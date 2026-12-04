/* PTY layer for mlrex: forkpty + shell spawn + resize, macOS <util.h>. */

#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/fail.h>
#include <caml/unixsupport.h>

#include <util.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <CommonCrypto/CommonDigest.h>
#include <libproc.h>
#include <sys/proc.h>

/* spawn shell rows cols -> (master_fd, pid)
   The child exec's the user's shell as a login shell with TERM set. */
static value spawn(value shell, value cols, value rows, value cwd, value args, value resume) {
  CAMLparam5(shell, cols, rows, cwd, args);
  CAMLxparam1(resume);
  CAMLlocal1(pair);
  char *argv[130];
  size_t argc = args == Val_unit ? 0 : Wosize_val(args);
  if (argc > 128) caml_invalid_argument("too many shell arguments");
  for (size_t i = 0; i < argc; i++)
    argv[i + 1] = (char *)String_val(Field(args, i));
  argv[argc + 1] = NULL;
  struct winsize ws;
  memset(&ws, 0, sizeof ws);
  ws.ws_col = (unsigned short)Int_val(cols);
  ws.ws_row = (unsigned short)Int_val(rows);

  int master = -1;
  pid_t pid = forkpty(&master, NULL, NULL, &ws);
  if (pid < 0) caml_failwith("mlpty_spawn: forkpty failed");
  if (pid == 0) {
    /* child */
    signal(SIGPIPE, SIG_DFL);
    /* A nested terminal must never propagate its parent's credentials or
       one-shot startup instructions. Only the PTY child gets the new token. */
    unsetenv("OSC7577_TOKEN");
    unsetenv("MLREX_RESUME_FILE");
    unsetenv("MLREX_RESUME_HELPER");
    unsetenv("MLREX_RESUME_MODE");
    if (resume != Val_unit) {
      const char *token = String_val(Field(resume, 0));
      if (*token && setenv("OSC7577_TOKEN", token, 1) != 0) _exit(127);
      const char *file = String_val(Field(resume, 1));
      if (*file) {
        char mode[64];
        snprintf(mode, sizeof mode, "%s:%d", Bool_val(Field(resume, 3)) ? "exec" : "job", getpid());
        if (setenv("MLREX_RESUME_MODE", mode, 1) != 0 ||
            setenv("MLREX_RESUME_FILE", file, 1) != 0 ||
            setenv("MLREX_RESUME_HELPER", String_val(Field(resume, 2)), 1) != 0) _exit(127);
      }
    }
    /* An OSC 7 directory may have disappeared since the session was
       saved. In that case inherit the ordinary launch directory. */
    if (caml_string_length(cwd) && String_val(cwd)[0] == '/')
      (void)chdir(String_val(cwd));
    const char *sh = String_val(shell);
    if (!sh || !*sh) sh = "/bin/zsh";
    setenv("TERM", "xterm-256color", 1);
    setenv("COLORTERM", "truecolor", 1);
    /* shell integration: for zsh, point ZDOTDIR at an integration dir
       prepared by the parent (env MLREX_ZDOTDIR) so OSC7 cwd reporting
       and prompt hooks are active without touching the user's config */
    const char *zdot = getenv("MLREX_ZDOTDIR");
    if (zdot && *zdot && strstr(sh, "zsh")) {
      const char *user = getenv("ZDOTDIR");
      if (user && !strcmp(user, zdot)) user = getenv("MLREX_USER_ZDOTDIR");
      setenv("MLREX_USER_ZDOTDIR", user ? user : "", 1);
      setenv("ZDOTDIR", zdot, 1);
    }
    /* login shell: argv[0] starts with '-' */
    char argv0[256];
    const char *base = strrchr(sh, '/');
    base = base ? base + 1 : sh;
    snprintf(argv0, sizeof argv0, "-%s", base);
    argv[0] = argc == 0 ? argv0 : (char *)sh;
    execv(sh, argv);
    _exit(127);
  }
  /* parent: nonblocking master so the frame loop never stalls */
  int flags = fcntl(master, F_GETFL, 0);
  fcntl(master, F_SETFL, flags | O_NONBLOCK);
  fcntl(master, F_SETFD, FD_CLOEXEC);

  pair = caml_alloc_tuple(2);
  Field(pair, 0) = Val_int(master);
  Field(pair, 1) = Val_int(pid);
  CAMLreturn(pair);
}

CAMLprim value mlpty_spawn_in(value shell, value cols, value rows, value cwd) {
  return spawn(shell, cols, rows, cwd, Val_unit, Val_unit);
}

CAMLprim value mlpty_spawn_args(value shell, value cols, value rows, value cwd, value args) {
  return spawn(shell, cols, rows, cwd, args, Val_unit);
}

CAMLprim value mlpty_spawn_session(value shell, value cols, value rows, value cwd, value params) {
  return spawn(shell, cols, rows, cwd, Field(params, 0), Field(params, 1));
}

/* OSC 7577 uses a suffix-keyed SHA-256, not HMAC. Verify in-process: the
   credential must never appear in a helper command line or a temporary file. */
CAMLprim value mlpty_resume_mac(value body, value token, value actual) {
  unsigned char hash[CC_SHA256_DIGEST_LENGTH];
  if (caml_string_length(actual) != sizeof(hash)*2) return Val_false;
  CC_SHA256_CTX ctx;
  CC_SHA256_Init(&ctx);
  CC_SHA256_Update(&ctx, String_val(body), (CC_LONG)caml_string_length(body));
  CC_SHA256_Update(&ctx, ":", 1);
  CC_SHA256_Update(&ctx, String_val(token), (CC_LONG)caml_string_length(token));
  CC_SHA256_Final(hash, &ctx);
  const char hex[] = "0123456789abcdef";
  unsigned diff = 0;
  for (size_t i = 0; i < sizeof(hash); ++i) {
    diff |= hex[hash[i] >> 4] ^ String_val(actual)[2*i];
    diff |= hex[hash[i] & 15] ^ String_val(actual)[2*i+1];
  }
  return Val_bool(diff == 0);
}

CAMLprim value mlpty_resume_unprivileged(value unit) {
  (void)unit;
  return Val_bool(getuid() != 0 && getuid() == geteuid() &&
                  getgid() == getegid() && !issetugid());
}

/* libproc identifies the actual owner (which may differ from the writer)
   and catches PID reuse. No ps command, environment dump or OSC 7 involved. */
CAMLprim value mlpty_resume_owner(value root, value owner) {
  CAMLparam2(root, owner);
  CAMLlocal3(some, info, cwd);
  struct proc_bsdinfo p, r;
  intnat n = Long_val(owner);
  if (n <= 0 || n > INT_MAX ||
      proc_pidinfo((int)n, PROC_PIDTBSDINFO, 0, &p, sizeof p) != sizeof p ||
      proc_pidinfo(Int_val(root), PROC_PIDTBSDINFO, 0, &r, sizeof r) != sizeof r ||
      p.pbi_status == SZOMB || p.pbi_uid != geteuid() || p.pbi_ruid != getuid() ||
      p.e_tdev == (uint32_t)-1 || p.e_tdev != r.e_tdev)
    CAMLreturn(Val_none);
  struct proc_vnodepathinfo paths;
  const char *dir = "";
  if (proc_pidinfo((int)n, PROC_PIDVNODEPATHINFO, 0, &paths, sizeof paths) == sizeof paths) {
    if (paths.pvi_rdir.vip_path[0] && strncmp(paths.pvi_rdir.vip_path, "/", sizeof(paths.pvi_rdir.vip_path)))
      CAMLreturn(Val_none);
    if (memchr(paths.pvi_cdir.vip_path, '\0', sizeof(paths.pvi_cdir.vip_path)))
      dir = paths.pvi_cdir.vip_path;
  }
  cwd = caml_copy_string(dir);
  info = caml_alloc_tuple(2);
  Field(info, 0) = Val_long(p.pbi_start_tvsec * 1000000 + p.pbi_start_tvusec);
  Field(info, 1) = cwd;
  some = caml_alloc_some(info);
  CAMLreturn(some);
}

CAMLprim value mlpty_foreground_group(value master) {
  return Val_int(tcgetpgrp(Int_val(master)));
}

/* No application credentials to transmit: ask the kernel who connected. */
CAMLprim value mlpty_same_user(value socket) {
  uid_t uid;
  gid_t gid;
  return Val_bool(getpeereid(Int_val(socket), &uid, &gid) == 0 && uid == geteuid());
}

/* read available bytes, up to max; returns "" on EOF/EIO or would-block */
CAMLprim value mlpty_read(value fd, value maxn) {
  CAMLparam2(fd, maxn);
  CAMLlocal1(s);
  int n = Int_val(maxn);
  if (n > 65536) n = 65536;
  s = caml_alloc_string(n);
  ssize_t got = read(Int_val(fd), Bytes_val(s), n);
  if (got <= 0) {
    CAMLreturn(caml_copy_string(""));
  }
  if ((size_t)got < (size_t)n) {
    value r = caml_alloc_string(got);
    memcpy(Bytes_val(r), Bytes_val(s), got);
    CAMLreturn(r);
  }
  CAMLreturn(s);
}

/* EOF/EIO detection: read returning 0 or error means child gone.
   Distinguished here: returns true when the fd hit end-of-file/error. */
CAMLprim value mlpty_eof(value fd) {
  CAMLparam1(fd);
  char b;
  /* peek via a zero-timeout probe: read with MSG trick is not portable on
     ttys; use ioctl FIONREAD plus a nonblocking read test is destructive.
     Instead: track child exit with waitpid in OCaml layer. Here just say no. */
  (void)b;
  CAMLreturn(Val_false);
}

CAMLprim value mlpty_write_from(value fd, value bytes, value offset) {
  CAMLparam3(fd, bytes, offset);
  mlsize_t len = caml_string_length(bytes);
  ssize_t off = Long_val(offset);
  if (off < 0 || (size_t)off > len) caml_invalid_argument("Pty.write_from");
  while (off < (ssize_t)len) {
    ssize_t w = write(Int_val(fd), Bytes_val(bytes) + off, len - off);
    if (w < 0) {
      if (errno == EAGAIN || errno == EWOULDBLOCK) break;
      if (errno == EINTR) continue;
      break;
    }
    off += w;
  }
  CAMLreturn(Val_int(off - Long_val(offset)));
}

CAMLprim value mlpty_write(value fd, value bytes) {
  return mlpty_write_from(fd, bytes, Val_int(0));
}

CAMLprim value mlpty_resize(value fd, value cols, value rows) {
  CAMLparam3(fd, cols, rows);
  struct winsize ws;
  memset(&ws, 0, sizeof ws);
  ws.ws_col = (unsigned short)Int_val(cols);
  ws.ws_row = (unsigned short)Int_val(rows);
  ioctl(Int_val(fd), TIOCSWINSZ, &ws);
  CAMLreturn(Val_unit);
}

/* non-blocking reap: returns pid status: 0 running, 1 exited, 2 signaled */
CAMLprim value mlpty_child_status(value pid) {
  CAMLparam1(pid);
  int st = 0;
  pid_t r;
  do { r = waitpid(Int_val(pid), &st, WNOHANG); } while (r < 0 && errno == EINTR);
  if (r == 0) CAMLreturn(Val_int(0));
  if (r < 0) CAMLreturn(Val_int(1)); /* already reaped or error: treat as gone */
  CAMLreturn(Val_int(WIFEXITED(st) ? 1 : 2));
}

CAMLprim value mlpty_close(value fd) {
  CAMLparam1(fd);
  close(Int_val(fd));
  CAMLreturn(Val_unit);
}

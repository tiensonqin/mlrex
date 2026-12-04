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

/* spawn shell rows cols -> (master_fd, pid)
   The child exec's the user's shell as a login shell with TERM set. */
CAMLprim value mlpty_spawn_in(value shell, value cols, value rows, value cwd) {
  CAMLparam4(shell, cols, rows, cwd);
  CAMLlocal1(pair);
  struct winsize ws;
  memset(&ws, 0, sizeof ws);
  ws.ws_col = (unsigned short)Int_val(cols);
  ws.ws_row = (unsigned short)Int_val(rows);

  int master = -1;
  pid_t pid = forkpty(&master, NULL, NULL, &ws);
  if (pid < 0) caml_failwith("mlpty_spawn: forkpty failed");
  if (pid == 0) {
    /* child */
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
    if (zdot && *zdot && strstr(sh, "zsh")) setenv("ZDOTDIR", zdot, 1);
    /* login shell: argv[0] starts with '-' */
    char argv0[256];
    const char *base = strrchr(sh, '/');
    base = base ? base + 1 : sh;
    snprintf(argv0, sizeof argv0, "-%s", base);
    execl(sh, argv0, (char *)NULL);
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

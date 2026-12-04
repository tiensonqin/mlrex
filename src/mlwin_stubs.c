/* Unified dark titlebar: titlebarAppearsTransparent + fullSizeContentView
   on every NSWindow, applied through the Objective-C runtime alone so no
   framework linkage beyond -lobjc is needed. */
#include <objc/objc.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/memory.h>
#include <string.h>
#include <sys/event.h>
#include <errno.h>
#include <caml/threads.h>
#include <caml/unixsupport.h>

/* One kqueue covers all pane subscriptions, including background tabs.
   Filters are tied to the open descriptor (close removes them); the worker
   never dereferences a pane or does I/O on a potentially recycled fd. */
CAMLprim value mlwin_wake_queue(value unit) {
  int fd = kqueue();
  if (fd == -1) caml_uerror("kqueue", Nothing);
  return Val_int(fd);
}

CAMLprim value mlwin_wake_arm(value queue, value socket, value write_pending) {
  struct kevent changes[2];
  EV_SET(&changes[0], Int_val(socket), EVFILT_READ, EV_ADD | EV_ONESHOT, 0, 0, NULL);
  EV_SET(&changes[1], Int_val(socket), EVFILT_WRITE, EV_ADD | EV_ONESHOT, 0, 0, NULL);
  int rc;
  do rc = kevent(Int_val(queue), changes, Bool_val(write_pending) ? 2 : 1, NULL, 0, NULL);
  while (rc == -1 && errno == EINTR);
  if (rc == -1) caml_uerror("kevent arm", Nothing);
  return Val_unit;
}

CAMLprim value mlwin_wake_wait(value queue, value stop) {
  int q = Int_val(queue), stop_fd = Int_val(stop), n;
  struct kevent ready[32];
  caml_enter_blocking_section();
  do n = kevent(q, NULL, 0, ready, 32, NULL); while (n == -1 && errno == EINTR);
  int err = errno;
  caml_leave_blocking_section();
  if (n == -1) caml_unix_error(err, "kevent wait", Nothing);
  for (int i = 0; i < n; ++i)
    if (ready[i].ident == (uintptr_t)stop_fd) return Val_false;
  return Val_true;
}

#define NSWindowStyleMaskFullSizeContentView (1UL << 15)

static void unify_one(id win) {
  /* titlebarAppearsTransparent = YES */
  ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setTitlebarAppearsTransparent:"), 1);
  /* titleVisibility = NSWindowTitleHidden (1) */
  ((void (*)(id, SEL, long))objc_msgSend)(win, sel_registerName("setTitleVisibility:"), 1);
  /* styleMask |= fullSizeContentView */
  unsigned long mask = ((unsigned long (*)(id, SEL))objc_msgSend)(win, sel_registerName("styleMask"));
  ((void (*)(id, SEL, unsigned long))objc_msgSend)(win, sel_registerName("setStyleMask:"), mask | NSWindowStyleMaskFullSizeContentView);
  /* keep the window movable by its background drag areas off: we drag
     the strip ourselves */
  ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setMovableByWindowBackground:"), 0);
  /* the system titlebar drag competes with in-app tab dragging in the
     unified strip: it moves the window underneath the pointer while the
     app is trying to reorder tabs. Disable it — the strip implements
     window dragging itself in OCaml (Wd_window). */
  ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setMovable:"), 0);
}

/* AppKit performs menu equivalents before mlrex consumes the SDL event.
   Match the shortcut chords in Terminal_app (including Find), not menu titles or
   an entire letter regardless of modifiers: e.g. Ctrl-Cmd-F is native
   Full Screen, and Quit/Hide are native rather than terminal commands. */
static BOOL reserved_equivalent(unsigned short c, unsigned long flags) {
  enum { shift = 1 << 17, ctrl = 1 << 18, opt = 1 << 19, cmd = 1 << 20 };
  unsigned long mods = flags & (shift | ctrl | opt | cmd);
  /* NSMenuItem may encode Shift in the character instead of the mask. */
  if (c >= 'A' && c <= 'Z') { c += 'a' - 'A'; mods |= shift; }
  if (c == '{' || c == '}') { c = c == '{' ? '[' : ']'; mods |= shift; }
  /* Reserve both the base Window > Minimize key and its alternates. */
  if (c == 'm')
    return mods == cmd || mods == (cmd | shift) || (mods & (cmd | opt)) == (cmd | opt);
  /* Close_pane handles Cmd-W even with extra modifiers; don't re-enable
     Window > Close All (Option-Cmd-W) when reserving Close. */
  if (c == 'w') return (mods & cmd) != 0;
  if (c == '\r' || c == 3) /* Return or keypad Enter */
    return mods == (cmd | shift) || mods == (cmd | opt) || mods == (cmd | opt | ctrl);
  if (c >= 0xf700 && c <= 0xf703) { /* AppKit Up, Down, Left, Right */
    return mods == (cmd | ctrl) || mods == (cmd | opt) || mods == (ctrl | opt)
        || (c >= 0xf702 && mods == (cmd | ctrl | shift));
  }
  if (c > 127 || c == 0) return 0;
  if (mods == cmd) return strchr("acdfgktv0123456789=+-_", c) != NULL;
  if (mods == (cmd | shift)) return strchr("dgpt[]+=-_", c) != NULL;
  return 0;
}

static id get_object(id obj, const char *name) {
  return ((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName(name));
}

/* SDL3 stores the updated area but does not notify Cocoa when the caret
   moves without a key event (PTY output, pane motion or a window move). */
CAMLprim value mlwin_invalidate_ime_coordinates(value cocoa_window) {
  id responder = get_object((id)Nativeint_val(cocoa_window), "firstResponder");
  if (responder && class_respondsToSelector(object_getClass(responder), sel_registerName("inputContext"))) {
    id context = get_object(responder, "inputContext");
    ((void (*)(id, SEL))objc_msgSend)(context, sel_registerName("invalidateCharacterCoordinates"));
  }
  return Val_unit;
}

static unsigned long get_unsigned(id obj, const char *name) {
  return ((unsigned long (*)(id, SEL))objc_msgSend)(obj, sel_registerName(name));
}

/* Variable-refresh display modes can omit a fixed refresh rate. Query the
   actual window's screen (not the application's main or key window). */
CAMLprim value mlwin_screen_max_fps(value cocoa_window) {
  id screen = get_object((id)Nativeint_val(cocoa_window), "screen");
  SEL fps = sel_registerName("maximumFramesPerSecond");
  if (!screen || !class_respondsToSelector(object_getClass(screen), fps)) return Val_int(0);
  return Val_long(((long (*)(id, SEL))objc_msgSend)(screen, fps));
}

static unsigned short single_character(id string) {
  if (get_unsigned(string, "length") != 1) return 0;
  return ((unsigned short (*)(id, SEL, unsigned long))objc_msgSend)(
      string, sel_registerName("characterAtIndex:"), 0);
}

static void strip_menu_shortcuts(id menu, id empty) {
  id items = get_object(menu, "itemArray");
  unsigned long n = get_unsigned(items, "count");
  for (unsigned long i = 0; i < n; i++) {
    id item = ((id (*)(id, SEL, unsigned long))objc_msgSend)(items, sel_registerName("objectAtIndex:"), i);
    unsigned short c = single_character(get_object(item, "keyEquivalent"));
    if (c && reserved_equivalent(c, get_unsigned(item, "keyEquivalentModifierMask")))
      ((void (*)(id, SEL, id))objc_msgSend)(item, sel_registerName("setKeyEquivalent:"), empty);
    id sub = get_object(item, "submenu");
    if (sub) strip_menu_shortcuts(sub, empty);
  }
}

/* On recent macOS, AppKit lazily inserts a system-hotkey-backed Minimize
   All *during* key dispatch, even if Minimize no longer has an equivalent.
   SDL's Cocoa event pump has already translated the key before AppKit's
   local monitors run. Suppress only the native copy of the minimize
   chords, never mouse menu actions or keys meant for a native dialog. */
static void guard_minimize_shortcuts(id app) {
  static id monitor;
  if (monitor) return;
  const unsigned long key_down_mask = 1UL << 10; /* NSEventMaskKeyDown */
  monitor = ((id (*)(id, SEL, unsigned long, id (^)(id)))objc_msgSend)(
      (id)objc_getClass("NSEvent"), sel_registerName("addLocalMonitorForEventsMatchingMask:handler:"),
      key_down_mask, ^id(id event) {
        if (!reserved_equivalent('m', get_unsigned(event, "modifierFlags"))) return event;
        unsigned short c = single_character(get_object(event, "charactersIgnoringModifiers"));
        if (c != 'm' && c != 'M') return event;
        id win = get_object(event, "window");
        return win && win == get_object(app, "mainWindow") && !get_object(app, "modalWindow")
            && !get_object(win, "attachedSheet") ? nil : event;
      });
}

CAMLprim value mlwin_unify(value unit) {
  id app = ((id (*)(id, SEL))objc_msgSend)((id)objc_getClass("NSApplication"), sel_registerName("sharedApplication"));
  /* a bare executable defaults to the prohibited activation policy: no
     key window, no mouse-moved events, clicks swallowed by activation.
     become a regular app and take focus so input actually arrives. */
  typedef long (*msg_l)(id, SEL, long);
  ((msg_l)objc_msgSend)(app, sel_registerName("setActivationPolicy:"), 0);
  typedef void (*msg_b)(id, SEL, int);
  ((msg_b)objc_msgSend)(app, sel_registerName("activateIgnoringOtherApps:"), 1);
  id menu = get_object(app, "mainMenu");
  if (menu) {
    id empty = ((id (*)(id, SEL, const char *))objc_msgSend)(
        (id)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), "");
    strip_menu_shortcuts(menu, empty);
  }
  guard_minimize_shortcuts(app);
  id wins = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("windows"));
  long n = ((long (*)(id, SEL))objc_msgSend)(wins, sel_registerName("count"));
  for (long i = 0; i < n; i++) {
    id win = ((id (*)(id, SEL, long))objc_msgSend)(wins, sel_registerName("objectAtIndex:"), i);
    unify_one(win);
  }
  return Val_unit;
}

CAMLprim value mlwin_move_window(value x, value y) {
  id app = ((id (*)(id, SEL))objc_msgSend)((id)objc_getClass("NSApplication"), sel_registerName("sharedApplication"));
  id wins = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("windows"));
  long n = ((long (*)(id, SEL))objc_msgSend)(wins, sel_registerName("count"));
  if (n < 1) return Val_unit;
  id win = ((id (*)(id, SEL, long))objc_msgSend)(wins, sel_registerName("objectAtIndex:"), 0);
  /* key window actually — use mainWindow */
  id main = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("mainWindow"));
  if (main) win = main;
  typedef struct { double x, y; } P;
  P p = { Double_val(x), Double_val(y) };
  ((void (*)(id, SEL, P))objc_msgSend)(win, sel_registerName("setFrameOrigin:"), p);
  return Val_unit;
}

typedef struct { double x, y; } mlwin_point;
typedef struct { double x, y, w, h; } mlwin_rect;

static id main_window(void) {
  id app = ((id (*)(id, SEL))objc_msgSend)((id)objc_getClass("NSApplication"), sel_registerName("sharedApplication"));
  id win = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("mainWindow"));
  if (!win) {
    id wins = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("windows"));
    if (((long (*)(id, SEL))objc_msgSend)(wins, sel_registerName("count")) > 0)
      win = ((id (*)(id, SEL, long))objc_msgSend)(wins, sel_registerName("objectAtIndex:"), 0);
  }
  return win;
}

CAMLprim value mlwin_frame(value unit) {
  CAMLparam0();
  CAMLlocal1(t);
  id win = main_window();
  if (!win) { t = caml_alloc_tuple(4); for (int i = 0; i < 4; i++) Store_field(t, i, caml_copy_double(0)); CAMLreturn(t); }
  mlwin_rect fr = ((mlwin_rect (*)(id, SEL))objc_msgSend)(win, sel_registerName("frame"));
  t = caml_alloc_tuple(4);
  Store_field(t, 0, caml_copy_double(fr.x));
  Store_field(t, 1, caml_copy_double(fr.y));
  Store_field(t, 2, caml_copy_double(fr.w));
  Store_field(t, 3, caml_copy_double(fr.h));
  CAMLreturn(t);
}

CAMLprim value mlwin_mouse_screen(value unit) {
  /* current mouse location in screen coords (AppKit bottom-left origin) */
  CAMLparam0();
  CAMLlocal1(t);
  id win = main_window();
  mlwin_point p = { 0, 0 };
  if (win) {
    id ev = ((id (*)(id, SEL))objc_msgSend)(win, sel_registerName("currentEvent"));
    if (ev) p = ((mlwin_point (*)(id, SEL))objc_msgSend)((id)objc_getClass("NSEvent"), sel_registerName("mouseLocation"));
    else p = ((mlwin_point (*)(id, SEL))objc_msgSend)((id)objc_getClass("NSEvent"), sel_registerName("mouseLocation"));
  }
  t = caml_alloc_tuple(2);
  Store_field(t, 0, caml_copy_double(p.x));
  Store_field(t, 1, caml_copy_double(p.y));
  CAMLreturn(t);
}

/* Cursor shapes: SDL owns cursor state for its windows, but its public
   API doesn't cover the splitResize variants; push NSCursor directly.
   The app calls this from its window-level mouse router on hover change. */
CAMLprim value mlwin_set_cursor(value name) {
  const char *n = String_val(name);
  id cls = (id)objc_getClass("NSCursor");
  id cur = 0;
  if (!strcmp(n, "resize-x"))
    cur = ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("resizeLeftRightCursor"));
  else if (!strcmp(n, "resize-y"))
    cur = ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("resizeUpDownCursor"));
  else if (!strcmp(n, "ibeam"))
    cur = ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("IBeamCursor"));
  else if (!strcmp(n, "hand"))
    cur = ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("pointingHandCursor"));
  else
    cur = ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("arrowCursor"));
  if (cur) ((void (*)(id, SEL))objc_msgSend)(cur, sel_registerName("set"));
  return Val_unit;
}

/* An OSC8 label can conceal a local file or a custom-scheme handler.
   Show the actual target before handing such a URI to Launch Services. */
CAMLprim value mlwin_confirm_open_uri(value uri) {
  id (*msg)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
  id (*string)(id, SEL, const char *) = (id (*)(id, SEL, const char *))objc_msgSend;
  void (*set)(id, SEL, id) = (void (*)(id, SEL, id))objc_msgSend;
  id (*add)(id, SEL, id) = (id (*)(id, SEL, id))objc_msgSend;
  id strings = (id)objc_getClass("NSString");
  SEL utf8 = sel_registerName("stringWithUTF8String:");
  id target = string(strings, utf8, String_val(uri));
  if (!target) return Val_false;
  id alert = msg((id)objc_getClass("NSAlert"), sel_registerName("new"));
  set(alert, sel_registerName("setMessageText:"), string(strings, utf8, "Open this terminal link?"));
  set(alert, sel_registerName("setInformativeText:"), target);
  add(alert, sel_registerName("addButtonWithTitle:"), string(strings, utf8, "Cancel"));
  add(alert, sel_registerName("addButtonWithTitle:"), string(strings, utf8, "Open"));
  long result = ((long (*)(id, SEL))objc_msgSend)(alert, sel_registerName("runModal"));
  ((void (*)(id, SEL))objc_msgSend)(alert, sel_registerName("release"));
  return Val_bool(result == 1001); /* NSAlertSecondButtonReturn */
}

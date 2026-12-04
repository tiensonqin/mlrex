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

static void reserve_pane_shortcuts(id app) {
  /* AppKit menu equivalents run before SDL receives the key. Keep
     Cmd-W and Option-Cmd-M for pane commands without taking Cmd-M
     away from the native window's Minimize item. */
  typedef id (*msg_id)(id, SEL);
  typedef long (*msg_len)(id, SEL);
  id menu = ((msg_id)objc_msgSend)(app, sel_registerName("mainMenu"));
  if (!menu) return;
  id strcls = (id)objc_getClass("NSString");
  id empty = ((id (*)(id, SEL, const char *))objc_msgSend)(
      ((msg_id)objc_msgSend)(strcls, sel_registerName("alloc")),
      sel_registerName("initWithUTF8String:"), "");
  id items = ((msg_id)objc_msgSend)(menu, sel_registerName("itemArray"));
  long n = ((msg_len)objc_msgSend)(items, sel_registerName("count"));
  for (long i = 0; i < n; i++) {
    id it = ((id (*)(id, SEL, long))objc_msgSend)(items, sel_registerName("objectAtIndex:"), i);
    id sub = ((msg_id)objc_msgSend)(it, sel_registerName("submenu"));
    if (!sub) continue;
    id sitems = ((msg_id)objc_msgSend)(sub, sel_registerName("itemArray"));
    long m = ((msg_len)objc_msgSend)(sitems, sel_registerName("count"));
    for (long j = 0; j < m; j++) {
      id sit = ((id (*)(id, SEL, long))objc_msgSend)(sitems, sel_registerName("objectAtIndex:"), j);
      id ke = ((msg_id)objc_msgSend)(sit, sel_registerName("keyEquivalent"));
      if (!ke) continue;
      if (((msg_len)objc_msgSend)(ke, sel_registerName("length")) == 1) {
        unsigned short c = ((unsigned short (*)(id, SEL, unsigned long))objc_msgSend)(
            ke, sel_registerName("characterAtIndex:"), 0);
        unsigned long modifiers = ((unsigned long (*)(id, SEL))objc_msgSend)(
            sit, sel_registerName("keyEquivalentModifierMask"));
        const unsigned long option_command = (1UL << 19) | (1UL << 20);
        if (c == 'w' || (c == 'm' && modifiers == option_command))
          ((void (*)(id, SEL, id))objc_msgSend)(sit, sel_registerName("setKeyEquivalent:"), empty);
      }
    }
  }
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
  reserve_pane_shortcuts(app);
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

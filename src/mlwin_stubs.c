/* Unified dark titlebar: titlebarAppearsTransparent + fullSizeContentView
   on every NSWindow, applied through the Objective-C runtime alone so no
   framework linkage beyond -lobjc is needed. */
#include <objc/objc.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/memory.h>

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

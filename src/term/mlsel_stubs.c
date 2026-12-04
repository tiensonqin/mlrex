/* Selection bindings for libghostty-vt: grid refs, drag gestures, copy.
   Struct layouts mirror the arm64 manifest (verified via ghostty_type_json):
   GridRef 24B {size u64@0, node ptr@8, x u16@16, y u16@18}
   point 24B {tag i32@0, x u16@8, y u32@12}  (tag 1 = viewport)
   SurfacePosition 16B {x f64@0, y f64@8}
   Geometry 16B {columns u32@0, cell_width u32@4, padding_left u32@8, screen_height u32@12}
   Selection 64B {size u64@0, start GridRef@8, end GridRef@32, rectangle bool@56}
   selectionFormatOptions 24B {size u64@0, emit i32@8, unwrap bool@12, trim bool@13, selection ptr@16} */
#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/fail.h>
#include <string.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>

typedef void *gh_term;
extern void *mlterm_ghostty_handle(value vt);

/* GhosttyPoint-by-value: the ABI passes the 24-byte struct itself, not
   a pointer (mirrors mygo's purego signature). layout: tag i32@0, x u16@8,
   y u32@12, tail padding to 24. */
typedef struct {
  int32_t tag;
  int32_t _p0;
  uint16_t x;
  uint16_t _p1;
  uint32_t y;
  uint64_t _p2;
} gh_point_val;
extern int ghostty_terminal_grid_ref(gh_term t, gh_point_val point, void *out_ref);
extern int ghostty_selection_gesture_new(uintptr_t alloc, void *out);
extern int ghostty_selection_gesture_free(void *g, gh_term t);
extern int ghostty_selection_gesture_event_new(uintptr_t alloc, void *out, int type);
extern int ghostty_selection_gesture_event_free(void *ev);
extern int ghostty_selection_gesture_event_set(void *ev, int opt, const void *data);
extern int ghostty_selection_gesture_event(void *g, gh_term t, void *ev, void *out_selection);
typedef struct { uintptr_t size, node; uint16_t x, y; } grid_ref;
typedef struct { uintptr_t size; grid_ref start, end; bool rectangle; } selection;
typedef struct { uintptr_t size; int32_t emit; bool unwrap, trim; selection *sel; } format_opts;
extern int ghostty_terminal_selection_format_alloc(gh_term t, uintptr_t alloc, format_opts opts, void *out_ptr, void *out_len);
extern void ghostty_free(uintptr_t alloc, void *ptr, uintptr_t len);

/* a gesture bundle: the gesture plus its reusable event objects */
typedef struct {
  void *g;
  void *press, *release, *drag;
  /* stable storage for event payloads in case ghostty retains the
     pointers rather than copying them */
  double pos[2];
  uint64_t time_ns;
  uint32_t geo[4];
  int rect;
  unsigned char refbuf[24];
} ml_sel_gesture;

/* build a viewport point for cell col x, row y and read the grid ref.
   returns the 24-byte ref as an OCaml bytes, or empty bytes on failure. */
CAMLprim value mlterm_grid_ref(value term, value x, value y) {
  CAMLparam3(term, x, y);
  CAMLlocal1(out);
  gh_point_val pt;
  memset(&pt, 0, sizeof pt);
  pt.tag = 1;                                     /* viewport */
  pt.x = (uint16_t)Int_val(x);
  pt.y = (uint32_t)Int_val(y);
  unsigned char ref[24];
  memset(ref, 0, sizeof ref);
  *(uint64_t *)(ref + 0) = 24;                    /* size */
  gh_term t = (gh_term)mlterm_ghostty_handle(term);
  int rc = ghostty_terminal_grid_ref(t, pt, ref);
  if (rc != 0) {
    out = caml_alloc_string(0);
  } else {
    out = caml_alloc_string(24);
    memcpy(Bytes_val(out), ref, 24);
  }
  CAMLreturn(out);
}

CAMLprim value mlsel_gesture_create(value unit) {
  CAMLparam1(unit);
  ml_sel_gesture *b = calloc(1, sizeof(ml_sel_gesture));
  if (ghostty_selection_gesture_new(0, &b->g) != 0) { free(b); caml_failwith("gesture_new"); }
  if (ghostty_selection_gesture_event_new(0, &b->press, 0) != 0 ||
      ghostty_selection_gesture_event_new(0, &b->release, 1) != 0 ||
      ghostty_selection_gesture_event_new(0, &b->drag, 2) != 0) {
    caml_failwith("gesture_event_new");
  }
  /* double-click interval 500ms, repeat distance 4px — platform-feel defaults */
  uint64_t interval = 500ULL * 1000 * 1000;
  double dist = 4.0;
  ghostty_selection_gesture_event_set(b->press, 3 /*? repeat interval is opt 4*/, &interval);
  ghostty_selection_gesture_event_set(b->press, 4, &interval);
  ghostty_selection_gesture_event_set(b->press, 2, &dist);
  CAMLreturn((value)caml_copy_nativeint((intnat)b));
}

/* press/drag/release: each returns the current selection as a 64-byte
   OCaml bytes (all-zero size field when there is none). */

static value run_event(ml_sel_gesture *b, void *ev, gh_term t) {
  CAMLparam0();
  CAMLlocal1(out);
  unsigned char sel[64];
  memset(sel, 0, sizeof sel);
  *(uint64_t *)(sel + 0) = 64;
  const char *skip = getenv("MLSEL_SKIP_EVENT");
  if (!(skip && *skip))
    ghostty_selection_gesture_event(b->g, t, ev, sel);
  out = caml_alloc_string(64);
  memcpy(Bytes_val(out), sel, 64);
  CAMLreturn(out);
}

CAMLprim value mlsel_press(value gest, value term, value refb, value x, value y, value ns) {
  CAMLparam5(gest, term, refb, x, y);
  CAMLxparam1(ns);
  ml_sel_gesture *b = (ml_sel_gesture *)(uintptr_t)Nativeint_val(gest);
  gh_term t = (gh_term)mlterm_ghostty_handle(term);
  b->pos[0] = Double_val(x); b->pos[1] = Double_val(y);
  b->time_ns = (uint64_t)Int64_val(ns);
  memcpy(b->refbuf, Bytes_val(refb), 24);
  ghostty_selection_gesture_event_set(b->press, 0, b->refbuf);  /* ref */
  ghostty_selection_gesture_event_set(b->press, 1, b->pos);     /* position */
  ghostty_selection_gesture_event_set(b->press, 3, &b->time_ns);/* time */
  CAMLreturn(run_event(b, b->press, t));
}
CAMLprim value mlsel_press_bytecode(value *argv, int argn) {
  return mlsel_press(argv[0], argv[1], argv[2], argv[3], argv[4], argv[5]);
}

CAMLprim value mlsel_drag(value gest, value term, value refb, value x, value y,
                          value cols, value cellw, value padleft, value height) {
  CAMLparam5(gest, term, refb, x, y);
  CAMLxparam4(cols, cellw, padleft, height);
  ml_sel_gesture *b = (ml_sel_gesture *)(uintptr_t)Nativeint_val(gest);
  gh_term t = (gh_term)mlterm_ghostty_handle(term);
  b->pos[0] = Double_val(x); b->pos[1] = Double_val(y);
  b->geo[0] = (uint32_t)Int_val(cols); b->geo[1] = (uint32_t)Int_val(cellw);
  b->geo[2] = (uint32_t)Int_val(padleft); b->geo[3] = (uint32_t)Int_val(height);
  b->rect = 0;
  memcpy(b->refbuf, Bytes_val(refb), 24);
  ghostty_selection_gesture_event_set(b->drag, 0, b->refbuf);
  ghostty_selection_gesture_event_set(b->drag, 1, b->pos);
  ghostty_selection_gesture_event_set(b->drag, 8, b->geo);
  ghostty_selection_gesture_event_set(b->drag, 7, &b->rect);
  CAMLreturn(run_event(b, b->drag, t));
}
CAMLprim value mlsel_drag_bytecode(value *argv, int argn) {
  return mlsel_drag(argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6], argv[7], argv[8]);
}

CAMLprim value mlsel_release(value gest, value term, value refb) {
  CAMLparam3(gest, term, refb);
  ml_sel_gesture *b = (ml_sel_gesture *)(uintptr_t)Nativeint_val(gest);
  gh_term t = (gh_term)mlterm_ghostty_handle(term);
  memcpy(b->refbuf, Bytes_val(refb), 24);
  ghostty_selection_gesture_event_set(b->release, 0, b->refbuf);
  CAMLreturn(run_event(b, b->release, t));
}

/* copy the selection as text: empty string when there is none. */
static value format(gh_term t, selection *sel) {
  CAMLparam0();
  CAMLlocal1(out);
  format_opts opts = { .size = sizeof opts, .unwrap = true, .trim = true, .sel = sel };
  void *buf = NULL;
  uintptr_t len = 0;
  int rc = ghostty_terminal_selection_format_alloc(t, 0, opts, &buf, &len);
  if (rc != 0 || !buf || len == 0) {
    out = caml_alloc_string(0);
  } else {
    out = caml_alloc_string(len);
    memcpy(Bytes_val(out), buf, len);
  }
  if (buf) ghostty_free(0, buf, len);
  CAMLreturn(out);
}

CAMLprim value mlsel_format(value term) {
  return format(mlterm_ghostty_handle(term), NULL);
}

/* Resolve absolute SCREEN points immediately before copying: grid refs are
   only valid until the next terminal mutation. No viewport changes needed. */
CAMLprim value mlsel_screen_text(value term, value sx, value sy, value ex, value ey) {
  gh_term t = mlterm_ghostty_handle(term);
  selection s = { .size = sizeof s, .start.size = sizeof(grid_ref), .end.size = sizeof(grid_ref) };
  gh_point_val a = { .tag = 2, .x = Int_val(sx), .y = Int_val(sy) };
  gh_point_val b = { .tag = 2, .x = Int_val(ex), .y = Int_val(ey) };
  if (ghostty_terminal_grid_ref(t, a, &s.start) || ghostty_terminal_grid_ref(t, b, &s.end))
    return caml_copy_string("");
  return format(t, &s);
}

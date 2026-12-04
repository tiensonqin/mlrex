/* OCaml bindings for libghostty-vt: terminal emulation core.

   Synchronous design with no OCaml callbacks: program-input responses the
   terminal writes back (writePTY) are buffered in C during vt_write and
   drained by mlterm_take_pty_out. State (title, pwd, cursor, scrollbar)
   is polled after writes.

   Cell reading v0 uses the grid-ref API: one ref per cell, graphemes and
   style extracted per ref. Struct layouts mirror the C API of the pinned
   dylib (sha256-checked at download time in tools/fetch_ghostty.sh). */

#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <string.h>
#include <stdlib.h>
#include <stdint.h>
#include <stdbool.h>

/* ---- minimal mirrored types of the C API ---- */

typedef struct { uint8_t r, g, b; } g_rgb;

/* GhosttyStyleColor: tag + padding + union(palette index u8, rgb). */
typedef struct {
  int32_t tag;
  int32_t _pad;
  uint8_t value[8];
} g_style_color;

/* GhosttyStyle — layout per vt/types.go (size first). */
typedef struct {
  uintptr_t size;
  g_style_color fg, bg, underline_color;
  bool bold, italic, faint, blink, inverse, invisible, strikethrough, overline;
  int32_t underline;
} g_style;

/* GhosttyGridRef — a cell reference valid until the terminal changes. */
typedef struct {
  uintptr_t size;
  uintptr_t node;
  uint16_t x, y;
} g_grid_ref;

/* GhosttyPoint whose value is a coordinate. */
typedef struct {
  int32_t tag;
  int32_t _pad;
  uint16_t x;
  uint16_t _pad2;
  uint32_t y;
  uint64_t _pad3;
} g_point;

/* GhosttyString. */
typedef struct { uintptr_t ptr, len; } g_string;

/* ---- imported symbols (linked directly against libghostty-vt) ---- */

extern int32_t ghostty_terminal_new(uintptr_t alloc, uintptr_t *out, uint16_t cols, uint16_t rows);
extern int32_t ghostty_terminal_free(uintptr_t t);
extern int32_t ghostty_terminal_reset(uintptr_t t);
extern int32_t ghostty_terminal_resize(uintptr_t t, uint16_t cols, uint16_t rows, uint16_t cw, uint16_t ch);
extern int32_t ghostty_terminal_set(uintptr_t t, uint32_t opt, uintptr_t value);
extern int32_t ghostty_terminal_get(uintptr_t t, uint32_t data, uintptr_t out);
extern int32_t ghostty_terminal_vt_write(uintptr_t t, uintptr_t ptr, uintptr_t len);
extern int32_t ghostty_terminal_grid_ref(uintptr_t t, g_point p, g_grid_ref *out);
extern int32_t ghostty_grid_ref_graphemes(g_grid_ref *ref, uint32_t *buf, uintptr_t len, uintptr_t *n);
extern int32_t ghostty_grid_ref_cell(g_grid_ref *ref, uint64_t *out);
extern int32_t ghostty_cell_get(uint64_t cell, int32_t data, void *out);
extern int32_t ghostty_grid_ref_style(g_grid_ref *ref, g_style *out);

/* mouse encoder API (opaque handles) */
extern int32_t ghostty_mouse_encoder_new(uintptr_t alloc, uintptr_t *out);
extern void ghostty_mouse_encoder_free(uintptr_t enc);
extern void ghostty_mouse_encoder_setopt(uintptr_t enc, int32_t opt, const void *value);
extern void ghostty_mouse_encoder_setopt_from_terminal(uintptr_t enc, uintptr_t term);
extern int32_t ghostty_mouse_encoder_encode(uintptr_t enc, uintptr_t ev, uint8_t *buf, uintptr_t len, uintptr_t *written);
extern int32_t ghostty_mouse_event_new(uintptr_t alloc, uintptr_t *out);
extern void ghostty_mouse_event_free(uintptr_t ev);
extern void ghostty_mouse_event_set_action(uintptr_t ev, int32_t action);
extern void ghostty_mouse_event_set_button(uintptr_t ev, int32_t button);
extern void ghostty_mouse_event_clear_button(uintptr_t ev);
extern void ghostty_mouse_event_set_mods(uintptr_t ev, uint16_t mods);
typedef struct { float x, y; } g_mouse_pos;
extern void ghostty_mouse_event_set_position(uintptr_t ev, g_mouse_pos pos);
extern int32_t ghostty_grid_ref_hyperlink_uri(const void *ref, uint8_t *buf, uintptr_t len, uintptr_t *written);

/* result codes: 0 = success (verify against the dylib at runtime) */

/* ---- terminal object ---- */

typedef struct {
  uintptr_t h;
  /* writePTY capture buffer */
  uint8_t *pty_buf;
  size_t pty_len, pty_cap;
  char prompt_events[64];
  size_t prompt_len;
  char notify_title[256], notify_body[1024];
} mlterm;

/* Effect payloads are borrowed for the duration of vt_write. Only retain
   bounded copies; no callback enters OCaml or launches a process. Layouts
   and selectors are from the bundled befcdfd2c3a1 ABI, not Ghostty main. */
typedef struct { size_t size; g_string title, body; } desktop_request;
typedef struct { size_t size; int32_t kind, prompt_kind; } prompt_prefix;
static void copy_effect(char *dst, size_t cap, g_string s) {
  size_t n = s.len < cap ? s.len : cap - 1;
  if (n && s.ptr) memcpy(dst, (const char *)s.ptr, n);
  dst[n] = 0;
}
static void on_desktop(uintptr_t handle, mlterm *t, const desktop_request *n) {
  (void)handle;
  copy_effect(t->notify_title, sizeof t->notify_title, n->title);
  copy_effect(t->notify_body, sizeof t->notify_body, n->body);
}
static void on_prompt(uintptr_t handle, mlterm *t, const prompt_prefix *p) {
  (void)handle;
  char event = (p->kind == 1 && p->prompt_kind == 0) ? 'A' : p->kind == 3 ? 'C' : 0;
  if (event) {
    /* Preserve the final prompt state even in a batch with excessive OSCs. */
    if (t->prompt_len == sizeof t->prompt_events) --t->prompt_len;
    t->prompt_events[t->prompt_len++] = event;
  }
}

#define Mlterm_val(v) (*(mlterm **)Data_custom_val(v))

static void mlterm_finalize(value v) {
  mlterm *t = Mlterm_val(v);
  if (t) {
    if (t->h) ghostty_terminal_free(t->h);
    free(t->pty_buf);
    free(t);
  }
}

static struct custom_operations mlterm_ops = {
  "mlrex.ghostty_terminal",
  mlterm_finalize,
  custom_compare_default,
  custom_hash_default,
  custom_serialize_default,
  custom_deserialize_default,
  custom_compare_ext_default,
  custom_fixed_length_default
};

/* Pinned GhosttyDeviceAttributes layout (vt/device.h). Report a VT220
   family device, firmware 0, with no vendor-specific extensions. */
typedef struct {
  struct { uint16_t level, features[64]; size_t count; } primary;
  struct { uint16_t type, firmware, rom; } secondary;
  struct { uint32_t unit_id; } tertiary;
} device_attrs;
static bool attributes(uintptr_t h, mlterm *t, device_attrs *a) {
  (void)h; (void)t;
  *a = (device_attrs){ .primary.level = 62, .secondary.type = 1 };
  return true;
}

/* Accept only numeric cursor position, secondary device attribute and
   mode reports. No OSC, clipboard data or arbitrary strings become input. */
static void capture_report(uintptr_t h, mlterm *t, const uint8_t *s, size_t n) {
  (void)h;
  if (n < 5 || n > 32 || s[0] != 27 || s[1] != '[') return;
  size_t start = 2, end = n - 1;
  if (s[2] == '>' && s[end] == 'c') ++start;  /* DA2 */
  else if (s[end] == 'y' && s[end-1] == '$') {  /* DECRPM */
    if (s[2] == '?') ++start;
    --end;
  } else if (s[end] != 'R') return;  /* CPR */
  for (size_t i = start; i < end; ++i)
    if (s[i] != ';' && !(s[i] >= '0' && s[i] <= '9')) return;
  if (t->pty_len + n > t->pty_cap) {
    size_t cap = t->pty_cap ? 2*t->pty_cap : 128;
    uint8_t *p = realloc(t->pty_buf, cap);
    if (!p) return;
    t->pty_buf = p; t->pty_cap = cap;
  }
  memcpy(t->pty_buf + t->pty_len, s, n); t->pty_len += n;
}

/* selection bindings need the raw ghostty handle behind the custom block */
void *mlterm_ghostty_handle(value vt) {
  return (void *)(uintptr_t)Mlterm_val(vt)->h;
}

CAMLprim value mlterm_create(value cols, value rows) {
  CAMLparam2(cols, rows);
  CAMLlocal1(v);
  mlterm *t = calloc(1, sizeof(mlterm));
  if (!t) caml_failwith("mlterm_create: out of memory");
  int32_t rc = ghostty_terminal_new(0, &t->h, (uint16_t)Int_val(cols), (uint16_t)Int_val(rows));
  if (rc != 0 || t->h == 0) {
    free(t);
    caml_failwith("mlterm_create: ghostty_terminal_new failed");
  }
  ghostty_terminal_set(t->h, 0 /* USERDATA */, (uintptr_t)t);
  ghostty_terminal_set(t->h, 8 /* DEVICE_ATTRIBUTES */, (uintptr_t)attributes);
  ghostty_terminal_set(t->h, 29 /* DESKTOP_NOTIFICATION */, (uintptr_t)on_desktop);
  ghostty_terminal_set(t->h, 42 /* SEMANTIC_PROMPT */, (uintptr_t)on_prompt);
  v = caml_alloc_custom(&mlterm_ops, sizeof(mlterm *), 0, 1);
  Mlterm_val(v) = t;
  CAMLreturn(v);
}

CAMLprim value mlterm_take_effects(value vt) {
  CAMLparam1(vt);
  CAMLlocal4(result, prompts, title, body);
  mlterm *t = Mlterm_val(vt);
  prompts = caml_alloc_initialized_string(t->prompt_len, t->prompt_events);
  title = caml_copy_string(t->notify_title);
  body = caml_copy_string(t->notify_body);
  t->prompt_len = 0;
  t->notify_title[0] = t->notify_body[0] = 0;
  result = caml_alloc_tuple(3);
  Field(result, 0) = prompts; Field(result, 1) = title; Field(result, 2) = body;
  CAMLreturn(result);
}

CAMLprim value mlterm_write(value vt, value bytes) {
  CAMLparam2(vt, bytes);
  mlterm *t = Mlterm_val(vt);
  mlsize_t len = caml_string_length(bytes);
  if (len > 0)
    ghostty_terminal_vt_write(t->h, (uintptr_t)Bytes_val(bytes), (uintptr_t)len);
  CAMLreturn(Val_unit);
}

CAMLprim value mlterm_set_scrollback_lines(value vt, value n) {
  size_t limit = Long_val(n);
  /* GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES in the bundled dylib. */
  if (Long_val(n) < 0 || ghostty_terminal_set(Mlterm_val(vt)->h, 28, (uintptr_t)&limit))
    caml_invalid_argument("Mlterm.set_scrollback_lines");
  return Val_unit;
}

CAMLprim value mlterm_write_reports(value vt, value bytes) {
  CAMLparam2(vt, bytes);
  mlterm *t = Mlterm_val(vt);
  t->pty_len = 0;
  ghostty_terminal_set(t->h, 1 /* WRITE_PTY */, (uintptr_t)capture_report);
  ghostty_terminal_vt_write(t->h, (uintptr_t)Bytes_val(bytes), caml_string_length(bytes));
  ghostty_terminal_set(t->h, 1, 0);
  CAMLreturn(Val_bool(t->pty_len != 0));
}

CAMLprim value mlterm_resize(value vt, value cols, value rows, value cw, value ch) {
  CAMLparam5(vt, cols, rows, cw, ch);
  mlterm *t = Mlterm_val(vt);
  ghostty_terminal_resize(t->h, (uint16_t)Int_val(cols), (uint16_t)Int_val(rows),
                          (uint16_t)Int_val(cw), (uint16_t)Int_val(ch));
  CAMLreturn(Val_unit);
}

/* terminal_get data selectors (vt/terminal.go) */
#define DATA_COLS 1
#define DATA_ROWS 2
#define DATA_CURSOR_X 3
#define DATA_CURSOR_Y 4
#define DATA_SCROLLBAR 9
#define DATA_TITLE 12
#define DATA_PWD 13

CAMLprim value mlterm_size(value vt) {
  CAMLparam1(vt);
  CAMLlocal1(v);
  mlterm *t = Mlterm_val(vt);
  uint16_t c = 0, r = 0;
  ghostty_terminal_get(t->h, DATA_COLS, (uintptr_t)&c);
  ghostty_terminal_get(t->h, DATA_ROWS, (uintptr_t)&r);
  v = caml_alloc_tuple(2);
  Field(v, 0) = Val_int(c);
  Field(v, 1) = Val_int(r);
  CAMLreturn(v);
}

CAMLprim value mlterm_cursor(value vt) {
  CAMLparam1(vt);
  CAMLlocal1(v);
  mlterm *t = Mlterm_val(vt);
  uint16_t x = 0, y = 0;
  ghostty_terminal_get(t->h, DATA_CURSOR_X, (uintptr_t)&x);
  ghostty_terminal_get(t->h, DATA_CURSOR_Y, (uintptr_t)&y);
  v = caml_alloc_tuple(2);
  Field(v, 0) = Val_int(x);
  Field(v, 1) = Val_int(y);
  CAMLreturn(v);
}

CAMLprim value mlterm_scrollbar(value vt) {
  CAMLparam1(vt);
  CAMLlocal1(v);
  mlterm *t = Mlterm_val(vt);
  uint64_t sb[3] = {0, 0, 0};
  ghostty_terminal_get(t->h, DATA_SCROLLBAR, (uintptr_t)sb);
  v = caml_alloc_tuple(3);
  Field(v, 0) = Val_int(sb[0]);
  Field(v, 1) = Val_int(sb[1]);
  Field(v, 2) = Val_int(sb[2]);
  CAMLreturn(v);
}

CAMLprim value mlterm_title(value vt) {
  CAMLparam1(vt);
  mlterm *t = Mlterm_val(vt);
  g_string s = {0, 0};
  ghostty_terminal_get(t->h, DATA_TITLE, (uintptr_t)&s);
  if (!s.ptr || !s.len) CAMLreturn(caml_copy_string(""));
  CAMLreturn(caml_alloc_initialized_string(s.len, (const char *)s.ptr));
}

CAMLprim value mlterm_pwd(value vt) {
  CAMLparam1(vt);
  mlterm *t = Mlterm_val(vt);
  g_string s = {0, 0};
  ghostty_terminal_get(t->h, DATA_PWD, (uintptr_t)&s);
  if (!s.ptr || !s.len) CAMLreturn(caml_copy_string(""));
  CAMLreturn(caml_alloc_initialized_string(s.len, (const char *)s.ptr));
}

/* Cell reading: one row of the viewport into a flat array.
   Returns array of cells; each cell is a tuple:
     (utf8 text, wide, fg_tag, fg, bg_tag, bg, attrs)
   where fg/bg are ints (palette index or 0xRRGGBB) interpreted per tag
   (0 none, 1 palette, 2 rgb) and attrs packs bold/italic/underline/
   inverse/strikethrough/faint/blink/invisible bits. */
CAMLprim value mlterm_row(value vt, value vy) {
  CAMLparam2(vt, vy);
  CAMLlocal4(arr, cell, txt, blank);
  mlterm *t = Mlterm_val(vt);
  int y = Int_val(vy);
  uint16_t cols = 0;
  ghostty_terminal_get(t->h, DATA_COLS, (uintptr_t)&cols);
  if (cols == 0) cols = 80;

  /* The common blank is immutable on the OCaml side. Share one record
     within this row rather than allocate a string + record per column. */
  blank = Val_unit;
  arr = caml_alloc_tuple(cols);
  int count = 0;
  for (int x = 0; x < cols; x++) {
    g_grid_ref ref = { .size = sizeof(g_grid_ref) };
    g_point p = { .tag = 1, .x = (uint16_t)x, .y = (uint32_t)y };
    if (ghostty_terminal_grid_ref(t->h, p, &ref) != 0) break;

    /* graphemes */
    uint32_t buf[16];
    uintptr_t n = 0;
    char utf8[16 * 4 + 1];
    int ulen = 0;
    if (ghostty_grid_ref_graphemes(&ref, buf, 16, &n) == 0 && n > 0) {
      for (uintptr_t i = 0; i < n && i < 16; i++) {
        uint32_t cp = buf[i];
        if (cp < 0x80) utf8[ulen++] = (char)cp;
        else if (cp < 0x800) {
          utf8[ulen++] = (char)(0xC0 | (cp >> 6));
          utf8[ulen++] = (char)(0x80 | (cp & 0x3F));
        } else if (cp < 0x10000) {
          utf8[ulen++] = (char)(0xE0 | (cp >> 12));
          utf8[ulen++] = (char)(0x80 | ((cp >> 6) & 0x3F));
          utf8[ulen++] = (char)(0x80 | (cp & 0x3F));
        } else {
          utf8[ulen++] = (char)(0xF0 | (cp >> 18));
          utf8[ulen++] = (char)(0x80 | ((cp >> 12) & 0x3F));
          utf8[ulen++] = (char)(0x80 | ((cp >> 6) & 0x3F));
          utf8[ulen++] = (char)(0x80 | (cp & 0x3F));
        }
      }
    }
    if (ulen == 0) { utf8[ulen++] = ' '; }
    utf8[ulen] = 0;

    /* style */
    g_style st;
    memset(&st, 0, sizeof st);
    st.size = sizeof(g_style);
    ghostty_grid_ref_style(&ref, &st);

    /* Use the public selector, not bit offsets into Ghostty's packed cell. */
    uint64_t raw = 0;
    int32_t wide = 0;
    if (ghostty_grid_ref_cell(&ref, &raw) == 0)
      ghostty_cell_get(raw, 3 /* GHOSTTY_CELL_DATA_WIDE */, &wide);
    if (wide >= 2) utf8[0] = 0;

    int attrs = 0;
    if (st.bold) attrs |= 1;
    if (st.italic) attrs |= 2;
    if (st.underline) attrs |= 4;
    if (st.inverse) attrs |= 8;
    if (st.strikethrough) attrs |= 16;
    if (st.faint) attrs |= 32;
    if (st.blink) attrs |= 64;
    if (st.invisible) attrs |= 128;

    uint32_t fgv = 0, bgv = 0;
    if (st.fg.tag == 1) fgv = st.fg.value[0];
    else if (st.fg.tag == 2) fgv = (st.fg.value[0] << 16) | (st.fg.value[1] << 8) | st.fg.value[2];
    if (st.bg.tag == 1) bgv = st.bg.value[0];
    else if (st.bg.tag == 2) bgv = (st.bg.value[0] << 16) | (st.bg.value[1] << 8) | st.bg.value[2];

    bool plain_space = wide == 0 && st.fg.tag == 0 && st.bg.tag == 0 &&
                       attrs == 0 && ulen == 1 && utf8[0] == ' ';
    if (plain_space && blank != Val_unit) {
      Store_field(arr, count, blank);
      count++;
      continue;
    }
    txt = caml_copy_string(utf8);
    cell = caml_alloc_tuple(7);
    Field(cell, 0) = txt;
    Field(cell, 1) = Val_int(wide);
    Field(cell, 2) = Val_int(st.fg.tag);
    Field(cell, 3) = Val_int(fgv);
    Field(cell, 4) = Val_int(st.bg.tag);
    Field(cell, 5) = Val_int(bgv);
    Field(cell, 6) = Val_int(attrs);
    if (plain_space) blank = cell;
    Store_field(arr, count, cell);
    count++;
  }
  /* shrink to count: allocate exact and copy */
  if (count < cols) {
    CAMLlocal1(exact);
    exact = caml_alloc_tuple(count);
    for (int i = 0; i < count; i++) Store_field(exact, i, Field(arr, i));
    CAMLreturn(exact);
  }
  CAMLreturn(arr);
}

/* Drain reports generated by the last designated live write. */
CAMLprim value mlterm_take_pty_out(value vt) {
  CAMLparam1(vt);
  mlterm *t = Mlterm_val(vt);
  if (!t->pty_len) CAMLreturn(caml_copy_string(""));
  value s = caml_alloc_string(t->pty_len);
  memcpy(Bytes_val(s), t->pty_buf, t->pty_len);
  t->pty_len = 0;
  CAMLreturn(s);
}

/* scroll_viewport: tagged delta — tag 0 top, 1 bottom, 2 delta rows
   (signed in value[0]), 3 absolute row. */
typedef struct {
  int32_t tag;
  int32_t _pad;
  uint64_t value[2];
} g_scroll_viewport;
extern void ghostty_terminal_scroll_viewport(uintptr_t t, g_scroll_viewport v);

CAMLprim value mlterm_scroll(value vt, value tag, value rows) {
  CAMLparam3(vt, tag, rows);
  mlterm *t = Mlterm_val(vt);
  g_scroll_viewport v;
  v.tag = (int32_t)Int_val(tag);
  v._pad = 0;
  v.value[0] = (uint64_t)(int64_t)Int_val(rows);
  v.value[1] = 0;
  ghostty_terminal_scroll_viewport(t->h, v);
  CAMLreturn(Val_unit);
}

/* ---- mouse reporting ----

   One mouse_encoder object per terminal on the OCaml side. It bundles a
   GhosttyMouseEncoder plus a reusable GhosttyMouseEvent. Before every
   encode the tracking mode and output format are synced from the
   terminal (setopt_from_terminal), so when the shell application has not
   enabled mouse reporting the encoder emits nothing.

   Cell coordinates are converted to surface pixels by declaring a
   geometry of 1x1-pixel cells over a cols x rows pixel screen: the event
   position (x+0.5, y+0.5) then lands in cell (x, y) regardless of the
   real renderer metrics. This is exact because the encoder only ever
   divides pixels by the cell size. */

typedef struct {
  uintptr_t enc;
  uintptr_t ev;
} ml_mouse_enc;

#define Ml_mouse_enc_val(v) (*(ml_mouse_enc **)Data_custom_val(v))

static void ml_mouse_enc_finalize(value v) {
  ml_mouse_enc *m = Ml_mouse_enc_val(v);
  if (m) {
    if (m->ev) ghostty_mouse_event_free(m->ev);
    if (m->enc) ghostty_mouse_encoder_free(m->enc);
    free(m);
  }
}

static struct custom_operations ml_mouse_enc_ops = {
  "mlrex.ghostty_mouse_encoder",
  ml_mouse_enc_finalize,
  custom_compare_default,
  custom_hash_default,
  custom_serialize_default,
  custom_deserialize_default,
  custom_compare_ext_default,
  custom_fixed_length_default
};

CAMLprim value mlterm_mouse_encoder_create(value unit) {
  CAMLparam1(unit);
  CAMLlocal1(v);
  ml_mouse_enc *m = calloc(1, sizeof(ml_mouse_enc));
  if (!m) caml_failwith("mouse_encoder_create: out of memory");
  if (ghostty_mouse_encoder_new(0, &m->enc) != 0 || !m->enc) {
    free(m);
    caml_failwith("mouse_encoder_create: ghostty_mouse_encoder_new failed");
  }
  if (ghostty_mouse_event_new(0, &m->ev) != 0 || !m->ev) {
    ghostty_mouse_encoder_free(m->enc);
    free(m);
    caml_failwith("mouse_encoder_create: ghostty_mouse_event_new failed");
  }
  /* dedupe motion events within the same cell, per the library docs */
  bool track = true;
  ghostty_mouse_encoder_setopt(m->enc, 4 /* TRACK_LAST_CELL */, &track);
  v = caml_alloc_custom(&ml_mouse_enc_ops, sizeof(ml_mouse_enc *), 0, 1);
  Ml_mouse_enc_val(v) = m;
  CAMLreturn(v);
}

CAMLprim value mlterm_mouse_tracking(value vt) {
  bool tracking = false;
  ghostty_terminal_get(Mlterm_val(vt)->h, 11 /* MOUSE_TRACKING */, (uintptr_t)&tracking);
  return Val_bool(tracking);
}

/* encoder size context: size u64 @0, then 8 u32 fields (screen w/h,
   cell w/h, padding top/bottom/right/left) */
typedef struct {
  uint64_t size;
  uint32_t screen_w, screen_h, cell_w, cell_h;
  uint32_t pad_top, pad_bottom, pad_right, pad_left;
} g_mouse_enc_size;

/* encode one mouse event; returns the escape sequence or "" when the
   terminal has mouse reporting off or the event produces no output.
   action: 0 press, 1 release, 2 motion.  button: 0 none, 1 left,
   2 right, 3 middle, 4/5 wheel, etc. (GhosttyMouseButton). x,y are
   viewport cell coordinates. mods is the GhosttyMods bitmask. */
CAMLprim value mlterm_mouse_encode(value venc, value vt, value vaction, value vbutton,
                                   value vx, value vy, value vmods) {
  CAMLparam5(venc, vt, vaction, vbutton, vx);
  CAMLxparam2(vy, vmods);
  CAMLlocal1(out);
  ml_mouse_enc *m = Ml_mouse_enc_val(venc);
  mlterm *t = Mlterm_val(vt);

  /* sync tracking mode and output format from terminal state */
  ghostty_mouse_encoder_setopt_from_terminal(m->enc, t->h);

  /* geometry: 1x1 px cells over a cols x rows px screen */
  uint16_t cols = 0, rows = 0;
  ghostty_terminal_get(t->h, DATA_COLS, (uintptr_t)&cols);
  ghostty_terminal_get(t->h, DATA_ROWS, (uintptr_t)&rows);
  if (!cols) cols = 80;
  if (!rows) rows = 24;
  g_mouse_enc_size sz;
  memset(&sz, 0, sizeof sz);
  sz.size = sizeof sz;
  sz.screen_w = cols;
  sz.screen_h = rows;
  sz.cell_w = 1;
  sz.cell_h = 1;
  ghostty_mouse_encoder_setopt(m->enc, 2 /* SIZE */, &sz);

  /* populate the event */
  ghostty_mouse_event_set_action(m->ev, (int32_t)Int_val(vaction));
  int button = Int_val(vbutton);
  bool pressed = Int_val(vaction) == 2 && button != 0;
  ghostty_mouse_encoder_setopt(m->enc, 3 /* ANY_BUTTON_PRESSED */, &pressed);
  if (button == 0)
    ghostty_mouse_event_clear_button(m->ev);
  else
    ghostty_mouse_event_set_button(m->ev, (int32_t)button);
  ghostty_mouse_event_set_mods(m->ev, (uint16_t)Int_val(vmods));
  g_mouse_pos pos = { (float)Int_val(vx) + 0.5f, (float)Int_val(vy) + 0.5f };
  ghostty_mouse_event_set_position(m->ev, pos);

  uint8_t buf[128];
  uintptr_t written = 0;
  int32_t rc = ghostty_mouse_encoder_encode(m->enc, m->ev, buf, sizeof buf, &written);
  if (rc != 0 || written == 0) {
    out = caml_alloc_string(0);
  } else {
    out = caml_alloc_string(written);
    memcpy(Bytes_val(out), buf, written);
  }
  CAMLreturn(out);
}
CAMLprim value mlterm_mouse_encode_bytecode(value *argv, int argn) {
  (void)argn;
  return mlterm_mouse_encode(argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6]);
}

/* ---- bracketed paste ----

   terminal mode query: GhosttyTerminalModeConfig is a frozen-layout
   struct {GhosttyMode mode u16 @0, bool value @2} (padded to 4).
   GHOSTTY_TERMINAL_DATA_MODE = 37. The packed mode is the mode number in
   bits 0-14 with bit 15 set for ANSI modes; bracketed paste is DEC
   private mode 2004, so the packed value is plain 2004. */

#define DATA_MODE 37
#define MODE_BRACKETED_PASTE 2004

CAMLprim value mlterm_bracketed_paste(value vt) {
  CAMLparam1(vt);
  mlterm *t = Mlterm_val(vt);
  uint8_t cfg[4];
  memset(cfg, 0, sizeof cfg);
  *(uint16_t *)(cfg + 0) = MODE_BRACKETED_PASTE;
  int32_t rc = ghostty_terminal_get(t->h, DATA_MODE, (uintptr_t)cfg);
  CAMLreturn(Val_bool(rc == 0 && cfg[2] != 0));
}

/* ---- hyperlink extraction ----

   build a viewport grid ref for cell (x, y) and read the OSC8 hyperlink
   URI, if any. Returns "" when the cell has no hyperlink. */

CAMLprim value mlterm_hyperlink_uri(value vt, value vx, value vy) {
  CAMLparam3(vt, vx, vy);
  CAMLlocal1(out);
  mlterm *t = Mlterm_val(vt);
  g_grid_ref ref;
  memset(&ref, 0, sizeof ref);
  ref.size = sizeof ref;
  g_point p;
  memset(&p, 0, sizeof p);
  p.tag = 1; /* viewport */
  p.x = (uint16_t)Int_val(vx);
  p.y = (uint32_t)Int_val(vy);
  if (ghostty_terminal_grid_ref(t->h, p, &ref) != 0)
    CAMLreturn(caml_alloc_string(0));

  uintptr_t need = 0;
  int32_t rc = ghostty_grid_ref_hyperlink_uri(&ref, NULL, 0, &need);
  if (need == 0)
    CAMLreturn(caml_alloc_string(0));
  out = caml_alloc_string(need);
  uintptr_t written = 0;
  rc = ghostty_grid_ref_hyperlink_uri(&ref, (uint8_t *)Bytes_val(out), need, &written);
  if (rc != 0)
    CAMLreturn(caml_alloc_string(0));
  (void)written; /* buffer sized exactly, written == need */
  CAMLreturn(out);
}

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
extern int32_t ghostty_grid_ref_style(g_grid_ref *ref, g_style *out);
extern int32_t ghostty_terminal_scroll_viewport(uintptr_t t, void *v);

/* result codes: 0 = success (verify against the dylib at runtime) */

/* ---- terminal object ---- */

typedef struct {
  uintptr_t h;
  /* writePTY capture buffer */
  uint8_t *pty_buf;
  size_t pty_len, pty_cap;
} mlterm;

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

/* writePTY callback: ghostty invokes it during vt_write with bytes the
   program must receive. We cannot run OCaml here, so append to the C
   buffer; the OCaml side drains it after each write.

   The callback signature per the C API: it receives the userdata and a
   string; exact shape is (userdata, GhosttyString) or similar — the Go
   binding registers a purego callback. Since we never register the
   callback at all in v0, terminal responses to queries (cursor position
   reports etc.) are simply not delivered — acceptable for v0 bring-up,
   noted in the OCaml interface. */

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
  v = caml_alloc_custom(&mlterm_ops, sizeof(mlterm *), 0, 1);
  Mlterm_val(v) = t;
  CAMLreturn(v);
}

CAMLprim value mlterm_write(value vt, value bytes) {
  CAMLparam2(vt, bytes);
  mlterm *t = Mlterm_val(vt);
  mlsize_t len = caml_string_length(bytes);
  if (len > 0)
    ghostty_terminal_vt_write(t->h, (uintptr_t)Bytes_val(bytes), (uintptr_t)len);
  CAMLreturn(Val_unit);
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
  CAMLreturn(caml_copy_string((const char *)s.ptr));
}

CAMLprim value mlterm_pwd(value vt) {
  CAMLparam1(vt);
  mlterm *t = Mlterm_val(vt);
  g_string s = {0, 0};
  ghostty_terminal_get(t->h, DATA_PWD, (uintptr_t)&s);
  if (!s.ptr || !s.len) CAMLreturn(caml_copy_string(""));
  CAMLreturn(caml_copy_string((const char *)s.ptr));
}

/* Cell reading: one row of the viewport into a flat array.
   Returns array of cells; each cell is a tuple:
     (utf8 text, wide, fg_tag, fg, bg_tag, bg, attrs)
   where fg/bg are ints (palette index or 0xRRGGBB) interpreted per tag
   (0 none, 1 palette, 2 rgb) and attrs packs bold/italic/underline/
   inverse/strikethrough/faint/blink/invisible bits. */
CAMLprim value mlterm_row(value vt, value vy) {
  CAMLparam2(vt, vy);
  CAMLlocal5(arr, cell, txt, vfg, vbg);
  mlterm *t = Mlterm_val(vt);
  int y = Int_val(vy);
  uint16_t cols = 0;
  ghostty_terminal_get(t->h, DATA_COLS, (uintptr_t)&cols);
  if (cols == 0) cols = 80;

  /* first pass: count cells present */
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

    /* wide flag from the packed cell */
    uint64_t raw = 0;
    ghostty_grid_ref_cell(&ref, &raw);
    int wide = 0;
    /* wide occupies bits per library layout; v0: treat all as narrow.
       Wide-tail cells render as continuation anyway since their head
       carries the glyph. */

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

    txt = caml_copy_string(utf8);
    cell = caml_alloc_tuple(7);
    Field(cell, 0) = txt;
    Field(cell, 1) = Val_int(wide);
    Field(cell, 2) = Val_int(st.fg.tag);
    Field(cell, 3) = Val_int(fgv);
    Field(cell, 4) = Val_int(st.bg.tag);
    Field(cell, 5) = Val_int(bgv);
    Field(cell, 6) = Val_int(attrs);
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

/* write-pty drain: v0 has no callback registered, always empty. */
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

CAMLprim value mlterm_scroll(value vt, value tag, value rows) {
  CAMLparam3(vt, tag, rows);
  mlterm *t = Mlterm_val(vt);
  g_scroll_viewport v;
  v.tag = (int32_t)Int_val(tag);
  v._pad = 0;
  v.value[0] = (uint64_t)(int64_t)Int_val(rows);
  v.value[1] = 0;
  ghostty_terminal_scroll_viewport(t->h, &v);
  CAMLreturn(Val_unit);
}

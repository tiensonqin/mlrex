(* Terminal emulation via libghostty-vt: the screen model behind each
   pane. One [t] is one terminal — feed it program output with [write],
   read the viewport with [row], and mirror its size with [resize].

   v0 note: write-pty responses (cursor position reports and other
   queries programs make) are not yet delivered back — the writePTY
   callback of the C API is not registered. Shells and full-screen
   programs that query capabilities still render; cooked-mode query
   answers land in a later revision. *)

type t

type cell = {
  text : string;
  wide : int; (* 0 narrow, 1 double-width glyph, 2 tail, 3 wrap spacer *)
  fg_tag : int; (* 0 none, 1 palette, 2 rgb *)
  fg : int; (* palette index, or 0xRRGGBB when rgb *)
  bg_tag : int;
  bg : int;
  attrs : int; (* bold=1 italic=2 underline=4 inverse=8 strike=16 faint=32 blink=64 invisible=128 *)
}

external create : cols:int -> rows:int -> t = "mlterm_create"
external set_scrollback_lines : t -> int -> unit = "mlterm_set_scrollback_lines"
external write : t -> bytes -> unit = "mlterm_write"
external resize : t -> cols:int -> rows:int -> cw:int -> ch:int -> unit = "mlterm_resize"
external size : t -> int * int = "mlterm_size"
external cursor : t -> int * int = "mlterm_cursor"
external scrollbar : t -> int * int * int = "mlterm_scrollbar"
external scroll : t -> tag:int -> rows:int -> unit = "mlterm_scroll"

let scroll_delta t rows = scroll t ~tag:2 ~rows
let scroll_top t = scroll t ~tag:0 ~rows:0
let scroll_bottom t = scroll t ~tag:1 ~rows:0
external title : t -> string = "mlterm_title"
external pwd : t -> string = "mlterm_pwd"
external take_pty_out : t -> string = "mlterm_take_pty_out"
external take_effects : t -> string * string * string = "mlterm_take_effects"

external row_raw : t -> int -> (string * int * int * int * int * int * int) array = "mlterm_row"

let row t y =
  Array.map
    (fun (text, wide, fg_tag, fg, bg_tag, bg, attrs) ->
      { text; wide; fg_tag; fg; bg_tag; bg; attrs })
    (row_raw t y)

(* ---- mouse reporting, bracketed paste, hyperlinks ---- *)

(* one encoder per terminal; syncs tracking mode/format from the
   terminal before each encode, so output is empty unless the shell
   application enabled mouse reporting *)
type mouse_encoder

external mouse_encoder_create : unit -> mouse_encoder = "mlterm_mouse_encoder_create"
external mouse_tracking : t -> bool = "mlterm_mouse_tracking"

(* action: 0 press, 1 release, 2 motion. button: 0 none, 1 left,
   2 right, 3 middle, 4 wheel-up, 5 wheel-down (GhosttyMouseButton).
   x,y are viewport cell coordinates. mods: shift=1 ctrl=2 alt=4 super=8. *)
external mouse_encode :
  mouse_encoder -> t -> action:int -> button:int -> x:int -> y:int -> mods:int -> string
  = "mlterm_mouse_encode_bytecode" "mlterm_mouse_encode"

(* true when the application enabled bracketed paste mode (2004):
   pasted text must then be wrapped in ESC[200~ ... ESC[201~ *)
external bracketed_paste : t -> bool = "mlterm_bracketed_paste"

let paste_text t text =
  if bracketed_paste t then
    (* Never let a pasted ESC end the bracket early. *)
    "\x1b[200~" ^ String.concat "" (String.split_on_char '\x1b' text) ^ "\x1b[201~"
  else text

(* the OSC8 hyperlink URI of viewport cell (x,y), or "" when none *)
external hyperlink_uri : t -> x:int -> y:int -> string = "mlterm_hyperlink_uri"

module Pty = Mlpty


(* ---- selection ---- *)
external grid_ref_raw : t -> x:int -> y:int -> bytes = "mlterm_grid_ref"
external gesture_create : unit -> nativeint = "mlsel_gesture_create"
external press_raw : nativeint -> t -> bytes -> float -> float -> int64 -> bytes = "mlsel_press_bytecode" "mlsel_press"
external drag_raw : nativeint -> t -> bytes -> float -> float -> int -> int -> int -> int -> bytes = "mlsel_drag_bytecode" "mlsel_drag"
external release_raw : nativeint -> t -> bytes -> bytes = "mlsel_release"
external format_selection : t -> string = "mlsel_format"
external screen_text : t -> int -> int -> int -> int -> string = "mlsel_screen_text"

(* decode a selection blob: (startx,starty,endx,endy) option — none when empty *)
let decode_selection (b : bytes) : (int * int * int * int) option =
  if Bytes.length b < 64 then None
  else
    let u16 off = Bytes.get_uint16_le b off in
    let sz = Bytes.get_int64_le b 0 in
    if sz = 0L then None
    else
      (* start GridRef at 8: x@+16 y@+18; end at 32: x@+16 y@+18 *)
      let sx = u16 (8 + 16) and sy = u16 (8 + 18) in
      let ex = u16 (32 + 16) and ey = u16 (32 + 18) in
      Some (sx, sy, ex, ey)

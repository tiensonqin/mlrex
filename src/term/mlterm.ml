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
  wide : int;
  fg_tag : int; (* 0 none, 1 palette, 2 rgb *)
  fg : int; (* palette index, or 0xRRGGBB when rgb *)
  bg_tag : int;
  bg : int;
  attrs : int; (* bold=1 italic=2 underline=4 inverse=8 strike=16 faint=32 blink=64 invisible=128 *)
}

external create : cols:int -> rows:int -> t = "mlterm_create"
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

external row_raw : t -> int -> (string * int * int * int * int * int * int) array = "mlterm_row"

let row t y =
  Array.map
    (fun (text, wide, fg_tag, fg, bg_tag, bg, attrs) ->
      { text; wide; fg_tag; fg; bg_tag; bg; attrs })
    (row_raw t y)

module Pty = Mlpty

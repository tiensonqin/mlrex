(* mlrex terminal application: one pane v0 — a live shell in the lui
   native backend. Elm-shaped like the demo app so the window driver
   needs only the module name swapped.

   Input: [Text_input] delivers typed text (and IME results); special
   keys arrive as [Key_down]. Both are fed to the pane's PTY. Output:
   each frame the driver asks [pump] to drain the PTY into the ghostty
   terminal model; a version counter bumps the reactive redraw. *)

open Lui_elements

type pane = {
  term : Mlterm.t;
  fd : int;
  pid : int;
  mutable alive : bool;
}

type model = {
  pane : pane;
  version : int;      (* bumps when the screen changed — drives redraw *)
  cell_w : int;       (* px per cell, measured once per font size *)
  cell_h : int;
  cols : int;
  rows : int;
  font_size : float;
  (* driver-compat surface (shared host driver contract) *)
  req_notify : int;
  req_clipboard : int;
  req_a11y : int;
  items : string list;
  badge : string;
}

type action =
  | Pumped of int        (* bytes consumed this frame *)
  | Typed of string
  | Key of string * bool (* key name, ctrl held *)
  | Dead
  | Dropped of string
  | Badge of string
  | Tab of int
  | Open of popup
  | Req_notify
  | Req_clipboard
  | Req_a11y

and popup = P_toast

let font_size = 13.0

(* approximate cell metrics for JetBrains Mono-ish monospace; refined by
   measuring once the text engine is up *)
let cell_wf = 7.8
let cell_hf = 17.0

let live_pane : pane option ref = ref None

let spawn cols rows =
  let shell = try Sys.getenv "SHELL" with Not_found -> "/bin/zsh" in
  let fd, pid = Mlterm.Pty.spawn ~shell ~cols ~rows in
  let p = { term = Mlterm.create ~cols ~rows; fd; pid; alive = true } in
  live_pane := Some p;
  ignore (Mlterm.Pty.write fd (Bytes.of_string "echo line-one; echo line-two; echo line-three
"));
  p

let initial =
  let cols = 100 and rows = 30 in
  { pane = spawn cols rows;
    version = 0;
    cell_w = int_of_float cell_wf;
    cell_h = int_of_float cell_hf;
    cols; rows; font_size;
    req_notify = 0; req_clipboard = 0; req_a11y = 0;
    items = []; badge = "" }

let update model action =
  match action with
  | Pumped n -> Printf.eprintf "[probe] Pumped %d\n%!" n; if n > 0 then { model with version = model.version + 1 } else model
  | Typed s ->
    if model.pane.alive then ignore (Mlterm.Pty.write model.pane.fd (Bytes.of_string s));
    model
  | Key (name, ctrl) ->
    if model.pane.alive then begin
      let bytes =
        match name, ctrl with
        | "return", _ -> Some "\r"
        | "backspace", _ -> Some "\x7f"
        | "tab", _ -> Some "\t"
        | "escape", _ -> Some "\x1b"
        | "up", _ -> Some "\x1b[A"
        | "down", _ -> Some "\x1b[B"
        | "right", _ -> Some "\x1b[C"
        | "left", _ -> Some "\x1b[D"
        | "delete", _ -> Some "\x1b[3~"
        | "home", _ -> Some "\x1b[H"
        | "end", _ -> Some "\x1b[F"
        | "pageup", _ -> Some "\x1b[5~"
        | "pagedown", _ -> Some "\x1b[6~"
        | k, true when String.length k = 1 ->
          (* ctrl+letter → control byte *)
          let c = Char.lowercase_ascii k.[0] in
          if c >= 'a' && c <= 'z' then Some (String.make 1 (Char.chr (Char.code c - 96)))
          else None
        | _ -> None
      in
      match bytes with
      | Some b ->
        ignore (Mlterm.Pty.write model.pane.fd (Bytes.of_string b))
      | None -> ()
    end;
    model
  | Dead -> model
  | Dropped _ -> model
  | Badge badge -> { model with badge }
  | Tab _ -> model
  | Open _ | Req_notify | Req_clipboard | Req_a11y -> model

(* Drain pending output into the terminal model; called by the driver
   each frame. Returns byte count so the driver can dispatch [Pumped]. *)
let pump model =
  if not model.pane.alive then 0
  else begin
    let data = Mlterm.Pty.read model.pane.fd 65536 in
    if String.length data > 0 then begin
      Mlterm.write model.pane.term (Bytes.of_string data);
      String.length data
    end else begin
      if Mlterm.Pty.child_status model.pane.pid <> 0 then model.pane.alive <- false;
      0
    end
  end

(* ---- rendering ---- *)

let hex_of_rgb v = Printf.sprintf "#%06x" (v land 0xffffff)

(* 256-color palette, xterm standard *)
let palette : string array Lazy.t = lazy (
  Array.init 256 (fun i ->
    if i < 16 then
      [| "#000000"; "#cd0000"; "#00cd00"; "#cdcd00"; "#0000ee"; "#cd00cd"; "#00cdcd"; "#e5e5e5";
         "#7f7f7f"; "#ff0000"; "#00ff00"; "#ffff00"; "#5c5cff"; "#ff00ff"; "#00ffff"; "#ffffff" |].(i)
    else if i < 232 then
      let n = i - 16 in
      let r = n / 36 and g = (n mod 36) / 6 and b = n mod 6 in
      let v x = if x = 0 then 0 else 55 + x * 40 in
      Printf.sprintf "#%02x%02x%02x" (v r) (v g) (v b)
    else
      let g = 8 + (i - 232) * 10 in
      Printf.sprintf "#%02x%02x%02x" g g g))

let color_of tag v fallback =
  if tag = 2 then hex_of_rgb v
  else if tag = 1 then (Lazy.force palette).(v land 0xff)
  else fallback

let default_fg = "#d0d0d0"
let default_bg = "#1a1b26"

(* Group a row's cells into same-styled runs. [cursor_x] inverts that
   cell's colors: the block cursor. *)
let runs_of_row ?(cursor_x = -1) cells =
  let runs = ref [] in
  let cur_text = Buffer.create 64 in
  let cur_key = ref "" in
  let flush () =
    if Buffer.length cur_text > 0 then begin
      runs := (!cur_key, Buffer.contents cur_text) :: !runs;
      Buffer.clear cur_text
    end
  in
  Array.iteri (fun x (c : Mlterm.cell) ->
    let fg = color_of c.fg_tag c.fg default_fg in
    let bg = color_of c.bg_tag c.bg default_bg in
    let fg, bg, inv =
      if x = cursor_x then bg, fg, true else fg, bg, false in
    let key = Printf.sprintf "%s|%s|%d|%b" fg bg c.attrs inv in
    if key <> !cur_key then begin flush (); cur_key := key end;
    Buffer.add_string cur_text c.text
  ) cells;
  flush ();
  List.rev !runs

let row_view cells _y cell_h cursor_x =
  let runs = runs_of_row ~cursor_x cells in
  row ~height:cell_h
    (List.map (fun (key, txt) ->
       let fg, bg = match String.split_on_char '|' key with
         | fg :: bg :: _ -> fg, bg
         | fg :: _ -> fg, default_bg
         | [] -> default_fg, default_bg
       in
       text ~value:txt ~foreground:fg ~background:bg
         ~font_family:"Menlo" ~font_size:"13" ~white_space:`pre_wrap [])
       runs)

let view _ctx model_s send : t =
  let _ = send in
  column ~grow:1. ~background:default_bg
    [ reactive
        (fun m ->
           let cx, cy = Mlterm.cursor m.pane.term in
           let _cols, nrows = Mlterm.size m.pane.term in
           let rows = List.init nrows (fun y ->
             let cells = Mlterm.row m.pane.term y in
             row_view cells y m.cell_h (if y = cy then cx else -1))
           in
           column ~grow:1. rows)
        model_s ]

(* Window pixel size, written by the driver on resize events. *)
let window_px = ref (900, 600)

(* Menlo 13 cell metrics: measured advance/line-height in logical px. *)
let cell_w_px = 8
let cell_h_px = 17

(* [pump_global] is what the window driver calls once per frame: drains
   every live pane's PTY into its terminal model. Returns total bytes so
   the driver can nudge a redraw. *)
let pump_global () =
  match !live_pane with
  | None -> 0
  | Some p ->
    if not p.alive then 0
    else begin
      (* track the window size: resize terminal + pty when it changes *)
      let wx, wy = !window_px in
      if wx > 0 && wy > 0 then begin
        let cols, rows = Mlterm.size p.term in
        let want_cols = max 20 ((wx - 8) / cell_w_px)
        and want_rows = max 4 ((wy - 8) / cell_h_px) in
        if want_cols <> cols || want_rows <> rows then begin
          Mlterm.resize p.term ~cols:want_cols ~rows:want_rows ~cw:cell_w_px ~ch:cell_h_px;
          Mlterm.Pty.resize p.fd ~cols:want_cols ~rows:want_rows
        end
      end;
      let data = Mlterm.Pty.read p.fd 65536 in
      if String.length data > 0 then begin
        Mlterm.write p.term (Bytes.of_string data);
        String.length data
      end else begin
        if Mlterm.Pty.child_status p.pid <> 0 then p.alive <- false;
        0
      end
    end

let create backend = Lui_app.create backend initial update view

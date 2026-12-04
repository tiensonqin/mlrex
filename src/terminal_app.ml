(* mlrex terminal application: tabs and splits over live shells in the
   lui native backend.

   Architecture: pane runtime state (terminal model, pty, process) is
   effectful and lives in a global registry keyed by pane id — the Elm
   model holds only pure structure (tabs, split tree, focus). The window
   driver pumps every pane once per frame via [pump_global] and forwards
   keyboard input as actions; output arrives through [Pumped]. *)

open Lui_elements

(* ---------- pane runtime registry (outside the model) ---------- *)

type pane_rt = {
  term : Mlterm.t;
  fd : int;
  pid : int;
  mutable alive : bool;
  mutable title : string;
  mutable gesture : nativeint;      (* lazy gesture bundle, 0n until first press *)
  mutable sel : (int * int * int * int) option;  (* normalized selection sx,sy,ex,ey *)
  mutable cw : int;                 (* cell metrics last sent to the terminal model *)
  mutable ch : int;
  mutable pane_font_size : int;     (* owning window's current terminal font size *)
}

let registry : (int, pane_rt) Hashtbl.t = Hashtbl.create 8

let font_size_min = 8
let font_size_max = 32
let font_size_default = 13


(* shell integration: write an embedded zshrc once per run; spawn_pane
   exports MLREX_ZDOTDIR so child shells pick it up *)
let esc = String.make 1 (Char.chr 27)
let zshrc_content =
  String.concat ""
    [ "# mlrex shell integration\n"
    ; "[ -f \"$HOME/.zshrc\" ] && source \"$HOME/.zshrc\"\n"
    ; "mlrex_precmd() { printf '"
    ; esc
    ; "]7;file://%s%s"
    ; esc
    ; "\\a' \"${HOST%%.*}\" \"$PWD\" }\n"
    ; "precmd_functions+=(mlrex_precmd)\n" ]
let ensure_shell_integration () =
  let dir = Filename.concat (Filename.get_temp_dir_name ()) "mlrex-zdotdir" in
  (try if not (Sys.file_exists dir) then Unix.mkdir dir 0o700 with _ -> ());
  let rc = Filename.concat dir ".zshrc" in
  let need = try (let ic = open_in rc in let c = really_input_string ic (in_channel_length ic) in close_in ic; c <> zshrc_content) with _ -> true in
  if need then begin
    let oc = open_out rc in output_string oc zshrc_content; close_out oc
  end;
  Unix.putenv "MLREX_ZDOTDIR" dir
let () = ensure_shell_integration ()

let spawn_pane ?(font_size = font_size_default) id cols rows =
  let shell = try Sys.getenv "SHELL" with Not_found -> "/bin/zsh" in
  let fd, pid = Mlterm.Pty.spawn ~shell ~cols ~rows in
  let rt = { term = Mlterm.create ~cols ~rows; fd; pid; alive = true; title = ""; gesture = 0n; sel = None; cw = 0; ch = 0; pane_font_size = font_size } in
  Hashtbl.replace registry id rt;
  rt

let kill_pane id =
  match Hashtbl.find_opt registry id with
  | None -> ()
  | Some rt ->
    rt.alive <- false;
    (try Mlterm.Pty.close rt.fd with _ -> ());
    Hashtbl.remove registry id

let anim_debug = Sys.getenv_opt "MLREX_DEBUG_ANIM" <> None

(* undo-close stack: most recent first *)
let closed_stack : (int * bool list * bool * string) list ref = ref []

(* ---------- pure model ---------- *)

type anim = {
  mutable cur : float;     (* current ratio, spring-integrated per frame *)
  mutable target : float;
  mutable vel : float;
  mutable closing_pane : int;   (* pane id being animated closed, 0 = none *)
  mutable px_extent : int;      (* this split's pixel width/height along its axis *)
}

type node =
  | Leaf of int                          (* pane id *)
  | Split of bool * anim * node * node   (* horizontal?, ratio anim, first, second *)

type tab = {
  tab_id : int;
  mutable title : string;
  mutable custom_title : string;   (* user rename; takes precedence when non-empty *)
  root : node;
  focus : int;                           (* focused pane id *)
  zoomed_pane : int;                     (* pane filling the content area, 0 = not zoomed *)
  mutable activity : bool;               (* output arrived while unfocused *)
}

type model = {
  tabs : tab list;
  active : int;                          (* index into tabs *)
  next_id : int;
  version : int;
  font_size : int;                       (* per-window terminal font size in px *)
  palette_open : bool;
  palette_query : string;
  palette_rename : bool;
  (* driver-compat surface *)
  req_notify : int;
  req_clipboard : int;
  req_a11y : int;
  items : string list;
  badge : string;
}

type mods = { ctrl : bool; shift : bool; meta : bool; alt : bool }

type action =
  | Pumped of int
  | Typed of string
  | Key of string * mods
  | New_tab
  | Close_tab
  | Select_tab of int
  | Next_tab | Prev_tab
  | Split_right | Split_down
  | Split_left | Split_up
  | Move_tab of int
  | Close_pane
  | Focus_dir of string                  (* "left" "right" "up" "down" *)
  | Balance
  | Zoom_toggle
  | Resize_divider of string             (* "left" "right" "up" "down" *)
  | Clear_screen
  | Font_size of int                     (* absolute size, px *)
  | Font_size_step of int                (* relative size step, px *)
  | Focus_pane of int
  | Collapse_now of int
  | Undo_close
  | Close_tab_at of int
  | Palette_toggle
  | Palette_input of string
  | Palette_run of string
  | Tick
  | Scroll_rows of int
  | Dead
  | Dropped of string
  | Badge of string
  | Tab of int
  | Open of popup
  | Req_notify
  | Req_clipboard
  | Req_a11y

and popup = P_toast

let pane_count node =
  let rec go = function
    | Leaf _ -> 1
    | Split (_, _, a, b) -> go a + go b
  in
  go node

let first_pane = function
  | Leaf id -> id
  | Split (_, _, a, _) ->
    let rec go = function Leaf id -> id | Split (_, _, x, _) -> go x in
    go a

let initial =
  let root = Leaf 1 in
  ignore (spawn_pane 1 100 30);
  { tabs = [ { tab_id = 1; title = "shell"; custom_title = ""; root; focus = 1; zoomed_pane = 0; activity = false } ];
    active = 0;
    next_id = 2;
    version = 0;
    font_size = 13;
    palette_open = false;
    palette_query = "";
    palette_rename = false;
    req_notify = 0; req_clipboard = 0; req_a11y = 0;
    items = []; badge = "" }

let active_tab m = List.nth m.tabs m.active

(* Replace the focused leaf in a split tree. *)
let map_leaf target f node =
  let rec go = function
    | Leaf id when id = target -> f ()
    | Leaf id -> Leaf id
    | Split (h, r, a, b) -> Split (h, r, go a, go b)  (* anim is shared mutable state *)
  in
  go node

(* Position of a leaf as a path: each step records whether the subtree
   containing the leaf was the first (true) or second child, outermost
   split last. *)
let rec path_of target = function
  | Leaf _ -> Some []
  | Split (_, _, a, b) ->
    (match path_of target a with
     | Some rest -> Some (true :: rest)
     | None ->
       match path_of target b with
       | Some rest -> Some (false :: rest)
       | None -> None)

(* Insert a leaf at a recorded path, splitting the node found there.
   Falls back to splitting the closest existing ancestor when the tree
   shape changed since the path was recorded. *)
let rec insert_at path horizontal new_leaf node =
  match path, node with
  | [], leaf -> Split (horizontal, { cur = 0.0; target = 0.5; vel = 0.0; closing_pane = 0; px_extent = 0 }, leaf, new_leaf)
  | true :: rest, Split (h, anim, a, b) -> Split (h, anim, insert_at rest horizontal new_leaf a, b)
  | false :: rest, Split (h, anim, a, b) -> Split (h, anim, a, insert_at rest horizontal new_leaf b)
  | _, Leaf _ -> Split (horizontal, { cur = 0.0; target = 0.5; vel = 0.0; closing_pane = 0; px_extent = 0 }, node, new_leaf)

(* Find the parent split of a leaf: its anim and whether the leaf is
   the first child. *)
let rec find_parent target = function
  | Leaf _ -> None
  | Split (_, anim, Leaf a, _) when a = target -> Some (anim, true)
  | Split (_, anim, _, Leaf b) when b = target -> Some (anim, false)
  | Split (_, _, a, b) ->
    (match find_parent target a with
     | Some _ as r -> r
     | None -> find_parent target b)

let rec find_parent_orientation target = function
  | Leaf _ -> None
  | Split (h, _, Leaf a, _) when a = target -> Some h
  | Split (h, _, _, Leaf b) when b = target -> Some h
  | Split (_, _, a, b) ->
    (match find_parent_orientation target a with
     | Some _ as r -> r
     | None -> find_parent_orientation target b)

(* Remove a leaf; collapses its parent split to the sibling. *)
let remove_leaf target node =
  let rec go = function
    | Leaf id -> if id = target then None else Some (Leaf id)
    | Split (h, r, a, b) ->
      match go a, go b with
      | None, None -> None
      | None, Some x -> Some x
      | Some x, None -> Some x
      | Some a', Some b' -> Some (Split (h, r, a', b'))
  in
  go node

let active_pane_rt m =
  let t = active_tab m in
  Hashtbl.find_opt registry t.focus

let write_to_focused m bytes =
  match active_pane_rt m with
  | Some rt when rt.alive -> ignore (Mlterm.Pty.write rt.fd bytes)
  | _ -> ()

(* Insert a split at the focused leaf: the leaf becomes a split of the
   original pane and a fresh one. *)
let split_at_focus ?(before = false) horizontal m =
  let t = active_tab m in
  let id = m.next_id in
  ignore (spawn_pane ~font_size:m.font_size id 80 24);
  let anim = { cur = 0.0; target = 0.5; vel = 0.0; closing_pane = 0; px_extent = 0 } in
  let replacement =
    if before then Split (horizontal, anim, Leaf id, Leaf t.focus)
    else Split (horizontal, anim, Leaf t.focus, Leaf id)
  in
  let root = map_leaf t.focus (fun () -> replacement) t.root in
  let tabs = List.mapi (fun i x -> if i = m.active then { x with root; focus = id; zoomed_pane = 0 } else x) m.tabs in
  { m with tabs; next_id = id + 1; version = m.version + 1 }

let close_focused_pane m =
  let t = active_tab m in
  if pane_count t.root <= 1 then m   (* last pane: closing means closing the tab, handled by caller *)
  else begin
    kill_pane t.focus;
    match remove_leaf t.focus t.root with
    | None -> m
    | Some root ->
      let focus = first_pane root in
      let tabs = List.mapi (fun i x ->
        if i = m.active then
          let zoomed_pane = if x.zoomed_pane = t.focus then 0 else x.zoomed_pane in
          { x with root; focus; zoomed_pane }
        else x) m.tabs in
      { m with tabs; version = m.version + 1 }
  end

let close_active_tab m =
  let t = active_tab m in
  (* kill all panes of the tab *)
  let rec kill_all = function
    | Leaf id -> kill_pane id
    | Split (_, _, a, b) -> kill_all a; kill_all b
  in
  kill_all t.root;
  let tabs = List.filteri (fun i _ -> i <> m.active) m.tabs in
  match tabs with
  | [] ->
    (* no tabs left: spawn a fresh one so the window is never empty *)
    let id = m.next_id in
    ignore (spawn_pane ~font_size:m.font_size id 100 30);
    { m with tabs = [ { tab_id = id; title = "shell"; custom_title = ""; root = Leaf id; focus = id; zoomed_pane = 0; activity = false } ];
             active = 0; next_id = id + 1; version = m.version + 1 }
  | _ ->
    { m with tabs; active = max 0 (min (List.length tabs - 1) m.active); version = m.version + 1 }

let new_tab m =
  let id = m.next_id in
  ignore (spawn_pane ~font_size:m.font_size id 100 30);
  let t = { tab_id = id; title = "shell"; custom_title = ""; root = Leaf id; focus = id; zoomed_pane = 0; activity = false } in
  { m with tabs = m.tabs @ [ t ]; active = List.length m.tabs;
           next_id = id + 1; version = m.version + 1 }

(* ---------- command palette ---------- *)

type cmd = { cmd_name : string; cmd_hint : string; cmd_tag : string }

let commands : cmd list = [
  { cmd_name = "New Tab"; cmd_hint = "cmd-t"; cmd_tag = "newtab" };
  { cmd_name = "Close Tab"; cmd_hint = "cmd-w"; cmd_tag = "closetab" };
  { cmd_name = "Split Right"; cmd_hint = "cmd-d"; cmd_tag = "splitright" };
  { cmd_name = "Split Left"; cmd_hint = "cmd-alt-left"; cmd_tag = "splitleft" };
  { cmd_name = "Split Down"; cmd_hint = "cmd-shift-d"; cmd_tag = "splitdown" };
  { cmd_name = "Split Up"; cmd_hint = "cmd-alt-up"; cmd_tag = "splitup" };
  { cmd_name = "Move Tab Left"; cmd_hint = "ctrl-shift-left"; cmd_tag = "movetableft" };
  { cmd_name = "Move Tab Right"; cmd_hint = "ctrl-shift-right"; cmd_tag = "movetabright" };
  { cmd_name = "Rename Tab"; cmd_hint = "type a name"; cmd_tag = "renametab" };
  { cmd_name = "Focus Pane Left"; cmd_hint = "cmd-ctrl-left"; cmd_tag = "focusleft" };
  { cmd_name = "Focus Pane Right"; cmd_hint = "cmd-ctrl-right"; cmd_tag = "focusright" };
  { cmd_name = "Focus Pane Up"; cmd_hint = "cmd-ctrl-up"; cmd_tag = "focusup" };
  { cmd_name = "Focus Pane Down"; cmd_hint = "cmd-ctrl-down"; cmd_tag = "focusdown" };
  { cmd_name = "Balance Panes"; cmd_hint = "equalize splits"; cmd_tag = "balance" };
  { cmd_name = "Zoom Pane"; cmd_hint = "cmd-shift-return"; cmd_tag = "zoom" };
  { cmd_name = "Clear Screen"; cmd_hint = "cmd-k"; cmd_tag = "clearscreen" };
  { cmd_name = "Increase Font Size"; cmd_hint = "cmd-="; cmd_tag = "fontbigger" };
  { cmd_name = "Decrease Font Size"; cmd_hint = "cmd--"; cmd_tag = "fontsmaller" };
  { cmd_name = "Reset Font Size"; cmd_hint = "cmd-0"; cmd_tag = "fontreset" };
  { cmd_name = "Move Divider Left"; cmd_hint = "ctrl-alt-left"; cmd_tag = "resizeleft" };
  { cmd_name = "Move Divider Right"; cmd_hint = "ctrl-alt-right"; cmd_tag = "resizeright" };
  { cmd_name = "Move Divider Up"; cmd_hint = "ctrl-alt-up"; cmd_tag = "resizeup" };
  { cmd_name = "Move Divider Down"; cmd_hint = "ctrl-alt-down"; cmd_tag = "resizedown" };
  { cmd_name = "Close Pane"; cmd_hint = ""; cmd_tag = "closepane" };
  { cmd_name = "Undo Close"; cmd_hint = "cmd-shift-t"; cmd_tag = "undo" };
  { cmd_name = "Next Tab"; cmd_hint = "cmd-shift-]"; cmd_tag = "nexttab" };
  { cmd_name = "Previous Tab"; cmd_hint = "cmd-shift-["; cmd_tag = "prevtab" };
]

let cmd_action = function
  | "newtab" -> New_tab
  | "closetab" -> Close_tab
  | "splitright" -> Split_right
  | "splitleft" -> Split_left
  | "splitup" -> Split_up
  | "movetableft" -> Move_tab (-1)
  | "movetabright" -> Move_tab 1
  | "splitdown" -> Split_down
  | "closepane" -> Close_pane
  | "undo" -> Undo_close
  | "nexttab" -> Next_tab
  | "prevtab" -> Prev_tab
  | "focusleft" -> Focus_dir "left"
  | "focusright" -> Focus_dir "right"
  | "focusup" -> Focus_dir "up"
  | "focusdown" -> Focus_dir "down"
  | "balance" -> Balance
  | "zoom" -> Zoom_toggle
  | "clearscreen" -> Clear_screen
  | "fontbigger" -> Font_size_step 1
  | "fontsmaller" -> Font_size_step (-1)
  | "fontreset" -> Font_size font_size_default
  | "resizeleft" -> Resize_divider "left"
  | "resizeright" -> Resize_divider "right"
  | "resizeup" -> Resize_divider "up"
  | "resizedown" -> Resize_divider "down"
  | _ -> Dead

(* subsequence fuzzy match, case-insensitive *)
let fuzzy_match query name =
  let q = String.lowercase_ascii query and n = String.lowercase_ascii name in
  let rec go qi ni =
    qi >= String.length q || (ni < String.length n && (if q.[qi] = n.[ni] then go (qi+1) (ni+1) else go qi (ni+1)))
  in
  q = "" || go 0 0


let pane_rects : (int, int * int * int * int) Hashtbl.t = Hashtbl.create 8  (* id -> x,y,w,h *)
let mouse_xy = ref (0.0, 0.0)

let sel_text rt =
  match rt.sel with
  | None -> ""
  | Some (sx, sy, ex, ey) ->
    let cols, _rows = Mlterm.size rt.term in
    let buf = Buffer.create 256 in
    for y = sy to ey do
      let cells = Mlterm.row rt.term y in
      let s0 = if y = sy then sx else 0 in
      let e0 = if y = ey then ex + 1 else cols in
      let line = Buffer.create 80 in
      for x = s0 to min (e0 - 1) (Array.length cells - 1) do
        Buffer.add_string line cells.(x).Mlterm.text
      done;
      (* trim trailing whitespace per line, like other terminals *)
      let str = Buffer.contents line in
      let len = ref (String.length str) in
      while !len > 0 && str.[!len - 1] = ' ' do decr len done;
      Buffer.add_string buf (String.sub str 0 !len);
      if y < ey then Buffer.add_char buf '\n'
    done;
    Buffer.contents buf


let sel_active_pane = ref (-1)
let sel_anchor = ref (0, 0)

let pane_at x y =
  let xi, yi = int_of_float x, int_of_float y in
  let found = ref None in
  Hashtbl.iter (fun id (px, py, w, h) ->
    if xi >= px && xi < px + w && yi >= py && yi < py + h then found := Some id) pane_rects;
  !found

let toggle_zoom m =
  let t = active_tab m in
  let zoomed_pane = if t.zoomed_pane = 0 then t.focus else 0 in
  let tabs = List.mapi (fun i x -> if i = m.active then { x with zoomed_pane } else x) m.tabs in
  { m with tabs; version = m.version + 1 }

let set_font_size size m =
  let size = max font_size_min (min font_size_max size) in
  if size = m.font_size then m
  else begin
    (* Remember the owning window's size on each pane runtime too: the
       global pump resizes terminals pane-by-pane, while redraws use the
       per-window model value. *)
    let rec tag_runtime = function
      | Leaf id ->
        (match Hashtbl.find_opt registry id with
         | Some rt -> rt.pane_font_size <- size
         | None -> ())
      | Split (_, _, a, b) -> tag_runtime a; tag_runtime b
    in
    List.iter (fun (t : tab) -> tag_runtime t.root) m.tabs;
    { m with font_size = size; version = m.version + 1 }
  end

let clear_focused_screen m =
  match active_pane_rt m with
  | Some rt when rt.alive ->
    (* Feed the erase sequence to the terminal model itself.  This is a
       local clear, not shell input: sending it to the pty would depend on
       the foreground program echoing it back. *)
    Mlterm.write rt.term (Bytes.of_string "\x1b[2J\x1b[3J\x1b[H");
    Mlterm.scroll_bottom rt.term;
    rt.sel <- None;
    { m with version = m.version + 1 }
  | _ -> m

(* Ancestor splits on the path to a leaf, innermost first.  [step_first]
   says whether the leaf is inside the first child of that split. *)
type divider_step = { step_anim : anim; step_horiz : bool; step_first : bool }

let divider_path target node =
  let rec go acc = function
    | Leaf id -> if id = target then Some acc else None
    | Split (horiz, anim, a, b) ->
      (match go ({ step_anim = anim; step_horiz = horiz; step_first = true } :: acc) a with
       | Some _ as r -> r
       | None -> go ({ step_anim = anim; step_horiz = horiz; step_first = false } :: acc) b)
  in
  go [] node

(* Move the focused pane's nearest divider in the requested direction,
   preferring the boundary on that side and falling back to the inward
   boundary at the edge.  Only the spring target changes; [cur] keeps
   interpolating in the frame pump, matching pointer drags after release. *)
let resize_focused_divider dir m =
  let t = active_tab m in
  match divider_path t.focus t.root with
  | None -> m
  | Some steps ->
    let want_horiz, want_first, delta =
      match dir with
      | "right" -> true, true, 0.05
      | "left" -> true, false, -0.05
      | "down" -> false, true, 0.05
      | _ -> false, false, -0.05
    in
    let usable s = s.step_horiz = want_horiz && s.step_anim.closing_pane = 0 in
    let candidate =
      match List.find_opt (fun s -> usable s && s.step_first = want_first) steps with
      | Some _ as r -> r
      | None ->
        (* Edge panes have no divider beyond them in the requested
           direction; move their nearest inward divider instead, so a
           two-pane split responds no matter which side is focused. *)
        List.find_opt usable steps
    in
    (match candidate with
     | None -> m
     | Some s ->
       let target = Float.min 0.9 (Float.max 0.1 (s.step_anim.target +. delta)) in
       if target = s.step_anim.target then m
       else begin
         s.step_anim.target <- target;
         { m with version = m.version + 1 }
       end)

let rec update_inner model action =
  match action with
  | Pumped n ->
    if n > 0 then begin
      (* pick up pane titles for the tab strip *)
      List.iter (fun (t : tab) ->
        let rec refresh = function
          | Leaf id ->
            (match Hashtbl.find_opt registry id with
             | Some rt ->
               let ti = Mlterm.title rt.term in
               if ti <> "" && ti <> rt.title then rt.title <- ti
             | None -> ())
          | Split (_, _, a, b) -> refresh a; refresh b
        in
        refresh t.root) model.tabs;
      { model with version = model.version + 1 }
    end else model
  | Typed s ->
    if model.palette_open then { model with palette_query = model.palette_query ^ s; version = model.version + 1 }
    else begin write_to_focused model (Bytes.of_string s); model end
  | Key (name, mods) ->
    (* meta (cmd) drives the app's own commands; everything else is shell input *)
    if mods.meta then begin
      match name with
      | "c" ->
        (* copy the focused pane's selection, if any *)
        (match active_pane_rt model with
         | Some rt when rt.sel <> None ->
           let txt = sel_text rt in
           if txt <> "" then ignore (Lui_shell.clipboard_write txt);
           rt.sel <- None;
           { model with version = model.version + 1 }
         | _ -> model)
      | "p" -> if mods.shift then { model with palette_open = not model.palette_open; palette_query = ""; version = model.version + 1 } else model
      | "t" -> if mods.shift then update_inner model Undo_close else new_tab model
      | "w" -> update_inner model Close_pane
      | "v" ->
        (match Lui_shell.clipboard_read () with
         | Some t when t <> "" -> write_to_focused model (Bytes.of_string t); model
         | _ -> model)
      | "d" -> split_at_focus (not mods.shift) model
      | "k" -> update_inner model Clear_screen
      | "return" when mods.shift -> update_inner model Zoom_toggle
      | "=" | "+" -> update_inner model (Font_size_step 1)
      | "-" | "_" -> update_inner model (Font_size_step (-1))
      | "0" -> update_inner model (Font_size font_size_default)
      | "[" -> if mods.shift then { model with active = (model.active - 1 + List.length model.tabs) mod List.length model.tabs; version = model.version + 1 } else model
      | "]" -> if mods.shift then { model with active = (model.active + 1) mod List.length model.tabs; version = model.version + 1 } else model
      | "left" when mods.ctrl && mods.shift -> update_inner model (Move_tab (-1))
      | "right" when mods.ctrl && mods.shift -> update_inner model (Move_tab 1)
      | "left" when mods.ctrl && mods.meta -> update_inner model (Focus_dir "left")
      | "right" when mods.ctrl && mods.meta -> update_inner model (Focus_dir "right")
      | "up" when mods.ctrl && mods.meta -> update_inner model (Focus_dir "up")
      | "down" when mods.ctrl && mods.meta -> update_inner model (Focus_dir "down")
      | "left" when mods.alt -> split_at_focus ~before:true true model
      | "right" when mods.alt -> split_at_focus true model
      | "up" when mods.alt -> split_at_focus ~before:true false model
      | "down" when mods.alt -> split_at_focus false model
      | _ -> model
    end else if mods.ctrl && mods.alt &&
              (name = "left" || name = "right" || name = "up" || name = "down") then
      update_inner model (Resize_divider name)
    else if model.palette_open then begin
      match name with
      | "escape" -> { model with palette_open = false; palette_query = ""; palette_rename = false; version = model.version + 1 }
      | "backspace" ->
        let q = model.palette_query in
        let q = if String.length q > 0 then String.sub q 0 (String.length q - 1) else q in
        { model with palette_query = q; version = model.version + 1 }
      | "return" ->
        if model.palette_rename then begin
          let q = model.palette_query in
          let tabs = List.mapi (fun i (x : tab) -> if i = model.active then (x.custom_title <- q; x) else x) model.tabs in
          { model with tabs; palette_open = false; palette_query = ""; palette_rename = false; version = model.version + 1 }
        end else begin
        let matches = List.filter (fun c -> fuzzy_match model.palette_query c.cmd_name) commands in
        (match matches with
         | c :: _ ->
           if c.cmd_tag = "renametab" then
             { model with palette_query = ""; palette_rename = true; version = model.version + 1 }
           else
             update_inner { model with palette_open = false; palette_query = ""; version = model.version + 1 } (cmd_action c.cmd_tag)
         | [] -> { model with palette_open = false; palette_query = ""; version = model.version + 1 })
        end
      | _ -> model
    end else begin
      let bytes =
        match name, mods.ctrl with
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
          let c = Char.lowercase_ascii k.[0] in
          if c >= 'a' && c <= 'z' then Some (String.make 1 (Char.chr (Char.code c - 96)))
          else None
        | _ -> None
      in
      (match bytes with
       | Some b -> write_to_focused model (Bytes.of_string b)
       | None -> ());
      model
    end
  | New_tab -> new_tab model
  | Close_tab -> close_active_tab model
  | Close_tab_at i ->
    if i = model.active then close_active_tab model
    else if i >= 0 && i < List.length model.tabs then
      let t = List.nth model.tabs i in
      let rec kill_all = function
        | Leaf id -> kill_pane id
        | Split (_, _, a, b) -> kill_all a; kill_all b
      in
      kill_all t.root;
      let tabs = List.filteri (fun j _ -> j <> i) model.tabs in
      let active = if model.active > i then model.active - 1 else model.active in
      { model with tabs; active; version = model.version + 1 }
    else model
  | Select_tab i ->
    (match List.nth_opt model.tabs i with Some tb -> tb.activity <- false | None -> ());
    if i >= 0 && i < List.length model.tabs then { model with active = i; version = model.version + 1 }
    else model
  | Next_tab ->
    let a = (model.active + 1) mod List.length model.tabs in
    (match List.nth_opt model.tabs a with Some tb -> tb.activity <- false | None -> ());
    { model with active = a; version = model.version + 1 }
  | Prev_tab ->
    let a = (model.active - 1 + List.length model.tabs) mod List.length model.tabs in
    (match List.nth_opt model.tabs a with Some tb -> tb.activity <- false | None -> ());
    { model with active = a; version = model.version + 1 }
  | Split_right -> split_at_focus true model
  | Split_left -> split_at_focus ~before:true true model
  | Split_up -> split_at_focus ~before:true false model
  | Move_tab dir ->
    let n = List.length model.tabs in
    let i = model.active in
    let j = i + dir in
    if n < 2 || j < 0 || j >= n then model
    else begin
      let arr = Array.of_list model.tabs in
      let tmp = arr.(i) in
      arr.(i) <- arr.(j);
      arr.(j) <- tmp;
      { model with tabs = Array.to_list arr; active = j; version = model.version + 1 }
    end
  | Split_down -> split_at_focus false model
  | Close_pane ->
    let t = active_tab model in
    if pane_count t.root <= 1 then close_active_tab model
    else begin
      (* animate the close: the split collapses toward the surviving
         sibling; the tree removal happens when the spring settles *)
      match find_parent t.focus t.root with
      | Some (anim, is_first) ->
        anim.closing_pane <- t.focus;
        anim.target <- (if is_first then 0.0 else 1.0);
        model
      | None -> close_focused_pane model
    end
  | Collapse_now id ->
    if anim_debug then Printf.eprintf "collapse_now %d\n%!" id;
    let t = active_tab model in
    (* remember position for undo-close: path, split orientation, cwd *)
    (match path_of id t.root, find_parent id t.root, Hashtbl.find_opt registry id with
     | Some path, Some (_, _), Some rt ->
       let horizontal = match find_parent_orientation id t.root with Some h -> h | None -> true in
       let cwd = Mlterm.pwd rt.term in
       closed_stack := (t.tab_id, path, horizontal, cwd) :: !closed_stack
     | _ -> ());
    kill_pane id;
    (match remove_leaf id t.root with
     | None -> model
     | Some root ->
       let focus = if t.focus = id then first_pane root else t.focus in
       let tabs = List.mapi (fun i x ->
         if i = model.active then
           let zoomed_pane = if x.zoomed_pane = id then 0 else x.zoomed_pane in
           { x with root; focus; zoomed_pane }
         else x) model.tabs in
       { model with tabs; version = model.version + 1 })
  | Tick -> { model with version = model.version + 1 }
  | Scroll_rows n ->
    let mx, my = !mouse_xy in
    let target = match pane_at mx my with Some id -> id | None -> (active_tab model).focus in
    (match Hashtbl.find_opt registry target with
     | Some rt when rt.alive -> Mlterm.scroll_delta rt.term n
     | _ -> ());
    { model with version = model.version + 1 }
  | Palette_toggle -> Printf.eprintf "palette toggle open=%b\n%!" (not model.palette_open); { model with palette_open = not model.palette_open; palette_query = ""; version = model.version + 1 }
  | Palette_input q -> { model with palette_query = q; version = model.version + 1 }
  | Palette_run tag ->
    let m = { model with palette_open = false; palette_query = ""; version = model.version + 1 } in
    update_inner m (cmd_action tag)
  | Undo_close ->
    (match !closed_stack with
     | [] -> model
     | (tab_id, path, horizontal, cwd) :: rest ->
       closed_stack := rest;
       (* restore into the remembered tab when it still exists, else the active one *)
       let idx =
         match List.find_index (fun (x : tab) -> x.tab_id = tab_id) model.tabs with
         | Some i -> i
         | None -> model.active
       in
       let id = model.next_id in
       ignore (spawn_pane ~font_size:model.font_size id 80 24);
       (* best-effort cwd restore: the shell starts in ~; cd over *)
       (match Hashtbl.find_opt registry id with
        | Some rt when cwd <> "" ->
          ignore (Mlterm.Pty.write rt.fd (Bytes.of_string (Printf.sprintf "cd %s\n" cwd)))
        | _ -> ());
       let tx = List.nth model.tabs idx in
       let root = insert_at path horizontal (Leaf id) tx.root in
       let tabs = List.mapi (fun i x -> if i = idx then { x with root; focus = id; zoomed_pane = 0 } else x) model.tabs in
       { model with tabs; active = idx; next_id = id + 1; version = model.version + 1 })
  | Balance ->
    let rec reset = function
      | Leaf _ -> ()
      | Split (_, anim, a, b) -> anim.target <- 0.5; anim.closing_pane <- 0; reset a; reset b
    in
    reset (active_tab model).root;
    { model with version = model.version + 1 }
  | Zoom_toggle -> toggle_zoom model
  | Resize_divider dir -> resize_focused_divider dir model
  | Clear_screen -> clear_focused_screen model
  | Font_size size -> set_font_size size model
  | Font_size_step step -> set_font_size (model.font_size + step) model
  | Focus_dir dir ->
    let t = active_tab model in
    (match Hashtbl.find_opt pane_rects t.focus with
     | None -> model
     | Some (fx, fy, fw, fh) ->
       let cx = fx + fw / 2 and cy = fy + fh / 2 in
       let best = ref None in
       Hashtbl.iter (fun id (x, y, w, h) ->
         if id <> t.focus then begin
           let ox = x + w / 2 and oy = y + h / 2 in
           let dx = ox - cx and dy = oy - cy in
           let ok = match dir with
             | "left" -> dx < 0 | "right" -> dx > 0
             | "up" -> dy < 0 | _ -> dy > 0 in
           if ok then begin
             (* weighted: orthogonal distance penalized 3x *)
             let dist = (match dir with
               | "left" | "right" -> abs dx + 3 * abs dy
               | _ -> abs dy + 3 * abs dx) in
             (match !best with
              | Some (_, bd) when bd <= dist -> ()
              | _ -> best := Some (id, dist))
           end
         end) pane_rects;
       (match !best with
        | None -> model
        | Some (id, _) -> update_inner model (Focus_pane id)))
  | Focus_pane id ->
    let t = active_tab model in
    if t.focus <> id then begin
      let tabs = List.mapi (fun i x -> if i = model.active then { x with focus = id } else x) model.tabs in
      { model with tabs; version = model.version + 1 }
    end else model
  | Dead -> model
  | Dropped _ -> model
  | Badge badge -> { model with badge }
  | Tab _ -> model
  | Open _ | Req_notify | Req_clipboard | Req_a11y -> model

(* Resize a leaf-region assignment: the view layer computes each pane's
   pixel rect during layout; resizing terminals to fit happens here,
   driven by the layout pass writing into this table. *)
let window_px = ref (900, 600)

(* The reducer's latest model is also the frame pump's view of the active
   tab layout. *)
let latest_model : model option ref = ref None

(* Menlo's advance is ~0.6023em.  Keep the fractional pixel advance for
   pointer/cell conversion, but pass a sensibly rounded integer advance to
   the terminal model; at the 13px default this preserves the original
   7.83px / 8px / 16px metrics. *)
let metrics_for_font size =
  let cell_w = 0.6023 *. float_of_int size in
  let cell_h_px = size + 3 in
  let cell_w_px = max 1 (int_of_float (Float.round cell_w)) in
  (cell_w, cell_h_px, cell_w_px)


(* The layout is deterministic: the window is window_px minus the 24px
   tab strip; each split divides its area by ratio, minus a 1px divider.
   Computing rects here keeps terminal sizes in sync without layout
   feedback. *)
(* divider hit lanes, recorded during layout for window-level dragging:
   lui's nested hit dispatch is unreliable under fully-tiled rows, so all
   mouse routing happens at the window level *)
type div_lane = { div_anim : anim; div_horiz : bool; div_x : int; div_y : int;
                  div_w : int; div_h : int; div_origin : int; div_extent : int }
let divider_lanes : div_lane list ref = ref []

let compute_rects ?(zoomed_pane = 0) node =
  let wx, wy = !window_px in
  let total_w = max 0 wx and total_h = max 0 (wy - 34) in
  Hashtbl.reset pane_rects;
  divider_lanes := [];
  let rec go x y w h = function
    | Leaf id -> Hashtbl.replace pane_rects id (x, y, w, h)
    | Split (horizontal, anim, a, b) ->
      let ratio = anim.cur in
      anim.px_extent <- (if horizontal then w else h);
      if horizontal then begin
        let w1 = int_of_float (float_of_int w *. ratio) in
        divider_lanes := { div_anim = anim; div_horiz = true;
                           div_x = x + w1 - 5; div_y = y; div_w = 11; div_h = h;
                           div_origin = x; div_extent = w } :: !divider_lanes;
        go x y w1 h a;
        go (x + w1 + 1) y (max 0 (w - w1 - 1)) h b
      end else begin
        let h1 = int_of_float (float_of_int h *. ratio) in
        divider_lanes := { div_anim = anim; div_horiz = false;
                           div_x = x; div_y = y + h1 - 5; div_w = w; div_h = 11;
                           div_origin = y; div_extent = h } :: !divider_lanes;
        go x y w h1 a;
        go x (y + h1 + 1) w (max 0 (h - h1 - 1)) b
      end
  in
  if zoomed_pane <> 0 then
    Hashtbl.replace pane_rects zoomed_pane (0, 34, total_w, total_h)
  else
    go 0 34 total_w total_h node

let divider_at x y =
  let xi, yi = int_of_float x, int_of_float y in
  List.find_opt (fun d ->
    xi >= d.div_x && xi < d.div_x + d.div_w && yi >= d.div_y && yi < d.div_y + d.div_h) !divider_lanes

let sync_sizes () =
  Hashtbl.iter (fun id rt ->
    match Hashtbl.find_opt pane_rects id with
    | Some (_, _, w, h) when w > 0 && h > 0 ->
      let cell_w, cell_h_px, cell_w_px = metrics_for_font rt.pane_font_size in
      let cols, rows = Mlterm.size rt.term in
      let want_cols = max 8 (int_of_float (float w /. cell_w)) and want_rows = max 2 (h / cell_h_px) in
      if want_cols <> cols || want_rows <> rows || rt.cw <> cell_w_px || rt.ch <> cell_h_px then begin
        Mlterm.resize rt.term ~cols:want_cols ~rows:want_rows ~cw:cell_w_px ~ch:cell_h_px;
        rt.cw <- cell_w_px;
        rt.ch <- cell_h_px;
        if want_cols <> cols || want_rows <> rows then
          Mlterm.Pty.resize rt.fd ~cols:want_cols ~rows:want_rows
      end
    | _ -> ()) registry

(* ---------- per-frame pump ---------- *)

(* active divider drag: the split's anim, axis, grab position and ratio *)
let drag_state : (anim * bool * float * float) option ref = ref None

let pending_collapse : int option ref = ref None

let take_pending_collapse () =
  let v = !pending_collapse in
  pending_collapse := None;
  v

let any_animating () =
  match !latest_model with
  | None -> false
  | Some m ->
    List.exists (fun (t : tab) ->
      let rec go = function
        | Leaf _ -> false
        | Split (_, anim, a, b) ->
          anim.cur <> anim.target || anim.vel <> 0.0 || go a || go b
      in
      go t.root) m.tabs

(* critically-damped-ish spring: response ~0.28s, damping 0.8 — the
   mlrex motion signature. Stepped at the frame rate the driver already
   runs at. *)
let spring_tick dt anim =
  if anim.cur <> anim.target || anim.vel <> 0.0 then begin
    let stiffness = 180.0 and damping = 22.0 in
    let accel = stiffness *. (anim.target -. anim.cur) -. damping *. anim.vel in
    anim.vel <- anim.vel +. accel *. dt;
    anim.cur <- anim.cur +. anim.vel *. dt;
    if Float.abs (anim.target -. anim.cur) < 0.004 && Float.abs anim.vel < 0.05 then begin
      anim.cur <- anim.target;
      anim.vel <- 0.0;
      if anim.closing_pane <> 0 then begin
        if anim_debug then Printf.eprintf "settle: collapse pane %d\n%!" anim.closing_pane;
        pending_collapse := Some anim.closing_pane;
        anim.closing_pane <- 0
      end
    end;
    true   (* still or was animating: caller must redraw *)
  end else false

let tick_node_animations dt node =
  let dirty = ref false in
  let rec go = function
    | Leaf _ -> ()
    | Split (_, anim, a, b) ->
      if anim_debug && (anim.cur <> anim.target || anim.vel <> 0.0) then
        Printf.eprintf "anim cur=%.4f target=%.2f vel=%.4f dt=%.4f closing=%d\n%!" anim.cur anim.target anim.vel dt anim.closing_pane;
      if spring_tick dt anim then dirty := true;
      go a; go b
  in
  go node;
  !dirty

let last_frame_time = ref 0.0

let rec pane_exists id = function
  | Leaf x -> x = id
  | Split (_, _, a, b) -> pane_exists id a || pane_exists id b

let pump_global () =
  let now = Unix.gettimeofday () in
  let slowmo = match Sys.getenv_opt "MLREX_SLOWMO" with
    | Some v -> (try Float.of_string v with _ -> 1.0)
    | None -> 1.0 in
  let dt = (if !last_frame_time = 0.0 then 0.016 else Float.min 0.05 (now -. !last_frame_time)) /. slowmo in
  last_frame_time := now;
  let animating =
    match !latest_model with
    | Some m ->
      List.fold_left (fun acc (t : tab) -> tick_node_animations dt t.root || acc) false m.tabs
    | None -> false
  in
  (match !latest_model with
   | Some m ->
     let t = active_tab m in
     compute_rects ~zoomed_pane:t.zoomed_pane t.root;
     sync_sizes ()
   | None -> ());
  let total = ref 0 in
  Hashtbl.iter (fun _id rt ->
    if rt.alive then begin
      let data = Mlterm.Pty.read rt.fd 65536 in
      if String.length data > 0 then begin
        Mlterm.write rt.term (Bytes.of_string data);
        total := !total + String.length data;
        (* activity flag: output in a pane of an unfocused tab *)
        (match !latest_model with
         | Some m ->
           List.iteri (fun ti (tb : tab) ->
             if ti <> m.active && pane_exists _id tb.root then tb.activity <- true) m.tabs
         | None -> ())
      end else if Mlterm.Pty.child_status rt.pid <> 0 then
        rt.alive <- false
    end) registry;
  if animating && !total = 0 then 1 else !total


(* ---------- rendering ---------- *)

let hex_of_rgb v = Printf.sprintf "#%06x" (v land 0xffffff)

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

let default_fg = "#d8dae8"
let default_bg = "#1a1b26"
let desktop_bg = "#0d0e17"       (* deep space behind the cards *)
let card_border = "#2e3048"
let strip_bg = "#12131f"

let blink_on = ref true

let sel_bg = "#3d5288"  (* muted blue, close to macOS selection tone *)

let runs_of_row ?(cursor_x = -1) ?(sel = None) cells =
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
    let in_sel = match sel with
      | Some (s0, e0) -> x >= s0 && x < e0
      | None -> false in
    let bg = if in_sel then sel_bg else bg in
    let fg, bg, inv =
      if x = cursor_x && !blink_on && not in_sel then bg, fg, true else fg, bg, false in
    let key = Printf.sprintf "%s|%s|%d|%b" fg bg c.attrs inv in
    if key <> !cur_key then begin flush (); cur_key := key end;
    Buffer.add_string cur_text c.text
  ) cells;
  flush ();
  List.rev !runs

let row_view ?(sel = None) ~font_size cells cell_h cursor_x =
  let runs = runs_of_row ~cursor_x ~sel cells in
  row ~height:cell_h
    (List.map (fun (key, txt) ->
       let fg, bg = match String.split_on_char '|' key with
         | fg :: bg :: _ -> fg, bg
         | fg :: _ -> fg, default_bg
         | [] -> default_fg, default_bg
       in
       let attrs = match String.split_on_char '|' key with
         | _ :: _ :: a :: _ -> (try int_of_string a with _ -> 0)
         | _ -> 0
       in
       let bold = attrs land 1 <> 0 and italic = attrs land 2 <> 0 in
       let underline = attrs land 4 <> 0 and inverse = attrs land 8 <> 0 in
       let strike = attrs land 16 <> 0 and faint = attrs land 32 <> 0 in
       let fg, bg = if inverse then bg, fg else fg, bg in
       let fg = if faint then
         (* dim toward the background *)
         (try Scanf.sscanf fg "#%02x%02x%02x" (fun r g b ->
            Printf.sprintf "#%02x%02x%02x" (r/2) (g/2) (b/2)) with _ -> fg)
       else fg in
       let deco = (if underline then "underline" else "") ^ (if strike then " line-through" else "") in
       text ~value:txt ~foreground:fg ~background:bg
         ~font_weight:(if bold then 700 else 400)
         ~font_style:(if italic then `italic else `normal)
         ?text_decoration:(let d = String.trim deco in if d = "" then None else Some d)
         ~font_family:"Menlo" ~font_size:(string_of_int font_size) ~white_space:`pre_wrap [])
       runs)

(* pixel position inside the pane's text grid -> viewport cell *)
let cell_at_pixel pane_id x y =
  match Hashtbl.find_opt pane_rects pane_id with
  | None -> None
  | Some (px, py, _w, _h) ->
    (* card chrome: margin 6 + border 1 + padding 9 on each side *)
    let font_size =
      match Hashtbl.find_opt registry pane_id with
      | Some rt -> rt.pane_font_size
      | None -> font_size_default
    in
    let cell_w, cell_h_px, _cell_w_px = metrics_for_font font_size in
    let tx = float (px + 16) and ty = float (py + 16) in
    let col = int_of_float ((x -. tx) /. cell_w) in
    let row = int_of_float ((y -. ty) /. float cell_h_px) in
    if col < 0 || row < 0 then None else Some (col, row)

let norm_sel (sx, sy, ex, ey) =
  if (sy, sx) <= (ey, ex) then (sx, sy, ex, ey) else (ex, ey, sx, sy)

let apply_sel rt b =
  rt.sel <- (match Mlterm.decode_selection b with
    | Some (sx, sy, ex, ey) -> Some (norm_sel (sx, sy, ex, ey))
    | None -> None)

(* window-level drag tracking: pointer moves anywhere in the window keep
   extending the selection of the pane where the press started (matching
   how real terminals capture drags). called from the window driver. *)
let sel_drag_window x y =
  let pid = !sel_active_pane in
  if pid >= 0 then
    match Hashtbl.find_opt registry pid with
    | Some rt ->
      (match cell_at_pixel pid x y with
       | Some (col, row) ->
         let ax, ay = !sel_anchor in
         rt.sel <- Some (norm_sel (ax, ay, col, row));
         Printf.eprintf "SELD sel=%s\n%!" (match rt.sel with Some (a,b,c,e) -> Printf.sprintf "%d,%d-%d,%d" a b c e | None -> "none");
         true
       | None -> false)
    | _ -> false
  else false

(* selection is tracked purely in OCaml: press remembers the anchor cell,
   drag extends the focus cell. (the ghostty selection-gesture FFI proved
   unstable — double/triple-click semantics can revisit it later) *)
let word_at cells col =
  let n = Array.length cells in
  if n = 0 || col >= n then (col, col)
  else
    let is_word c = match c.Mlterm.text with
      | "" | " " -> false
      | t -> not (String.length t = 1 && (let ch = t.[0] in ch = ' ')) in
    let cls c = match c.Mlterm.text with
      | " " | "" -> 0
      | t when String.length t = 1 ->
        let ch = t.[0] in
        if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch = '_' then 1
        else 2
      | _ -> 1 in
    let k = cls cells.(col) in
    if k = 0 then (col, col)
    else begin
      let lo = ref col and hi = ref col in
      while !lo > 0 && cls cells.(!lo - 1) = k do decr lo done;
      while !hi < n - 1 && cls cells.(!hi + 1) = k do incr hi done;
      ignore is_word;
      (!lo, !hi)
    end

let sel_press_window ?(clicks = 1) x y =
  match pane_at x y with
  | None -> false
  | Some pid ->
    (match Hashtbl.find_opt registry pid with
     | Some rt ->
       (match cell_at_pixel pid x y with
        | Some (col, row) ->
          sel_active_pane := pid;
          if clicks >= 3 then begin
            (* triple click: whole line *)
            let cols, _ = Mlterm.size rt.term in
            sel_anchor := (0, row);
            rt.sel <- Some (0, row, cols - 1, row)
          end else if clicks = 2 then begin
            let cells = Mlterm.row rt.term row in
            let lo, hi = word_at cells col in
            sel_anchor := (lo, row);
            rt.sel <- Some (norm_sel (lo, row, hi, row))
          end else begin
            sel_anchor := (col, row);
            rt.sel <- None
          end;
          true
        | None -> false)
     | None -> false)

let sel_release_window () =
  let pid = !sel_active_pane in
  sel_active_pane := -1;
  pid >= 0

(* ---------- window-level mouse routing ----------
   lui's detail-target hit dispatch is unreliable for handlers nested
   under fully-tiled rows/columns, so the window driver routes every
   press/drag/release through here using the deterministic geometry we
   compute ourselves. Priority: strip (y<34) → divider lanes → panes. *)

let strip_h = 34.0
let pill_stride = 152.0   (* width 148 + 2x margin_horizontal 2 *)
let pill_x0 = 74.0        (* strip padding 4 + spacer 70 *)
let hover_tab = ref (-1)

let pill_at x y =
  if y >= strip_h then None
  else
    let n = match !latest_model with Some m -> List.length m.tabs | None -> 0 in
    let rec find i =
      if i >= n then None
      else
        let x0 = pill_x0 +. float i *. pill_stride in
        if x >= x0 && x < x0 +. pill_stride then Some i else find (i + 1)
    in
    find 0

(* what is currently being dragged at window level *)
type win_drag =
  | Wd_none
  | Wd_divider of div_lane
  | Wd_tab of int * float * bool   (* index, press x, moved *)
  | Wd_window of float * float * float * float
let win_drag = ref Wd_none

let strip_press x _y =
  let n = match !latest_model with Some m -> List.length m.tabs | None -> 0 in
  Printf.eprintf "WIN strip press x=%.0f n=%d pill=%s\n%!" x n (match pill_at x 0.0 with Some i -> string_of_int i | None -> "none");
  match pill_at x 0.0 with
  | Some i ->
    let x0 = pill_x0 +. float i *. pill_stride in
    if x >= x0 +. pill_stride -. 30.0 then
      (* close button zone at the pill's right edge *)
      [ Close_tab_at i ]
    else begin
      win_drag := Wd_tab (i, x, false);
      []
    end
  | None ->
    (* + button sits right after the last pill *)
    let plus_x0 = pill_x0 +. float n *. pill_stride in
    if x >= plus_x0 && x < plus_x0 +. 34.0 then [ New_tab ]
    else begin
      let mx, my = Mlwin.mouse_screen () in
      let fx, fy, _, _ = Mlwin.frame () in
      win_drag := Wd_window (mx, my, fx, fy);
      []
    end

(* returns actions to dispatch; mutates drag state directly *)
let win_mouse_down x y ~clicks =
  if y < strip_h then strip_press x y
  else match divider_at x y with
    | Some d ->
      win_drag := Wd_divider d;
      []
    | None ->
      (match pane_at x y with
       | Some pid ->
         ignore (sel_press_window ~clicks x y);
         [ Focus_pane pid; Pumped 1 ]
       | None -> [])

let win_mouse_move x y =
  (* hover tracking drives the close-button visibility *)
  let hv = match pill_at x y with Some i -> i | None -> -1 in
  let hover_dirty = hv <> !hover_tab in
  if hover_dirty then hover_tab := hv;
  let acts = ref [] in
  (match !win_drag with
   | Wd_divider d ->
     let pos = if d.div_horiz then x else y in
     let ext = max 1 d.div_extent in
     let ratio = Float.min 0.9 (Float.max 0.1 ((pos -. float d.div_origin) /. float ext)) in
     d.div_anim.cur <- ratio;
     d.div_anim.target <- ratio;
     d.div_anim.vel <- 0.0;
     acts := [ Pumped 1 ]
   | Wd_tab (i, x0, moved) ->
     let delta = x -. x0 in
     let half = pill_stride /. 2.0 in
     let move = if delta > half then 1 else if delta < -. half then -1 else 0 in
     if move <> 0 then begin
       let n = match !latest_model with Some m -> List.length m.tabs | None -> 0 in
       if i + move >= 0 && i + move < n then begin
         win_drag := Wd_tab (i + move, x0 +. float move *. pill_stride, true);
         acts := [ Move_tab move; Pumped 1 ]
       end
     end else if not moved then win_drag := Wd_tab (i, x0, false)
   | Wd_window (mx0, my0, fx0, fy0) ->
     let mx, my = Mlwin.mouse_screen () in
     Mlwin.move_window (fx0 +. (mx -. mx0)) (fy0 +. (my -. my0));
     acts := []
   | Wd_none ->
     if sel_drag_window x y then acts := [ Pumped 1 ]);
  let acts = if hover_dirty then Pumped 1 :: !acts else !acts in
  acts

let win_mouse_up x _y =
  let acts = ref [] in
  (match !win_drag with
   | Wd_tab (i, _, moved) ->
     if not moved then acts := [ Select_tab i ];
     win_drag := Wd_none
   | Wd_divider _ | Wd_window _ -> win_drag := Wd_none
   | Wd_none -> ());
  if sel_release_window () then acts := Pumped 1 :: !acts;
  ignore x;
  !acts

let pane_view _send ~font_size ?(zoomed = false) pane_id focused =
  match Hashtbl.find_opt registry pane_id with
  | None -> column ~grow:1. []
  | Some rt ->
    let cx, cy = Mlterm.cursor rt.term in
    let _cols, nrows = Mlterm.size rt.term in
    let cols_n, _ = Mlterm.size rt.term in
    let _cell_w, cell_h_px, _cell_w_px = metrics_for_font font_size in
    let rows = List.init nrows (fun y ->
      let cells = Mlterm.row rt.term y in
      let row_sel = match rt.sel with
        | Some (sx, sy, ex, ey) when y >= sy && y <= ey ->
          let s0 = if y = sy then sx else 0 in
          let e0 = if y = ey then ex + 1 else cols_n in
          if e0 > s0 then Some (s0, e0) else None
        | _ -> None
      in
      row_view ~sel:row_sel ~font_size cells cell_h_px (if y = cy && focused then cx else -1))
    in
    column ~grow:1. ~margin:6
      ~background:(if focused then default_bg else "#14151f")
      ~corner_radius:8
      ~shadow:"0 10 30 0 #000000cc"
      ~border_color:(if zoomed then "#6878e8" else if focused then "#3d4266" else card_border)
      ~border_width:1
      ~padding:9
      rows

(* The split tree lays out recursively: each split is a row or column
   dividing space by ratio, with a 1px divider between. *)
let rec node_view send ~font_size focus_id = function
  | Leaf id -> pane_view send ~font_size id (id = focus_id)
  | Split (horizontal, anim, a, b) ->
    let va = node_view send ~font_size focus_id a and vb = node_view send ~font_size focus_id b in
    (* divider drag is routed at the window level; the visual lane is a
       transparent strip in the gap between cards *)
    let divider =
      if horizontal then row ~width:2 []
      else row ~height:2 []
    in
    let r = Float.max 0.02 (Float.min 0.98 anim.cur) in
    if horizontal then
      row ~grow:1.
        [ column ~grow:r [ va ]; divider; column ~grow:(1.0 -. r) [ vb ] ]
    else
      column ~grow:1.
        [ row ~grow:r [ va ]; divider; row ~grow:(1.0 -. r) [ vb ] ]

let strip_drag : (float * float * float * float) option ref = ref None

(* tab drag-reorder: press records the origin; crossing a neighbor's
   midpoint live-swaps the tabs (spring FLIP is a lui#523 follow-up) *)
let tab_drag : (int * float) option ref = ref None  (* tab index, last x *)

(* Tab strip: a row of tab buttons. *)
let strip_view m _send : t =
  let tabs = List.mapi (fun i (t : tab) ->
    let cur = i = m.active in
    let label =
      if t.custom_title <> "" then t.custom_title else
      match Hashtbl.find_opt registry t.focus with
      | Some rt when rt.title <> "" -> rt.title
      | Some rt ->
        (match Mlterm.pwd rt.term with
         | "" -> t.title
         | p ->
           (match String.rindex_opt p '/' with
            | Some i when i < String.length p - 1 -> String.sub p (i + 1) (String.length p - i - 1)
            | _ -> p))
      | _ -> t.title
    in
    (* Rex-style pill: fixed width, truncate, close visible on hover only.
       All mouse interaction is routed at the window level — no handlers
       here, this is pure visual output. *)
    [ row ~cross:`center ~width:148 ~height:26
        ~background:(if cur then "#2e3252" else "#00000000")
        ~corner_radius:7 ~margin_horizontal:2
        [ text ~value:(if t.activity then "● " else "")
            ~foreground:"#5c9dff" ~font_size:"9" ~white_space:`nowrap [];
          text ~value:label
            ~foreground:(if cur then "#e8eaf2" else "#6a6d84")
            ~font_size:"12" ~padding_horizontal:9 ~white_space:`nowrap
            ~text_alignment:`center
            ~truncate:true ~grow:1. [];
          text ~value:(if !hover_tab = i then "×" else "")
            ~foreground:(if cur then "#9a9db8" else "#464963")
            ~font_size:"13" ~padding_horizontal:7 ~width:21 [] ] ])
    m.tabs
  in
  let tabs = List.flatten tabs in
  let new_btn =
    text ~value:"+" ~foreground:"#6a6d84" ~font_size:"15"
      ~padding_horizontal:9 ~padding_vertical:2 ~white_space:`nowrap []
  in
  let zoom_badge =
    if (active_tab m).zoomed_pane = 0 then []
    else
      [ row ~grow:1. [];
        text ~value:"ZOOM" ~foreground:"#7f8cff" ~font_size:"10"
          ~padding_horizontal:8 ~white_space:`nowrap [] ]
  in
  row ~height:34 ~cross:`center ~padding_horizontal:4
    ([ row ~width:70 [] ] @ tabs @ [ new_btn ] @ zoom_badge)

let palette_view m send : t list =
  if not m.palette_open then []
  else
    let matches = List.filter (fun c -> fuzzy_match m.palette_query c.cmd_name) commands in
    let rows = List.mapi (fun i c ->
      row ~cross:`center ~padding_horizontal:12 ~padding_vertical:5
        ~background:(if i = 0 then "#2e3252" else "#00000000")
        ~corner_radius:5
        ~on_pointer_down:(fun _ -> ignore (send (Palette_run c.cmd_tag)))
        [ text ~value:c.cmd_name ~foreground:"#e8eaf2" ~font_size:"13" ~grow:1. [];
          text ~value:c.cmd_hint ~foreground:"#6a6d84" ~font_size:"11" ~white_space:`nowrap [] ])
      matches
    in
    [ row ~grow:1. ~main:`center
        [ column ~width:420 ~margin_top:60 ~max_height:400
            ~background:"#1e2033" ~corner_radius:10 ~border_width:1 ~border_color:"#3d4266"
            ~padding:6
            ([ row ~padding_horizontal:10 ~padding_vertical:6
                 [ text ~value:(if m.palette_query = "" then "Type a command…" else m.palette_query)
                     ~foreground:(if m.palette_query = "" then "#6a6d84" else "#e8eaf2")
                     ~font_size:"13" ~white_space:`nowrap [] ] ]
             @ rows) ] ]

let view _ctx model_s send : t =
  column ~grow:1. ~background:"linear-gradient(165deg, #20243f, #0b0c16)"
    [ reactive
        (fun m ->
           let t = active_tab m in
           let content =
             if t.zoomed_pane <> 0 && pane_exists t.zoomed_pane t.root then
               pane_view send ~font_size:m.font_size ~zoomed:true t.zoomed_pane true
             else
               node_view send ~font_size:m.font_size t.focus t.root
           in
           column ~grow:1.
             [ strip_view m send;
               overlay ~grow:1.
                 [ content;
                   row ~grow:1. (palette_view m send) ] ])
        model_s ]

let update model action =
  let m = update_inner model action in
  latest_model := Some m;
  m

let create backend =
  latest_model := Some initial;
  Lui_app.create backend initial update view

let inject_input_debug bytes =
  match !latest_model with
  | Some m ->
    Printf.eprintf "inject write len=%d\n%!" (String.length bytes);
    ignore (write_to_focused m (Bytes.of_string bytes))
  | None -> Printf.eprintf "inject: no model\n%!"

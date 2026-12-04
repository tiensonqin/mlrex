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
  encoder : Mlterm.mouse_encoder;
  mutable wheel_remainder : float;
  mutable wheel_x_remainder : float;
  queue : bytes Queue.t;
  mutable sent : int;
  mutable sel : (int * int * int * int) option;  (* inclusive absolute screen rows *)
  mutable cw : int;                 (* cell metrics last sent to the terminal model *)
  mutable ch : int;
  mutable pane_font_size : int;     (* owning window's current terminal font size *)
}

let registry : (int, pane_rt) Hashtbl.t = Hashtbl.create 8

(* Desktop effects are replaceable in headless mode: scripts should neither
   inspect the user's pasteboard nor open a browser/change the OS cursor. *)
type desktop = {
  clipboard_read : unit -> string option;
  clipboard_write : string -> bool;
  confirm_uri : string -> bool;
  launch_uri : string -> unit;
  set_cursor : string -> unit;
}
let desktop = ref {
  clipboard_read = Lui_shell.clipboard_read; clipboard_write = Lui_shell.clipboard_write;
  confirm_uri = Mlwin.confirm_open_uri; set_cursor = Mlwin.set_cursor;
  launch_uri = (fun uri ->
    try
      let pid = Unix.create_process "/usr/bin/open" [|"open"; "--"; uri|]
        Unix.stdin Unix.stdout Unix.stderr in
      ignore (Unix.waitpid [] pid)
    with Unix.Unix_error _ -> ());
}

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
  let rt = { term = Mlterm.create ~cols ~rows; fd; pid; alive = true; title = "";
             encoder = Mlterm.mouse_encoder_create (); wheel_remainder = 0.; wheel_x_remainder = 0.;
             queue = Queue.create (); sent = 0; sel = None; cw = 0; ch = 0; pane_font_size = font_size } in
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

type menu_target = Pane_menu of int | Tab_menu of int
type context = { at_x : int; at_y : int; target : menu_target }

type model = {
  tabs : tab list;
  active : int;                          (* index into tabs *)
  next_id : int;
  version : int;
  font_size : int;                       (* per-window terminal font size in px *)
  palette_open : bool;
  palette_query : string;
  palette_rename : bool;
  menu : context option;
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
  | Copy | Paste | Select_all | Rename_tab
  | Context of context option
  | Choose of action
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
    menu = None;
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

let rec drain_input rt =
  match Queue.peek_opt rt.queue with
  | None -> ()
  | Some bytes ->
    rt.sent <- rt.sent + Mlterm.Pty.write_from rt.fd bytes rt.sent;
    if rt.sent = Bytes.length bytes then begin
      ignore (Queue.take rt.queue);
      rt.sent <- 0;
      drain_input rt
    end

let send_bytes rt bytes =
  if rt.alive then begin Queue.add bytes rt.queue; drain_input rt end

let sel_active_pane = ref (-1)
let sel_anchor = ref (0, 0)

let write_to_focused m bytes =
  match active_pane_rt m with
  | Some rt when rt.alive && Bytes.length bytes > 0 ->
    sel_active_pane := -1;
    rt.sel <- None;
    Mlterm.scroll_bottom rt.term;
    send_bytes rt bytes;
    { m with version = m.version + 1 }
  | _ -> m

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
  | Some (sx, sy, ex, ey) -> Mlterm.screen_text rt.term sx sy ex ey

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
  | Context menu -> { model with menu; version = model.version + 1 }
  | Choose action ->
    let m = { model with menu = None; version = model.version + 1 } in
    (match model.menu with
     | None -> m
     | Some {target = Tab_menu tid; _} ->
       (match List.find_index (fun t -> t.tab_id = tid) m.tabs with
        | Some i -> update_inner (update_inner m (Select_tab i)) action
        | None -> m)
     | Some {target = Pane_menu pid; _} when Hashtbl.mem registry pid ->
       update_inner (update_inner m (Focus_pane pid)) action
     | Some _ -> m)
  | Key ("escape", _) when model.menu <> None -> update_inner model (Context None)
  | (Key _ | Typed _) when model.menu <> None -> model
  | Pumped n ->
    if n > 0 then { model with version = model.version + 1 } else model
  | Typed s ->
    if model.palette_open then { model with palette_query = model.palette_query ^ s; version = model.version + 1 }
    else write_to_focused model (Bytes.of_string s)
  | Copy ->
    (match active_pane_rt model with
     | Some rt when rt.sel <> None ->
       let txt = sel_text rt in
       if txt <> "" then ignore (!desktop.clipboard_write txt);
       rt.sel <- None;
       { model with version = model.version + 1 }
     | _ -> model)
  | Paste ->
    (match active_pane_rt model, !desktop.clipboard_read () with
     | Some rt, Some t when rt.alive && t <> "" ->
       write_to_focused model (Bytes.of_string (Mlterm.paste_text rt.term t))
     | _ -> model)
  | Select_all ->
    (match active_pane_rt model with
     | Some rt ->
       let cols, _ = Mlterm.size rt.term and total, _, _ = Mlterm.scrollbar rt.term in
       rt.sel <- Some (0, 0, cols - 1, total - 1);
       { model with version = model.version + 1 }
     | None -> model)
  | Rename_tab ->
    { model with palette_open = true; palette_query = ""; palette_rename = true;
                 version = model.version + 1 }
  | Key (name, mods) ->
    (* meta (cmd) drives the app's own commands; everything else is shell input *)
    if mods.meta then begin
      match name with
      | "c" -> update_inner model Copy
      | "a" -> update_inner model Select_all
      | "p" -> if mods.shift then { model with palette_open = not model.palette_open; palette_query = ""; version = model.version + 1 } else model
      | "t" -> if mods.shift then update_inner model Undo_close else new_tab model
      | "w" -> update_inner model Close_pane
      | "v" -> update_inner model Paste
      | digit when String.length digit = 1 && digit.[0] >= '1' && digit.[0] <= '9' ->
        update_inner model (Select_tab (Char.code digit.[0] - Char.code '1'))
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
       | None -> model)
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
    if i >= 0 && i < List.length model.tabs then begin
      (List.nth model.tabs i).activity <- false;
      { model with active = i; version = model.version + 1 }
    end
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
      if j > i then Array.blit arr (i + 1) arr i (j - i)
      else Array.blit arr j arr (j + 1) (i - j);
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
    (match List.find_opt (fun t -> path_of id t.root <> None) model.tabs with
    | None -> model
    | Some t ->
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
       let tabs = List.map (fun x ->
         if x.tab_id = t.tab_id then
           let zoomed_pane = if x.zoomed_pane = id then 0 else x.zoomed_pane in
           { x with root; focus; zoomed_pane }
         else x) model.tabs in
       { model with tabs; version = model.version + 1 }))
  | Tick -> { model with version = model.version + 1 }
  | Scroll_rows n ->
    let mx, my = !mouse_xy in
    let target = match pane_at mx my with Some id -> id | None -> (active_tab model).focus in
    (match Hashtbl.find_opt registry target with
     | Some rt -> Mlterm.scroll_delta rt.term (-n)
     | _ -> ());
    { model with version = model.version + 1 }
  | Palette_toggle -> Printf.eprintf "palette toggle open=%b\n%!" (not model.palette_open); { model with palette_open = not model.palette_open; palette_query = ""; version = model.version + 1 }
  | Palette_input q -> { model with palette_query = q; version = model.version + 1 }
  | Palette_run "renametab" -> update_inner model Rename_tab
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
        | Some rt when cwd <> "" && String.for_all (fun c -> c >= ' ' && c <> '\x7f') cwd ->
          send_bytes rt (Bytes.of_string (Printf.sprintf "cd -- %s\n" (Filename.quote cwd)))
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

let strip_height = 34
let card_margin = 6
let card_padding = 9
let inset = card_margin + 1 + card_padding
let header_height = 22
let divider_width = 2

let split_sizes extent ratio =
  let space = max 0 (extent - divider_width) in
  let ratio = Float.max 0.02 (Float.min 0.98 ratio) in
  let first = Float.to_int (Float.round (float space *. ratio)) in
  first, space - first

(* Invert the rendered run boundaries for hit testing, including fractional
   advances. E.g. the second CJK glyph in "aa猫犬Z" starts at x=47, not 48. *)
let cell_boundary advance col = Float.to_int (Float.round (float col *. advance))
let cell_column advance x =
  let guess = Float.to_int (floor (x /. advance)) in
  if x < float (cell_boundary advance guess) then guess - 1
  else if x >= float (cell_boundary advance (guess + 1)) then guess + 1
  else guess

(* divider hit lanes, recorded during layout for window-level dragging:
   lui's nested hit dispatch is unreliable under fully-tiled rows, so all
   mouse routing happens at the window level *)
type div_lane = { div_anim : anim; div_horiz : bool; div_x : int; div_y : int;
                  div_w : int; div_h : int; div_origin : int; div_extent : int }
let divider_lanes : div_lane list ref = ref []

let compute_rects ?(zoomed_pane = 0) node =
  let wx, wy = !window_px in
  let total_w = max 0 wx and total_h = max 0 (wy - strip_height) in
  Hashtbl.reset pane_rects;
  divider_lanes := [];
  let rec go x y w h = function
    | Leaf id -> Hashtbl.replace pane_rects id (x, y, w, h)
    | Split (horizontal, anim, a, b) ->
      let ratio = anim.cur in
      anim.px_extent <- (if horizontal then w else h);
      if horizontal then begin
        let w1, w2 = split_sizes w ratio in
        divider_lanes := { div_anim = anim; div_horiz = true;
                           div_x = x + w1 - 5; div_y = y; div_w = 11; div_h = h;
                           div_origin = x; div_extent = w } :: !divider_lanes;
        go x y w1 h a;
        go (x + w1 + divider_width) y w2 h b
      end else begin
        let h1, h2 = split_sizes h ratio in
        divider_lanes := { div_anim = anim; div_horiz = false;
                           div_x = x; div_y = y + h1 - 5; div_w = w; div_h = 11;
                           div_origin = y; div_extent = h } :: !divider_lanes;
        go x y w h1 a;
        go x (y + h1 + divider_width) w h2 b
      end
  in
  if zoomed_pane <> 0 then
    Hashtbl.replace pane_rects zoomed_pane (0, strip_height, total_w, total_h)
  else
    go 0 strip_height total_w total_h node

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
      let want_cols = max 1 (int_of_float (float (w - 2 * inset) /. cell_w))
      and want_rows = max 1 ((h - 2 * inset - header_height) / cell_h_px) in
      if want_cols <> cols || want_rows <> rows || rt.cw <> cell_w_px || rt.ch <> cell_h_px then begin
        (* Resizing reflows the backing grid, invalidating screen coordinates. *)
        if want_cols <> cols then begin
          rt.sel <- None;
          if !sel_active_pane = id then sel_active_pane := -1
        end;
        Mlterm.resize rt.term ~cols:want_cols ~rows:want_rows ~cw:cell_w_px ~ch:cell_h_px;
        rt.cw <- cell_w_px;
        rt.ch <- cell_h_px;
        if want_cols <> cols || want_rows <> rows then
          Mlterm.Pty.resize rt.fd ~cols:want_cols ~rows:want_rows
      end
    | _ -> ()) registry

(* ---------- per-frame pump ---------- *)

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

let pump_global ?frame_dt () =
  let now = Unix.gettimeofday () in
  let slowmo = match Sys.getenv_opt "MLREX_SLOWMO" with
    | Some v -> (try Float.of_string v with _ -> 1.0)
    | None -> 1.0 in
  let dt = Option.value frame_dt ~default:(if !last_frame_time = 0.0 then 0.016
    else Float.min 0.05 (now -. !last_frame_time)) /. slowmo in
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
      drain_input rt;
      let data = Mlterm.Pty.read rt.fd 65536 in
      if String.length data > 0 then begin
        Mlterm.write rt.term (Bytes.of_string data);
        rt.title <- Mlterm.title rt.term;
        total := !total + String.length data;
        (* activity flag: output in a pane of an unfocused tab *)
        (match !latest_model with
         | Some m ->
           List.iteri (fun ti (tb : tab) ->
             if ti <> m.active && pane_exists _id tb.root then tb.activity <- true) m.tabs
         | None -> ())
      end else if Mlterm.Pty.child_status rt.pid <> 0 then begin
        rt.alive <- false;
        Queue.clear rt.queue;
        incr total
      end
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
  let cur_key = ref ("", "", 0) and start = ref 0 and stop = ref 0 in
  let flush () =
    if Buffer.length cur_text > 0 then begin
      runs := (!start, !stop, !cur_key, Buffer.contents cur_text) :: !runs;
      Buffer.clear cur_text
    end
  in
  Array.iteri (fun x (c : Mlterm.cell) ->
    (* Give a wide grapheme its own two-column box. Fallback font advances
       are not necessarily two Menlo cells, even when CoreText shapes the
       grapheme correctly. Its tail consumes no additional layout space. *)
    if c.wide <> 2 then begin
    let span = if c.wide = 1 then 2 else 1 in
    let fg = color_of c.fg_tag c.fg default_fg in
    let bg = color_of c.bg_tag c.bg default_bg in
    let in_sel = match sel with
      | Some (s0, e0) -> x + span > s0 && x < e0
      | None -> false in
    let bg = if in_sel then sel_bg else bg in
    let fg, bg =
      if cursor_x >= x && cursor_x < x + span && !blink_on && not in_sel then bg, fg else fg, bg in
    let key = fg, bg, c.attrs in
    if key <> !cur_key || span = 2 then flush ();
    if Buffer.length cur_text = 0 then start := x;
    cur_key := key;
    stop := x + span;
    Buffer.add_string cur_text (if c.wide = 3 then " " else c.text);
    if span = 2 then flush ()
    end
  ) cells;
  flush ();
  List.rev !runs

let row_view ?(sel = None) ~font_size cells cell_h cursor_x =
  let runs = runs_of_row ~cursor_x ~sel cells in
  let cw, _, _ = metrics_for_font font_size in
  let boundary = cell_boundary cw in
  row ~height:cell_h ~shrink:0.
    (List.map (fun (start, stop, (fg, bg, attrs), txt) ->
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
       text ~value:txt ~foreground:fg ~background:bg ~width:(boundary stop - boundary start)
         ~font_weight:(if bold then 700 else 400)
         ~font_style:(if italic then `italic else `normal)
         ?text_decoration:(let d = String.trim deco in if d = "" then None else Some d)
         ~font_family:"Menlo" ~font_size:(string_of_int font_size) ~white_space:`nowrap [])
       runs)

(* pixel position inside the pane's text grid -> viewport cell *)
let grid_position pid rt x y =
  Option.map (fun (px, py, _, _) ->
    let cw, ch, _ = metrics_for_font rt.pane_font_size in
    let col = cell_column cw (x -. float (px + inset)) in
    let row = Float.to_int (floor ((y -. float (py + inset + header_height)) /. float ch)) in
    let cols, rows = Mlterm.size rt.term in
    col, row, cols, rows) (Hashtbl.find_opt pane_rects pid)

let cell_at_pixel pid rt x y =
  match grid_position pid rt x y with
  | Some (c, r, cols, rows) when c >= 0 && c < cols && r >= 0 && r < rows -> Some (c, r)
  | _ -> None

let norm_sel (sx, sy, ex, ey) =
  if (sy, sx) <= (ey, ex) then (sx, sy, ex, ey) else (ex, ey, sx, sy)

(* window-level drag tracking: pointer moves anywhere in the window keep
   extending the selection of the pane where the press started (matching
   how real terminals capture drags). called from the window driver. *)
let sel_drag_window ?(auto_scroll = false) x y =
  let pid = !sel_active_pane in
  if pid >= 0 then
    match Hashtbl.find_opt registry pid with
    | Some rt ->
      (match grid_position pid rt x y with
       | Some (col, row, cols, rows) ->
         let beyond = if row < 0 then row else max 0 (row - rows + 1) in
         if auto_scroll && beyond <> 0 then
           Mlterm.scroll_delta rt.term (Int.max (-rows) (Int.min rows beyond));
         let _, top, _ = Mlterm.scrollbar rt.term in
         let col = max 0 (min (cols - 1) col) and row = top + max 0 (min (rows - 1) row) in
         let ax, ay = !sel_anchor in
         let range = Some (norm_sel (ax, ay, col, row)) in
         let changed = (not auto_scroll || beyond <> 0) && rt.sel <> range in
         if changed then rt.sel <- range;
         changed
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
       (match cell_at_pixel pid rt x y with
        | Some (col, viewport_row) ->
          let _, top, _ = Mlterm.scrollbar rt.term in
          let row = top + viewport_row in
          sel_active_pane := pid;
          if clicks >= 3 then begin
            (* triple click: whole line *)
            let cols, _ = Mlterm.size rt.term in
            sel_anchor := (0, row);
            rt.sel <- Some (0, row, cols - 1, row)
          end else if clicks = 2 then begin
            let cells = Mlterm.row rt.term viewport_row in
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

let strip_h = float strip_height
let pill_start = 74
let pill_gap = 4
let close_width = 21
let plus_width = 30
let page_button_width = 20
let hover_tab = ref (-1)

let pane_title (rt : pane_rt) =
  if rt.title <> "" then rt.title else
  match Mlterm.pwd rt.term with
  | "" -> "shell"
  | cwd -> Filename.basename cwd

let tab_label t =
  if t.custom_title <> "" then t.custom_title else
  match Hashtbl.find_opt registry t.focus with Some rt -> pane_title rt | None -> t.title

type pill = { index : int; left : int; width : int; label : string; activity : bool }
type strip = { pills : pill list; after : int; page : (int * int) option }
let tab_font = lazy (Lui_text.system ~size:12. ())
let measure_cache = Lui_text.Cache.create 128

(* The view and ALL pointer paths consume these same logical-point boxes.
   Integer prefix scaling distributes rounding errors rather than losing a
   pixel per pill. Once even minimum widths won't fit, page the strip. *)
let tab_strip m =
  let n = List.length m.tabs in
  let budget = max 0 (fst !window_px - pill_start - plus_width - 4) in
  let min_w = 64 in
  let capacity = max 1 ((budget - 2 * page_button_width) / (min_w + pill_gap)) in
  let overflow = n * (min_w + pill_gap) > budget in
  let first = if overflow then m.active / capacity * capacity else 0 in
  let last = if overflow then min n (first + capacity) else n in
  let visible = List.filter_mapi (fun i t ->
    if i < first || i >= last then None else
    let label = tab_label t in
    let text_w, _ = Lui_text.Cache.measure measure_cache (Lazy.force tab_font) label in
    let want = Float.to_int (ceil text_w) + close_width + 18 + (if t.activity then 10 else 0) in
    Some (i, label, t.activity, max min_w (min 214 want))) m.tabs in
  let extra = List.fold_left (fun s (_, _, _, w) -> s + w - min_w) 0 visible in
  let available = budget - (if overflow then 2 * page_button_width else 0)
    - (last - first) * (min_w + pill_gap) in
  let share v = if extra = 0 then 0 else v * max 0 (min extra available) / extra in
  let prefix = ref 0 and x = ref pill_start in
  let pills = List.map (fun (index, label, activity, want) ->
    let prev = share !prefix in
    prefix := !prefix + want - min_w;
    let width = min_w + share !prefix - prev in
    let p = {index; left = !x; width; label; activity} in
    x := !x + width + pill_gap; p) visible in
  {pills; after = !x; page = if overflow then Some (first - 1, last) else None}

let current_strip () = match !latest_model with
  | None -> {pills = []; after = pill_start; page = None}
  | Some m -> tab_strip m

let mouse_cell pid rt x y =
  Option.map (fun (c, r, cols, rows) ->
    max 0 (min (cols - 1) c), max 0 (min (rows - 1) r)) (grid_position pid rt x y)

let report_mouse pid rt x y mods action button =
  Option.iter (fun (x, y) ->
    let bit yes mask = if yes then mask else 0 in
    let mods = bit mods.shift 1 lor bit mods.ctrl 2 lor bit mods.alt 4 lor bit mods.meta 8 in
    let seq = Mlterm.mouse_encode rt.encoder rt.term ~action ~button ~x ~y ~mods in
    if seq <> "" then send_bytes rt (Bytes.of_string seq)) (mouse_cell pid rt x y)

let reporting rt mods = rt.alive && not mods.shift && Mlterm.mouse_tracking rt.term

let link_at pid rt x y mods =
  if not mods.meta || mods.shift then "" else
  match cell_at_pixel pid rt x y with
  | None -> ""
  | Some (x, y) -> Mlterm.hyperlink_uri rt.term ~x ~y

let open_link uri =
  (* OSC8 is untrusted output. Require an absolute URI, never interpret
     it as a shell command, and confirm potentially executable handlers. *)
  let scheme = match String.index_opt uri ':' with
    | Some i -> String.lowercase_ascii (String.sub uri 0 i)
    | None -> "" in
  let letter c = c >= 'a' && c <= 'z' in
  let valid = scheme <> "" && letter scheme.[0] &&
    String.for_all (function 'a'..'z' | '0'..'9' | '+' | '-' | '.' -> true | _ -> false) scheme &&
    String.for_all (fun c -> c >= ' ' && c <> '\x7f') uri in
  if valid && (List.mem scheme ["https"; "http"; "mailto"] || !desktop.confirm_uri uri) then
    !desktop.launch_uri uri

let with_pane x y f =
  match pane_at x y with
  | None -> []
  | Some id -> (match Hashtbl.find_opt registry id with None -> [] | Some rt -> f id rt)

let wheel_steps remainder delta =
  let acc = remainder +. delta *. 3. in
  let steps = int_of_float acc in
  steps, acc -. float steps

let win_wheel dx dy mods =
  let x, y = !mouse_xy in
  if Option.exists (fun m -> m.menu <> None || m.palette_open) !latest_model then [] else
  with_pane x y (fun pid rt ->
    match cell_at_pixel pid rt x y with
    | None -> []
    | Some _ ->
      let rows, rem = wheel_steps rt.wheel_remainder dy in
      rt.wheel_remainder <- rem;
      if reporting rt mods then begin
        let horizontal, rem = wheel_steps rt.wheel_x_remainder dx in
        rt.wheel_x_remainder <- rem;
        for _ = 1 to abs rows do report_mouse pid rt x y mods 0 (if rows > 0 then 4 else 5) done;
        for _ = 1 to abs horizontal do report_mouse pid rt x y mods 0 (if horizontal > 0 then 7 else 6) done;
        []
      end else if rows <> 0 then begin
        (* SDL wheel-up is positive; Ghostty deltas increase toward newer rows. *)
        Mlterm.scroll_delta rt.term (-rows);
        [Pumped 1]
      end else [])

let pill_at x y =
  if y < 4. || y >= strip_h -. 4. then None else
  List.find_opt (fun p -> x >= float p.left && x < float (p.left + p.width)) (current_strip ()).pills

(* what is currently being dragged at window level *)
type win_drag =
  | Wd_none
  | Wd_divider of div_lane * float
  | Wd_report of int * int
  | Wd_tab of int * float   (* index, pointer-to-pill-center offset *)
  | Wd_window of float * float * float * float
let win_drag = ref Wd_none

let hover_header = ref (-1)
let hover_control = ref (-1)
let hover_lane : anim option ref = ref None
let header_actions = [| "◫", Split_right; "⊟", Split_down; "⛶", Zoom_toggle; "×", Close_pane |]
let control_width w = max 0 (min 21 ((w - 2 * inset - 12) / Array.length header_actions))

let header_at pid x y =
  match Hashtbl.find_opt pane_rects pid with
  | Some (px, py, w, _) when x >= float (px + inset) && x < float (px + w - inset)
    && y >= float (py + inset) && y < float (py + inset + header_height) ->
    let width = control_width w in
    let dx = int_of_float x - (px + w - inset - Array.length header_actions * width) in
    Some (if dx >= 0 && width > 0 then dx / width else -1)
  | _ -> None

(* Lui's context_menu is trigger/host-hit-owned: it has no imperative open
   at (x,y) for this window router. Use a positioned overlay so that
   application-owned mouse presses are never also delivered to a menu. *)
let menu_entries = function
  | Tab_menu _ -> ["New Tab", Some New_tab; "Close Tab", Some Close_tab; "Rename Tab", Some Rename_tab]
  | Pane_menu pid ->
    let can_copy = match Hashtbl.find_opt registry pid with Some rt -> rt.sel <> None | _ -> false in
    ["Copy", (if can_copy then Some Copy else None); "Paste", Some Paste;
     "Select All", Some Select_all; "", None; "Split Right", Some Split_right;
     "Split Down", Some Split_down; "Toggle Zoom", Some Zoom_toggle; "Close Pane", Some Close_pane]

let menu_row_height = function "", _ -> 7 | _ -> 24
let menu_inset = 5
let menu_width = 158

let menu_layout menu =
  let entries = menu_entries menu.target in
  let h = List.fold_left (fun h e -> h + menu_row_height e) (2 * menu_inset) entries in
  let ww, wh = !window_px in
  let x = max 0 (min menu.at_x (ww - menu_width)) and y = max 0 (min menu.at_y (wh - h)) in
  x, y, h, entries

let menu_hit menu x y =
  let left, top, _, entries = menu_layout menu in
  let rec find dy = function
    | [] -> None
    | e :: rest -> if dy < menu_row_height e then Some e else find (dy - menu_row_height e) rest
  in
  let dy = int_of_float (floor y) - top - menu_inset in
  if x < float (left + menu_inset) || x >= float (left + menu_width - menu_inset) || dy < 0
  then None else find dy entries

let menu_at target x y =
  Context (Some {target; at_x = int_of_float x; at_y = int_of_float y})

let active_menu () = Option.bind !latest_model (fun m -> m.menu)
let hover_menu_row = ref None
let cursor_shape = ref ""
let set_cursor shape =
  if shape <> !cursor_shape then begin cursor_shape := shape; !desktop.set_cursor shape end

let center p = float p.left +. float p.width /. 2.

let strip_press x y =
  match pill_at x y with
  | Some p ->
    if x >= float (p.left + p.width - close_width) then
      [Close_tab_at p.index]
    else begin
      win_drag := Wd_tab (p.index, center p -. x);
      [Select_tab p.index]
    end
  | None ->
    let strip = current_strip () in
    let dx = int_of_float x - strip.after in
    let controls = if strip.page = None then 0 else 2 * page_button_width in
    if dx >= 0 && dx < controls then begin
      match strip.page with
      | Some (prev, next) -> [Select_tab (if dx < page_button_width then prev else next)]
      | None -> []
    end else if dx >= controls && dx < controls + plus_width then [ New_tab ]
    else begin
      let mx, my = Mlwin.mouse_screen () in
      let fx, fy, _, _ = Mlwin.frame () in
      win_drag := Wd_window (mx, my, fx, fy);
      []
    end

(* returns actions to dispatch; mutates drag state directly *)
let win_mouse_down x y ~clicks ~button ~mods =
  mouse_xy := x, y;
  match active_menu () with
  | Some menu ->
    (match menu_hit menu x y with
     | Some (_, Some act) when button = 1 -> [Choose act]
     | Some _ when button = 1 -> []
     | _ -> [Context None])
  | None ->
  if y < strip_h then
    (match button, !latest_model with
     | 1, _ -> strip_press x y
     | 2, Some m ->
       let i = match pill_at x y with Some p -> p.index | None -> m.active in
       [menu_at (Tab_menu (List.nth m.tabs i).tab_id) x y]
     | _ -> [])
  else match divider_at x y with
    | Some d when button = 1 && d.div_anim.closing_pane = 0 ->
      if clicks = 2 then begin
        d.div_anim.target <- 0.5; d.div_anim.vel <- 0.; [Pumped 1]
      end else begin
        let pos = if d.div_horiz then x else y in
        let extent = max 1 (d.div_extent - divider_width) in
        win_drag := Wd_divider (d, d.div_anim.cur *. float extent -. (pos -. float d.div_origin));
        []
      end
    | _ ->
      with_pane x y (fun pid rt ->
        let focus = [Focus_pane pid] in
        if cell_at_pixel pid rt x y <> None && reporting rt mods && button <> 0 then begin
          win_drag := Wd_report (pid, button);
          report_mouse pid rt x y mods 0 button;
          focus
        end else if button = 2 then
          [Focus_pane pid; menu_at (Pane_menu pid) x y]
        else if button = 1 then begin
          match header_at pid x y with
          | Some i when i >= 0 -> [Focus_pane pid; snd header_actions.(i)]
          | Some _ -> focus
          | None ->
            let uri = link_at pid rt x y mods in
            if uri <> "" then open_link uri else ignore (sel_press_window ~clicks x y);
            [Focus_pane pid; Pumped 1]
        end else focus)

let win_mouse_move x y ~mods =
  mouse_xy := x, y;
  match active_menu () with
  | Some menu ->
    set_cursor "arrow";
    let entry = menu_hit menu x y in
    if entry = !hover_menu_row then [] else begin hover_menu_row := entry; [Tick] end
  | None ->
  (* hover tracking drives the close-button visibility *)
  let hv = match pill_at x y with Some p -> p.index | None -> -1 in
  let pid, control = match pane_at x y with
    | Some pid -> (match header_at pid x y with Some i -> pid, i | None -> -1, -1)
    | None -> -1, -1 in
  let lane = match !win_drag with Wd_divider (d, _) -> Some d
    | Wd_none when !sel_active_pane < 0 -> divider_at x y | _ -> None in
  let anim = Option.map (fun d -> d.div_anim) lane in
  let lane_changed = match anim, !hover_lane with
    | Some a, Some b -> a != b | None, None -> false | _ -> true in
  let hover_dirty = hv <> !hover_tab || pid <> !hover_header || control <> !hover_control || lane_changed in
  hover_tab := hv; hover_header := pid; hover_control := control; hover_lane := anim;
  let shape = match lane with
    | Some d -> if d.div_horiz then "resize-x" else "resize-y"
    | None when control >= 0 -> "hand"
    | None when y < strip_h || pid >= 0 -> "arrow"
    | None ->
      (match pane_at x y with
       | Some id ->
         (match Hashtbl.find_opt registry id with
          | Some rt when link_at id rt x y mods <> "" && not (reporting rt mods) -> "hand"
          | _ -> "ibeam")
       | None -> "arrow") in
  set_cursor shape;
  let acts = ref [] in
  (match !win_drag with
   | Wd_report (pid, button) ->
     Option.iter (fun rt -> report_mouse pid rt x y mods 2 button) (Hashtbl.find_opt registry pid)
   | Wd_divider (d, grab_offset) ->
     let pos = if d.div_horiz then x else y in
     let ext = max 1 (d.div_extent - divider_width) in
     let ratio = Float.min 0.9 (Float.max 0.1 ((pos -. float d.div_origin +. grab_offset) /. float ext)) in
     d.div_anim.cur <- ratio;
     d.div_anim.target <- ratio;
     d.div_anim.vel <- 0.0;
     acts := [ Pumped 1 ]
   | Wd_tab (i, offset) ->
     let pos = x +. offset in
     let j = List.fold_left (fun j p ->
       if p.index > i && pos >= center p then max j p.index
       else if p.index < i && pos <= center p then min j p.index else j)
       i (current_strip ()).pills in
     if i <> j then begin
       win_drag := Wd_tab (j, offset);
       acts := [Move_tab (j - i)]
     end
   | Wd_window (mx0, my0, fx0, fy0) ->
     let mx, my = Mlwin.mouse_screen () in
     Mlwin.move_window (fx0 +. (mx -. mx0)) (fy0 +. (my -. my0));
     acts := []
   | Wd_none ->
     if !sel_active_pane >= 0 then begin
       if sel_drag_window x y then acts := [ Pumped 1 ]
     end else
       acts := with_pane x y (fun pid rt ->
         if cell_at_pixel pid rt x y <> None && reporting rt mods then report_mouse pid rt x y mods 2 0;
         []));
  let acts = if hover_dirty then Pumped 1 :: !acts else !acts in
  acts

let win_mouse_up x y ~button ~mods =
  mouse_xy := x, y;
  let acts = ref [] in
  (match !win_drag with
   | Wd_report (pid, held) when held = button ->
     Option.iter (fun rt -> report_mouse pid rt x y mods 1 button) (Hashtbl.find_opt registry pid);
     win_drag := Wd_none
   | Wd_report _ -> ()
   | Wd_tab _ -> win_drag := Wd_none
   | Wd_divider _ | Wd_window _ -> win_drag := Wd_none
   | Wd_none -> ());
  if button = 1 && sel_release_window () then acts := Pumped 1 :: !acts;
  !acts

let cancel_drag () = win_drag := Wd_none; sel_active_pane := -1

let auto_scroll_tick () =
  let x, y = !mouse_xy in
  !sel_active_pane >= 0 && sel_drag_window ~auto_scroll:true x y

let pane_view _send ~font_size ?(zoomed = false) pane_id focused =
  match Hashtbl.find_opt registry pane_id with
  | None -> column ~grow:1. []
  | Some rt ->
    let cx, cy = Mlterm.cursor rt.term in
    let cols_n, nrows = Mlterm.size rt.term in
    let _cell_w, cell_h_px, _cell_w_px = metrics_for_font font_size in
    let total, top, len = Mlterm.scrollbar rt.term in
    let cursor_row = cy + total - len - top in
    let rows = List.init nrows (fun y ->
      let cells = Mlterm.row rt.term y in
      let screen_y = y + top in
      let row_sel = match rt.sel with
        | Some (sx, sy, ex, ey) when screen_y >= sy && screen_y <= ey ->
          let s0 = if screen_y = sy then sx else 0 in
          let e0 = if screen_y = ey then ex + 1 else cols_n in
          if e0 > s0 then Some (s0, e0) else None
        | _ -> None
      in
      row_view ~sel:row_sel ~font_size cells cell_h_px (if y = cursor_row && focused && rt.alive then cx else -1))
    in
    let w = match Hashtbl.find_opt pane_rects pane_id with Some (_, _, w, _) -> w | None -> 0 in
    let inner = max 0 (w - 2 * inset) in
    let button_w = control_width w in
    let controls =
      if !hover_header <> pane_id || button_w = 0 then [] else
      Array.to_list (Array.mapi (fun i (glyph, _) ->
        text ~width:button_w ~height:header_height ~value:glyph ~text_alignment:`center
          ~background:(if i = !hover_control then "#353954" else "#00000000")
          ~foreground:"#b5b8d0" ~font_size:"12" ~white_space:`nowrap []) header_actions)
    in
    let id part = Printf.sprintf "pane-%d-%s" pane_id part in
    let header = row ~accessibility_identifier:(id "header") ~height:header_height ~shrink:0. ~cross:`center
      ([row ~width:6 ~height:6 ~corner_radius:3 ~margin_right:6
          ~background:(if rt.alive then "#77b89a" else "#6a6d84") [];
        text ~value:(pane_title rt) ~width:(max 0 (inner - 12 - List.length controls * button_w))
          ~font_size:"11" ~foreground:"#9a9db8" ~truncate:true ~white_space:`nowrap []] @ controls)
    in
    let body = column ~accessibility_identifier:(id "grid") ~grow:1. rows in
    let body = if rt.alive then body else
      overlay ~grow:1. [body; column ~grow:1. ~main:`center ~cross:`center
        [text ~accessibility_identifier:(id "exited") ~value:"[process exited — press any key to close]" ~font_size:"12"
           ~text_alignment:`center ~padding:5 ~foreground:"#e8eaf2" ~background:"#2e3048" []]] in
    column ~grow:1. ~margin:card_margin
      ~background:(if focused then default_bg else "#14151f")
      ~corner_radius:8
      ~shadow:"0 10 30 0 #000000cc"
      ~border_color:(if zoomed then "#6878e8" else if focused then "#3d4266" else card_border)
      ~border_width:1
      ~padding:card_padding
      [header; body]

(* The split tree lays out recursively using the same divider and ratio
   rounding as the hit-test/PTY rectangles. *)
let rec node_view send ~font_size ~w ~h focus_id = function
  | Leaf id -> pane_view send ~font_size id (id = focus_id)
  | Split (horizontal, anim, a, b) ->
    let first, second = split_sizes (if horizontal then w else h) anim.cur in
    let child extent = node_view send ~font_size ~w:(if horizontal then extent else w)
      ~h:(if horizontal then h else extent) focus_id in
    let va = child first a and vb = child second b in
    let active = match !hover_lane with Some a -> a == anim | None -> false in
    let divider =
      if horizontal then column ~width:divider_width ~main:`center
        (if active then [row ~height:36 ~background:"#6878ae" ~corner_radius:1 []] else [])
      else row ~height:divider_width ~main:`center
        (if active then [row ~width:36 ~background:"#6878ae" ~corner_radius:1 []] else [])
    in
    if horizontal then
      row ~grow:1.
        [ column ~width:first [ va ]; divider; column ~width:second [ vb ] ]
    else
      column ~grow:1.
        [ column ~height:first [ va ]; divider; column ~height:second [ vb ] ]

(* Tab strip: a row of tab buttons. *)
let strip_view m _send : t =
  let strip = tab_strip m in
  let tabs = List.map (fun p ->
    let cur = p.index = m.active in
    row ~accessibility_identifier:("tab-" ^ string_of_int (p.index + 1))
        ~cross:`center ~width:p.width ~height:26 ~shrink:0.
        ~background:(if cur then "#2e3252" else "#00000000")
        ~corner_radius:7 ~margin_right:pill_gap
        [ text ~value:(if p.activity then "●" else "") ~width:(if p.activity then 10 else 0)
            ~foreground:"#5c9dff" ~font_size:"9" ~white_space:`nowrap [];
          text ~value:p.label ~width:(p.width - close_width - (if p.activity then 10 else 0))
            ~foreground:(if cur then "#e8eaf2" else "#6a6d84")
            ~font_size:"12" ~padding_horizontal:9 ~white_space:`nowrap
            ~text_alignment:`center
            ~truncate:true [];
          text ~value:(if !hover_tab = p.index then "×" else "")
            ~foreground:(if cur then "#9a9db8" else "#464963")
            ~font_size:"13" ~text_alignment:`center ~width:close_width [] ]) strip.pills
  in
  let btn width value = text ~value ~width ~text_alignment:`center ~foreground:"#9a9db8"
    ~font_size:"15" ~white_space:`nowrap [] in
  let paging = if strip.page = None then [] else [btn page_button_width "‹"; btn page_button_width "›"] in
  let used = strip.after + List.length paging * page_button_width + plus_width in
  let badge = if (active_tab m).zoomed_pane <> 0 && used + 50 < fst !window_px then
    [row ~grow:1. []; text ~value:"ZOOM" ~foreground:"#7f8cff" ~font_size:"10" ~width:45 []] else [] in
  row ~height:strip_height ~cross:`center ~shrink:0. ~padding_horizontal:4
    (row ~width:(pill_start - 4) [] :: tabs @ paging @ [btn plus_width "+"] @ badge)

let palette_view m send : t list =
  if not m.palette_open then []
  else
    let matches = if m.palette_rename then [] else List.filter (fun c -> fuzzy_match m.palette_query c.cmd_name) commands in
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
                 [ text ~value:(if m.palette_query <> "" then m.palette_query
                                 else if m.palette_rename then "New tab title…" else "Type a command…")
                     ~foreground:(if m.palette_query = "" then "#6a6d84" else "#e8eaf2")
                     ~font_size:"13" ~white_space:`nowrap [] ] ]
             @ rows) ] ]

let context_view menu =
  let x, y, height, entries = menu_layout menu in
  let mx, my = !mouse_xy in
  let hit = menu_hit menu mx my in
  row ~cross:`start [
    column ~accessibility_identifier:"context-menu" ~width:menu_width ~height ~margin_left:x ~margin_top:y
      ~padding:(menu_inset - 1) ~background:"#1e2033" ~border_width:1
      ~border_color:"#3d4266" ~corner_radius:7 ~shadow:"0 5 14 0 #00000099"
      (List.map (fun ((label, action) as entry) ->
        if label = "" then column ~height:(menu_row_height entry) ~main:`center
          [row ~height:1 ~background:card_border []]
        else row ~height:(menu_row_height entry) ~cross:`center ~padding_horizontal:7
          ~background:(if hit = Some entry && action <> None then "#343957" else "#00000000")
          ~corner_radius:4 [text ~value:label ~font_size:"12"
            ~foreground:(if action = None then "#66697e" else "#e8eaf2") []]) entries)]

let view _ctx model_s send : t =
  column ~grow:1. ~background:"linear-gradient(165deg, #20243f, #0b0c16)"
    [ reactive
        (fun m ->
           let t = active_tab m in
           let w, h = !window_px in
           let content =
             if t.zoomed_pane <> 0 && pane_exists t.zoomed_pane t.root then
               pane_view send ~font_size:m.font_size ~zoomed:true t.zoomed_pane true
             else
               node_view send ~font_size:m.font_size ~w ~h:(max 0 (h - strip_height)) t.focus t.root
           in
           let base = column ~grow:1.
             [ strip_view m send;
               overlay ~grow:1.
                 (content :: palette_view m send) ] in
           match m.menu with None -> base | Some menu -> overlay ~grow:1. [base; context_view menu])
        model_s ]

let update model action =
  let m = update_inner model action in
  let t = active_tab m in
  compute_rects ~zoomed_pane:t.zoomed_pane t.root;
  sync_sizes ();
  latest_model := Some m;
  m

let create backend =
  compute_rects (active_tab initial).root;
  sync_sizes ();
  latest_model := Some initial;
  Lui_app.create backend initial update view

let inject_input_debug bytes =
  match !latest_model with
  | Some m ->
    Printf.eprintf "inject write len=%d\n%!" (String.length bytes);
    ignore (write_to_focused m (Bytes.of_string bytes))
  | None -> Printf.eprintf "inject: no model\n%!"

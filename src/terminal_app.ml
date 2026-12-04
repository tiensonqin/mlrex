(* mlrex terminal application: tabs and splits over live shells in the
   lui native backend.

   Architecture: pane runtime state (terminal model, server subscription) is
   effectful and lives in a global registry keyed by pane id — the Elm
   model holds only pure structure (tabs, split tree, focus). The window
   driver drains each window's pane sockets on wake and forwards keyboard
   input as actions. [Pumped] publishes accumulated output on a frame. *)

open Lui_elements

(* ---------- pane runtime registry (outside the model) ---------- *)

type pane_rt = {
  term : Mlterm.t;
  session : Session_client.t;
  created : bool;
  mutable alive : bool;
  mutable title : string;
  launch_cwd : string;
  mutable last_output : float;
  mutable running : bool;
  mutable quiet_command : bool;
  mutable last_notice : float;
  mutable revision : int;             (* search snapshots expire on writes/reflow *)
  encoder : Mlterm.mouse_encoder;
  mutable wheel_remainder : float;
  mutable wheel_x_remainder : float;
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
  notify : string -> string -> unit;
}

(* Reap our notification helpers, never the server's shell processes. *)
let reap_later = ref []
let reap_children () =
  reap_later := List.filter (fun pid ->
    try fst (Unix.waitpid [Unix.WNOHANG] pid) = 0 with
    | Unix.Unix_error (Unix.EINTR,_,_) -> true
    | Unix.Unix_error (Unix.ECHILD,_,_) -> false) !reap_later

let os_notify title body =
  let script = "on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv)\nend run" in
  try
    let pid = Unix.create_process "/usr/bin/osascript"
      [|"osascript"; "-e"; script; "--"; title; body|] Unix.stdin Unix.stdout Unix.stderr in
    reap_later := pid :: !reap_later
  with Unix.Unix_error _ -> ()

let desktop = ref {
  clipboard_read = Lui_shell.clipboard_read; clipboard_write = Lui_shell.clipboard_write;
  confirm_uri = Mlwin.confirm_open_uri; set_cursor = Mlwin.set_cursor;
  notify = os_notify;
  launch_uri = (fun uri ->
    try
      let pid = Unix.create_process "/usr/bin/open" [|"open"; "--"; uri|]
        Unix.stdin Unix.stdout Unix.stderr in
      ignore (Unix.waitpid [] pid)
    with Unix.Unix_error _ -> ());
}

let font_size_min = 8
let font_size_max = 32
module Files = Mlwin.Files
let files_enabled = not (Array.length Sys.argv > 1 && List.mem Sys.argv.(1) ["--server";"--resume-exec"]) &&
  (not (Array.mem "--headless" Sys.argv)
   || Option.exists ((<>) "") (Sys.getenv_opt "MLREX_HOME") || Array.mem "--restore" Sys.argv)
let config = if not files_enabled then [] else Files.guarded "config.json" [] (fun () ->
  match Files.read "config.json" with None -> [] | Some (Obj kv) -> kv | _ -> Files.invalid ())
let setting k = List.assoc_opt k config
let font_size_default = match setting "font_size" with
  | Some (Int n) -> Int.max font_size_min (Int.min font_size_max n) | _ -> 13
let font_family = match setting "font_family" with
  | Some (Str s) when String.trim s <> "" -> s | _ -> "Menlo"
let font_families = if font_family = "Menlo" then "Menlo" else font_family ^ ", Menlo"
let scrollback_lines = match setting "scrollback_lines" with
  | Some (Int n) when n >= 0 -> Some n | _ -> None
type layout_mode = Tile | Scroll
let layout_name = function Tile -> "tiled" | Scroll -> "scrolling"
let default_layout = if setting "default_layout" = Some (Str "scrolling") then Scroll else Tile
let scroll_column_width = match setting "scroll_column_width" with
  | Some (Int n) when n > 0 -> min 16384 n | _ -> 0
let scroll_row_height = match setting "scroll_row_height" with
  | Some (Int n) when n > 0 -> min 16384 n | _ -> 0
let light = ref (setting "theme" = Some (Str "light"))
let toggle_theme () =
  light := not !light;
  if files_enabled then Files.guarded "config.json" () (fun () ->
    let fields = match Files.read "config.json" with
      | Some (Obj kv) -> kv | None -> [] | _ -> Files.invalid () in
    Files.write "config.json" (Obj (("theme", Str (if !light then "light" else "dark")) ::
      List.remove_assoc "theme" fields)))

let tone dark day = if !light then day else dark


(* The server owns the lifetime of the integration directory too. *)
let zshrc_content =
  {|# mlrex shell integration
mlrex_precmd() {
  emulate -L zsh
  local LC_ALL=C dir='' byte escaped
  for byte in ${(s::)PWD}; do
    case "$byte" in
      [a-zA-Z0-9/._-]) dir+="$byte" ;;
      *) printf -v escaped '%%%02X' "'$byte"; dir+="$escaped" ;;
    esac
  done
  printf '\e]7;file://%s%s\a\e]133;A\a' "${HOST%%.*}" "$dir"
}
mlrex_preexec() { printf '\e]133;C\a' }
precmd_functions+=(mlrex_precmd)
preexec_functions+=(mlrex_preexec)
|}

let zlogin_content =
  {|# Run after the user's login files and first-prompt hooks, only in the
# original shell. No reported value ever becomes shell source or tty input.
if [[ ${MLREX_RESUME_MODE-} == (job|exec):$$ ]]; then
  _mlrex_resume_once() {
    emulate -L zsh
    local mode=$MLREX_RESUME_MODE helper=$MLREX_RESUME_HELPER file=$MLREX_RESUME_FILE
    unset MLREX_RESUME_MODE MLREX_RESUME_HELPER MLREX_RESUME_FILE
    precmd_functions=(${precmd_functions:#_mlrex_resume_once})
    if [[ $mode == exec:$$ ]]; then
      exec "$helper" --resume-exec "$file"
    else
      command "$helper" --resume-exec "$file"
    fi
  }
  precmd_functions+=(_mlrex_resume_once)
fi
|}
let ensure_shell_integration () =
  let dir = Filename.temp_dir ~perms:0o700 "mlrex-zdotdir-" "" in
  let files = [".zshenv","";".zprofile","";".zshrc",zshrc_content;
               ".zlogin",zlogin_content;".zlogout",""] in
  List.iter (fun (file,extra) ->
    Out_channel.with_open_text (Filename.concat dir file) (fun oc ->
      Printf.fprintf oc {|ZDOTDIR=${MLREX_USER_ZDOTDIR:-$HOME}
if [[ $ZDOTDIR != "$MLREX_ZDOTDIR" && -f "$ZDOTDIR/%s" ]]; then
  source "$ZDOTDIR/%s"
fi
export MLREX_USER_ZDOTDIR=${ZDOTDIR:-$HOME}
export ZDOTDIR=$MLREX_ZDOTDIR
%s|} file file extra)) files;
  at_exit (fun () -> try List.iter (fun (f,_) -> Sys.remove (Filename.concat dir f)) files;
    Unix.rmdir dir with Sys_error _ | Unix.Unix_error _ -> ());
  Unix.putenv "MLREX_ZDOTDIR" dir

let spawn_pane ?(font_size = font_size_default) ?(cwd="") ?session_id id cols rows =
  let shell = try Sys.getenv "SHELL" with Not_found -> "/bin/zsh" in
  let sid = match session_id with Some s -> s | None -> Session_client.new_id () in
  let session,cols,rows,created = Session_client.open_pane ~id:sid
    ~cwd:(if cwd="" then Sys.getcwd () else cwd) ~cols ~rows ~shell in
  let term = Mlterm.create ~cols ~rows and encoder = Mlterm.mouse_encoder_create () in
  Option.iter (Mlterm.set_scrollback_lines term) scrollback_lines;
  let rt = { term; session; created; alive = true; title = ""; launch_cwd = cwd;
             last_output = 0.; running = false; quiet_command = false; last_notice = neg_infinity; revision = 0;
             encoder; wheel_remainder = 0.; wheel_x_remainder = 0.;
             sel = None; cw = 0; ch = 0; pane_font_size = font_size } in
  Hashtbl.replace registry id rt;
  rt

let release_pane ~kill id =
  match Hashtbl.find_opt registry id with
  | None -> ()
  | Some rt ->
    if kill then Session_client.control (Kill rt.session.id);
    rt.alive <- false;
    Session_client.close rt.session;
    Hashtbl.remove registry id

let kill_pane = release_pane ~kill:true
let detach_pane = release_pane ~kill:false

let local_cwd rt =
  let raw = Mlterm.pwd rt.term in
  let absolute p = p <> "" && p.[0] = '/' && not (String.contains p '\000') in
  if absolute raw then raw else if not (String.starts_with ~prefix:"file://" raw) then rt.launch_cwd else
  match String.index_from_opt raw 7 '/' with
  | None -> ""
  | Some i ->
    let host = String.lowercase_ascii (String.sub raw 7 (i-7)) in
    let local = String.lowercase_ascii (Unix.gethostname ()) in
    if not (List.mem host [""; "localhost"; local; List.hd (String.split_on_char '.' local)]) then "" else
    let path = Buffer.create 64 in
    let rec decode j =
      if j < String.length raw then begin
        if raw.[j] = '%' && j + 2 < String.length raw then
          match int_of_string_opt ("0x" ^ String.sub raw (j+1) 2) with
          | Some n -> Buffer.add_char path (Char.chr n); decode (j+3)
          | None -> Buffer.add_char path '%'; decode (j+1)
        else (Buffer.add_char path raw.[j]; decode (j+1))
      end in
    decode i;
    let p = Buffer.contents path in if absolute p then p else ""

let anim_debug = Sys.getenv_opt "MLREX_DEBUG_ANIM" <> None

(* ---------- pure model ---------- *)

type anim = {
  mutable cur : float;     (* current ratio, spring-integrated per frame *)
  mutable target : float;
  mutable vel : float;
  mutable closing_pane : int;   (* pane id being animated closed, 0 = none *)
  mutable px_extent : int;      (* this split's pixel width/height along its axis *)
}

type node =
  | Empty                                  (* root only, when all panes float *)
  | Leaf of int                          (* pane id *)
  | Split of bool * anim * node * node   (* horizontal?, ratio anim, first, second *)

let spring at = {cur=at; target=at; vel=0.; closing_pane=0; px_extent=0}
type frame = int * int * int * int
type transition = { source : (int,frame) Hashtbl.t; progress : anim }
type pan_sample = { delta : float; time : float }
type pan = { until : float; direction : int }  (* last nonzero viewport movement *)
type strip_motion = {
  offset : anim; mutable pan : pan option; mutable transition : transition option;
  mutable metrics : (int * int) option;
}
let strip_motion px = {offset=spring (float px); pan=None; transition=None; metrics=None}

(* In a binary tiled layout a rectangular stack is the largest subtree of
   up/down splits containing the anchor. Never flatten a sideways fork:
   its neighboring tiles and their divider ratios must remain independent. *)
type tiled_column = {
  branch : node; rows : int list;
  height_splits : (anim * bool) list;   (* outermost first, for destination height *)
  vertical : strip_motion;
}

let rec iter_panes f = function
  | Empty -> ()
  | Leaf id -> f id
  | Split (_,_,a,b) -> iter_panes f a; iter_panes f b

let column_containing root anchor vertical =
  let rec walk path node = match node with
    | Empty -> true,None
    | Leaf id -> true,(if id=anchor then Some (node,path) else None)
    | Split (sideways,a,l,r) ->
      let ls,left = walk (if sideways then path else (a,true)::path) l in
      let rs,right = walk (if sideways then path else (a,false)::path) r in
      let stack = not sideways && ls && rs in
      let hit = match left with None -> right | _ -> left in
      stack,(if stack && Option.is_some hit then Some (node,path) else hit) in
  Option.map (fun (branch,path) ->
    let ids = ref [] in iter_panes (fun id -> ids := id :: !ids) branch;
    {branch; rows=List.rev !ids; height_splits=List.rev path; vertical}) (snd (walk [] root))

let rebind_column root col =
  (* IDs, unlike a saved split path/index, survive splits/removals to the
     left. If the anchor closes or floats, keep its first surviving row. *)
  let alive = Hashtbl.create 8 in iter_panes (fun id -> Hashtbl.add alive id ()) root;
  Option.bind (List.find_opt (Hashtbl.mem alive) col.rows)
    (fun id -> column_containing root id col.vertical)

(* The tree remains the sole owner of live tiles. A horizontal fork places
   its right child after its left child's columns; a vertical fork stacks
   its children at the same column origin. This projection is linear even
   for a very unbalanced tree. An unedited round trip keeps all tiled ratios. *)
let columns_of root =
  let buckets = Hashtbl.create 8 in
  let rec place i = function
    | Empty -> i
    | Leaf id ->
      Hashtbl.replace buckets i (id :: Option.value ~default:[] (Hashtbl.find_opt buckets i));
      i+1
    | Split (horizontal,_,a,b) ->
      let next = place i a in
      max next (place (if horizontal then next else i) b) in
  let n = place 0 root in
  List.init n (fun i -> List.rev (Hashtbl.find buckets i))

let tree_of_columns columns =
  let join horizontal nodes =
    let a = Array.of_list nodes in
    let rec build i n = if n=0 then Empty else if n=1 then a.(i) else
      let k = n/2 in
      Split (horizontal,spring (float k /. float n),build i k,build (i+k) (n-k)) in
    build 0 (Array.length a) in
  join true (List.map (fun stack -> join false (List.map (fun id -> Leaf id) stack)) columns)

let locate id columns =
  List.find_mapi (fun c stack -> Option.map (fun r -> c,r,stack)
    (List.find_index ((=) id) stack)) columns

let rec insert i item = function
  | [] -> [item]
  | xs when i<=0 -> item :: xs
  | x::xs -> x :: insert (i-1) item xs

let map_at i f xs = List.mapi (fun j x -> if i=j then f x else x) xs
let without_pane id = List.filter_map (fun stack -> match List.filter ((<>) id) stack with
  | [] -> None | rest -> Some rest)

type floating = {
  pane : int; x : int; y : int; width : int; height : int;
  layer : int; minimized : bool;
}

type tab = {
  tab_id : int;
  mutable title : string;
  mutable custom_title : string;   (* user rename; takes precedence when non-empty *)
  root : node;
  layout : layout_mode;
  motion : strip_motion;
  column_scroll : tiled_column option;
  exiting : (int * bool) list;           (* presentation only; true = collapsing column *)
  floating : floating list;
  landing : int option;                  (* tiled leaf still presented by the moving overlay *)
  focus : int;                           (* focused pane id *)
  zoomed_pane : int;                     (* pane filling the content area, 0 = not zoomed *)
  mutable activity : bool;               (* output arrived while unfocused *)
}

type placement = Tiled of bool list * bool | Strip_slot of int * int * bool | Floating of floating

type menu_target = Pane_menu of int | Tab_menu of int
type context = { at_x : int; at_y : int; target : menu_target }

(* Ghostty owns grapheme matching, soft-wraps and tracked scrollback ranges.
   The app only keeps its query and immutable screen-coordinate snapshots. *)
type search_handle
external search_create : Mlterm.t -> search_handle = "mlterm_search_create"
external search_query : search_handle -> string -> unit = "mlterm_search_query"
external search_step : search_handle -> bool -> unit = "mlterm_search_step"
external search_snapshot : Mlterm.t -> search_handle -> int * int * int array = "mlterm_search_snapshot"
type find = { owner : int; handle : search_handle; query : string; select_all : bool;
              mutable snapshot_key : (int * int) option;
              mutable index : int; mutable count : int; mutable ranges : int array }

type text_target = [ `Pane of int | `Find of int | `Palette of bool * int | `None ]

type model = {
  tabs : tab list;
  dimensions : (int * int) ref;
  closed : (int * placement * string) list ref; (* per-window undo stack *)
  active : int;                          (* index into tabs *)
  version : int;
  font_size : int;                       (* per-window terminal font size in px *)
  find : find option;
  palette_open : bool;
  palette_query : string;
  palette_rename : bool;
  menu : context option;
  preedit : (text_target * string) option;   (* transient; never part of a session *)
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
  | Preedit of string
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
  | Toggle_layout | Move_pane of string | Peek of int | Pan_strip of pan_sample | Focus_edge of bool
  | Toggle_column_scroll | Pan_column of pan_sample
  | Close_pane
  | New_floating_pane | Float_pane | Dock_pane | Finish_dock of int
  | Minimize_pane | Restore_pane of int | Minimize_all | Restore_all
  | Move_float of int * int * int
  | Focus_dir of string                  (* "left" "right" "up" "down" *)
  | Balance
  | Zoom_toggle
  | Resize_divider of string             (* "left" "right" "up" "down" *)
  | Clear_screen | Toggle_theme | Find_open | Find_close | Find_step of bool | Find_query of string
  | Save_session | Restore_session | Kill_server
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
    | Empty -> 0
    | Leaf _ -> 1
    | Split (_, _, a, b) -> go a + go b
  in
  go node

let rec first_pane = function
  | Empty -> 0
  | Leaf id -> id
  | Split (_, _, a, _) -> first_pane a

let find_float t id = List.find_opt (fun p -> p.pane = id) t.floating
let top_layer floats = List.fold_left (fun n p -> max n p.layer) 0 floats
let max_saved_layer = 1_000_000_000

(* Raising normally changes just one property. Compact exceptional imported
   layers before an increment would produce an invalid session value. *)
let reserve_top floats =
  let top = top_layer floats in
  if top < max_saved_layer then floats,top+1 else
  let ranks = Hashtbl.create (List.length floats) in
  List.sort (fun a b -> compare (a.layer,a.pane) (b.layer,b.pane)) floats
  |> List.iteri (fun i p -> Hashtbl.add ranks p.pane (i+1));
  List.map (fun p -> {p with layer=Hashtbl.find ranks p.pane}) floats, Hashtbl.length ranks+1

let fallback_focus t =
  if t.zoomed_pane <> 0 then t.zoomed_pane else
  match first_pane t.root with
  | 0 ->
    List.fold_left (fun best p -> if p.minimized || Option.exists (fun b -> b.layer > p.layer) best
      then best else Some p) None t.floating |> Option.fold ~none:0 ~some:(fun p -> p.pane)
  | id -> id

let next_id = ref 0
let fresh_id () = incr next_id; !next_id

let model_of_tabs tabs active =
  { tabs; active; dimensions = ref (900,600); closed = ref [];
    version = 0;
    font_size = font_size_default;
    find = None; palette_open = false;
    palette_query = "";
    palette_rename = false;
    menu = None; preedit = None;
    req_notify = 0; req_clipboard = 0; req_a11y = 0;
    items = []; badge = "" }

let fresh_tab id =
  {tab_id=id; title="shell"; custom_title=""; root=Leaf id; layout=default_layout;
   motion=strip_motion 0; column_scroll=None; exiting=[]; floating=[]; landing=None;
   focus=id; zoomed_pane=0; activity=false}

let initial () =
  let id = fresh_id () in
  ignore (spawn_pane id 100 30);
  model_of_tabs [fresh_tab id] 0

let iter_tab f t = iter_panes f t.root; List.iter (fun p -> f p.pane) t.floating
let forget_exits t = List.iter (fun (id,_) -> Hashtbl.remove registry id) t.exiting
let dispose_model m =
  let rec release = function
    | Empty -> () | Leaf id -> detach_pane id
    | Split (_,a,left,right) ->
      (* A close animation is already omitted from the saved layout. Finish
         its explicit kill instead of leaving an unreferenced server shell. *)
      if a.closing_pane <> 0 then kill_pane a.closing_pane;
      release left; release right in
  List.iter (fun t -> release t.root; forget_exits t;
    List.iter (fun p -> detach_pane p.pane) t.floating) m.tabs

let font_metrics_cache = Hashtbl.create 4
let metrics_for_font size = match Hashtbl.find_opt font_metrics_cache size with
  | Some metrics -> metrics
  | None ->
    let cell_w = if font_family = "Menlo" then 0.6023 *. float_of_int size else
      let families = String.split_on_char ',' font_families |> List.map String.trim
                     |> List.filter ((<>) "") in
      let f = Lui_text.create ~families ~size:(float size) () in
      max 1. (fst (Lui_text.measure f "MMMMMMMMMM") /. 10.) in
    let cell_h_px = size + 3 in
    let cell_w_px = max 1 (int_of_float (Float.round cell_w)) in
    let metrics = cell_w, cell_h_px, cell_w_px in
    Hashtbl.add font_metrics_cache size metrics; metrics

let card_margin = 4
let card_padding = 9
let inset = card_margin + 1 + card_padding
let column_width m =
  if scroll_column_width > 0 then scroll_column_width else
  let advance,_,_ = metrics_for_font m.font_size in
  max (int_of_float (ceil (80. *. advance)) + 2*inset) (fst !(m.dimensions) / 3)

let strip_height = 34
let divider_width = 2
let closing_extent extent (anim : anim) ratio =
  let remaining = if anim.target = 0. then ratio else 1. -. ratio in
  Float.to_int (Float.round (float extent *. Float.max 0. (Float.min 1. remaining)))

let split_sizes extent anim ratio =
  let extent = max 0 extent in
  if anim.closing_pane <> 0 then begin
    (* The disappearing pane and its divider share the last few pixels.
       At the endpoint the sibling already fills the unsplit bounds. *)
    let remaining = closing_extent extent anim ratio in
    let divider = min divider_width remaining in
    if anim.target = 0. then remaining - divider, divider, extent - remaining
    else extent - remaining, divider, remaining - divider
  end else begin
    let divider = min divider_width extent in
    let space = extent - divider in
    let ratio = Float.max 0.02 (Float.min 0.98 ratio) in
    let first = Float.to_int (Float.round (float space *. ratio)) in
    first, divider, space - first
  end

type axis = { item : int; view : int; count : int }
let horizontal_axis m count = {item=column_width m; view=fst !(m.dimensions); count}
let vertical_axis m col =
  let content = max 1 (snd !(m.dimensions) - strip_height) in
  let view = List.fold_left (fun h (a,first) ->
    let left,_,right = split_sizes h a a.target in if first then left else right)
    content col.height_splits in
  {item=(if scroll_row_height=0 then content else scroll_row_height); view; count=List.length col.rows}

let limit_offset axis px = Float.max 0. (Float.min px (float (axis.count * axis.item - axis.view)))
(* Compare reachable positions: the last interval can be shorter than an
   item. Return the column/row origin for the session format; scroll_to
   clamps that origin to the trailing edge of the live viewport. *)
let snap_origin motion axis =
  let px = if motion.pan=None then motion.offset.target else motion.offset.cur in
  let px = limit_offset axis px and item = float axis.item in
  let lo = floor (px /. item) *. item in
  let hi = lo +. item in
  let left = px -. lo and right = limit_offset axis hi -. px in
  if px = lo then lo else
  (* Advance after one fifth of the reachable gap in the most recent
     direction. Without a gesture, use ordinary nearest-stop rounding. *)
  let threshold = (left +. right) /. 5. in
  let toward_hi = match motion.pan with
    | Some p when p.direction > 0 -> left >= threshold
    | Some p when p.direction < 0 -> right < threshold
    | _ -> left >= right in
  if toward_hi then hi else lo

let scroll_to motion axis px =
  motion.pan <- None;
  motion.offset.target <- limit_offset axis px

let direct_pan motion axis sample =
  let a = motion.offset in
  let px = limit_offset axis (a.cur +. sample.delta) in
  let direction = if px <> a.cur then Float.compare px a.cur else
    Option.fold ~none:0 ~some:(fun p -> p.direction) motion.pan in
  a.cur <- px; a.target <- px; a.vel <- 0.;
  motion.pan <- Some {until=sample.time +. 0.200; direction}

let reveal_item motion axis index =
  motion.offset.target <- limit_offset axis motion.offset.target;
  Option.iter (fun i ->
    let a = float (i*axis.item) and b = float ((i+1)*axis.item-axis.view) in
    (* An oversized item already filling the viewport keeps its visible slice. *)
    scroll_to motion axis (Float.max (min a b) (Float.min (max a b) motion.offset.cur))) index

let reveal m t =
  if t.zoomed_pane=0 then match t.layout with
  | Scroll ->
    let columns = columns_of t.root in
    reveal_item t.motion (horizontal_axis m (List.length columns))
      (Option.map (fun (i,_,_) -> i) (locate t.focus columns))
  | Tile -> Option.iter (fun col -> reveal_item col.vertical (vertical_axis m col)
            (List.find_index ((=) t.focus) col.rows)) t.column_scroll

module Session = struct
  open Files
  type leaf = { saved:int; cwd:string; sid:string option }
  type tree = Pane of leaf | Branch of bool * float * tree * tree
  type saved_tab = { name:string; tree:tree option; panels:(floating * leaf) list;
                     focused:int; zoom:int; mode:layout_mode; columns:int list list; offset:int;
                     column_scroll:(int * int) option }
  type window = { width:int; height:int; selected:int; tabs:saved_tab list }

  let pane_fields id =
    let rt = Hashtbl.find registry id in
    let cwd = local_cwd rt in
    ("pane", Int id) :: ("session_id", Str rt.session.id) :: (if cwd="" then [] else ["cwd", Str cwd])

  let rec encode_node = function
    | Empty -> Null
    | Leaf id -> Obj (pane_fields id)
    | Split (_, a, Leaf id, other) when a.closing_pane = id -> encode_node other
    | Split (_, a, other, Leaf id) when a.closing_pane = id -> encode_node other
    | Split (horizontal, a, first, second) ->
      Obj ["split", Str (if horizontal then "right" else "down");
           "ratio", Num a.target; "first", encode_node first; "second", encode_node second]

  let encode_window (m:model) =
    let w,h = !(m.dimensions) in
    let panel p = Obj (("x",Int p.x) :: ("y",Int p.y) :: ("width",Int p.width) ::
      ("height",Int p.height) :: ("layer",Int p.layer) :: ("minimized",Bool p.minimized) ::
      pane_fields p.pane) in
    let column (t:tab) = Option.bind t.column_scroll (fun col ->
      (* encode_node elides closing leaves even before the next frame. *)
      let closing = Hashtbl.create 2 in
      let rec visit = function
        | Empty | Leaf _ -> ()
        | Split (_,a,l,r) ->
          if a.closing_pane<>0 then Hashtbl.replace closing a.closing_pane ();
          visit l; visit r in
      visit t.root;
      Option.map (fun id ->
        let axis = vertical_axis m col and motion = col.vertical in
        let px = if motion.pan<>None then snap_origin motion axis else motion.offset.target in
        "column_scroll",Obj ["pane",Int id; "offset",Int (int_of_float (limit_offset axis px))])
        (List.find_opt (fun id -> not (Hashtbl.mem closing id)) col.rows)) in
    let tab (t:tab) = Obj (["title",Str t.custom_title; "tree",encode_node t.root;
                     "layout_mode",Str (layout_name t.layout);
                     "focus",Int t.focus; "zoom",Int t.zoomed_pane] @
                     (if t.layout = Tile then [] else let cols = columns_of t.root in
                       ["columns",Arr (List.map (fun stack -> Arr (List.map (fun id -> Int id) stack))
                                           cols);
                        "viewport_offset",Int (int_of_float (snap_origin t.motion
                          (horizontal_axis m (List.length cols))))]) @
                     Option.to_list (column t) @
                     (if t.floating=[] then [] else ["floating",Arr (List.map panel t.floating)])) in
    Obj ["width",Int w; "height",Int h; "active",Int m.active; "tabs",Arr (List.map tab m.tabs)]

  let save ?(detached=[]) models focused = models <> [] && guarded "save session" false (fun () ->
    let has_floats = List.exists (fun (m:model) -> List.exists (fun t -> t.floating<>[]) m.tabs) models in
    write "session.json" (Obj (["version", Int (if has_floats || detached<>[] then 2 else 1);
       "focused_window", Int focused; "windows", Arr (List.map encode_window models)] @
       (if detached=[] then [] else ["detached_windows", Arr detached]))); true)

  let load () = guarded "restore session" None (fun () ->
    let obj = function Obj kv -> kv | _ -> invalid () in
    let get v k = List.assoc k (obj v) in
    let int = function Int n -> n | _ -> invalid () in
    let str = function Str s -> s | _ -> invalid () in
    let nonempty = function Arr (_::_ as a) -> a | _ -> invalid () in
    let panes = ref 0 and session_ids = Hashtbl.create 8 in
    let tab value =
      let seen = Hashtbl.create 4 in
      let pane t =
        let id = int (get t "pane") in
        incr panes;
        if id <= 0 || Hashtbl.mem seen id || !panes > 512 then invalid ();
        Hashtbl.add seen id ();
        let cwd = match List.assoc_opt "cwd" (obj t) with
          | Some (Str p) when not (Filename.is_relative p || String.contains p '\000') -> p
          | _ -> "" in
        let sid = match List.assoc_opt "session_id" (obj t) with
          | None -> None
          | Some (Str s) when Session_wire.valid_id s && not (Hashtbl.mem session_ids s) ->
            Hashtbl.add session_ids s (); Some s
          | _ -> invalid () in
        {saved=id;cwd;sid} in
      let rec tree t =
        match List.assoc_opt "pane" (obj t) with
        | Some _ -> Pane (pane t)
        | None ->
          let horiz = match str (get t "split") with "right" -> true | "down" -> false | _ -> invalid () in
          let ratio = match get t "ratio" with Int i -> float i | Num n -> n | _ -> invalid () in
          if not (Float.is_finite ratio) then invalid ();
          Branch (horiz, Float.max 0.1 (Float.min 0.9 ratio), tree (get t "first"), tree (get t "second")) in
      let panel t =
        let leaf = pane t in
        let bounded k lo hi =
          let n = int (get t k) in if n < lo || n > hi then invalid (); n in
        {pane=leaf.saved; x=bounded "x" (-16384) 16384; y=bounded "y" 0 16384;
         width=bounded "width" 1 16384; height=bounded "height" 1 16384;
         layer=bounded "layer" 1 max_saved_layer;
         minimized=(match get t "minimized" with Bool b -> b | _ -> invalid ())},leaf in
      let panels = match List.assoc_opt "floating" (obj value) with
        | None -> [] | Some (Arr ps) -> List.map panel ps | _ -> invalid () in
      let tree = match get value "tree" with
        | Null when panels <> [] -> None | json -> Some (tree json) in
      let mode,columns,offset = match List.assoc_opt "layout_mode" (obj value) with
        | None | Some (Str "tiled") -> Tile,[],0
        | Some (Str "scrolling") ->
          let refs = Hashtbl.copy seen in
          List.iter (fun (_,leaf) -> Hashtbl.remove refs leaf.saved) panels;
          let stack v = List.map (fun item -> let id = int item in
            if not (Hashtbl.mem refs id) then invalid ();
            Hashtbl.remove refs id; id) (nonempty v) in
          let cols = match get value "columns" with Arr xs -> List.map stack xs | _ -> invalid () in
          let px = int (get value "viewport_offset") in
          if px<0 || Hashtbl.length refs<>0 then invalid ();
          Scroll,cols,px
        | _ -> invalid () in
      let column_scroll = Option.map (fun v ->
        let id = int (get v "pane") and px = int (get v "offset") in
        if px<0 || not (Hashtbl.mem seen id) || List.exists (fun (p,_) -> p.pane=id) panels then invalid ();
        id,px) (List.assoc_opt "column_scroll" (obj value)) in
      {name=str (get value "title"); tree; panels; mode; columns; offset; column_scroll;
       focused=int (get value "focus"); zoom=int (get value "zoom")} in
    let window v =
      let tabs = List.map tab (nonempty (get v "tabs")) in
      let dim k = let n = int (get v k) in if n <= 0 || n > 16384 then invalid (); n in
      {tabs; width=dim "width"; height=dim "height";
       selected=max 0 (min (List.length tabs - 1) (int (get v "active")))} in
    Option.map (fun root ->
      (match get root "version" with Int (1 | 2) -> () | _ -> invalid ());
      let ws = nonempty (get root "windows") in
      let ws = match List.assoc_opt "detached_windows" (obj root) with
        | None -> ws | Some (Arr rest) -> ws @ rest | _ -> invalid () in
      if List.length ws > 8 then invalid ();
      let focus = match List.assoc_opt "focused_window" (obj root) with
        | Some (Int n) when n >= 0 && n < List.length ws -> n | _ -> 0 in
      focus,List.map window ws) (read "session.json"))

  (* Build every new shell before destroying any existing window. Failure
     (for example PTY exhaustion) must leave the current session usable. *)
  let materialize (focus,ws) =
    let created = ref [] in
    let tab t =
      let ids = Hashtbl.create 4 in
      let spawn leaf =
        let id = fresh_id () in
        let rt = spawn_pane ~cwd:leaf.cwd ?session_id:leaf.sid id 80 24 in
        created := (id,rt.created) :: !created;
        Hashtbl.add ids leaf.saved id; id in
      let rec make = function
        | Pane leaf -> Leaf (spawn leaf)
        | Branch (h,r,a,b) ->
          let a = make a in
          Split (h,{cur=r; target=r; vel=0.; closing_pane=0; px_extent=0},a,make b) in
      let root = Option.fold ~none:Empty ~some:make t.tree in
      let root = if t.mode=Tile then root else
        let cols = List.map (List.map (Hashtbl.find ids)) t.columns in
        if columns_of root = cols then root else tree_of_columns cols in
      let zoomed_pane = Option.value ~default:0 (Hashtbl.find_opt ids t.zoom) in
      let floating = List.map (fun (p,leaf) -> {p with pane=spawn leaf}) t.panels in
      let column_scroll = Option.bind t.column_scroll (fun (id,px) ->
        column_containing root (Hashtbl.find ids id) (strip_motion px)) in
      let tab = {root; layout=t.mode; motion=strip_motion t.offset; column_scroll; exiting=[];
                 floating; landing=None; focus=0; zoomed_pane; tab_id=fresh_id ();
                 title="shell"; custom_title=t.name; activity=false} in
      let focus = match Hashtbl.find_opt ids t.focused with
        | Some id when not (Option.exists (fun p -> p.minimized) (find_float tab id)) -> id
        | _ -> fallback_focus tab in
      {tab with focus} in
    try Some (focus, List.map (fun w -> let m = model_of_tabs (List.map tab w.tabs) w.selected in
      m.dimensions := w.width,w.height;
      List.iter (fun t ->
        let clamp (motion:strip_motion) axis =
          let a = motion.offset in a.cur <- limit_offset axis a.cur; a.target <- a.cur in
        clamp t.motion (horizontal_axis m (List.length (columns_of t.root)));
        Option.iter (fun c -> clamp c.vertical (vertical_axis m c)) t.column_scroll) m.tabs;
      m) ws)
    with (Failure _ | Unix.Unix_error _ | End_of_file | Session_wire.Invalid) as e ->
      List.iter (fun (id,kill) -> release_pane ~kill id) !created;
      Printf.eprintf "mlrex: cannot start restored shells: %s\n%!" (Printexc.to_string e); None
end

let active_tab m = List.nth m.tabs m.active

let replace_tab m t =
  let old = active_tab m in
  let t = if old.root==t.root then t else
    {t with column_scroll=Option.bind t.column_scroll (rebind_column t.root)} in
  if old.layout <> t.layout || old.focus <> t.focus || old.root != t.root ||
     old.column_scroll != t.column_scroll || old.zoomed_pane <> t.zoomed_pane then reveal m t;
  {m with tabs=List.mapi (fun i old -> if i=m.active then t else old) m.tabs;
          version=m.version+1}

(* Replace the focused leaf in a split tree. *)
let map_leaf target f node =
  let rec go = function
    | Empty -> Empty
    | Leaf id when id = target -> f ()
    | Leaf id -> Leaf id
    | Split (h, r, a, b) -> Split (h, r, go a, go b)  (* anim is shared mutable state *)
  in
  go node

(* Root-to-leaf path: first (true) or second child at each split. *)
let rec path_of target = function
  | Empty -> None
  | Leaf id -> if id=target then Some [] else None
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
  | _, Empty -> new_leaf
  | [], leaf -> Split (horizontal, { cur = 1.0; target = 0.5; vel = 0.0; closing_pane = 0; px_extent = 0 }, leaf, new_leaf)
  | true :: rest, Split (h, anim, a, b) -> Split (h, anim, insert_at rest horizontal new_leaf a, b)
  | false :: rest, Split (h, anim, a, b) -> Split (h, anim, a, insert_at rest horizontal new_leaf b)
  | _, Leaf _ -> Split (horizontal, { cur = 1.0; target = 0.5; vel = 0.0; closing_pane = 0; px_extent = 0 }, node, new_leaf)

(* Find the parent split of a leaf: its anim and whether the leaf is
   the first child. *)
let rec find_parent target = function
  | Leaf _ | Empty -> None
  | Split (_, anim, Leaf a, _) when a = target -> Some (anim, true)
  | Split (_, anim, _, Leaf b) when b = target -> Some (anim, false)
  | Split (_, _, a, b) ->
    (match find_parent target a with
     | Some _ as r -> r
     | None -> find_parent target b)

let rec find_parent_orientation target = function
  | Leaf _ | Empty -> None
  | Split (h, _, Leaf a, _) when a = target -> Some h
  | Split (h, _, _, Leaf b) when b = target -> Some h
  | Split (_, _, a, b) ->
    (match find_parent_orientation target a with
     | Some _ as r -> r
     | None -> find_parent_orientation target b)

(* Remove a leaf; collapses its parent split to the sibling. *)
let remove_leaf target node =
  let rec go = function
    | Empty -> None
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

(* Keyboard focus in this app is a pane or a custom prompt, not generally a
   focused Lui text-field. Pane IDs are process-unique, including across tabs. *)
let text_target m : text_target =
  let pane = (active_tab m).focus in
  if m.menu <> None then `None
  else if m.palette_open then `Palette (m.palette_rename, (active_tab m).tab_id)
  else if m.find <> None then `Find pane
  else if Option.exists (fun rt -> rt.alive) (Hashtbl.find_opt registry pane) then `Pane pane
  else `None

let edit_find m f query =
  if query = f.query && not f.select_all then m else begin
    if query <> f.query then begin
      search_query f.handle query;
      if query <> "" then search_step f.handle false
    end;
    {m with find = Some {f with query; select_all=false; snapshot_key=None}; version = m.version + 1}
  end

let remove_last_utf8 s =
  if s = "" then s else
  let rec start i = if i > 0 && Char.code s.[i] land 0xc0 = 0x80 then start (i-1) else i in
  String.sub s 0 (start (String.length s - 1))

let send_bytes rt bytes =
  if rt.alive then Session_client.write rt.session bytes

let sel_active_pane = ref (-1)
let sel_anchor = ref (0, 0)

let write_to_focused m bytes =
  match active_pane_rt m with
  | Some rt when rt.alive && Bytes.length bytes > 0 ->
    sel_active_pane := -1;
    let total,top,rows = Mlterm.scrollbar rt.term in
    let scrolled = top < total - rows in
    let redraw = scrolled || rt.sel <> None in
    rt.sel <- None;
    Mlterm.scroll_bottom rt.term;
    send_bytes rt bytes;
    (* Echo belongs to the program; don't rebuild the old screen before
       its reply. Clearing a selection or leaving scrollback is immediate. *)
    if redraw then { m with version = m.version + 1 } else m
  | _ -> m

(* Insert a split at the focused leaf: the leaf becomes a split of the
   original pane and a fresh one. *)
let split_at_focus ?(before = false) horizontal m =
  let t = active_tab m in
  let id = fresh_id () in
  ignore (spawn_pane ~font_size:m.font_size id 80 24);
  let cur = if before then 0.0 else 1.0 in
  let anim = { cur; target = 0.5; vel = 0.0; closing_pane = 0; px_extent = 0 } in
  let tiled = if find_float t t.focus <> None then first_pane t.root else t.focus in
  let root = if tiled=0 then Leaf id else if t.layout=Scroll then
    let cols = columns_of t.root in
    let c,r,_ = Option.get (locate tiled cols) in
    let step = if before then 0 else 1 in
    tree_of_columns (if horizontal then insert (c+step) [id] cols
                     else map_at c (insert (r+step) id) cols)
  else map_leaf tiled (fun () ->
    if before then Split (horizontal, anim, Leaf id, Leaf tiled)
    else Split (horizontal, anim, Leaf tiled, Leaf id)) t.root in
  replace_tab m {t with root; focus=id; zoomed_pane=0}

let close_active_tab m =
  let t = active_tab m in
  (* kill all panes of the tab *)
  iter_tab kill_pane t;
  forget_exits t;
  let tabs = List.filteri (fun i _ -> i <> m.active) m.tabs in
  match tabs with
  | [] ->
    (* no tabs left: spawn a fresh one so the window is never empty *)
    let id = fresh_id () in
    ignore (spawn_pane ~font_size:m.font_size id 100 30);
    { m with tabs = [fresh_tab id];
             active = 0; version = m.version + 1 }
  | _ ->
    { m with tabs; active = max 0 (min (List.length tabs - 1) m.active); version = m.version + 1 }

let new_tab m =
  let id = fresh_id () in
  ignore (spawn_pane ~font_size:m.font_size id 100 30);
  let t = fresh_tab id in
  { m with tabs = m.tabs @ [ t ]; active = List.length m.tabs;
           version = m.version + 1 }

(* ---------- command palette ---------- *)

type cmd = { cmd_name : string; cmd_hint : string; cmd_tag : string }

let commands : cmd list = [
  { cmd_name = "New Tab"; cmd_hint = "cmd-t"; cmd_tag = "newtab" };
  { cmd_name = "Close Tab"; cmd_hint = "cmd-w"; cmd_tag = "closetab" };
  { cmd_name = "Split Right"; cmd_hint = "cmd-d"; cmd_tag = "splitright" };
  { cmd_name = "Split Left"; cmd_hint = "cmd-alt-left"; cmd_tag = "splitleft" };
  { cmd_name = "Split Down"; cmd_hint = "cmd-shift-d"; cmd_tag = "splitdown" };
  { cmd_name = "Split Up"; cmd_hint = "cmd-alt-up"; cmd_tag = "splitup" };
  { cmd_name = "Move Tab Left"; cmd_hint = "cmd-ctrl-shift-left"; cmd_tag = "movetableft" };
  { cmd_name = "Move Tab Right"; cmd_hint = "cmd-ctrl-shift-right"; cmd_tag = "movetabright" };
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
  { cmd_name = "Toggle Layout"; cmd_hint = "ctrl-shift-L"; cmd_tag = "layout" };
  { cmd_name = "Toggle Column Scroll"; cmd_hint = "ctrl-shift-S (tiled)"; cmd_tag = "colscroll" };
  { cmd_name = "Focus Leftmost Column"; cmd_hint = "visible columns"; cmd_tag = "leftmost" };
  { cmd_name = "Focus Rightmost Column"; cmd_hint = "visible columns"; cmd_tag = "rightmost" };
  { cmd_name = "Move Pane Left"; cmd_hint = "ctrl-shift-left (strip)"; cmd_tag = "moveleft" };
  { cmd_name = "Move Pane Right"; cmd_hint = "ctrl-shift-right (strip)"; cmd_tag = "moveright" };
  { cmd_name = "Move Pane Up"; cmd_hint = "ctrl-shift-up (strip)"; cmd_tag = "moveup" };
  { cmd_name = "Move Pane Down"; cmd_hint = "ctrl-shift-down (strip)"; cmd_tag = "movedown" };
  { cmd_name = "Float Pane"; cmd_hint = "cmd-alt-return"; cmd_tag = "float" };
  { cmd_name = "New Floating Pane"; cmd_hint = ""; cmd_tag = "newfloat" };
  { cmd_name = "Dock Pane"; cmd_hint = "cmd-alt-return"; cmd_tag = "dock" };
  { cmd_name = "Minimize Pane"; cmd_hint = "cmd-alt-m"; cmd_tag = "minimize" };
  { cmd_name = "Minimize All Floating Panes"; cmd_hint = "ctrl-alt-cmd-return"; cmd_tag = "minimizeall" };
  { cmd_name = "Restore All Floating Panes"; cmd_hint = ""; cmd_tag = "restoreall" };
  { cmd_name = "Undo Close"; cmd_hint = "cmd-shift-t"; cmd_tag = "undo" };
  { cmd_name = "Next Tab"; cmd_hint = "cmd-shift-]"; cmd_tag = "nexttab" };
  { cmd_name = "Previous Tab"; cmd_hint = "cmd-shift-["; cmd_tag = "prevtab" };
  { cmd_name = "Toggle Light/Dark Theme"; cmd_hint = ""; cmd_tag = "theme" };
  { cmd_name = "Save Session"; cmd_hint = "all windows"; cmd_tag = "save" };
  { cmd_name = "Restore Session"; cmd_hint = "replace all windows"; cmd_tag = "restore" };
  { cmd_name = "Kill Session Server"; cmd_hint = "terminate all shells"; cmd_tag = "killserver" };
]

let cmd_action = function
  | "layout" -> Toggle_layout
  | "colscroll" -> Toggle_column_scroll
  | "leftmost" -> Focus_edge false | "rightmost" -> Focus_edge true
  | "moveleft" -> Move_pane "left" | "moveright" -> Move_pane "right"
  | "moveup" -> Move_pane "up" | "movedown" -> Move_pane "down"
  | "save" -> Save_session | "restore" -> Restore_session
  | "killserver" -> Kill_server
  | "theme" -> Toggle_theme
  | "newtab" -> New_tab
  | "closetab" -> Close_tab
  | "splitright" -> Split_right
  | "splitleft" -> Split_left
  | "splitup" -> Split_up
  | "movetableft" -> Move_tab (-1)
  | "movetabright" -> Move_tab 1
  | "splitdown" -> Split_down
  | "closepane" -> Close_pane
  | "float" -> Float_pane | "newfloat" -> New_floating_pane | "dock" -> Dock_pane
  | "minimize" -> Minimize_pane | "minimizeall" -> Minimize_all | "restoreall" -> Restore_all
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
let pane_sizes : (int, int * int) Hashtbl.t = Hashtbl.create 8
(* Window projections serve existing cell/header/find logic. The strip
   index excludes departing panes and floats; the latter are hit first in
   window coordinates, even when their native overlay is in flight. *)
let strip_hit_rects : (int,frame) Hashtbl.t = Hashtbl.create 8
let projected_offset : float option ref = ref None
let column_hit_rects : (int,frame) Hashtbl.t = Hashtbl.create 8
let projected_column : (frame * float) option ref = ref None
let rounded px = int_of_float (Float.round px)
let subpixel px = px -. Float.round px
let mouse_xy = ref (0.0, 0.0)

type surface_kind = Free | Capsule | Landing
type panel_surface = {
  id : int; kind : surface_kind; z : int;
  frame : int * int * int * int;   (* window coordinates, like pane_rects *)
}
let panel_surfaces : panel_surface list ref = ref []
let presented_find_rect = ref None
let surface_name id = "floating-" ^ string_of_int id
let contains (px,py,w,h) x y =
  x >= float px && x < float (px+w) && y >= float py && y < float (py+h)
let intersects (x,y,w,h) (a,b,c,d) =
  w>0 && h>0 && c>0 && d>0 && x<a+c && x+w>a && y<b+d && y+h>b
let surface_at x y =
  List.fold_left (fun top s -> if contains s.frame x y &&
    not (Option.exists (fun hit -> (hit.z,hit.id) > (s.z,s.id)) top)
    then Some s else top) None !panel_surfaces

(* Coordinates are relative to the content overlay, never the tab strip.
   Keep the title reachable even after the window becomes smaller. *)
let panel_frame (ww, wh) p =
  let area_h = max 1 (wh - strip_height) in
  let w = min p.width (max 1 ww) and h = min p.height area_h in
  (* At the left edge it is the trailing end of the header that remains
     on screen. Leave room for its controls AND a draggable title grip. *)
  max (min 124 w - w) (min (ww-min 60 w) p.x), max 0 (min (area_h - min h 40) p.y), w, h

let add_float m ~detach =
  let t = active_tab m in
  if detach && (t.focus=0 || find_float t t.focus <> None) then m else
  let id = if detach then t.focus else begin
    let id = fresh_id () in ignore (spawn_pane ~font_size:m.font_size id 80 24); id end in
  let w,h = !(m.dimensions) in
  let offset = 24 * (List.length t.floating mod 6) in
  let floating,layer = reserve_top t.floating in
  let panel = {pane=id; x=32+offset; y=24+offset;
               width=max 180 (min 680 (w*2/3)); height=max 120 (min 460 ((h-strip_height)*2/3));
               layer; minimized=false} in
  let root = if not detach then t.root else if t.layout=Scroll then begin
    let cols = columns_of t.root in
    let kept = without_pane id cols in
    let axis = horizontal_axis m (List.length kept) in
    let a = t.motion.offset in
    (* Keep the same content at the viewport's leading edge. Only the
       part of a removed column to its left shifts that edge; detaching
       one row from a stack doesn't shift it at all. *)
    let px = match locate id cols with
      | Some (c,_,[_]) ->
        let left = float (c * axis.item) in
        if c=axis.count && a.cur>=left then
          (* No visible survivor: show the previous column's prompt, not
             its trailing slice, if it too is wider than the window. *)
          float (max 0 (c-1) * axis.item)
        else a.cur -. Float.max 0. (Float.min (float axis.item) (a.cur -. left))
      | _ -> a.cur in
    a.cur <- limit_offset axis px; a.target <- a.cur; a.vel <- 0.;
    (* The card transition animates from the old window rectangles. No
       second spring toward the floated pane's old focus target is needed. *)
    tree_of_columns kept
  end else Option.value ~default:Empty (remove_leaf id t.root) in
  replace_tab m {t with root; focus=id; zoomed_pane=(if detach then 0 else t.zoomed_pane);
                        landing=None; floating=floating @ [panel]}

let dock_pane m =
  let t = active_tab m in
  match find_float t t.focus with
  | None -> m
  | Some p ->
    let root = if t.layout=Scroll then tree_of_columns (columns_of t.root @ [[p.pane]])
      else match t.root with Empty -> Leaf p.pane | root ->
      Split (true, {cur=0.5; target=0.5; vel=0.; closing_pane=0; px_extent=0}, root, Leaf p.pane) in
    replace_tab m {t with root; zoomed_pane=0; landing=Some p.pane;
                          floating=List.filter (fun f -> f.pane<>p.pane) t.floating}

let focus_tab t id =
  match find_float t id with
  | Some p when not p.minimized ->
    let top = top_layer t.floating in
    let floating = if p.layer=top && not (List.exists (fun f -> f.pane<>id && f.layer=top) t.floating)
      then t.floating else
      let floats,layer = reserve_top t.floating in
      List.map (fun f -> if f.pane=id then {f with layer} else f) floats in
    {t with focus=id; floating}
  | None when path_of id t.root <> None -> {t with focus=id}
  | _ -> t

let set_minimized m ~all ~id minimized =
  let t = active_tab m in
  let floating = List.map (fun p -> if all || p.pane=id then {p with minimized} else p) t.floating in
  if floating=t.floating then m else
  let t = {t with floating} in
  let t = if not (all || minimized) then focus_tab t id
    else if t.focus=0 || Option.exists (fun p -> p.minimized) (find_float t t.focus)
    then {t with focus=fallback_focus t} else t in
  replace_tab m t

let sel_text rt =
  match rt.sel with
  | None -> ""
  | Some (sx, sy, ex, ey) -> Mlterm.screen_text rt.term sx sy ex ey

let pane_below surface x y =
  let hit rects ~skip x y =
    Hashtbl.fold (fun id frame result ->
      if not (skip id) && contains frame x y then Some id else result) rects None in
  match surface with
  | Some {kind=Capsule;_} -> None
  | Some s -> Some s.id
  | None ->
    let column = match !projected_column with
      | Some (bounds,dy) when contains bounds x y ->
        hit column_hit_rects ~skip:(fun _ -> false) x (y+.dy)
      | _ -> None in
    match column with Some _ -> column | None ->
    let skip = match !projected_column with None -> (fun _ -> false)
      | Some _ -> Hashtbl.mem column_hit_rects in
    match !projected_offset with
    | None -> hit pane_rects ~skip x y
    | Some dx -> hit strip_hit_rects ~skip (x+.dx) y

let pane_at x y = pane_below (surface_at x y) x y

let toggle_zoom m =
  let t = active_tab m in
  if t.focus=0 || find_float t t.focus <> None then m else
  let zoomed_pane = if t.zoomed_pane = 0 then t.focus else 0 in
  replace_tab m {t with zoomed_pane; landing=None}

let set_font_size size m =
  let size = max font_size_min (min font_size_max size) in
  if size = m.font_size then m
  else begin
    (* Remember the owning window's size on each pane runtime too: the
       global pump resizes terminals pane-by-pane, while redraws use the
       per-window model value. *)
    List.iter (iter_tab (fun id -> Option.iter (fun rt -> rt.pane_font_size <- size)
      (Hashtbl.find_opt registry id))) m.tabs;
    { m with font_size = size; version = m.version + 1 }
  end

let clear_focused_screen m =
  match active_pane_rt m with
  | Some rt when rt.alive ->
    (* Include the visual reset in the replay stream, never in shell input. *)
    Session_client.push rt.session (Clear rt.session.id);
    Mlterm.scroll_bottom rt.term;
    rt.sel <- None;
    { m with version = m.version + 1 }
  | _ -> m

(* Ancestor splits on the path to a leaf, innermost first.  [step_first]
   says whether the leaf is inside the first child of that split. *)
type divider_step = { step_anim : anim; step_horiz : bool; step_first : bool }

let divider_path target node =
  let rec go acc = function
    | Empty -> None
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
let layout_dirty = ref false
let resize_focused_divider dir m =
  let t = active_tab m in
  if t.layout=Scroll then m else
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
    (* A vertical resize in a scrolling stack may move an outer divider,
       never a hidden divider between uniform rows. *)
    let steps = match t.column_scroll with
      | Some c when not want_horiz && List.mem t.focus c.rows ->
        List.map (fun (a,first) -> {step_anim=a; step_horiz=false; step_first=first})
          (List.rev c.height_splits)
      | _ -> steps in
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
         layout_dirty := true;
         { m with version = m.version + 1 }
       end)

let session_requests = Queue.create ()
let rec update_inner model action =
  match action with
  | Toggle_layout ->
    let rec finish m = function
      | Empty | Leaf _ -> m
      | Split (_,a,l,r) ->
        let m = if a.closing_pane=0 then m else update_inner m (Collapse_now a.closing_pane) in
        finish (finish m l) r in
    let model = finish model (active_tab model).root in
    let t = active_tab model in
    let layout = if t.layout=Tile then Scroll else Tile in
    if layout=Tile then begin
      let a = t.motion.offset in a.cur <- 0.; a.target <- 0.; a.vel <- 0.; t.motion.pan <- None
    end;
    replace_tab model {t with layout; zoomed_pane=0}
  | Toggle_column_scroll ->
    let t = active_tab model in
    if t.layout<>Tile || t.zoomed_pane<>0 || find_float t t.focus<>None then model else
    let column_scroll = if Option.exists (fun col -> List.mem t.focus col.rows) t.column_scroll
      then None else column_containing t.root t.focus (strip_motion 0) in
    replace_tab model {t with column_scroll}
  | Pan_column dy ->
    let t = active_tab model in
    (match t.layout,t.zoomed_pane,t.column_scroll with
     | Tile,0,Some col ->
       direct_pan col.vertical (vertical_axis model col) dy; {model with version=model.version+1}
     | _ -> model)
  | (Peek _ | Pan_strip _) as act ->
    let t = active_tab model in
    if t.layout=Tile || t.zoomed_pane<>0 then model else
    let axis = horizontal_axis model (List.length (columns_of t.root)) in
    (match act with
     | Peek d -> scroll_to t.motion axis (t.motion.offset.target +. float (d * axis.item))
     | Pan_strip dx -> direct_pan t.motion axis dx
     | _ -> ());
    (* A continuous gesture is checkpointed once, at settle, not once per
       trackpad packet. Explicit saves still see the live rounded position. *)
    (match act with Peek _ -> layout_dirty := true | _ -> ());
    {model with version=model.version+1}
  | Focus_edge right ->
    let t = active_tab model in
    let cols = columns_of t.root in
    if t.layout=Tile || cols=[] || t.zoomed_pane<>0 then model else
    let w = column_width model and view = fst !(model.dimensions) in
    let edge = int_of_float (Float.round t.motion.offset.cur) + (if right then view-1 else 0) in
    let i = max 0 (min (List.length cols-1) (edge / w)) in
    let stack = List.nth cols i in
    let m = replace_tab model {t with focus=(if List.mem t.focus stack then t.focus else List.hd stack)} in
    scroll_to t.motion (horizontal_axis m (List.length cols)) (float (i*w) +. float (w-view) /. 2.);
    m
  | Move_pane dir ->
    let t = active_tab model in
    let cols = columns_of t.root in
    (match if t.layout=Scroll then locate t.focus cols else None with
     | None -> model
     | Some (c,r,stack) ->
       let swap i j xs = let a = Array.of_list xs in
         let tmp = a.(i) in a.(i) <- a.(j); a.(j) <- tmp; Array.to_list a in
       let horiz = dir="left" || dir="right" in
       let i = if horiz then c else r in
       let j = i + (if dir="left" || dir="up" then -1 else 1) in
       if j<0 || j >= (if horiz then List.length cols else List.length stack) then model else
       replace_tab model {t with root=tree_of_columns (if horiz then swap i j cols
         else map_at c (swap i j) cols)})
  | New_floating_pane -> add_float model ~detach:false
  | Float_pane -> add_float model ~detach:true
  | Dock_pane -> dock_pane model
  | Finish_dock id ->
    let t = active_tab model in
    if t.landing=Some id then replace_tab model {t with landing=None} else model
  | Move_float (id,x,y) ->
    let t = active_tab model in
    let floating = List.map (fun p -> if p.pane<>id || p.minimized then p else
      let x,y,_,_ = panel_frame !(model.dimensions) {p with x;y} in {p with x;y}) t.floating in
    replace_tab model {t with floating}
  | Minimize_pane -> set_minimized model ~all:false ~id:(active_tab model).focus true
  | Minimize_all -> set_minimized model ~all:true ~id:0 true
  | Restore_pane id -> set_minimized model ~all:false ~id false
  | Restore_all -> set_minimized model ~all:true ~id:0 false
  | Save_session | Restore_session -> Queue.add action session_requests; model
  | Kill_server -> Session_client.control Shutdown; model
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
  | Preedit text ->
    let target = text_target model in
    let preedit = if text = "" || target = `None then None else Some (target, text) in
    if preedit = model.preedit then model else begin
      (* Like typing, starting composition makes the live cursor visible.
         This does not write, echo, or otherwise edit the terminal grid. *)
      (match model.preedit, preedit with
       | None, Some (`Pane _, _) ->
         Option.iter (fun rt -> Mlterm.scroll_bottom rt.term) (active_pane_rt model)
       | _ -> ());
      {model with preedit}
    end
  | Find_open when Option.is_some model.find ->
    {model with find=Option.map (fun f -> {f with select_all=true}) model.find; version=model.version+1}
  | Find_open ->
    (match active_pane_rt model with
     | Some rt ->
       {model with palette_open = false; palette_rename = false; version = model.version + 1;
         find = Some {owner = (active_tab model).focus; handle = search_create rt.term;
                      query = ""; select_all=false; snapshot_key=None; index = -1; count = 0; ranges = [||]}}
     | None -> model)
  | Find_close -> {model with find = None; version = model.version + 1}
  | Find_query q -> (match model.find with Some f -> edit_find model f q | None -> model)
  | Find_step older ->
    Option.iter (fun f -> search_step f.handle older; f.snapshot_key <- None) model.find;
    {model with version = model.version + 1}
  | Key ("f", {meta=true; _}) -> update_inner model Find_open
  | (Typed _ | Key _ | Paste | Copy | Select_all) when Option.is_some model.find ->
    let f = Option.get model.find in
    let prefix = if f.select_all then "" else f.query in
    (match action with
     | Typed s -> edit_find model f (prefix ^ s)
     | Key ("backspace", _) -> edit_find model f (remove_last_utf8 prefix)
     | Key ("a", {meta=true; _}) | Select_all -> update_inner model Find_open
     | Key ("c", {meta=true; _}) | Copy ->
       if f.select_all && f.query <> "" then ignore (!desktop.clipboard_write f.query); model
     | Key ("escape", _) -> update_inner model Find_close
     | Key ("return", mods) | Key ("g", ({meta=true; _} as mods)) ->
       update_inner model (Find_step mods.shift)
     | Key ("v", {meta=true; _}) | Paste ->
       (match !desktop.clipboard_read () with Some s -> edit_find model f (prefix ^ s) | None -> model)
     | Key ("f", _) -> model
     | Key (_, {meta=true; _}) -> update_inner {model with find=None} action
     | _ -> model)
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
      | "return" when mods.ctrl && mods.alt && not mods.shift -> update_inner model Minimize_all
      | "return" when mods.alt && not mods.shift ->
        let t = active_tab model in
        update_inner model (if find_float t t.focus <> None then Dock_pane else Float_pane)
      | "m" when mods.alt -> update_inner model Minimize_pane
      | "return" when mods.shift -> update_inner model Zoom_toggle
      | "=" | "+" -> update_inner model (Font_size_step 1)
      | "-" | "_" -> update_inner model (Font_size_step (-1))
      | "0" -> update_inner model (Font_size font_size_default)
      | "[" -> if mods.shift then { model with active = (model.active - 1 + List.length model.tabs) mod List.length model.tabs; version = model.version + 1 } else model
      | "]" -> if mods.shift then { model with active = (model.active + 1) mod List.length model.tabs; version = model.version + 1 } else model
      | ("left" | "right" | "up" | "down") when mods.ctrl && mods.shift &&
          (active_tab model).layout=Scroll -> update_inner model (Move_pane name)
      | "left" when mods.ctrl && mods.shift -> update_inner model (Move_tab (-1))
      | "right" when mods.ctrl && mods.shift -> update_inner model (Move_tab 1)
      | "left" when mods.ctrl && mods.meta -> update_inner model (Focus_dir "left")
      | "right" when mods.ctrl && mods.meta -> update_inner model (Focus_dir "right")
      | "up" when mods.ctrl && mods.meta -> update_inner model (Focus_dir "up")
      | "down" when mods.ctrl && mods.meta -> update_inner model (Focus_dir "down")
      | ("left" | "right" | "up" | "down") when mods.alt && (active_tab model).layout=Scroll ->
        (match name with "left" -> update_inner model (Peek (-1)) | "right" -> update_inner model (Peek 1)
         | _ -> model)
      | "left" when mods.alt -> split_at_focus ~before:true true model
      | "right" when mods.alt -> split_at_focus true model
      | "up" when mods.alt -> split_at_focus ~before:true false model
      | "down" when mods.alt -> split_at_focus false model
      | _ -> model
    end else if mods.ctrl && mods.shift && not mods.alt && name="l" then update_inner model Toggle_layout
    else if mods.ctrl && mods.shift && not mods.alt && name="s" && (active_tab model).layout=Tile then
      update_inner model Toggle_column_scroll
    else if mods.ctrl && mods.shift && not mods.alt && (active_tab model).layout=Scroll &&
      List.mem name ["left";"right";"up";"down"] then update_inner model (Move_pane name)
    else if mods.ctrl && mods.alt &&
              (name = "left" || name = "right" || name = "up" || name = "down") then
      update_inner model (Resize_divider name)
    else if model.palette_open then begin
      match name with
      | "escape" -> { model with palette_open = false; palette_query = ""; palette_rename = false; version = model.version + 1 }
      | "backspace" ->
        let q = model.palette_query in
        let q = remove_last_utf8 q in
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
      iter_tab kill_pane t;
      forget_exits t;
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
    if t.focus=0 then model else
    (match find_float t t.focus with
    | Some p ->
      let cwd = Option.fold ~none:"" ~some:local_cwd (Hashtbl.find_opt registry p.pane) in
      model.closed := (t.tab_id,Floating p,cwd) :: !(model.closed);
      let t = {t with floating=List.filter (fun f -> f.pane<>p.pane) t.floating} in
      if t.root=Empty && t.floating=[] then close_active_tab model else begin
        kill_pane p.pane; replace_tab model {t with focus=fallback_focus t}
      end
    | None ->
    if pane_count t.root <= 1 && t.floating=[] then close_active_tab model
    else if t.layout=Scroll then begin
      let id = t.focus and cols = columns_of t.root in
      let c,r,stack = Option.get (locate id cols) in
      let single = List.length stack=1 in
      let rt = Hashtbl.find registry id in
      model.closed := (t.tab_id,Strip_slot (c,r,single),local_cwd rt) :: !(model.closed);
      (* Keep only the frozen terminal grid for the exit animation. A busy
         shell must not keep waking an undrained socket while its tab exits. *)
      Session_client.control (Kill rt.session.id);
      Session_client.close rt.session;
      let cols = without_pane id cols in
      let t = {t with root=tree_of_columns cols; exiting=(id,single)::t.exiting;
                      zoomed_pane=0; landing=None} in
      let focus = match cols with [] -> fallback_focus t | _ ->
        let s = List.nth cols (min c (List.length cols-1)) in List.nth s (min r (List.length s-1)) in
      replace_tab model {t with focus}
    end else begin
      (* animate the close: the split collapses toward the surviving
         sibling; the tree removal happens when the spring settles *)
      match find_parent t.focus t.root with
      | Some (anim, is_first) ->
        anim.closing_pane <- t.focus;
        anim.target <- (if is_first then 0.0 else 1.0);
        model
      | None -> update_inner model (Collapse_now t.focus)
    end)
  | Collapse_now id ->
    if anim_debug then Printf.eprintf "collapse_now %d\n%!" id;
    if List.exists (fun t -> List.mem_assoc id t.exiting) model.tabs then begin
      Hashtbl.remove registry id;
      {model with tabs=List.map (fun t -> {t with exiting=List.remove_assoc id t.exiting}) model.tabs;
                  version=model.version+1}
    end else (match List.find_opt (fun t -> path_of id t.root <> None) model.tabs with
    | None -> model
    | Some t ->
       (* Remember path, split orientation and cwd for undo-close. *)
       (match path_of id t.root, Hashtbl.find_opt registry id with
        | Some path, Some rt ->
          let horizontal = Option.value ~default:true (find_parent_orientation id t.root) in
          model.closed := (t.tab_id, Tiled (path,horizontal), local_cwd rt) :: !(model.closed)
        | _ -> ());
       kill_pane id;
       let root = Option.value ~default:Empty (remove_leaf id t.root) in
       let tabs = List.map (fun x ->
         if x.tab_id = t.tab_id then
           let zoomed_pane = if x.zoomed_pane = id then 0 else x.zoomed_pane in
           let column_scroll = Option.bind x.column_scroll (rebind_column root) in
           let x = {x with root; zoomed_pane; column_scroll; landing=None} in
           let x = {x with focus=(if x.focus=id then fallback_focus x else x.focus)} in
           if Option.is_some column_scroll then reveal model x;
           x
         else x) model.tabs in
       { model with tabs; version = model.version + 1 })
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
    (match !(model.closed) with
     | [] -> model
     | (tab_id, placement, cwd) :: rest ->
       model.closed := rest;
       (* restore into the remembered tab when it still exists, else the active one *)
       let idx =
         match List.find_index (fun (x : tab) -> x.tab_id = tab_id) model.tabs with
         | Some i -> i
         | None -> model.active
       in
       let id = fresh_id () in
       ignore (spawn_pane ~font_size:model.font_size ~cwd id 80 24);
       let tx = List.nth model.tabs idx in
       let t = match placement with
         | Strip_slot (c,r,single) ->
           let cols = columns_of tx.root in
           let cols = if single || c>=List.length cols then insert c [id] cols
             else map_at c (insert r id) cols in
           {tx with root=tree_of_columns cols}
         | Tiled (path,horizontal) -> {tx with root=insert_at path horizontal (Leaf id) tx.root}
         | Floating p ->
           let floats,layer = reserve_top tx.floating in
           {tx with floating=floats @ [{p with pane=id; layer; minimized=false}]} in
       replace_tab {model with active=idx} {t with focus=id; zoomed_pane=0; landing=None})
  | Balance ->
    if (active_tab model).layout=Scroll then model else
    let rec reset = function
      | Leaf _ | Empty -> ()
      | Split (_, anim, a, b) -> anim.target <- 0.5; anim.closing_pane <- 0; reset a; reset b
    in
    reset (active_tab model).root;
    layout_dirty := true;
    { model with version = model.version + 1 }
  | Zoom_toggle -> toggle_zoom model
  | Resize_divider dir -> resize_focused_divider dir model
  | Clear_screen -> clear_focused_screen model
  | Toggle_theme -> toggle_theme (); {model with version = model.version + 1}
  | Font_size size -> set_font_size size model
  | Font_size_step step -> set_font_size (model.font_size + step) model
  | Focus_dir dir ->
    let t = active_tab model in
    let directional ids = Option.bind (List.find_index ((=) t.focus) ids) (fun r ->
      let next = r + (if dir="up" then -1 else 1) in
      if next<0 then None else List.nth_opt ids next) in
    let within = match t.layout,t.zoomed_pane,t.column_scroll with
      | Tile,0,Some c when dir="up" || dir="down" -> directional c.rows
      | _ -> None in
    let cols = if t.layout=Scroll then columns_of t.root else [] in
    (match within,locate t.focus cols with
     | Some id,_ -> update_inner model (Focus_pane id)
     | _,Some (c,r,stack) when t.zoomed_pane=0 ->
       let at xs i = if i<0 then None else List.nth_opt xs i in
       let next = match dir with
         | "up" -> at stack (r-1) | "down" -> at stack (r+1)
         | _ -> Option.map (fun s ->
             List.nth s ((2*r+1)*List.length s / (2*List.length stack)))
             (at cols (c + if dir="left" then -1 else 1)) in
       Option.fold ~none:model ~some:(fun id -> update_inner model (Focus_pane id)) next
     | _ ->
    (match Hashtbl.find_opt pane_rects t.focus with
     | None -> model
     | Some (fx, fy, fw, fh) ->
       let cx = fx + fw / 2 and cy = fy + fh / 2 in
       let at_stack_edge = Hashtbl.mem column_hit_rects t.focus && (dir="up" || dir="down") in
       let best = ref None in
       Hashtbl.iter (fun id (x, y, w, h) ->
         let clipped = Hashtbl.mem column_hit_rects id &&
           Option.exists (fun (bounds,_) -> not (intersects bounds (x,y,w,h))) !projected_column in
         if id <> t.focus && not clipped then begin
           let ox = x + w / 2 and oy = y + h / 2 in
           let dx = ox - cx and dy = oy - cy in
           let ok = match dir with
             | "left" -> dx < 0 | "right" -> dx > 0
             | "up" -> dy < 0 | _ -> dy > 0 in
           (* Past the first/last row one may enter a tile above/below the
              stack, not a shorter tile merely sitting beside it. *)
           if ok && (not at_stack_edge || (x<fx+fw && fx<x+w && not (Hashtbl.mem column_hit_rects id))) then begin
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
        | Some (id, _) -> update_inner model (Focus_pane id))))
  | Focus_pane id ->
    let t = active_tab model in
    let t' = focus_tab t id in
    if t.focus=t'.focus && t.floating==t'.floating then begin
      if id=t.focus && (t.layout=Scroll || Option.exists (fun col -> List.mem id col.rows) t.column_scroll)
      then begin reveal model t; layout_dirty := true end; model
    end else replace_tab model t'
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

let header_height = 22

(* Invert the rendered run boundaries for hit testing, including fractional
   advances. E.g. the second CJK glyph in "aa猫犬Z" starts at x=47, not 48. *)
let cell_boundary advance col = Float.to_int (Float.round (float col *. advance))
let cell_column advance x =
  let guess = Float.to_int (floor (x /. advance)) in
  if x < float (cell_boundary advance guess) then guess - 1
  else if x >= float (cell_boundary advance (guess + 1)) then guess + 1
  else guess

let viewport_cursor rt =
  let col, row = Mlterm.cursor rt.term in
  let total, top, visible = Mlterm.scrollbar rt.term in
  col, row + total - visible - top, top

(* [lookup] returns the painted node in window points, including header,
   card padding, split/floating placement and the tab strip. Use the same
   rounded column boundaries as row_view, not the integer PTY cell width. *)
let ime_area m ~lookup =
  match text_target m with
  | `Pane pane ->
    (match active_pane_rt m, lookup (Printf.sprintf "pane-%d-grid" pane) with
     | Some rt, Some (x,y,w,h) when rt.alive && w > 0 && h > 0 ->
       let cw,ch,_ = metrics_for_font rt.pane_font_size in
       let col,row,_ = viewport_cursor rt in
       let left = min (w-1) (max 0 (cell_boundary cw col)) in
       (* A scrolled-away cursor anchors to the nearest edge until the
          first edit returns the terminal to its live screen. *)
       let top = min (max 0 (h-ch)) (max 0 (row*ch)) in
       Some (x+left, y+top, max 1 (min w (cell_boundary cw (col+1)) - left), min h ch)
     | _ -> None)
  | `Find _ | `Palette _ as target ->
    let name = match target with `Find _ -> "find-input" | _ -> "palette-prompt" in
    Option.map (fun (x,y,_,h) -> x,y,1,max 1 h) (lookup name)
  | `None -> None

(* divider hit lanes, recorded during layout for window-level dragging:
   lui's nested hit dispatch is unreliable under fully-tiled rows, so all
   mouse routing happens at the window level *)
type div_lane = { div_anim : anim; div_horiz : bool; div_x : int; div_y : int;
                  div_w : int; div_h : int; div_origin : int; div_extent : int }
let divider_lanes : div_lane list ref = ref []

let compute_rects m t =
  let wx, wy = !window_px in
  let total_w = max 0 wx and total_h = max 0 (wy - strip_height) in
  Hashtbl.clear pane_rects;
  Hashtbl.clear pane_sizes;
  divider_lanes := [];
  (* Hit testing follows the painted spring. Terminals use the destination
     size so one split does not reflow history and signal the PTY each frame. *)
  let col = if t.zoomed_pane=0 then t.column_scroll else None in
  let rec go x y w h target_w target_h node = match node with
    | _ when Option.exists (fun c -> c.branch==node) col ->
      let c = Option.get col in
      let axis = vertical_axis m c in
      let metrics = Some (target_h,axis.item) in
      if c.vertical.metrics<>None && c.vertical.metrics<>metrics then reveal m t;
      c.vertical.metrics <- metrics;
      let dy = limit_offset {axis with view=h} c.vertical.offset.cur in
      projected_column := Some ((x,y,w,h),dy);
      List.iteri (fun i id ->
        let top = y + i*axis.item in
        Hashtbl.replace column_hit_rects id (x,top,w,axis.item);
        Hashtbl.replace pane_rects id (x,top-rounded dy,w,axis.item);
        Hashtbl.replace pane_sizes id (target_w,axis.item)) c.rows
    | Empty -> ()
    | Leaf id ->
      Hashtbl.replace pane_rects id (x, y, w, h);
      Hashtbl.replace pane_sizes id (target_w, target_h)
    | Split (horizontal, anim, a, b) ->
      let ratio = anim.cur in
      anim.px_extent <- (if horizontal then w else h);
      (if horizontal then begin
        let w1, divider, w2 = split_sizes w anim ratio in
        let target1, _, target2 = split_sizes target_w anim anim.target in
        divider_lanes := { div_anim = anim; div_horiz = true;
                           div_x = x + w1 - 5; div_y = y; div_w = 11; div_h = h;
                           div_origin = x; div_extent = w } :: !divider_lanes;
        go x y w1 h target1 target_h a;
        go (x + w1 + divider) y w2 h target2 target_h b
      end else begin
        let h1, divider, h2 = split_sizes h anim ratio in
        let target1, _, target2 = split_sizes target_h anim anim.target in
        divider_lanes := { div_anim = anim; div_horiz = false;
                           div_x = x; div_y = y + h1 - 5; div_w = w; div_h = 11;
                           div_origin = y; div_extent = h } :: !divider_lanes;
        go x y w h1 target_w target1 a;
        go x (y + h1 + divider) w h2 target_w target2 b
      end);
      if anim.closing_pane <> 0 then Hashtbl.remove pane_sizes anim.closing_pane
  in
  if t.zoomed_pane <> 0 then
    go 0 strip_height total_w total_h total_w total_h (Leaf t.zoomed_pane)
  else
    go 0 strip_height total_w total_h total_w total_h t.root

let lerp_rect p (x,y,w,h) (tx,ty,tw,th) =
  (* Interpolate edges, not independent extents, so adjacent cards share
     the same pixel throughout the transition. *)
  let lerp a b = a + int_of_float (Float.round (p *. float (b-a))) in
  let left = lerp x tx and top = lerp y ty in
  left,top, max 0 (lerp (x+w) (tx+tw)-left), max 0 (lerp (y+h) (ty+th)-top)

let layout_tiles m t =
  Hashtbl.clear strip_hit_rects;
  projected_offset := None;
  Hashtbl.clear column_hit_rects;
  projected_column := None;
  let transition = t.motion.transition in
  let strip = t.layout=Scroll && t.zoomed_pane=0 in
  if strip then begin
    let metrics = Some (fst !(m.dimensions),column_width m) in
    if t.motion.metrics<>None && t.motion.metrics<>metrics then reveal m t;
    t.motion.metrics <- metrics
  end;
  if not strip then compute_rects m t else begin
    Hashtbl.clear pane_rects; Hashtbl.clear pane_sizes; divider_lanes := []
  end;
  if strip || (transition<>None && t.zoomed_pane=0) then begin
    let cols = if strip then columns_of t.root else [] in
    let offset = if strip then Float.max 0. t.motion.offset.cur else 0. in
    projected_offset := Some offset;
    divider_lanes := [];
    (* On a strip -> tiled transition the arriving sidebar also has a
       moving clip. Its offscreen rows must not spill across sibling tiles,
       and the hit index must follow the painted frame, not its destination. *)
    (match transition,!projected_column with
     | Some tr,Some (bounds,dy) ->
       let w,h = !(m.dimensions) in
       projected_column := Some (lerp_rect (Float.max 0. (Float.min 1. tr.progress.cur))
         (0,strip_height,w,max 0 (h-strip_height)) bounds,dy)
     | _ -> ());
    let paint id fallback target hit =
      let x,y,w,h as frame = match transition with
        | None -> target
        | Some tr ->
          let src = Option.value ~default:fallback (Hashtbl.find_opt tr.source id) in
          lerp_rect (Float.max 0. (Float.min 1. tr.progress.cur)) src target in
      Hashtbl.replace pane_rects id (x-rounded offset,y,w,h);
      (match !projected_column with
       | Some (_,dy) when Hashtbl.mem column_hit_rects id ->
         Hashtbl.replace column_hit_rects id (x,y+rounded dy,w,h)
       | _ -> ());
      if hit then Hashtbl.replace strip_hit_rects id frame in
    if strip then begin
      let width = column_width m and height = max 0 (snd !(m.dimensions)-strip_height) in
      List.iteri (fun c stack ->
        let n = List.length stack in
        List.iteri (fun r id ->
          let x = c*width and y = strip_height + height*r/n in
          let h = height*(r+1)/n - height*r/n in
          Hashtbl.replace pane_sizes id (width,h);
          let start = if n=1 then x,y,0,h else x,y,width,0 in
          paint id start (x,y,width,h) (Some id<>t.landing)) stack) cols
    end else
      iter_panes (fun id -> Option.iter (fun rect -> paint id rect rect true)
                  (Hashtbl.find_opt pane_rects id)) t.root;
    Option.iter (fun tr -> List.iter (fun (id,column) ->
      Option.iter (fun ((x,y,w,h) as src) ->
        paint id src (if column then x,y,0,h else x,y,w,0) false)
        (Hashtbl.find_opt tr.source id)) t.exiting) transition
  end

let activate m =
  window_px := !(m.dimensions);
  presented_find_rect := None;
  let t = active_tab m in
  layout_tiles m t;
  let ww,wh = !window_px in
  let top = top_layer t.floating and slot = ref 0 in
  let count = List.fold_left (fun n p -> if p.minimized then n+1 else n) 0 t.floating in
  let rows = max 1 ((wh-strip_height-2) / 32) in
  let needed_across = max 1 ((count+rows-1) / rows) in
  let cap_w = max 1 (min 140 ((ww-8)/needed_across - 6)) in
  let across = max 1 ((ww - 8) / (cap_w+6)) in
  let panels = List.map (fun p ->
    if p.minimized then begin
      let i = !slot in incr slot;
      {id=p.pane; kind=Capsule; z=top+2; frame=(8+i mod across*(cap_w+6),
        max strip_height (wh-34-i/across*32), cap_w,26)}
    end else begin
      let x,y,w,h = panel_frame !window_px p in
      let frame = x,y+strip_height,w,h in
      Hashtbl.replace pane_rects p.pane frame;
      Hashtbl.replace pane_sizes p.pane (w,h);
      {id=p.pane; kind=Free; z=p.layer; frame}
    end) t.floating in
  panel_surfaces := Option.fold ~none:panels ~some:(fun id ->
    match Hashtbl.find_opt pane_rects id with
    | Some frame -> {id; kind=Landing; z=top+1; frame} :: panels | None -> panels) t.landing;
  latest_model := Some m

(* Layout is the source of truth during a native spring. Read only the
   mounted floating surfaces, by indexed identifier, before routing input;
   PTY sizing and model persistence continue to use target geometry. *)
let use_presented_panels lookup =
  if Option.exists (fun m -> m.find<>None) !latest_model then
    presented_find_rect := lookup "find-bar";
  panel_surfaces := List.map (fun s -> match lookup (surface_name s.id) with
    | None -> s
    | Some frame ->
      if s.kind<>Capsule then Hashtbl.replace pane_rects s.id frame;
      {s with frame}) !panel_surfaces

let tiled_divider_at x y =
  let xi, yi = int_of_float x, int_of_float y in
  List.find_opt (fun d ->
    xi >= d.div_x && xi < d.div_x + d.div_w && yi >= d.div_y && yi < d.div_y + d.div_h) !divider_lanes

let sync_sizes () =
  Hashtbl.iter (fun id (w,h) ->
    match Hashtbl.find_opt registry id with
    | Some rt when w > 0 && h > 0 ->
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
        rt.revision <- rt.revision + 1;
        rt.cw <- cell_w_px;
        rt.ch <- cell_h_px;
        if want_cols <> cols || want_rows <> rows then
          Session_client.resize rt.session ~cols:want_cols ~rows:want_rows
      end
    | _ -> ()) pane_sizes

(* ---------- per-frame pump ---------- *)

(* The quiet interval needs one timer wake, not a repaint every refresh.
   Use the packet clock: a late frame must not subtract time that elapsed
   before the most recent wheel event. *)
let service_pan_deadlines m ~now =
  let next = ref Float.infinity in
  let service motion axis = match motion.pan with
    | None -> ()
    | Some p when now < p.until -> next := min !next p.until
    | Some _ ->
      let axis = axis () in
      scroll_to motion axis (snap_origin motion axis);
      layout_dirty := true in
  List.iter (fun t ->
    service t.motion (fun () -> horizontal_axis m (List.length (columns_of t.root)));
    Option.iter (fun c -> service c.vertical (fun () -> vertical_axis m c)) t.column_scroll) m.tabs;
  !next

let animating m =
  let moving motion = motion.pan=None &&
    (motion.offset.cur<>motion.offset.target || motion.offset.vel<>0.) in
  List.exists (fun (t : tab) ->
      let rec go = function
        | Empty | Leaf _ -> false
        | Split (_, anim, a, b) ->
          anim.cur <> anim.target || anim.vel <> 0.0 || go a || go b
      in
      t.motion.transition<>None || moving t.motion ||
      Option.exists (fun c -> moving c.vertical) t.column_scroll || go t.root) m.tabs

(* critically-damped-ish spring: response ~0.28s, damping 0.8 — the
   mlrex motion signature. Stepped at the frame rate the driver already
   runs at. *)
let spring_tick dt anim collapse =
  if anim.cur <> anim.target || anim.vel <> 0.0 then begin
    (* Exact damped oscillator for k=180, c=22, unit mass. No Euler
       instability after a stall and the trajectory is independent of Hz. *)
    let decay = 11. and omega = sqrt 59. in
    let x = anim.cur -. anim.target and v = anim.vel in
    let envelope = exp (-.decay *. dt)
    and c = cos (omega *. dt) and s = sin (omega *. dt) /. omega in
    anim.cur <- anim.target +. envelope *. (x *. c +. (v +. decay *. x) *. s);
    anim.vel <- envelope *. (v *. c -. (decay *. v +. 180. *. x) *. s);
    let settled =
      if anim.closing_pane <> 0 && anim.px_extent > 0 then
        closing_extent anim.px_extent anim anim.cur = 0
      else Float.abs (anim.target -. anim.cur) < 0.004 && Float.abs anim.vel < 0.05 in
    if settled then begin
      anim.cur <- anim.target;
      anim.vel <- 0.0;
      if anim.closing_pane <> 0 then begin
        if anim_debug then Printf.eprintf "settle: collapse pane %d\n%!" anim.closing_pane;
        collapse anim.closing_pane;
        anim.closing_pane <- 0
      end
    end;
    true   (* still or was animating: caller must redraw *)
  end else false

let step_animations m ~dt =
  let slowmo = match Option.bind (Sys.getenv_opt "MLREX_SLOWMO") float_of_string_opt with
    | Some n when Float.is_finite n && n > 0. -> n | _ -> 1. in
  let dt = dt /. slowmo in
  let dirty = ref false in
  let collapsed = ref [] in
  let rec go = function
    | Empty | Leaf _ -> ()
    | Split (_, anim, a, b) ->
      if anim_debug && (anim.cur <> anim.target || anim.vel <> 0.0) then
        Printf.eprintf "anim cur=%.4f target=%.2f vel=%.4f dt=%.4f closing=%d\n%!" anim.cur anim.target anim.vel dt anim.closing_pane;
      if spring_tick dt anim (fun pane -> collapsed := pane :: !collapsed) then dirty := true;
      go a; go b
  in
  let step_viewport motion =
    let a = motion.offset in
    let before = a.cur -. a.target in
    if motion.pan=None && spring_tick dt a ignore then begin
      dirty := true;
      (* A scroll ends at the requested edge rather than exposing a sliver
         of empty strip on the spring's first overshoot. *)
      if before *. (a.cur -. a.target) <= 0. then (a.cur <- a.target; a.vel <- 0.)
    end in
  List.iter (fun (t : tab) ->
    go t.root;
    let motion = t.motion in
    step_viewport motion;
    Option.iter (fun c -> step_viewport c.vertical) t.column_scroll;
    Option.iter (fun tr ->
      ignore (spring_tick dt tr.progress ignore); dirty := true;
      if tr.progress.cur=tr.progress.target && tr.progress.vel=0. then begin
        motion.transition <- None;
        List.iter (fun (id,_) -> collapsed := id :: !collapsed) t.exiting
      end) motion.transition) m.tabs;
  !dirty, !collapsed

let rec pane_exists id = function
  | Empty -> false
  | Leaf x -> x = id
  | Split (_, _, a, b) -> pane_exists id a || pane_exists id b

let pane_title (rt : pane_rt) =
  if rt.title <> "" then rt.title else
  match local_cwd rt with "" -> "shell" | cwd -> Filename.basename cwd

let tab_label t =
  if t.custom_title <> "" then t.custom_title else
  match Hashtbl.find_opt registry t.focus with Some rt -> pane_title rt | None -> t.title

let notice_text limit s =
  let b = Buffer.create 64 in
  let rec loop i n =
    if i < String.length s && n > 0 then begin
      let d = String.get_utf_8_uchar s i in
      let u = Uchar.utf_decode_uchar d in
      let c = Uchar.to_int u in
      if c >= 0x20 && not (0x7f <= c && c <= 0x9f || 0x202a <= c && c <= 0x202e
        || 0x2066 <= c && c <= 0x2069) then Buffer.add_utf_8_uchar b u else Buffer.add_char b ' ';
      loop (i + Uchar.utf_decode_length d) (n-1)
    end in loop 0 limit; String.trim (Buffer.contents b)

let output_snippet rt =
  let total,_,rows = Mlterm.scrollbar rt.term and _,cy = Mlterm.cursor rt.term in
  let cols,_ = Mlterm.size rt.term in
  let rec previous y n =
    if y < 0 || n=0 then "Command completed" else
    let row = String.trim (Mlterm.screen_text rt.term 0 y (cols-1) y) in
    if row <> "" then row else previous (y-1) (n-1) in
  previous (total-rows+cy-1) 4

let on_output ~now ~background rt tab =
  let events, title, body = Mlterm.take_effects rt.term in
  if rt.running && now -. rt.last_output >= 8. then rt.quiet_command <- true;
  rt.last_output <- now;
  let notify message =
    if background && now -. rt.last_notice >= 30. then begin
      rt.last_notice <- now;
      !desktop.notify ("mlrex — " ^ notice_text 80 (tab_label tab)) (notice_text 180 (message ()))
    end in
  if title <> "" || body <> "" then notify (fun () ->
    if title = "" then body else if body = "" then title else title ^ ": " ^ body);
  String.iter (function
    | 'C' -> rt.running <- true; rt.quiet_command <- false
    | 'A' ->
      if rt.quiet_command then notify (fun () -> output_snippet rt);
      rt.running <- false; rt.quiet_command <- false
    | _ -> ()) events

let reap_sessions () =
  reap_children ();
  Session_client.reap ()

let pump_window ~now ~focused m =
  let total = ref 0 in
  let pump m current ti tb id =
    let rt = Hashtbl.find registry id in
    if rt.alive then begin
      Session_client.poll rt.session (fun ~replay ~reports data ->
        let bytes = Bytes.unsafe_of_string data in
        if reports then begin
          if Mlterm.write_reports rt.term bytes then
            Session_client.write rt.session (Bytes.unsafe_of_string (Mlterm.take_pty_out rt.term))
        end else Mlterm.write rt.term bytes;
        rt.revision <- rt.revision + 1;
        rt.title <- Mlterm.title rt.term;
        total := !total + String.length data;
        (* activity flag: output in a pane of an unfocused tab *)
        if not replay && ti <> m.active then tb.activity <- true;
        on_output ~now ~background:(not replay && (not current || ti <> m.active || tb.focus <> id)) rt tb);
      if rt.session.closed then begin
        rt.alive <- false;
        incr total
      end
    end in
  List.iteri (fun i tb -> iter_tab (pump m focused i tb) tb) m.tabs;
  !total

let arm_session_wakes arm =
  Hashtbl.iter (fun _ rt ->
    let s = rt.session in
    if not s.closed then arm s.fd (s.tx.pending > 0)) registry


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

let default_fg () = tone "#d8dae8" "#242631"
let default_bg () = tone "#1a1b26" "#fffefa"
let card_border () = tone "#2e3048" "#c7cad6"
let chrome_fg () = tone "#e8eaf2" "#272938"
let muted () = tone "#9a9db8" "#515970"
let subtle () = tone "#6a6d84" "#636877"
let panel () = tone "#1e2033" "#f6f7fb"
let accent_bg () = tone "#2e3252" "#d7ddef"
let focus_border () = tone "#3d4266" "#8c97bb"
let control_hover_bg () = tone "#ffffff18" "#27293814"

let blink_on = ref true

let runs_of_row ?highlights ?(cursor_x = -1) ?(sel = None) cells =
  let default_fg = default_fg () and default_bg = default_bg ()
  and sel_bg = tone "#3d5288" "#bccff6" in
  let runs = ref [] in
  let cur_text = Buffer.create 64 in
  let cur_key = ref ("", "", 0) and start = ref 0 and stop = ref 0 in
  (* Keep a cursor in plain trailing padding as one cell in both phases.
     A blink then changes its two colors, not the row's text node topology.
     Do not split shaped text, selected cells, or highlighted runs. *)
  let trailing_cursor =
    let rec padding i =
      i >= Array.length cells ||
      (let c : Mlterm.cell = cells.(i) in
       c.text = " " && c.wide = 0 && c.attrs = 0 &&
       c.fg_tag = 0 && c.bg_tag = 0 && padding (i + 1)) in
    cursor_x >= 0 && Option.is_none sel && Option.is_none highlights && padding cursor_x in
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
    let key = match highlights with
      | Some marks when x < Array.length marks && marks.(x) <> 0 ->
        (* Do not invert or dim the find highlight a second time. *)
        "#211c12", (if marks.(x) = 2 then "#ffb35c" else "#edda88"), c.attrs land (lnot (8 lor 32))
      | _ -> fg, bg, c.attrs in
    let isolated = span = 2 || (trailing_cursor && x = cursor_x) in
    if key <> !cur_key || isolated then flush ();
    if Buffer.length cur_text = 0 then start := x;
    cur_key := key;
    stop := x + span;
    Buffer.add_string cur_text (if c.wide = 3 then " " else c.text);
    if isolated then flush ()
    end
  ) cells;
  flush ();
  List.rev !runs

let row_view ?highlights ?(sel = None) ~font_size cells cell_h cursor_x =
  let runs = runs_of_row ?highlights ~cursor_x ~sel cells in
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
         ~font_family:font_families ~font_size:(string_of_int font_size) ~white_space:`nowrap [])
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
   compute ourselves. Priority below the strip: floating surfaces (top
   layer first), divider lanes, tiled panes. Menus and Find take priority. *)

let strip_h = float strip_height
let pill_start = 74
let pill_gap = 4
let close_width = 21
let plus_width = 30
let layout_width = 42
let page_button_width = 20

type pill = { index : int; left : int; width : int; label : string; activity : bool }
type strip = { pills : pill list; after : int; page : (int * int) option }
let tab_font = lazy (Lui_text.system ~size:12. ())
let measure_cache = Lui_text.Cache.create 128

(* The view and ALL pointer paths consume these same logical-point boxes.
   Integer prefix scaling distributes rounding errors rather than losing a
   pixel per pill. Once even minimum widths won't fit, page the strip. *)
let tab_strip m =
  let n = List.length m.tabs in
  let budget = max 0 (fst !window_px - pill_start - plus_width - layout_width - 4) in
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

type find_box = { left:int; top:int; width:int; height:int; button:int; counter:int }
let find_box f =
  Option.bind (Hashtbl.find_opt pane_rects f.owner) (fun (x,y,w,h) ->
    let width = min 346 (max 0 (w - 2 * inset)) in
    let box = {left = x + w - inset - width; top = y + inset + header_height; width;
     height = min 28 (max 0 (h - 2 * inset - header_height));
     button = min 25 (width / 6); counter = min 68 (width / 4)} in
    match !projected_column with
    | Some ((_,top,_,height),_) when Hashtbl.mem column_hit_rects f.owner &&
        (box.top<top || box.top+box.height>top+height) -> None
    | _ -> Some box)

let find_hit x y =
  Option.bind !latest_model (fun m -> Option.bind m.find (fun f ->
    Option.bind (find_box f) (fun b ->
      let b = match !presented_find_rect with Some (left,top,width,height) ->
        {b with left;top;width;height} | None -> b in
      let dx = int_of_float (floor x) - b.left in
      if dx < 0 || dx >= b.width || y < float b.top || y >= float (b.top+b.height)
      then None else
      Some (if dx < b.width - 3*b.button then None
        else if dx < b.width - 2*b.button then Some (Find_step true)
        else if dx < b.width - b.button then Some (Find_step false)
        else Some Find_close))))

let win_wheel ~now dx dy mods =
  let x, y = !mouse_xy in
  if find_hit x y <> None || Option.exists (fun m -> m.menu <> None || m.palette_open) !latest_model then [] else
  (* A diagonal gesture may briefly produce packets on only the other axis.
     Keep its existing pan alive without taking that axis from the grid. *)
  let pan = y>=float strip_height && surface_at x y=None &&
    Option.exists (fun m -> let t=active_tab m in t.layout=Scroll && t.zoomed_pane=0 &&
      (dx<>0. || (dy<>0. && t.motion.pan<>None))) !latest_model in
  let pan_y = not mods.shift && surface_at x y=None &&
    (match !projected_column,!latest_model with
     | Some (((_,top,_,height) as bounds),_),Some m when contains bounds x y ->
       let col = Option.get (active_tab m).column_scroll in
       let motion = col.vertical and axis = vertical_axis m col in
       (* A fully presented grid at rest owns the wheel if it has history.
          Partial cards, the header, and an in-flight gesture pan the strip.
          Shift always goes through the normal terminal scrollback path. *)
       let hovered = pane_at x y in
       (dy<>0. || (dx<>0. && motion.pan<>None)) &&
       axis.item * axis.count > height && Option.exists (Hashtbl.mem column_hit_rects) hovered &&
       not (motion.pan=None && motion.offset.cur=motion.offset.target && motion.offset.vel=0. &&
         Option.exists (fun id ->
           match Hashtbl.find_opt registry id,Hashtbl.find_opt pane_rects id with
           | Some rt,Some (_,py,_,h) when cell_at_pixel id rt x y<>None ->
             let total,_,visible = Mlterm.scrollbar rt.term in
             total>visible && py>=min top (top+height-h) && py<=max top (top+height-h)
           | _ -> false) hovered)
     | _ -> false) in
  let horizontal = if pan then 0. else dx in
  let terminal = with_pane x y (fun pid rt ->
    match cell_at_pixel pid rt x y with
    | None -> []
    | Some _ ->
      let rows, rem = wheel_steps rt.wheel_remainder (if pan_y then 0. else dy) in
      rt.wheel_remainder <- rem;
      if reporting rt mods then begin
        let horizontal, rem = wheel_steps rt.wheel_x_remainder horizontal in
        rt.wheel_x_remainder <- rem;
        for _ = 1 to abs rows do report_mouse pid rt x y mods 0 (if rows > 0 then 4 else 5) done;
        for _ = 1 to abs horizontal do report_mouse pid rt x y mods 0 (if horizontal > 0 then 7 else 6) done;
        []
      end else if rows <> 0 then begin
        (* SDL wheel-up is positive; Ghostty deltas increase toward newer rows. *)
        Mlterm.scroll_delta rt.term (-rows);
        [Pumped 1]
      end else []) in
  (* SDL3's Cocoa_HandleMouseWheel sends (-scrollingDeltaX, scrollingDeltaY)
     times 0.1 for precise wheels. Undo only its unit conversion, preserving
     the user's natural-scroll direction. SDL doesn't tag detents separately.
     Terminal row/report routing above intentionally stays in SDL units. *)
  let points d = {delta=d *. 10.; time=now} in
  if pan then Pan_strip (points dx) :: terminal
  else if pan_y then Pan_column (points (-.dy)) :: terminal else terminal

let pill_at strip x y =
  if y < 4. || y >= strip_h -. 4. then None else
  List.find_opt (fun (p : pill) -> x >= float p.left && x < float (p.left + p.width)) strip.pills

let over_close (p : pill) x = x >= float (p.left + p.width - close_width)
let paging_width strip = if strip.page = None then 0 else 2 * page_button_width
let over_plus strip x =
  let dx = int_of_float x - strip.after - paging_width strip in
  dx >= 0 && dx < plus_width

let over_layout strip x =
  let left = strip.after + paging_width strip + plus_width in
  x >= float left && x < float (left+layout_width)

let strip_hover strip x y =
  if y < 0. || y >= strip_h then -1, `None else
  match pill_at strip x y with
  | Some p -> p.index, (if over_close p x then `Close else `None)
  | None -> -1, (if over_plus strip x then `Plus else if over_layout strip x then `Layout else `None)

(* what is currently being dragged at window level *)
type win_drag =
  | Wd_none
  | Wd_float of int * int * int          (* pane and local grab point *)
  | Wd_divider of div_lane * float
  | Wd_report of int * int
  | Wd_tab of int * float   (* index, pointer-to-pill-center offset *)
  | Wd_window of float * float * float * float
let win_drag = ref Wd_none

let hover_header = ref (-1)
let hover_control = ref (-1)
let hover_capsule = ref (-1)
let hover_lane : anim option ref = ref None
type chrome_icon = [ `Close | `Dock | `Float | `Minimize | `Plus | `Split_down | `Split_right | `Zoom ]
let tiled_actions : (chrome_icon * action) array =
  [| `Float, Float_pane; `Split_right, Split_right; `Split_down, Split_down;
     `Zoom, Zoom_toggle; `Close, Close_pane |]
let float_actions = [| `Dock, Dock_pane; `Minimize, Minimize_pane; `Close, Close_pane |]
let is_floating id = List.exists (fun s -> s.id=id && s.kind=Free) !panel_surfaces
let header_actions id = if is_floating id then float_actions else tiled_actions
let control_width w actions = max 0 (min 21 ((w - 2 * inset - 12) / Array.length actions))

let header_at pid x y =
  match Hashtbl.find_opt pane_rects pid with
  | Some (px, py, w, _) when x >= float (px + inset) && x < float (px + w - inset)
    && y >= float (py + inset) && y < float (py + inset + header_height) ->
    let actions = header_actions pid in
    let width = control_width w actions in
    let dx = int_of_float x - (px + w - inset - Array.length actions * width) in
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
     "Select All", Some Select_all; "", None] @
    (if is_floating pid then ["Dock Pane", Some Dock_pane; "Minimize Pane", Some Minimize_pane]
     else ["Split Right", Some Split_right; "Split Down", Some Split_down; "Toggle Zoom", Some Zoom_toggle]) @
    ["Close Pane", Some Close_pane]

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

let center (p : pill) = float p.left +. float p.width /. 2.

let strip_press x y =
  let strip = current_strip () in
  match pill_at strip x y with
  | Some p ->
    if over_close p x then
      [Close_tab_at p.index]
    else begin
      win_drag := Wd_tab (p.index, center p -. x);
      [Select_tab p.index]
    end
  | None ->
    let dx = int_of_float x - strip.after in
    if dx >= 0 && dx < paging_width strip then begin
      match strip.page with
      | Some (prev, next) -> [Select_tab (if dx < page_button_width then prev else next)]
      | None -> []
    end else if over_plus strip x then [ New_tab ]
    else if over_layout strip x then [Toggle_layout]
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
  | None when Option.is_some (find_hit x y) ->
    if button = 1 then Option.to_list (Option.join (find_hit x y)) else []
  | None ->
  if y < strip_h then
    (match button, !latest_model with
     | 1, _ -> strip_press x y
     | 2, Some m ->
       let i = match pill_at (current_strip ()) x y with Some p -> p.index | None -> m.active in
       [menu_at (Tab_menu (List.nth m.tabs i).tab_id) x y]
     | _ -> [])
  else let surface = surface_at x y in match surface with
  | Some {id;kind=Capsule;_} -> if button=1 then [Restore_pane id] else []
  | _ -> (match (if surface = None then tiled_divider_at x y else None) with
    | Some d when button = 1 && d.div_anim.closing_pane = 0 ->
      if clicks = 2 then begin
        d.div_anim.target <- 0.5; d.div_anim.vel <- 0.; layout_dirty := true; [Pumped 1]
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
          | Some i when i >= 0 -> [Focus_pane pid; snd (header_actions pid).(i)]
          | Some _ when is_floating pid ->
            let px,py,_,_ = Hashtbl.find pane_rects pid in
            let x0 = int_of_float x and y0 = int_of_float y in
            win_drag := Wd_float (pid,x0-px,y0-py);
            [Focus_pane pid; Move_float (pid,px,py-strip_height)]
          | Some _ -> focus
          | None ->
            let uri = link_at pid rt x y mods in
            if uri <> "" then open_link uri else ignore (sel_press_window ~clicks x y);
            [Focus_pane pid; Pumped 1]
        end else focus))

let win_mouse_move x y ~mods =
  let old_x, old_y = !mouse_xy in
  mouse_xy := x, y;
  match active_menu () with
  | Some menu ->
    set_cursor "arrow";
    let entry = menu_hit menu x y in
    if entry = !hover_menu_row then [] else begin hover_menu_row := entry; [Tick] end
  | None when !win_drag = Wd_none && !sel_active_pane < 0 && find_hit x y <> None ->
    set_cursor (if Option.join (find_hit x y) = None then "ibeam" else "hand"); []
  | None ->
  (* Share hits only within this event. Across events a panel spring, resize,
     tab switch or scroll may have changed the geometry under the pointer. *)
  let strip = lazy (current_strip ()) in
  let strip_hit = if y < strip_h then strip_hover (Lazy.force strip) x y else -1, `None in
  let strip_changed = (old_y < strip_h || y < strip_h) &&
    strip_hover (Lazy.force strip) old_x old_y <> strip_hit in
  let surface = surface_at x y in
  let capsule = match surface with Some {id;kind=Capsule;_} -> id | _ -> -1 in
  let pane = pane_below surface x y in
  let pid, control = match pane with
    | Some pid -> (match header_at pid x y with Some i -> pid, i | None -> -1, -1)
    | None -> -1, -1 in
  let lane = match !win_drag with Wd_divider (d, _) -> Some d
    | Wd_none when !sel_active_pane < 0 && surface = None -> tiled_divider_at x y | _ -> None in
  let anim = Option.map (fun d -> d.div_anim) lane in
  let lane_changed = match anim, !hover_lane with
    | Some a, Some b -> a != b | None, None -> false | _ -> true in
  let hover_dirty = strip_changed || capsule <> !hover_capsule ||
    pid <> !hover_header || control <> !hover_control || lane_changed in
  hover_capsule := capsule; hover_header := pid; hover_control := control; hover_lane := anim;
  let shape = match lane with
    | Some d -> if d.div_horiz then "resize-x" else "resize-y"
    | None when control >= 0 || capsule >= 0 || snd strip_hit <> `None -> "hand"
    | None when y < strip_h || pid >= 0 -> "arrow"
    | None ->
      (match pane with
       | Some id ->
         (match Hashtbl.find_opt registry id with
          | Some rt when link_at id rt x y mods <> "" && not (reporting rt mods) -> "hand"
          | _ -> "ibeam")
       | None -> "arrow") in
  set_cursor shape;
  let acts = ref [] in
  (match !win_drag with
   | Wd_float (pid,dx,dy) ->
     acts := [Move_float (pid,int_of_float x-dx,int_of_float y-dy-strip_height)]
   | Wd_report (pid, button) ->
     Option.iter (fun rt -> report_mouse pid rt x y mods 2 button) (Hashtbl.find_opt registry pid)
   | Wd_divider (d, grab_offset) ->
     let pos = if d.div_horiz then x else y in
     let ext = max 1 (d.div_extent - divider_width) in
     let ratio = Float.min 0.9 (Float.max 0.1 ((pos -. float d.div_origin +. grab_offset) /. float ext)) in
     d.div_anim.cur <- ratio;
     d.div_anim.target <- ratio;
     layout_dirty := true;
     d.div_anim.vel <- 0.0;
     acts := [ Pumped 1 ]
   | Wd_tab (i, offset) ->
     let pos = x +. offset in
     let j = List.fold_left (fun j p ->
       if p.index > i && pos >= center p then max j p.index
       else if p.index < i && pos <= center p then min j p.index else j)
       i (Lazy.force strip).pills in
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
       Option.iter (fun pid -> Option.iter (fun rt ->
         if reporting rt mods && cell_at_pixel pid rt x y <> None then
           report_mouse pid rt x y mods 2 0) (Hashtbl.find_opt registry pid)) pane);
  let acts = if hover_dirty then Pumped 1 :: !acts else !acts in
  acts

let win_mouse_up x y ~button ~mods =
  (* Button packets carry their own position. Finish a local direct
     manipulation there even if no separate motion packet preceded it.
     A tracking terminal gets the real release, not an invented motion. *)
  let finish = button = 1 && (x,y) <> !mouse_xy &&
    (match !win_drag with Wd_tab _ | Wd_divider _ -> true
     | Wd_none -> !sel_active_pane >= 0 | _ -> false) in
  let acts = ref (if finish then win_mouse_move x y ~mods else []) in
  mouse_xy := x, y;
  (match !win_drag with
   | Wd_float (pid,dx,dy) when button=1 ->
     win_drag := Wd_none;
     acts := [Move_float (pid,int_of_float x-dx,int_of_float y-dy-strip_height)]
   | Wd_float _ -> ()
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

(* The positioned-overlay release admits Shadow on columns in the protocol,
   but does not expose a column ~shadow label. Keep the existing card chrome. *)
let with_shadow value child = custom (fun ctx parent ->
  let node = mount ctx ?parent child in
  Lui_ui.string_property ctx node Shadow value; node)

let clip_overflow child = custom (fun ctx parent ->
  let node = mount ctx ?parent child in
  Lui_ui.string_property ctx node Overflow "hidden"; node)

(* One-point keylines on small window silhouettes, independent of shell font
   and symbol-font fallback. Keep the square highlight inside the input slot:
   the air between adjacent buttons is not a dead zone for pointer input. *)
let chrome_icon ?(width=13) ink =
  (* In a narrow split the router compresses all slots equally. Scale the
     silhouette, but never make a drawn line thinner than one point. *)
  let scale n = (n * min width 13 + 6) / 13 in
  let length n = max 1 (scale n) in
  let rule w h = row ~width:(length w) ~height:(length h) ~background:ink [] in
  let window ?(main=`center) w h children =
    row ~width:(length w) ~height:(length h) ~main ~cross:`center ~border_width:1 ~border_color:ink
      ~corner_radius:2 children in
  let drawing w h layers =
    let w = length w and h = length h in
    overlay ~width:w ~height:h (row ~width:w ~height:h [] :: layers) in
  let at x y = overlay_child ~x:(float (scale x)) ~y:(float (scale y)) in
  function
  | `Split_right -> window 13 11 [rule 1 9]
  | `Split_down -> window 13 11 [rule 11 1]
  | `Float ->
    drawing 13 11 [at 0 3 (rule 1 8); at 0 10 (rule 10 1); at 3 0 (window 10 8 [])]
  | `Dock -> window ~main:`end_ 13 11 [row ~width:(length 5) ~height:(length 5) ~margin_right:1
      ~margin_top:(scale 2) ~corner_radius:1 ~background:ink []]
  | `Zoom -> drawing 11 11 [
      at 0 0 (rule 4 1); at 0 0 (rule 1 4); at 7 0 (rule 4 1); at 10 0 (rule 1 4);
      at 0 7 (rule 1 4); at 0 10 (rule 4 1); at 7 10 (rule 4 1); at 10 7 (rule 1 4)]
  | `Minimize -> rule 9 1
  | `Close -> text ~value:"×" ~font_size:(string_of_int (length 17)) ~font_weight:300
      ~text_alignment:`center ~white_space:`nowrap ~margin_bottom:3 ~foreground:ink []
  | `Plus -> drawing 11 11 [at 0 5 (rule 11 1); at 5 0 (rule 1 11)]

let chrome_control ~width ~hover icon =
  let side = min width 19 in
  row ~width ~height:19 ~main:`center ~cross:`center [
    row ~width:side ~height:19 ~main:`center ~cross:`center ~corner_radius:5
      ?background:(if hover then Some (control_hover_bg ()) else None)
      [chrome_icon ~width (if hover then chrome_fg () else muted ()) icon]]

let pane_view _send ~font_size ~find ~marked ?(zoomed = false) ?(floating=false) pane_id focused =
  match Hashtbl.find_opt registry pane_id with
  | None -> column ~grow:1. []
  | Some rt ->
    let cx, cursor_row, top = viewport_cursor rt in
    let cols_n, nrows = Mlterm.size rt.term in
    let cell_w, cell_h_px, _cell_w_px = metrics_for_font font_size in
    let marks = match find with
      | Some f when f.owner = pane_id && Array.length f.ranges > 0 ->
        let marks = Array.make_matrix nrows cols_n 0 in
        for i = 0 to Array.length f.ranges / 5 - 1 do
          let k = 5*i and r = f.ranges in
          let sy = r.(k+1) and ey = r.(k+3) in
          for y = max top sy to min (top+nrows-1) ey do
            let first = if y = sy then r.(k) else 0
            and last = if y = ey then r.(k+2) else cols_n-1 in
            for x = max 0 first to min (cols_n-1) last do
              marks.(y-top).(x) <- max marks.(y-top).(x) (1 + r.(k+4))
            done
          done
        done; Some marks
      | _ -> None in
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
      row_view ?highlights:(Option.map (fun m -> m.(y)) marks)
        ~sel:row_sel ~font_size cells cell_h_px (if y = cursor_row && focused && rt.alive then cx else -1))
    in
    let w = match Hashtbl.find_opt pane_rects pane_id with Some (_, _, w, _) -> w | None -> 0 in
    let inner = max 0 (w - 2 * inset) in
    let actions = if floating then float_actions else tiled_actions in
    let button_w = control_width w actions in
    let controls =
      if (not floating && !hover_header <> pane_id) || button_w = 0 then [] else
      Array.to_list (Array.mapi (fun i (icon, _) ->
        chrome_control ~width:button_w ~hover:(!hover_header=pane_id && i = !hover_control) icon) actions)
    in
    let id part = Printf.sprintf "pane-%d-%s" pane_id part in
    let header = row ~accessibility_identifier:(id "header") ~height:header_height ~shrink:0. ~cross:`center
      ([row ~width:6 ~height:6 ~corner_radius:3 ~margin_right:6
          ~background:(if rt.alive then tone "#77b89a" "#388162" else subtle ()) [];
        text ~value:(pane_title rt) ~width:(max 0 (inner - 12 - List.length controls * button_w))
          ~font_size:"11" ~foreground:(muted ()) ~truncate:true ~white_space:`nowrap []] @ controls)
    in
    let body = column ~accessibility_identifier:(id "grid") ~grow:1. rows |> clip_overflow in
    let body = if marked = "" || not focused || not rt.alive ||
                  cursor_row < 0 || cursor_row >= nrows then body else
      let x = cell_boundary cell_w cx in
      overlay ~grow:1. [body;
        overlay_child ~x:(float x) ~y:(float (cursor_row * cell_h_px))
          (text ~value:marked ~accessibility_identifier:"ime-preedit"
             ~height:cell_h_px ~max_width:(max 1 (cell_boundary cell_w cols_n - x))
             ~font_size:(string_of_int font_size) ~font_family:font_families
             ~background:(default_bg ()) ~foreground:(default_fg ())
             ~text_decoration:"underline" ~white_space:`nowrap ~truncate:true [])] in
    let body = if rt.alive then body else
      overlay ~grow:1. [body; column ~grow:1. ~main:`center ~cross:`center
        [text ~accessibility_identifier:(id "exited") ~value:"[process exited — press any key to close]" ~font_size:"12"
           ~text_alignment:`center ~padding:5 ~foreground:(chrome_fg ()) ~background:(card_border ()) []]] in
    column ~grow:1. ~margin:card_margin
      ~background:(if focused then default_bg () else tone "#14151f" "#f6f6f2")
      ~corner_radius:8
      ~border_color:(if zoomed then "#6878e8" else if focused then focus_border () else card_border ())
      ~border_width:1
      ~padding:card_padding
      [header; body] |> with_shadow "0 10 30 0 #000000cc"

let positioned_card send ~font_size ~find ~marked ~origin:(left,top) focus id (x,y,width,height) =
  overlay_child ~x:(float x -. left) ~y:(float y -. top) ~clamp_to_overlay:false
    (column ~key:("tile-"^string_of_int id) ~width ~height
      [pane_view send ~font_size ~find ~marked id (id=focus)] |> clip_overflow)

let column_view send ~font_size ~find ~marked ~landing focus col (((left,top,_,_) as bounds),dy) =
  let cards = List.filter_map (fun id ->
    let frame = Hashtbl.find pane_rects id in
    if landing=Some id || not (intersects bounds frame) then None else
    Some (positioned_card send ~font_size ~find ~marked ~origin:(float left,float top +. subpixel dy)
      focus id frame)) col.rows in
  overlay ~grow:1. (column ~grow:1. [] :: cards) |> clip_overflow

(* The split tree lays out recursively using the same divider and ratio
   rounding as the hit-test/PTY rectangles. *)
let rec node_view send ~font_size ~find ~marked ~landing ~col_scroll ~w ~h focus_id node =
  match col_scroll,!projected_column with
  | Some col,Some projection when node==col.branch ->
    column_view send ~font_size ~find ~marked ~landing focus_id col projection
  | _ -> match node with
  | Empty -> column ~grow:1. []
  | Leaf id when landing=Some id -> column ~grow:1. []
  | Leaf id -> pane_view send ~font_size ~find ~marked id (id = focus_id)
  | Split (horizontal, anim, a, b) ->
    let first, divider_size, second = split_sizes (if horizontal then w else h) anim anim.cur in
    let child extent branch =
      let view = node_view send ~font_size ~find ~marked ~landing ~col_scroll ~w:(if horizontal then extent else w)
        ~h:(if horizontal then h else extent) focus_id branch in
      let slot = if horizontal then column ~width:extent [view] else column ~height:extent [view] in
      match branch with
      | Leaf id when id = anim.closing_pane -> clip_overflow slot
      | _ -> slot in
    let va = child first a and vb = child second b in
    let active = anim.closing_pane = 0 && Option.exists (fun a -> a == anim) !hover_lane in
    let divider =
      if horizontal then column ~width:divider_size ~main:`center
        (if active then [row ~height:36 ~background:"#6878ae" ~corner_radius:1 []] else [])
      else row ~height:divider_size ~main:`center
        (if active then [row ~width:36 ~background:"#6878ae" ~corner_radius:1 []] else [])
    in
    if horizontal then row ~grow:1. [va; divider; vb]
    else column ~grow:1. [va; divider; vb]

(* Tab strip: a row of tab buttons. *)
let strip_view m send : t =
  let strip = tab_strip m in
  (* Adding, closing or renaming a tab can move the plus and close slots
     underneath a stationary pointer. Hit-test the layout being drawn. *)
  let x, y = !mouse_xy in
  let hovered, action = strip_hover strip x y in
  let tabs = List.map (fun p ->
    let cur = p.index = m.active in
    row ~accessibility_identifier:("tab-" ^ string_of_int (p.index + 1))
        ~cross:`center ~width:p.width ~height:26 ~shrink:0.
        ~background:(if cur then accent_bg () else "#00000000")
        ~corner_radius:7 ~margin_right:pill_gap
        [ text ~value:(if p.activity then "●" else "") ~width:(if p.activity then 10 else 0)
            ~foreground:"#5c9dff" ~font_size:"9" ~white_space:`nowrap [];
          text ~value:p.label ~width:(p.width - close_width - (if p.activity then 10 else 0))
            ~foreground:(if cur then chrome_fg () else subtle ())
            ~font_size:"12" ~padding_horizontal:9 ~white_space:`nowrap
            ~text_alignment:`center
            ~truncate:true [];
          (if hovered = p.index then
             chrome_control ~width:close_width ~hover:(action = `Close) `Close
           else row ~width:close_width []) ]) strip.pills
  in
  let btn width value = text ~value ~width ~text_alignment:`center ~foreground:(muted ())
    ~font_size:"15" ~white_space:`nowrap [] in
  let paging = if strip.page = None then [] else [btn page_button_width "‹"; btn page_button_width "›"] in
  let used = strip.after + List.length paging * page_button_width + plus_width + layout_width in
  let label = layout_name (active_tab m).layout in
  let layout = button ~accessibility_identifier:"layout-indicator" ~width:layout_width ~height:22
    ~label:("Toggle layout: "^label) ~text:(if (active_tab m).layout=Tile then "Tiled" else "Strip")
    ~tooltip:"Toggle Layout (Ctrl-Shift-L)" ~padding:0 ~foreground:(if action=`Layout then chrome_fg () else muted ())
    ~background:(if action=`Layout then control_hover_bg () else "#00000000")
    ~on_press:(fun () -> ignore (send Toggle_layout)) [] in
  let badge = if (active_tab m).zoomed_pane <> 0 && used + 50 < fst !window_px then
    [row ~grow:1. []; text ~value:"ZOOM" ~foreground:"#7f8cff" ~font_size:"10" ~width:45 []] else [] in
  row ~height:strip_height ~cross:`center ~shrink:0. ~padding_horizontal:4
    (row ~width:(pill_start - 4) [] :: tabs @ paging @
      [chrome_control ~width:plus_width ~hover:(action = `Plus) `Plus; layout] @ badge)

let palette_view m send : t list =
  if not m.palette_open then []
  else
    let matches = if m.palette_rename then [] else List.filter (fun c -> fuzzy_match m.palette_query c.cmd_name) commands in
    let rows = List.mapi (fun i c ->
      let hint = if (active_tab m).layout=Scroll &&
        List.mem c.cmd_tag ["splitleft";"splitup";"movetableft";"movetabright"]
        then "" else c.cmd_hint in
      row ~accessibility_identifier:("palette-" ^ c.cmd_tag)
        ~height:30 ~shrink:0. ~cross:`center ~gap:8 ~padding_horizontal:12
        ~background:(if i = 0 then accent_bg () else "#00000000")
        ~corner_radius:5
        ~on_pointer_down:(fun _ -> ignore (send (Palette_run c.cmd_tag)))
        [ text ~value:c.cmd_name ~foreground:(chrome_fg ()) ~font_size:"13"
            ~grow:1. ~min_width:0 ~white_space:`nowrap ~truncate:true [];
          text ~value:hint ~foreground:(subtle ()) ~font_size:"11" ~white_space:`nowrap [] ])
      matches
    in
    let w, h = !(m.dimensions) in
    let available = max 0 (h - strip_height) in
    let margin_top = min 60 (available / 4) in
    [ row ~grow:1. ~main:`center ~cross:`start
        [ column ~width:(min 420 (max 0 (w - 16))) ~margin_top
            ~max_height:(min 400 (max 0 (available - margin_top - 8)))
            ~background:(panel ()) ~corner_radius:10 ~border_width:1 ~border_color:(focus_border ())
            ~padding:6
            [ row ~height:32 ~shrink:0. ~cross:`center ~padding_horizontal:10
                 [ text ~accessibility_identifier:"palette-prompt" ~value:(if m.palette_query <> "" then m.palette_query
                                 else if m.palette_rename then "New tab title…" else "Type a command…")
                     ~foreground:(if m.palette_query = "" then subtle () else chrome_fg ())
                     ~font_size:"13" ~min_width:0 ~truncate:true ~white_space:`nowrap [] ];
              scroll ~key:m.palette_query ~accessibility_identifier:"palette-results" ~gap:2 rows ] ] ]

let context_view menu =
  let x, y, height, entries = menu_layout menu in
  let mx, my = !mouse_xy in
  let hit = menu_hit menu mx my in
  row ~cross:`start [
    column ~accessibility_identifier:"context-menu" ~width:menu_width ~height ~margin_left:x ~margin_top:y
      ~padding:(menu_inset - 1) ~background:(panel ()) ~border_width:1
      ~border_color:(focus_border ()) ~corner_radius:7
      (List.map (fun ((label, action) as entry) ->
        if label = "" then column ~height:(menu_row_height entry) ~main:`center
          [row ~height:1 ~background:(card_border ()) []]
        else row ~height:(menu_row_height entry) ~cross:`center ~padding_horizontal:7
          ~background:(if hit = Some entry && action <> None then accent_bg () else "#00000000")
          ~corner_radius:4 [text ~value:label ~font_size:"12"
            ~foreground:(if action = None then subtle () else chrome_fg ()) []]) entries)
      |> with_shadow "0 5 14 0 #00000099"]

let find_view send f b =
  let lbl name width value = text ~value ~accessibility_identifier:name ~width ~height:b.height
    ~text_alignment:`center ~foreground:(chrome_fg ()) ~font_size:"12" ~white_space:`nowrap [] in
  let control id label text action = button ~accessibility_identifier:id ~label ~text
    ~width:b.button ~height:b.height ~padding:0 ~foreground:(chrome_fg ()) ~background:(panel ())
    ~on_press:(fun () -> ignore (send action)) [] in
  row ~cross:`start [row ~accessibility_identifier:"find-bar" ~margin_left:b.left ~margin_top:b.top
    ~width:b.width ~height:b.height ~cross:`center ~background:(panel ()) ~corner_radius:5
    [text_field ~accessibility_identifier:"find-input" ~label:"Find in terminal" ~placeholder:"Find…"
       ~text:f.query ~on_input:(fun q -> ignore (send (Find_query q))) ~foreground:(chrome_fg ())
       ~background:(if f.select_all && f.query <> "" then focus_border () else accent_bg ())
       ~width:(b.width - b.counter - 3*b.button) ~height:b.height [];
     lbl "find-count" b.counter (Printf.sprintf "%d/%d"
       (if f.index < 0 then 0 else f.count - f.index) f.count);
     control "find-previous" "Previous match" "↑" (Find_step true);
     control "find-next" "Next match" "↓" (Find_step false);
     control "find-close" "Close Find" "×" Find_close]]

let panel_motion = {Lui_motion.spatial_default with channels=[Position]}

let surface_view m send ~marked s =
  let x,y,w,h = s.frame in
  let name = surface_name s.id in
  let motion = match !win_drag with Wd_float (id,_,_) when id=s.id -> None | _ -> Some panel_motion in
  let child = match s.kind with
    | Capsule ->
      let title = Option.fold ~none:"shell" ~some:pane_title (Hashtbl.find_opt registry s.id) in
      let hover = !hover_capsule = s.id in
      let ink = if hover then chrome_fg () else muted () in
      column ~key:name ~accessibility_identifier:name ~width:w ~height:h ~main:`center
        ~background:(if hover then accent_bg () else panel ()) ~border_width:1
        ~border_color:(card_border ()) ~corner_radius:13
        [row ~cross:`center ~gap:7 ~padding_horizontal:9
           ((if w >= 55 then [chrome_icon ink `Float] else []) @
            [text ~value:title ~foreground:ink ~font_size:"12" ~truncate:true ~white_space:`nowrap []])]
    | Free | Landing ->
      column ~key:name ~accessibility_identifier:name ~width:w ~height:h
        [pane_view send ~font_size:m.font_size ~find:m.find ~marked ~floating:(s.kind=Free)
           s.id (s.id=(active_tab m).focus)] in
  overlay_child ~x:(float x) ~y:(float (y-strip_height)) ~layer:s.z
    ~clamp_to_overlay:(s.kind=Capsule) ?motion child

(* Only mount cards intersecting the viewport. Offscreen PTYs keep their
   final grid size and keep draining normally; panning never reflows them. *)
let positioned_tiles m send t marked =
  let cards = ref [] and w,h = !(m.dimensions) in
  let bounds = 0,strip_height,w,max 0 (h-strip_height) in
  let dx = subpixel (Option.value ~default:0. !projected_offset) in
  let clipped_text = ref false in
  let card id = match Hashtbl.find_opt pane_rects id with
    | Some ((x,_,width,_) as frame) when Some id<>t.landing && intersects bounds frame &&
                                         not (Hashtbl.mem column_hit_rects id) ->
      let cut = dx -. float x in
      if t.layout=Scroll && cut > float inset && cut < float (width-inset) then clipped_text := true;
      cards := positioned_card send ~font_size:m.font_size ~find:m.find ~marked
        ~origin:(dx,float strip_height) t.focus id frame :: !cards
    | _ -> () in
  iter_panes card t.root; List.iter (fun (id,_) -> card id) t.exiting;
  (match t.column_scroll,!projected_column with
   | Some col,Some (((x,y,width,height),_) as projection) ->
     let rows = column_view send ~font_size:m.font_size ~find:m.find ~marked ~landing:t.landing t.focus col projection in
     cards := overlay_child ~x:(float x) ~y:(float (y-strip_height)) ~clamp_to_overlay:false
       (column ~width ~height [rows]) :: !cards
   | _ -> ());
  (* Soften glyphs that cross the window edge without moving the grid or
     changing its hit coordinates. This layer stays below floating panels. *)
  let edge = if not !clipped_text then [] else
    [overlay_child ~x:0. ~y:0. (row ~accessibility_identifier:"strip-left-fade"
      ~width:(min w 12) ~height:(h-strip_height) ~background:(tone
        "linear-gradient(90deg, #14151f, #14151f00)"
        "linear-gradient(90deg, #f6f6f2, #f6f6f200)") [])] in
  overlay ~grow:1. (column ~grow:1. [] :: List.rev_append !cards edge) |> clip_overflow

(* A painted position indicator, not a scrollbar widget: the window router
   continues to hit the underlying pane. Coordinates are local to content,
   including when the scrolling column is nested inside another split. *)
let viewport_indicator m t =
  let thumb ~vertical (x,y,w,h) extent offset =
    let view, cross = if vertical then h,w else w,h in
    let inset = 2 and thickness = 4 in
    let track = view - 2*inset in
    if extent <= view || track <= 0 || cross < thickness + inset then [] else
    let length = min track (max 12 (rounded (float track *. float view /. float extent))) in
    let progress = Float.max 0. (Float.min 1. (offset /. float (extent-view))) in
    let along = float inset +. progress *. float (track-length) in
    let across = float (cross-inset-thickness) in
    let dx,dy,width,height,name = if vertical
      then across,along,thickness,length,"column-scroll-indicator"
      else along,across,length,thickness,"strip-scroll-indicator" in
    [overlay_child ~x:(float x +. dx) ~y:(float (y-strip_height) +. dy)
       (row ~accessibility_identifier:name ~width ~height ~corner_radius:2
         ~background:(tone "#bbc0d5aa" "#50566baa") [])] in
  if t.zoomed_pane<>0 then [] else
  match t.layout,t.column_scroll,!projected_column with
  | Scroll,_,_ ->
    let w,h = !(m.dimensions) in
    let axis = horizontal_axis m (List.length (columns_of t.root)) in
    thumb ~vertical:false (0,strip_height,w,h-strip_height) (axis.count*axis.item) t.motion.offset.cur
  | Tile,Some col,Some (clip,offset) ->
    let axis = vertical_axis m col in
    thumb ~vertical:true clip (axis.count*axis.item) offset
  | _ -> []

let view _ctx model_s send : t =
  column ~grow:1.
    [ reactive
        (fun m ->
           activate m;
           let t = active_tab m in
           let marked = match m.preedit with
             | Some ((`Pane _ as owner), text) when owner = text_target m -> text
             | _ -> "" in
           let w, h = !window_px in
           let content =
             if t.zoomed_pane <> 0 && pane_exists t.zoomed_pane t.root then
               pane_view send ~font_size:m.font_size ~find:m.find ~marked ~zoomed:true t.zoomed_pane (t.focus=t.zoomed_pane)
             else if t.layout=Scroll || t.motion.transition<>None then positioned_tiles m send t marked
             else
               node_view send ~font_size:m.font_size ~find:m.find ~marked ~landing:t.landing ~col_scroll:t.column_scroll
                 ~w ~h:(max 0 (h - strip_height)) t.focus t.root
           in
           let surfaces = List.sort (fun a b -> compare a.id b.id) !panel_surfaces in
           let palette_layer = top_layer t.floating+3 in
           let overlays = List.map (overlay_child ~layer:palette_layer) (palette_view m send) in
           let base = column ~grow:1. ~background:(tone "linear-gradient(165deg, #20243f, #0b0c16)"
             "linear-gradient(165deg, #e9ecf7, #d8dce7)")
             [ strip_view m send;
               overlay ~grow:1.
                 (content :: viewport_indicator m t @ List.map (surface_view m send ~marked) surfaces @ overlays) ] in
           let find = Option.bind m.find (fun f -> Option.map (find_view send f) (find_box f)) in
           overlay ~grow:1. (base :: Option.to_list find @ Option.to_list (Option.map context_view m.menu)))
        model_s ]

let update model action =
  activate model;
  let m = update_inner model action in
  if m.tabs != model.tabs || m.active <> model.active then layout_dirty := true;
  let old = active_tab model and t = active_tab m in
  (* Capture exactly what was painted, including an interrupted transition.
     Scroll snapshots are in strip coordinates, so viewport and structural
     motion compose rather than fighting over the x position of each card. *)
  let needs_transition old = old.layout<>t.layout || (t.layout=Scroll && old.root!=t.root) in
  let previous = if old.tab_id=t.tab_id then
    (if needs_transition old then Some old else None)
    else List.find_mapi (fun i old ->
      if old.tab_id=t.tab_id && needs_transition old then begin
        (* Undo may reactivate a different tab. Its geometry, not the tab
           that issued Undo, supplies the insertion's starting frame. *)
        activate {model with active=i};
        Some old
      end else None) model.tabs in
  Option.iter (fun old ->
    let source = Hashtbl.create (Hashtbl.length pane_rects) in
    (* The old frames are in window coordinates. Express them relative to
       the new viewport (which may have been rebased on detach), so the
       first structural spring sample still paints exactly those frames. *)
    let offset = if t.layout=Scroll && t.zoomed_pane=0 then rounded t.motion.offset.cur else 0 in
    let save id = Option.iter (fun (x,y,w,h) -> Hashtbl.replace source id (x+offset,y,w,h))
      (Hashtbl.find_opt pane_rects id) in
    iter_panes save old.root; List.iter (fun (id,_) -> save id) old.exiting;
    let progress = spring 0. in progress.target <- 1.;
    t.motion.transition <- Some {source;progress}) previous;
  activate m;
  sync_sizes ();
  let m = match m.find with
    | Some f when t.focus <> f.owner || m.palette_open -> {m with find=None}
    | Some f ->
      Option.iter (fun rt ->
        let _,top,_ = Mlterm.scrollbar rt.term in
        let key = Some (rt.revision,top) in
        if f.snapshot_key <> key then begin
          let i,n,r = search_snapshot rt.term f.handle in
          f.index <- i; f.count <- n; f.ranges <- r; f.snapshot_key <- key
        end) (active_pane_rt m); m
    | None -> m in
  latest_model := Some m;
  m

let create backend initial =
  activate initial;
  sync_sizes ();
  latest_model := Some initial;
  Lui_app.create backend initial update view

let inject_input_debug bytes =
  match !latest_model with
  | Some m ->
    Printf.eprintf "inject write len=%d\n%!" (String.length bytes);
    ignore (write_to_focused m (Bytes.of_string bytes))
  | None -> Printf.eprintf "inject: no model\n%!"

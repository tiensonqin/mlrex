(* SDL window driver: creates the renderer ladder (Metal > GL 3.3
   core > CPU blit > no-op loop renderer), wires each window into its
   own Lui_host + Lui_app surface, routes SDL events to the right
   window by SDL windowID, and presents frames per window.

   Multi-window model (see Lui_window.Multi for the rationale): each
   top-level window is an independent surface — its own host, app,
   interaction state, renderer and a11y tree. The registry below maps
   SDL windowID -> surface; events that carry a windowID dispatch
   there, global events (quit, display hotplug) apply process-wide.
   A window crossing monitors or a display change re-queries that
   window's drawable size, recomputes the backing scale and marks the
   surface dirty so the next frame re-lays out.

   Flags: --server, or --restore --width N --height N --headless N
   --windows N --drop-file PATH. *)

open Lui_window

module Sdl = Lui_sdl3

let log fmt = Printf.printf (fmt ^^ "\n%!")
let warn fmt = Printf.eprintf (fmt ^^ "\n%!")

let sdl_ok = function
  | Ok v -> v
  | Error (`Msg m) -> failwith ("SDL: " ^ m)

let frame_stats = Sys.getenv_opt "LUI_FRAME_STATS" = Some "1"
let mouse_stats = Sys.getenv_opt "MLREX_MOUSE_STATS" = Some "1"

let perf_s () =
  Int64.to_float (Sdl.get_performance_counter ())
  /. Int64.to_float (Sdl.get_performance_frequency ())

let profile_layout_ms = ref 0.
let profile_encode_ms = ref 0.

module Profiled_layout = struct
  include Lui_layout
  let sync ?scale ?measure ?text_flow ?image_measure ?hidden ?ctx_anchor ?vport ?anchor_shift ~width ~height t store =
    if not frame_stats then
      Lui_layout.sync ?scale ?measure ?text_flow ?image_measure ?hidden ?ctx_anchor ?vport ?anchor_shift ~width ~height t store
    else begin
      let start = perf_s () in
      Lui_layout.sync ?scale ?measure ?text_flow ?image_measure ?hidden ?ctx_anchor ?vport ?anchor_shift ~width ~height t store;
      profile_layout_ms := !profile_layout_ms +. (perf_s () -. start) *. 1000.
    end
end

let mods_of_keymod km =
  Input.
    { ctrl = km land Sdl.Kmod.ctrl <> 0;
      shift = km land Sdl.Kmod.shift <> 0;
      alt = km land Sdl.Kmod.alt <> 0;
      meta = km land Sdl.Kmod.gui <> 0 }

let terminal_mods (m : Input.mods) =
  Terminal_app.{ ctrl = m.ctrl; shift = m.shift; alt = m.alt; meta = m.meta }

let terminal_button : Input.mouse_button -> int = function
  | Left -> 1 | Right -> 2 | Middle -> 3 | Other _ -> 0

(* One SDL event → at most one backend-neutral input. Window and
   display events are handled (and routed) in [handle_window_event] /
   [drain_events] before this is called, so the Window_event arm here
   only sees events that survived routing. *)
let raw_log = ref (try Sys.getenv "MLREX_RAWLOG" = "1" with Not_found -> false)

let input_of_event e =
  let open Input in
  match (Sdl.Event.value e).kind with
  | Sdl.Event.Quit -> Some Quit_input
  | Window (Resized, w, h) ->
    Some (Resize (w, h))
  | Window (Close_requested, _, _) -> Some Quit_input
  | Key_down key -> Some (Key_down (Input.key_of_sdl_scancode key.scancode,
                                   mods_of_keymod key.keymod, key.repeat))
  | Text_input text -> Some (Text_input text)
  | Text_editing (text, start, length) -> Some (Text_editing (text, start, length))
  | Mouse_motion motion ->
    (if !raw_log then Printf.eprintf "RAW motion %.0f %.0f\n%!" motion.x motion.y);
    Some (Move (motion.x, motion.y))
  | Mouse_button_down button ->
    (if !raw_log then Printf.eprintf "RAW btn-down %.0f %.0f\n%!" button.x button.y);
    
    Some (Button_down (button.x, button.y, Input.button_of_sdl button.button,
                       button.clicks, mods_of_keymod (Sdl.get_mod_state ())))
  | Mouse_button_up button ->
    Some (Button_up (button.x, button.y, Input.button_of_sdl button.button,
                     mods_of_keymod (Sdl.get_mod_state ())))
  | Mouse_wheel (x, y) ->
    (if !raw_log then Printf.eprintf "RAW wheel SDL %.6g %.6g\n%!" x y);
    Some (Wheel_mods (x, y, mods_of_keymod (Sdl.get_mod_state ())))
  | Drop_file file -> Some (Drop_file file)
  | Drop_text text -> Some (Drop_text text)
  | _ -> None

type stats = {
  mutable frames : int;
  mutable acc_ms : float;
  mutable min_ms : float;
  mutable max_ms : float;
}

let stats_update st ms =
  st.frames <- st.frames + 1;
  st.acc_ms <- st.acc_ms +. ms;
  st.min_ms <- Float.min st.min_ms ms;
  st.max_ms <- Float.max st.max_ms ms

let stats_report st renderer_name =
  if st.frames > 0 then begin
    let avg = st.acc_ms /. float st.frames in
    log "stats: frames=%d frame_ms=%.2f (min %.2f max %.2f) renderer=%s"
      st.frames avg st.min_ms st.max_ms
      renderer_name;
    st.frames <- 0;
    st.acc_ms <- 0.;
    st.min_ms <- 1e9;
    st.max_ms <- 0.
  end

(* ---------- driver state per window ---------- *)

(* Everything the loop needs per window beyond the pure state kept in
   [Multi.surface]: the OS window/context/renderer handles, the shared
   host assembly and the IME anchor closure the pipeline built during
   setup. The backend pieces are cells because a renderer demote swaps
   them live: it drops the GL context, recreates the window (which
   also re-keys the surface — [Multi.rekey]) and installs the next
   rung's renderer. *)
type drv = {
  mutable sdl : Sdl.window;
  gctx_cell : Sdl.gl_context option ref;
  gl_live_cell : bool ref;
  mutable vsync : bool;
  mutable rate_limited : bool; (* the display's swap rate exceeds our target *)
  blit_cell : Lui_blit.t option ref;
  popups : Lui_blit.Popups.t;
  mutable metal : Lui_metal.t option;
  mutable display_link : bool;
  mutable tick_requested : bool;
  renderer_cell : Lui_host.renderer ref;
  app : (Terminal_app.model, Terminal_app.action) Lui_app.reducer_app;
  a11y : Lui_a11y.t;
  mutable drop_seen : int;
  mutable suppress_text : bool;
  reqs_seen : (string, int) Hashtbl.t;
  checksum : Checksum.t;
  mutable frame : int;
  stats : stats;
  presentations : (Presentation_meter.t * Presentation_meter.t) option;
  mutable published_model : Terminal_app.model;
  mutable content_dirty : bool;
  mutable pointer_stamp : int64 option; (* latest visual pointer change awaiting paint *)
  mutable last_pointer_paint_s : float;
  mutable spring_time : float option;  (* starts on activation, not at the last idle paint *)
  mutable last_slot_ms : float option;
  idx : int;                   (* registry/log index, 0-based *)
  sched : Frame.t;             (* frame scheduler: dirty → deadline → present *)
  asm : Assembly.t;            (* shared host assembly *)
  mutable ime_area : (int * int * int * int) option;
  mutable ime_cancelled_through : int64;
}

type surf = drv Multi.surface

(* Process-wide driver state: the window registry, the quit flag and
   the parsed config/loop targets (set once in main before any window
   is created). *)
let windows : drv Multi.t = Multi.create ()
let quit = ref false
let cfg = ref default_config
let headless = ref false
(* Test clock only. Interactive windows always use real display time. *)
let simulated_dt = lazy (
  let hz = match Option.bind (Sys.getenv_opt "MLREX_HEADLESS_HZ") int_of_string_opt with
    | Some hz when hz > 0 && hz <= 120 -> hz | _ -> 60 in
  1. /. float hz)
let use_cpu = ref false
let prefer_metal = ref false
let frames_target : int option ref = ref None
let iter_no = ref 0
let headless_elapsed = ref 0.
let blink_phase = ref 0
let last_activity_s = ref neg_infinity
let cursor_idle_s = 8.
let last_drag_tick = ref 0.
let boot_t0 = ref (Unix.gettimeofday())
let inject_fired = ref false
(* Model actions the macOS shell layer queues out-of-band (menu-bar
   icon menu): the event drain sends them into the focused window's
   app on the next frame, same as pointer input. *)
let pending : Terminal_app.action Queue.t = Queue.create ()

(* ---------- per-window helpers ---------- *)

let surface_time_s (s : surf) =
  if !headless then float s.driver.frame *. Lazy.force simulated_dt else perf_s ()

(* Router and dock handoff use the last painted frame, not the spring
   target. Native rects are device pixels; SDL events are logical points. *)
let panel_rect (s : surf) name =
  Option.bind (Lui_store.find_identifier (Lui_host.store s.host) name) (fun node ->
    Option.map (fun (r : Lui_scene.rect) ->
      let px v = Float.to_int (Float.round (v /. Multi.scale s)) in
      px r.x, px r.y, px r.w, px r.h) (Lui_host.presented_rect s.host node))

let drawable (s : surf) =
  (* Under the dummy driver this may report 0x0; fall back to the
     logical size so layout still gets a sane extent. *)
  match Sdl.get_window_size_in_pixels s.driver.sdl with
  | 0, 0 -> (s.Multi.logical_w, s.Multi.logical_h)
  | d -> d

let keyboard_focus (s : surf) =
  !headless || Int64.logand (Sdl3.Sdl.Window.get_flags s.driver.sdl)
    Sdl3.Sdl.window_input_focus <> 0L

let clear_preedit (s : surf) =
  if (Lui_app.model s.driver.app).preedit <> None then begin
    ignore (Lui_app.send s.driver.app (Terminal_app.Preedit ""));
    (* Drop text already in the SDL queue for the previous target, not the
       next genuine text-only commit (dictation/IME need no raw keydown). *)
    s.driver.ime_cancelled_through <- Sdl.get_ticks_ns ()
  end

let check_preedit_owner (s : surf) =
  let m = Lui_app.model s.driver.app in
  match m.preedit with
  | Some (owner, _) when owner <> Terminal_app.text_target m ->
    (* SDL_ClearComposition is a no-op on Cocoa. Recreate its field editor
       only when switching away from an actual marked session. *)
    if keyboard_focus s then begin
      Sdl.stop_text_input s.driver.sdl;
      Sdl.start_text_input s.driver.sdl
    end;
    clear_preedit s
  | _ -> ()

let update_ime_area ?(force=false) (s : surf) =
  check_preedit_owner s;
  (* Cocoa shares one field editor across windows. A PTY in a background
     window may redraw, but must not reposition the foreground candidate. *)
  if keyboard_focus s then begin
    let d = s.driver in
    (* Start on creation/gain, never on behalf of a background window.
       Subsequent SDL keyboard-focus changes reattach the Cocoa client. *)
    if force && not (Sdl.is_text_input_active d.sdl) then Sdl.start_text_input d.sdl;
    let area = Terminal_app.ime_area (Lui_app.model d.app) ~lookup:(panel_rect s) in
    if force || area <> d.ime_area then begin
      (* Cocoa uses the rect itself, not SDL's separate cursor offset. *)
      Sdl.set_text_input_area d.sdl
        (Option.map (fun (x,y,w,h) -> Sdl.Rect.create ~x ~y ~w ~h) area) ~cursor:0;
      d.ime_area <- area;
      if not !headless && (Lui_app.model d.app).preedit <> None then
        match Sdl.native_handle d.sdl with
        | Some (Cocoa_window nswindow) -> Mlwin.invalidate_ime_coordinates nswindow
        | _ -> ()
    end
  end

(* Prefer the actual display mode. If neither API reports a rate, keep
   the previous target (Frame's initial unknown-display fallback is 60). *)
let update_refresh (s : surf) =
  let mode = if s.Multi.display <= 0 then 0. else
    Result.value ~default:0. (Sdl.display_refresh_rate s.Multi.display) in
  let hz = if mode > 0. then mode else
    match Sdl.native_handle s.driver.sdl with
    | Some (Cocoa_window win) -> float (Mlwin.screen_max_fps win)
    | _ -> 0. in
  if hz > 0. then begin
    s.driver.rate_limited <- hz > 120.;
    Frame.set_refresh_hz s.driver.sched (Float.min 120. hz)
  end

let update_display_link d =
  d.tick_requested <- false;
  Option.iter (fun metal ->
    let hz = max 1 (int_of_float (Float.round (Frame.refresh_hz d.sched))) in
    d.display_link <-
      try Lui_metal.set_frame_rate metal hz; true
      with Failure _ -> false) d.metal;
  if not !headless then
    log "frame_clock: win=%d target_hz=%.2f display_link=%b"
      d.idx (Frame.refresh_hz d.sched) d.display_link

let poll_metal_tick d metal =
  let ready = Lui_metal.request_frame_tick metal in
  d.tick_requested <- not ready;
  ready

(* A move or display event may change both backing scale and refresh. *)
let refresh_scale (s : surf) =
  (match Sdl.get_window_display_id s.driver.sdl with
   | Ok di when di <> s.Multi.display -> s.Multi.display <- di
   | _ -> ());
  let sched = s.driver.sched in
  let previous = Frame.refresh_hz sched in
  update_refresh s;
  if Frame.refresh_hz sched <> previous then update_display_link s.driver;
  let dw, dh = drawable s in
  if Multi.apply_drawable s ~dw ~dh then
    log "win=%d: drawable %dx%d scale %.2f (display %d)" s.driver.idx
      dw dh (Multi.scale s) s.Multi.display

let rec apply_actions (s : surf) acts =
  let d = s.driver in
  List.iter
    (function
      | Dispatch ev ->
        (* A control can update local signals without replacing the root model. *)
        Frame.request_frame d.sched;
        (try ignore (Lui_app.dispatch_event d.app ev)
         with Invalid_argument msg ->
           warn "dispatch rejected event: %s" msg)
      | Clipboard_write text ->
        if not !headless then ignore (Lui_shell.clipboard_write text)
      | Paste_request ->
        (* clipboard I/O is a driver concern: read + feed back as
           Input.Paste into the same window (interactive only —
           headless never types Cmd-V) *)
        (match if !headless then None else Lui_shell.clipboard_read () with
         | Some text -> apply_actions s (Multi.dispatch s (Input.Paste text))
         | None -> ())
      | Resize_host _ ->
        let dw, dh = drawable s in
        (match !(d.blit_cell) with
         | Some b ->
           (match Lui_blit.resize b ~w:dw ~h:dh with
            | Ok () -> ()
            | Error m -> warn "blit resize: %s" m)
         | None -> ());
        ignore (Multi.apply_drawable s ~dw ~dh)
      | Focus_changed id ->
        ignore
          (if id = 0 then Lui_a11y.clear_focused d.a11y
           else Lui_a11y.set_focused d.a11y id)
      | Ime_rect _ -> update_ime_area s
      | Quit -> quit := true)
    acts

(* Public window ops: open/close/focus — the [open_window] path lives
   further down since it needs the full pipeline setup. *)
let close_window id =
  match Multi.unregister windows id with
  | None -> ()
  | Some s ->
    Terminal_app.dispose_model (Lui_app.model s.driver.app);
    Lui_blit.Popups.clear s.driver.popups;
    ignore (Lui_app.dispose s.driver.app);
    (match !(s.driver.gctx_cell) with
     | Some c -> Sdl.gl_delete_context c
     | None -> ());
    (match s.driver.metal with
     | Some m -> Lui_metal.release m
     | None -> ());
    Sdl.destroy_window s.driver.sdl;
    log "win=%d closed (%d left)" s.driver.idx (Multi.count windows);
    if Multi.count windows = 0 then quit := true

let models () =
  let ms = ref [] in
  Multi.iter windows (fun s -> ms := Lui_app.model s.driver.app :: !ms);
  List.rev !ms

let autosave = ref Terminal_app.files_enabled
let detached_windows = ref []
let explicit_snapshot = ref None
let save_windows () =
  let focused = Multi.focused windows in
  let i = ref 0 and focus = ref 0 in
  Multi.iter windows (fun s -> if s.Multi.id = focused then focus := !i; incr i);
  Terminal_app.Session.save ~detached:(List.rev_map fst !detached_windows) (models ()) !focus
let auto_save () = if !autosave then ignore (save_windows ())
let request_close id =
  if Multi.count windows = 1 then auto_save ()
  else Option.iter (fun (s:surf) ->
    let open Terminal_app in
    let m = Lui_app.model s.driver.app and ids = ref [] in
    List.iter (iter_tab (fun id -> ids := (Hashtbl.find registry id).session.id :: !ids)) m.tabs;
    detached_windows := (Session.encode_window m,!ids) :: !detached_windows)
    (Multi.find windows id);
  close_window id;
  if Multi.count windows > 0 then auto_save ()

let inject_drops (s : surf) =
  let store = Lui_host.store s.host in
  List.iter
    (fun path ->
       let payload = "file:" ^ path in
       match
         List.find_opt
           (fun id -> Ui.drop_accepts store id payload)
           (Lui_store.preorder store)
       with
       | Some id ->
         let r = Rects.get s.Multi.rects id in
         let sc = Multi.scale s in
         let cx = (r.Lui_scene.x +. r.Lui_scene.w /. 2.) /. sc
         and cy = (r.Lui_scene.y +. r.Lui_scene.h /. 2.) /. sc in
         apply_actions s
           (Multi.dispatch s (Input.Move (cx, cy)));
         apply_actions s
           (Multi.dispatch s (Input.Drop_file path))
       | None -> log "drop: no target accepts %s" payload)
    (List.rev !cfg.drop_files)

(* Drops are host-local: the app learns of them through this poll,
   which forwards each new (target, payload, serial) triple into the
   demo model once. *)
let poll_drop (s : surf) =
  match Ui.last_drop s.Multi.ui with
  | Some (_, payload, seq) when seq <> s.driver.drop_seen ->
    s.driver.drop_seen <- seq;
    log "drop: payload=%s" payload;
    ignore (Lui_app.send s.driver.app (Terminal_app.Dropped payload))
  | _ -> ()

(* Side effects the demo requests through the model: a counter bump
   means the driver runs the shell call once, outside the
   deterministic store. Interactive only — headless frames never
   produce requests, keeping the checksum stable. *)
let poll_driver (s : surf) =
  let d = s.driver in
  if not !headless then begin
    let m = Lui_app.model d.app in
    let req_hit name n =
      let seen =
        Option.value ~default:0 (Hashtbl.find_opt d.reqs_seen name)
      in
      if n > seen then begin Hashtbl.replace d.reqs_seen name n; true end
      else false
    in
    if req_hit "notify" m.Terminal_app.req_notify then begin
      let posted, detail =
        Lui_shell.notify ~id:"demo" ~title:"lui_window"
          ~body:"notification from the native demo" () in
      log "shell notify: posted=%b (%s)" posted detail
    end;
    if req_hit "clipboard" m.Terminal_app.req_clipboard then begin
      let text =
        Printf.sprintf "lui_window %dx%d renderer=%s frames=%d"
          s.Multi.drawable_w s.Multi.drawable_h
          (!(d.renderer_cell)).Lui_host.name
          d.frame in
      log "shell clipboard: wrote %d chars (ok=%b)" (String.length text)
        (Lui_shell.clipboard_write text)
    end;
    if req_hit "a11y" m.Terminal_app.req_a11y then begin
      let names =
        List.map
          (fun n -> Lui_a11y.role_name n.Lui_a11y.role)
          (Lui_a11y.flatten d.a11y) in
      log "a11y: %d nodes — %s" (Lui_a11y.node_count d.a11y)
        (String.concat ", " names)
    end;
    Lui_shell.set_dock_badge
      (match m.Terminal_app.items with
       | [] -> None
       | l -> Some (string_of_int (List.length l)))
  end

(* Service deadlines on every wake. Stabilize the reactive tree, advance
   animation and rebuild the scene only on an admitted frame, not on each
   socket packet / key / display-link request. *)
let tick ?(live_resize = false) (s : surf) ~t0 =
  let d = s.driver in
  let now_s = surface_time_s s in
  let now_ms = now_s *. 1000. in
  if Lui_app.tick_clock d.app ~now:now_ms > 0 then Frame.request_frame d.sched;
  if Lui_resource.drain_all () > 0 then
    Multi.iter windows (fun w -> Frame.request_frame w.driver.sched);
  (match d.metal, d.presentations with
   | Some metal, Some (display, submissions) when not !headless ->
     let displayed_frames = Lui_metal.presented_frames metal in
     (match Presentation_meter.sample display ~now_ms ~displayed_frames,
            Presentation_meter.sample submissions ~now_ms ~displayed_frames:d.frame with
      | Some fps, Some submitted ->
        (* A paravirtual Metal device can present visibly but never supply a
           positive drawable presentedTime. Do not pass submissions off as
           scanout, or turn absence of feedback into a fictitious 0 fps. *)
        let frames, rate = if displayed_frames = 0 then "unavailable", "unavailable"
          else string_of_int displayed_frames, Printf.sprintf "%.2f" fps in
        log "display_stats: time_s=%.6f displayed_frames=%s fps=%s submitted_frames=%d submitted_fps=%.2f"
          now_s frames rate d.frame submitted
      | _ -> ())
   | _ -> ());
  let store = Lui_host.store s.host in
  Ui.tick_scrollbars s.ui ~now_ms;
  if not !headless then
    apply_actions s (Ui.tick_toasts s.ui store
      ~pointer_in_window:(Sdl.has_mouse_focus d.sdl) ~now_ms);
  poll_drop s;
  (* Headless proves the loop: force a repaint every iteration so
     the frame counter and checksum actually run. *)
  let m = Lui_app.model d.app in
  let moving = Terminal_app.animating m and ui_dirty = Ui.want_frame s.ui s.host in
  if moving && d.spring_time = None then d.spring_time <- Some now_s;
  if !headless || d.content_dirty || moving || ui_dirty || m != d.published_model then
    Frame.request_frame d.sched;
  let slot_ms = perf_s () *. 1000. in
  let shown = Frame.visibility d.sched = Frame.Shown in
  let period = 1000. /. Frame.refresh_hz d.sched in
  let swap_paced = d.vsync && not d.rate_limited in
  let decision =
    if !headless then Frame.Present
    else if not shown && not live_resize then begin
      (* A cursor blink or shell output must not recreate drawables for
         a hidden window. Its next visible frame uses the latest state. *)
      Option.iter Lui_metal.trim d.metal;
      Frame.Idle
    end
    else match d.metal with
      | _ when live_resize -> Frame.Present
      | Some metal when d.display_link && shown ->
        (* The first pointer change on a quiet surface already has a full
           refresh budget. Don't arm a dormant display callback and then wait
           another refresh just to start drawing. During a gesture (recent
           slots), or if a callback is outstanding, stay on the display link. *)
        if d.pointer_stamp <> None && not d.tick_requested &&
           Option.exists (fun last -> slot_ms -. last >= 2. *. period) d.last_slot_ms
        then Frame.Present else
        (match Frame.poll_display_link d.sched ~now_ms:slot_ms
                 ~ready:(fun () -> poll_metal_tick d metal) with
         | Frame.Wait_ms ms -> Frame.Wait_ms (Float.min ms period)
         | decision -> decision)
      | _ -> Frame.poll d.sched ~now_ms:slot_ms ~vsync:(shown && swap_paced)
  in
  let decision = match decision, d.metal with
    | Frame.Present, Some metal when not (Lui_metal.ready metal) ->
      (* A missed slot is backpressure, not a completed frame. Keep it dirty
         and rearm only after consuming this slot, never queue a second scene. *)
      Frame.request_frame d.sched;
      if d.display_link && shown then ignore (poll_metal_tick d metal);
      Frame.Wait_ms period
    | _ -> decision in
  (match decision with
   | Frame.Present ->
     let mouse_slot = if mouse_stats then Sdl.get_ticks_ns () else 0L in
     let frame_s = surface_time_s s in
     profile_layout_ms := 0.;
     profile_encode_ms := 0.;
     let allocation_before = if frame_stats then
       Some (Gc.allocated_bytes (), (Gc.quick_stat ()).minor_collections) else None in
     Lui_host.tick s.host ~now:frame_s;
     let changed, collapsed = match d.spring_time with
       | Some previous when moving ->
         let dt = if !headless then Lazy.force simulated_dt else Float.max 0. (frame_s -. previous) in
         Terminal_app.step_animations (Lui_app.model d.app) ~dt
       | _ -> false, [] in
     List.iter (fun id -> ignore (Lui_app.send d.app (Terminal_app.Collapse_now id))) collapsed;
     d.spring_time <- (if Terminal_app.animating (Lui_app.model d.app) then Some frame_s else None);
     if d.spring_time <> None && d.display_link && shown then
       Option.iter (fun metal -> ignore (poll_metal_tick d metal)) d.metal;
     (* Many socket packets can arrive between refreshes. Publish their
        final viewport together with the spring sample, exactly once.
        Collapse_now already publishes the final model. *)
     if collapsed = [] && (changed || d.content_dirty) then
       ignore (Lui_app.send d.app (Terminal_app.Pumped 1));
     d.content_dirty <- false;
     if d.pointer_stamp <> None then d.last_pointer_paint_s <- frame_s;
     d.pointer_stamp <- None;
     ignore (Lui_app.flush d.app);
     apply_actions s (Ui.store_changed s.ui store);
     (* Effects may dispatch a second batch. Apply it before painting. *)
     ignore (Lui_app.flush d.app);
     d.published_model <- Lui_app.model d.app;
     poll_driver s;
     (* Assembly.repaint repaints and refreshes the hit-test mirror *)
     (* populate's anchor-drift corrections surface as VisibleRange
        dispatches — apply them like any other Ui action *)
     let repaint_start = perf_s () in
     let _, after_paint = Assembly.repaint s.driver.asm in
     update_ime_area s;
     let model = Lui_app.model d.app in
     Option.iter (fun pid ->
       Terminal_app.activate model;
       let placed = panel_rect s (Terminal_app.surface_name pid)
       and target = Hashtbl.find_opt Terminal_app.pane_rects pid in
       match placed,target with
       | Some (x,y,_,_), Some (tx,ty,_,_) when abs (x-tx)>1 || abs (y-ty)>1 -> ()
       | _ -> ignore (Lui_app.send d.app (Terminal_app.Finish_dock pid)))
       (Terminal_app.active_tab model).landing;
     let repaint_ms = (perf_s () -. repaint_start) *. 1000. in
     ignore (Lui_a11y.sync
       ~visibility_changed:(Assembly.take_fitting_visibility_changes d.asm) d.a11y);
     if !(d.gl_live_cell) then begin
       (match !(d.gctx_cell) with
        | Some c -> ignore (Sdl.gl_make_current d.sdl c)
        | None -> ());
       Sdl.gl_swap_window d.sdl
     end;
     Ui.frame_done s.ui;
     d.frame <- d.frame + 1;
     if mouse_stats then log "mouse_frame: win=%d frame=%d start=%Ld submitted=%Ld"
       d.idx d.frame mouse_slot (Sdl.get_ticks_ns ());
     if !headless then Checksum.add_scene d.checksum (Lui_host.scene s.host);
     if !headless && not !(d.gl_live_cell) then
       log "win=%d frame=%d ops=%d" d.idx d.frame
         (List.length (Lui_host.scene s.host).Lui_scene.ops);
     let frame_ms = (perf_s () -. t0) *. 1000. in
     stats_update d.stats frame_ms;
     (match allocation_before with
      | None -> ()
      | Some (before, collections) ->
        let after = Gc.quick_stat () in
        log "frame_stats: frame=%d time_s=%.6f cpu_ms=%.3f repaint_ms=%.3f allocated_bytes=%.0f minor_gc=%d ops=%d layout_ms=%.3f encode_ms=%.3f present_ms=%.3f"
          d.frame (perf_s ()) frame_ms repaint_ms
          (Gc.allocated_bytes () -. before)
          (after.minor_collections - collections)
          (List.length (Lui_host.scene s.host).Lui_scene.ops)
          !profile_layout_ms !profile_encode_ms 0.);
     (* For timer-paced backends use frame START slots, not paint completion
        plus a whole new period. Preserve phase across rounded SDL waits. *)
     let slot = match d.last_slot_ms with
       | Some prev when shown && not (d.display_link || swap_paced || live_resize)
                        && slot_ms >= prev +. period && slot_ms -. prev <= period +. 1. ->
         prev +. period
       | _ -> slot_ms in
     d.last_slot_ms <- (if shown then Some slot else None);
     Frame.presented d.sched ~now_ms:slot;
     (* These dispatches can dirty local signals without replacing the model.
        Apply them after acknowledging this frame, not before clearing dirty. *)
     apply_actions s after_paint;
     if d.frame mod 60 = 0 then begin
       stats_report d.stats (!(d.renderer_cell)).Lui_host.name
     end
   | Frame.Idle when shown && now_s -. max !last_activity_s d.last_pointer_paint_s >= cursor_idle_s ->
     Option.iter Lui_metal.trim d.metal
   | Frame.Wait_ms _ | Frame.Idle -> ());
  decision


(* ---------- window creation ---------- *)

let flags_for gl =
  let base = Sdl.Window.(resizable + high_pixel_density) in
  if gl then Sdl.Window.(base + opengl) else base

(* ---------- runtime backend-loss recovery ---------- *)

(* A rung that reports frames without touching a GPU; the demote walk
   ends here so recovery always terminates. *)
let noop_renderer =
  { Lui_host.name = "noop";
    render =
      (fun s ->
         Bytes.create (s.Lui_scene.width * s.Lui_scene.height * 4)) }

let gl_renderer gl =
  { Lui_host.name = "lui_gl";
    render = (fun s -> Lui_gl.render gl s; Bytes.empty) }

(* CPU rung: Lui_raster renders the scene, Lui_blit uploads the damaged
   rects (or the whole frame) to the window texture. *)
let cpu_renderer b =
  let rr = Lui_raster.Renderer.create () in
  { Lui_host.name = "lui_raster+blit";
    render =
      (fun s ->
         let dirty = Lui_raster.Renderer.render rr s in
         let img = Lui_raster.Renderer.image rr in
         let stride = img.Lui_raster.Image.stride / 4 in
         if Lui_raster.Renderer.whole rr || dirty = [] then
           ignore
             (Lui_blit.update b ~pix:img.Lui_raster.Image.pix ~stride)
         else
           List.iter
             (fun (r : Lui_scene.irect) ->
                ignore
                  (Lui_blit.update_region b ~x0:r.x0 ~y0:r.y0 ~x1:r.x1
                     ~y1:r.y1 ~pix:img.Lui_raster.Image.pix ~stride))
             dirty;
         Lui_blit.present b;
         img.Lui_raster.Image.pix) }

(* Creation walks the Metal>GL>CPU ladder once; an SDL render-target/
   device reset event (0x2000/0x2001) or a render exception demotes the
   surface's active rung at runtime. The scene store is untouched, so
   the next repaint re-uploads a full scene to the new backend. A rung
   change may need a differently-flagged window (CPU blits cannot
   target an opengl window): the old window is destroyed and the new
   one mints a fresh windowID, so the surface is re-keyed in the
   registry — focus, iteration order and event routing all follow. *)
let rec demote (s : surf) reason =
  let d = s.driver in
  let dead = !(d.renderer_cell).Lui_host.name in
  (* The cell moves to noop first so a failing next rung still
     terminates the walk. *)
  warn "win=%d: renderer %s lost (%s); stepping down the ladder" d.idx
    dead reason;
  d.renderer_cell := noop_renderer;
  d.vsync <- false;
  (match !(d.gctx_cell) with
   | Some c ->
     Sdl.gl_delete_context c;
     d.gctx_cell := None
   | None -> ());
  let next_gl = dead = "lui_metal" in
  if next_gl then begin
    Option.iter Lui_metal.release d.metal;
    d.metal <- None;
    d.display_link <- false
  end;
  if dead <> "noop" then begin
    Lui_blit.Popups.clear d.popups;
    Lui_host.invalidate_paint s.host;
    clear_preedit s;
    Sdl.destroy_window d.sdl;
    d.sdl <-
      sdl_ok
        (Sdl.create_window "lui_window" ~w:!cfg.width ~h:!cfg.height
           (flags_for next_gl));
    ignore (Multi.rekey windows s.Multi.id (Sdl.get_window_id d.sdl));
    update_ime_area ~force:true s
  end;
  if next_gl then
    match Sdl.gl_create_context d.sdl with
    | Ok c -> (
      sdl_ok (Sdl.gl_make_current d.sdl c);
      match Lui_gl.init () with
      | Ok gl ->
        d.gctx_cell := Some c;
        d.gl_live_cell := true;
        d.vsync <- Result.is_ok (Sdl.gl_set_swap_interval 1);
        d.renderer_cell := gl_renderer gl;
        log "win=%d: renderer lui_gl (recovered)" d.idx
      | Error msg ->
        warn "lui_gl.init failed: %s" msg;
        demote s "gl init failed")
    | Error (`Msg m) ->
      warn "gl_create_context failed: %s" m;
      demote s "gl context failed"
  else if dead = "lui_gl" || dead = "lui_raster+blit" then begin
    d.gl_live_cell := false;
    let dw, dh = drawable s in
    match Lui_blit.create d.sdl ~w:dw ~h:dh with
    | Ok b ->
      d.blit_cell := Some b;
      d.renderer_cell := cpu_renderer b;
      log "win=%d: renderer lui_raster+blit (recovered)" d.idx
    | Error m ->
      warn "lui_blit.create failed: %s" m;
      demote s "blit create failed"
  end

(* Builds one surface end to end: SDL window, renderer ladder, host
   hooks/text engine, app, a11y — the same wiring the single-window
   driver did, now per window, then registers it by SDL windowID.
   [idx] is the log/demo index; window [idx] 0 is primary (autofocus,
   synthetic drops). *)
let open_window ~title ~idx (model : Terminal_app.model) =
  let width,height = !(model.dimensions) in
  let gl_flag = not !headless && not !use_cpu && not !prefer_metal in
  let win =
    ref
      (sdl_ok
         (Sdl.create_window title ~w:width ~h:height
            (flags_for gl_flag)))
  in
  (* Metal attempt — before any GL context. On failure the plain
     window is replaced by an opengl-flagged one and the GL path
     continues below. *)
  let metal =
    match !prefer_metal with
    | false -> None
    | true -> (
      match Lui_metal.init_window ~readback:false (Sdl.unsafe_ptr_of_window !win) with
      | Ok m -> Some m
      | Error e ->
        warn "lui_metal.init_window failed (%s); falling back to GL" e;
        Sdl.destroy_window !win;
        win :=
          sdl_ok
            (Sdl.create_window title ~w:width ~h:height
               (flags_for true));
        None)
  in
  (* The dummy driver cannot create a GL context at all; a real
     window without one is useless, so only headless continues. *)
  let gctx =
    if !use_cpu || Option.is_some metal then None
    else match Sdl.gl_create_context !win with
    | Ok c ->
      sdl_ok (Sdl.gl_make_current !win c);
      Some c
    | Error (`Msg m) ->
      if !headless then begin
        warn "gl_create_context failed (expected headless): %s" m;
        None
      end
      else failwith ("SDL: " ^ m)
  in
  let vsync =
    match gctx with
    | Some _ -> (match Sdl.gl_set_swap_interval 1 with
        | Ok () -> not !headless
        | Error _ -> false)
    | None -> false
  in
  let drawable_of w =
    match Sdl.get_window_size_in_pixels w with
    | 0, 0 -> (width, height)
    | d -> d
  in
  let dw, dh = drawable_of !win in
  let scale = Float.max 0.01 (float dw /. float width) in
  let renderer, gl_live, blit =
    match metal with
    | Some m ->
      log "renderer: lui_metal";
      (* Acquiring the drawable and waiting for the GPU must not serialize
         the next input pump or the next display-link request. [tick] checks
         readiness before allowing another scene onto the serial queue. *)
      ( { Lui_host.name = "lui_metal";
          render =
            (fun s ->
               if not frame_stats then begin
                 Lui_metal.render_and_present m s
               end else begin
                 let start = perf_s () in
                 Lui_metal.render_and_present m s;
                 profile_encode_ms := !profile_encode_ms +. (perf_s () -. start) *. 1000.
               end;
               Bytes.empty) },
        false, None )
    | None ->
    if !use_cpu then begin
      match Lui_blit.create !win ~w:dw ~h:dh with
      | Error m ->
        warn "lui_blit.create failed: %s" m;
        (noop_renderer, false, None)
      | Ok b -> (cpu_renderer b, false, Some b)
    end
    else match gctx with
    | None ->
      warn "no GL context; using no-op loop renderer";
      (noop_renderer, false, None)
    | Some _ ->
    match Lui_gl.init () with
    | Ok gl ->
      log "renderer: Lui_gl (GL context %s)"
        (match Sdl.gl_get_attribute Sdl.Gl.context_major_version with
         | Ok v -> Printf.sprintf "%d.x" v
         | Error _ -> "?");
      (gl_renderer gl, true, None)
    | Error msg ->
      warn "lui_gl.init failed: %s" msg;
      warn "falling back to no-op loop renderer";
      (noop_renderer, false, None)
  in
  (* The host owns a stable renderer record whose render delegates to
     the live rung cell, so a demote needs no host rebuild. A render
     exception is treated as backend loss: demote, then replay the
     frame once. [surf_cell] exists because the demote path needs the
     registered surface while [renderer_live] is built before it. *)
  let renderer_cell = ref renderer
  and gl_live_cell = ref gl_live
  and blit_cell = ref blit
  and gctx_cell = ref gctx in
  let surf_cell = ref (None : surf option) in
  let renderer_live =
    { Lui_host.name = "lui (resilient)";
      render =
        (fun scene ->
           try (!(renderer_cell)).Lui_host.render scene
           with exn ->
             (match !surf_cell with
              | Some s -> demote s (Printexc.to_string exn)
              | None -> raise exn);
             (!(renderer_cell)).Lui_host.render scene) }
  in
  (* Shared host assembly: hooks, the real layout engine, the
     scroll-shifted hit-test mirror and the scroll caps are all wired
     by [Lui_window.Assembly] — the same code Linux and Windows run,
     so every platform paints, scrolls and hit-tests identically.
     The text engine's scene/store accessors are cell-reads because it
     must exist before the assembly hands the host back. *)
  let scale_cell = ref scale in
  let host_cell = ref None in
  let text_engine =
    Lui_window_text.create
      ~scene:(fun () -> Lui_host.scene (Option.get !host_cell))
      ~scale:(fun () -> !scale_cell)
      ~store:(fun () -> Lui_host.store (Option.get !host_cell))
  in
  let asm =
    Assembly.create ~layout:(module Profiled_layout) ~scale_cell
      ~text:
        Assembly.
          { measure = Lui_window_text.measure_text text_engine;
            text_ops = Lui_window_text.text_ops text_engine;
            hit_text = Lui_window_text.hit_text text_engine;
            caret_ops = Lui_window_text.caret_ops text_engine }
      ~renderer:renderer_live ~width:dw ~height:dh ()
  in
  Lui_window_text.seed_window_atlases (Lui_host.scene (Assembly.host asm));
  host_cell := Some (Assembly.host asm);
  let host = Assembly.host asm
  and ui = Assembly.ui asm
  and rects = Assembly.rects asm
  and store = Assembly.store asm in
  let backend =
    Assembly.backend asm
      (Lui_protocol.profile Lui_protocol.MacOS Lui_protocol.GenericHost)
  in
  let app = Terminal_app.create backend model in
  ignore (Lui_app.start app);
  ignore (Lui_app.flush app);
  (* Priming paint: syncs the flex engine and renders once so the
     hit-test mirror and scroll caps see real rects. *)
  ignore (Assembly.repaint asm);
  (* The a11y forest mirrors the store: synced after every repaint,
     focused along with the Ui focus, dumped on request and at quit. *)
  let a11y = Lui_a11y.of_store ~hidden:(Lui_host.fit_child_hidden host) store in
  (* Hand focus to the first autofocus field — primary window only,
     secondary windows start unfocused. *)
  if idx = 0 then
    (match Assembly.first_autofocus asm with
     | Some id -> Ui.set_focused ui store id
     | None -> ());
  let id = Sdl.get_window_id !win in
  let d =
    { sdl = !win; gctx_cell; gl_live_cell; vsync; rate_limited = false; blit_cell; metal;
      display_link = false;
      popups = Lui_blit.Popups.create ();
      renderer_cell; app; a11y; drop_seen = 0; suppress_text = false;
      reqs_seen = Hashtbl.create 8; checksum = Checksum.create ();
      frame = 0;
      stats = { frames = 0; acc_ms = 0.; min_ms = 1e9; max_ms = 0. };
      presentations = Option.map (fun m ->
        let meter = Presentation_meter.create ~now_ms:(perf_s () *. 1000.) in
        meter ~displayed_frames:(Lui_metal.presented_frames m), meter ~displayed_frames:0) metal;
      published_model = Lui_app.model app;
      content_dirty = false; pointer_stamp = None; tick_requested = false; last_pointer_paint_s = neg_infinity;
      spring_time = None; last_slot_ms = None;
      idx; sched = Frame.create (); asm; ime_area = None; ime_cancelled_through = -1L }
  in
  if not !headless then
    Lui_host.set_popup_presenter host (Some
      ((fun id kind (r : Lui_scene.rect) scene ->
        Lui_blit.Popups.present d.popups ~parent:d.sdl ~id
          ~tooltip:(kind = "tooltip") ~scale:!scale_cell
          ~rect:(r.x, r.y, r.w, r.h) (fun () ->
            let img = Lui_raster.render ~scene:(scene ()) () in
            img.pix, img.stride / 4)),
       (fun () -> Lui_blit.Popups.finish d.popups)));
  let s =
    Multi.make_surface ~id ~host ~driver:d ~ui ~rects ~scale_cell
      ~w:width ~h:height
  in
  Multi.register windows s;
  if mouse_stats then log "mouse_window: win=%d id=%d ticks=%Ld monotonic=%.9f"
    idx id (Sdl.get_ticks_ns ()) (perf_s ());
  surf_cell := Some s;
  update_ime_area ~force:true s;
  (match Sdl.get_window_display_id !win with
   | Ok di -> s.Multi.display <- di
   | Error _ -> ());
  update_refresh s;
  update_display_link d;
  log "lui_window[%d]: %dx%d drawable (scale %.2f), renderer=%s%s"
    idx dw dh scale (!(renderer_cell)).Lui_host.name
    (if !headless then " [headless]" else "");
  s

let show_models ?focus models =
  let active = ref None in
  List.iteri (fun idx model ->
    let window = open_window ~title:"mlrex" ~idx model in
    if focus = Some idx then active := Some window) models;
  Option.iter (fun s ->
    Multi.set_focused windows s.Multi.id;
    if not !headless then Sdl.raise_window s.driver.sdl) !active

let restore_models () =
  Option.bind (Terminal_app.Session.load ()) Terminal_app.Session.materialize

let service_session_requests () =
  let open Terminal_app in
  while not (Queue.is_empty session_requests) do
    match Queue.take session_requests with
    | Save_session when files_enabled -> if save_windows () then begin
        autosave := true; explicit_snapshot := Session.load ()
      end
    | Restore_session when files_enabled ->
      Option.iter (fun (focus,ms) ->
        let old = ref [] in Multi.iter windows (fun s -> old := s.Multi.id :: !old);
        (* Discard shells explicitly removed by Restore, but never kill an
           existing shell that a replacement pane has just reattached to. *)
        let keep = Hashtbl.create 16 in
        let each_pane ms f = List.iter (fun m -> List.iter (iter_tab (fun id ->
          f (Hashtbl.find registry id).session.id)) m.tabs) ms in
        each_pane ms (fun sid -> Hashtbl.replace keep sid ());
        let discard sid = if not (Hashtbl.mem keep sid) then Session_client.control (Kill sid) in
        each_pane (models ()) discard;
        List.iter (fun (_,ids) -> List.iter discard ids) !detached_windows;
        detached_windows := [];
        show_models ~focus ms;
        List.iter close_window !old;
        autosave := true;
        auto_save ();
        cancel_drag ();
        if not !headless then Mlwin.unify ())
        (match !explicit_snapshot with None -> restore_models () | Some s -> Session.materialize s)
    | _ -> ()
  done

(* ---------- event routing ---------- *)

(* The SDL windowID an event belongs to; None = process-global. *)
let window_id_of e =
  let id = (Sdl.Event.value e).window_id in
  if id = 0 then None else Some id

(* Window lifecycle, routed by windowID: logical resize feeds the
   window's Ui (which emits Resize_host, applied against the real
   drawable), moves re-query the backing scale (monitor crossing),
   focus updates the registry's focused window, close destroys just
   that surface. *)
let handle_window_event e =
  let event = Sdl.Event.value e in
  match Multi.find windows event.window_id, event.kind with
  | Some s, Sdl.Event.Window (change, w, h) ->
    let id = event.window_id in
    (match change with
     | Resized ->
       Multi.apply_logical_size s ~w ~h;
       (Lui_app.model s.driver.app).dimensions := (w,h);
       Terminal_app.layout_dirty := true;
       ignore (Lui_app.send s.driver.app Terminal_app.Tick);
       apply_actions s (Multi.dispatch s (Input.Resize (w, h)))
     | Pixel_size_changed | Display_scale_changed | Display_changed | Moved ->
       refresh_scale s;
       if (Lui_app.model s.driver.app).preedit <> None then update_ime_area ~force:true s
     | Close_requested -> if not !quit then request_close id
     | Hidden -> Frame.set_visibility s.driver.sched Frame.Hidden
     | Minimized -> Frame.set_visibility s.driver.sched Frame.Minimized
     | Shown | Restored -> Frame.set_visibility s.driver.sched Frame.Shown
     | Exposed -> Frame.request_frame s.driver.sched
     | Focus_gained ->
       last_activity_s := perf_s ();
       Multi.set_focused windows id; Terminal_app.layout_dirty := true;
       update_ime_area ~force:true s
     | Focus_lost ->
       (* SDL tears down the old Cocoa field editor on native focus loss. *)
       clear_preedit s;
       Terminal_app.cancel_drag ();
       if Multi.focused windows = id then Multi.clear_focus windows
     | Other_window _ -> ())
  | _ -> ()

let key_name : Input.key -> string = function
  | Return -> "return" | Escape -> "escape" | Backspace -> "backspace"
  | Delete -> "delete" | Tab -> "tab" | Space -> " "
  | Arrow_left -> "left" | Arrow_right -> "right" | Arrow_up -> "up" | Arrow_down -> "down"
  | Home -> "home" | End -> "end" | Page_up -> "pageup" | Page_down -> "pagedown"
  | Other n ->
    (match Input.char_of_scancode n with
     | Some c -> String.make 1 c
     | None -> match n with
       | 45 | 86 -> "-" | 46 | 103 -> "=" | 47 -> "[" | 48 -> "]"
       | 87 -> "+" | 98 -> "0"
       | _ -> "")

let handle_input ?(timestamp_ns=Int64.max_int) (s : surf) input =
  if not !headless then begin
    match input with
    | Input.Key_down _ | Text_input _ | Text_editing _ | Button_down _ | Wheel_mods _ ->
      last_activity_s := perf_s ()
    | _ -> ()
  end;
  check_preedit_owner s;
  Ui.tick_scrollbars s.ui ~now_ms:(surface_time_s s *. 1000.);
  let send a = ignore (Lui_app.send s.driver.app a) in
  let model = Lui_app.model s.driver.app in
  Terminal_app.activate model;
  Terminal_app.use_presented_panels (panel_rect s);
  let pointer actions =
    let d = s.driver in
    let visual = List.fold_left (fun changed -> function
      (* Hover, selection and divider position have already been applied.
         Publish them (and reflow the terminal grid) once for the frame,
         not via a complete reducer/layout pass for each motion packet. *)
      | Terminal_app.Pumped _ -> d.content_dirty <- true; true
      | action -> send action; changed) false actions in
    if visual || model != Lui_app.model d.app then d.pointer_stamp <- Some timestamp_ns in
  (* Only one consumer per event: e.g. generic editable-field Cmd-V
     must not paste unbracketed bytes in addition to the terminal paste. *)
  (match input with
  | (Input.Button_up _ | Button_down _ | Move _ | Wheel_mods _) when model.palette_open ->
    apply_actions s (Multi.dispatch s input)
  | Input.Button_up (x, y, button, mods) ->
    pointer (Terminal_app.win_mouse_up x y ~button:(terminal_button button) ~mods:(terminal_mods mods))
  | Input.Button_down (x, y, button, clicks, mods) ->
    pointer (Terminal_app.win_mouse_down x y ~clicks ~button:(terminal_button button) ~mods:(terminal_mods mods))
  | Input.Move (x, y) ->
    let mods = terminal_mods (mods_of_keymod (Sdl.get_mod_state ())) in
    pointer (Terminal_app.win_mouse_move x y ~mods)
  | Input.Wheel_mods (dx, dy, mods) ->
    List.iter send (Terminal_app.win_wheel ~now:(surface_time_s s) dx dy (terminal_mods mods))
  | (Input.Text_editing _ | Input.Text_input _) when timestamp_ns <= s.driver.ime_cancelled_through -> ()
  | Input.Text_editing (text, _, _) ->
    if text <> "" then s.driver.suppress_text <- false;
    send (Terminal_app.Preedit text)
  | Input.Text_input text ->
    if model.preedit <> None then send (Terminal_app.Preedit "");
    if text <> "" && not s.driver.suppress_text then send (Terminal_app.Typed text)
  | Input.Key_down _ when model.preedit <> None ->
    (* Cocoa interprets the key before SDL dispatch. A key still reported
       while marked (including Return, Escape, Backspace or an arrow) is
       not also a VT key. Text_input alone commits UTF-8 bytes. *)
    ()
  | Input.Key_down (_, _, true) when s.driver.suppress_text -> ()
  | Input.Key_down (key, mods, _) ->
    let exited = model.menu = None && model.find = None && not model.palette_open &&
      not (mods.meta && key_name key = "f") &&
      Option.exists (fun (rt : Terminal_app.pane_rt) -> not rt.alive) (Terminal_app.active_pane_rt model) in
    s.driver.suppress_text <- exited;
    if exited then send Terminal_app.Close_pane else
    let name = key_name key in
    if name <> "" then send (Terminal_app.Key (name, terminal_mods mods))
  | _ -> apply_actions s (Multi.dispatch s input));
  let next = Lui_app.model s.driver.app in
  if next != model && Terminal_app.text_target next <> Terminal_app.text_target model then
    update_ime_area s

(* One SDL event, routed: process-global events apply everywhere,
   window-tagged events go to their surface. *)
let handle_sdl_event e =
  match (Sdl.Event.value e).kind with
  | Sdl.Event.Render_reset -> Multi.iter windows (fun s -> demote s "SDL render reset")
  | Quit -> quit := true
  | Window _ -> handle_window_event e
  | Display_changed -> Multi.iter windows refresh_scale
  | _ ->
    let target, e = match window_id_of e with
      | Some id -> (match Multi.find windows id with
          | Some s -> Some s, e
          | None ->
            let routed = ref (None, e) in
            Multi.iter windows (fun s ->
              Option.iter (fun e -> routed := Some s, e)
                (Lui_blit.Popups.route s.driver.popups e));
            !routed)
      | None -> Multi.find_focused windows, e in
    (match target, input_of_event e with
     | Some s, Some input ->
       let stamp = (Sdl.Event.value e).timestamp_ns in
       (match input with
        | (Input.Move (x,y) | Button_down (x,y,_,_,_) | Button_up (x,y,_,_)) when mouse_stats ->
          let start = Sdl.get_ticks_ns () in
          handle_input ~timestamp_ns:stamp s input;
          let stop = Sdl.get_ticks_ns () in
          let kind = match input with Move _ -> "move" | Button_down _ -> "down" | _ -> "up" in
          log "mouse_event: win=%d kind=%s x=%.1f y=%.1f event=%Ld start=%Ld end=%Ld changed=%b"
            s.driver.idx kind x y stamp start stop (s.driver.pointer_stamp = Some stamp)
        | _ -> handle_input ~timestamp_ns:stamp s input)
     | _ -> ())

(* Geometry diagnostics and synthetic inputs exercise the same router as SDL.
   "inspect" and "probe" explicitly opt into logging terminal content. *)
let script_input (s : surf) action =
  let m = Lui_app.model s.driver.app in
  Terminal_app.activate m;
  let send a = ignore (Lui_app.send s.driver.app a) in
  let input = handle_input s in
  let text_event kind =
    handle_sdl_event Sdl.Event.(of_event (make ~window_id:s.Multi.id ~timestamp_ns:(Sdl.get_ticks_ns ()) kind)) in
  (* Exercise SDL's actual float fields, event queue and LUI decoder, not
     just an OCaml Wheel_mods constructed downstream of that boundary. *)
  let push_wheel x y =
    let module E = Sdl3.Sdl.Event in
    let module W = Sdl3.T.MouseWheelEvent in
    let e = E.create ~typ:Sdl3.Sdl.event_mouse_wheel () in
    let w = E.get e E.wheel in
    W.set w W.window_id s.Multi.id;
    W.set w W.x (float_of_string x); W.set w W.y (float_of_string y);
    sdl_ok (E.push e) in
  let mods = Input.mods_none in
  match String.split_on_char ':' action with
  | ["wait"] -> if !headless then Unix.sleepf 0.05
  | ["advance"; seconds] when !headless ->
    Option.iter (fun n -> if n >= 0 && n <= 3600 then
      headless_elapsed := !headless_elapsed +. float n) (int_of_string_opt seconds)
  | ["closewindow"] -> request_close s.Multi.id
  | ["ime-area"] ->
    let module R = Sdl3.T.Rect in
    let r = R.create () in
    let cursor = sdl_ok (Sdl3.Sdl.get_text_input_area s.driver.sdl (Some r)) in
    log "ime-area %d %d %d %d cursor=%d active=%b" (R.get r R.x) (R.get r R.y)
      (R.get r R.w) (R.get r R.h) cursor (Sdl.is_text_input_active s.driver.sdl)
  | ["restore"] ->
    let t = Terminal_app.active_tab m in
    Option.iter (fun (p : Terminal_app.floating) -> send (Terminal_app.Restore_pane p.pane))
      (List.find_opt (fun (p : Terminal_app.floating) -> p.minimized) t.floating)
  | ["inspect"] ->
    let t = Terminal_app.active_tab m in
    log "inspect active=%d focus=%d tabs=%d menu=%b zoom=%d" m.active t.focus
      (List.length m.tabs) (m.menu <> None) t.zoomed_pane;
    log "layout=%s offset=%.2f target=%.2f column_width=%d columns=%s"
      (Terminal_app.layout_name t.layout) t.motion.offset.cur t.motion.offset.target
      (Terminal_app.column_width m)
      (Terminal_app.columns_of t.root |> List.map (fun s -> String.concat ":" (List.map string_of_int s))
       |> String.concat ",");
    Option.iter (fun (col:Terminal_app.tiled_column) ->
      let axis = Terminal_app.vertical_axis m col in
      log "column_scroll rows=%s offset=%.2f target=%.2f row_height=%d viewport_height=%d"
        (String.concat ":" (List.map string_of_int col.rows))
        col.vertical.offset.cur col.vertical.offset.target axis.item axis.view) t.column_scroll;
    log "cursor=%s" !(Terminal_app.cursor_shape);
    List.iter (fun (p : Terminal_app.floating) ->
      log "float pane=%d x=%d y=%d width=%d height=%d layer=%d minimized=%b"
        p.pane p.x p.y p.width p.height p.layer p.minimized) t.floating;
    log "settings font=%S size=%d theme=%s" Terminal_app.font_family m.font_size
      (if !(Terminal_app.light) then "light" else "dark");
    Option.iter (fun (f : Terminal_app.find) ->
      log "find=%S match=%d/%d spans=%d" f.query
        (if f.index < 0 then 0 else f.count - f.index) f.count (Array.length f.ranges / 5)) m.find;
    let store = Lui_host.store s.host and sc = Multi.scale s in
    Lui_store.iter_preorder store (fun id ->
      match Lui_store.string_prop store id "accessibility-identifier" with
      | None -> ()
      | Some name ->
        let r = Rects.get s.rects id in
        log "rect %s %.1f %.1f %.1f %.1f" name (r.x /. sc) (r.y /. sc) (r.w /. sc) (r.h /. sc));
    Option.iter (fun (rt : Terminal_app.pane_rt) ->
      let total, top, len = Mlterm.scrollbar rt.term in
      log "screen total=%d top=%d rows=%d alive=%b" total top len rt.alive;
      log "selection=%S" (Terminal_app.sel_text rt)) (Terminal_app.active_pane_rt m)
  | [("probe" | "style") as kind; prefix] ->
    let store = Lui_host.store s.host and sc = Multi.scale s in
    Lui_store.iter_preorder store (fun id ->
      match Lui_store.string_prop store id "text" with
      | Some txt when String.starts_with ~prefix txt ->
        let r = Rects.get s.rects id in
        log "probe %S %.1f %.1f %.1f %.1f" (String.trim txt)
          (r.x /. sc) (r.y /. sc) (r.w /. sc) (r.h /. sc);
        if kind = "style" then
          log "style bg=%S font=%S" (Option.value ~default:"" (Lui_store.string_prop store id "background"))
            (Option.value ~default:"" (Lui_store.string_prop store id "font-family"))
      | _ -> ())
  | ["cmd"; key] when String.length key = 1 ->
    let c = key.[0] in
    let sc = if c >= '1' && c <= '9' then 30 + Char.code c - Char.code '1'
      else if c = '0' then 39 else 4 + Char.code c - Char.code 'a' in
    input (Input.Key_down (Input.key_of_sdl_scancode sc, {mods with meta = true}, false))
  | ["enter"] -> input (Input.Key_down (Return, mods, false))
  | ["backspace"] -> input (Input.Key_down (Backspace, mods, false))
  | ["left"] -> input (Input.Key_down (Arrow_left, mods, false))
  | ["ctrl-shift-l"] -> input (Input.Key_down (Input.key_of_sdl_scancode 15,
      {mods with ctrl=true; shift=true}, false))
  | ["ctrl-shift-s"] -> input (Input.Key_down (Input.key_of_sdl_scancode 22,
      {mods with ctrl=true; shift=true}, false))
  | [(("peek" | "focus" | "move-pane") as command); direction] ->
    let key = match direction with "left" -> Input.Arrow_left | "right" -> Arrow_right
      | "up" -> Arrow_up | _ -> Arrow_down in
    input (Input.Key_down (key, {meta=command<>"move-pane"; alt=command="peek";
      shift=command="move-pane"; ctrl=command<>"peek"}, false))
  | ["cmd-alt-enter"] -> input (Input.Key_down (Return, {mods with meta=true; alt=true}, false))
  | ["cmd-alt-m"] -> input (Input.Key_down (Input.key_of_sdl_scancode 16, {mods with meta=true; alt=true}, false))
  | ["shift-enter"] -> input (Input.Key_down (Return, {mods with shift=true}, false))
  | ["escape"] -> input (Input.Key_down (Escape, mods, false))
  | ["rename"] -> send Terminal_app.Rename_tab
  | "editing" :: text -> text_event (Text_editing (String.concat ":" text, 0, 0))
  | "type" :: text -> text_event (Text_input (String.concat ":" text))
  | ["wheel"; dy] -> push_wheel "0" dy
  | ["shift-wheel"; dy] -> input (Input.Wheel_mods (0., float_of_string dy, {mods with shift=true}))
  | ["wheel"; dx; dy] -> push_wheel dx dy
  | [kind; xs; ys] ->
    (match float_of_string_opt xs, float_of_string_opt ys with
     | Some x, Some y ->
       (match kind with
        | "press" | "double" | "right" | "shift-press" | "cmd-press" ->
          input (Input.Button_down (x, y, (if kind = "right" then Right else Left),
            (if kind = "double" then 2 else 1),
            {mods with shift = kind = "shift-press"; meta = kind = "cmd-press"}))
        | "cmd-move" -> List.iter send (Terminal_app.win_mouse_move x y ~mods:(terminal_mods {mods with meta=true}))
        | "move" -> input (Input.Move (x, y))
        | "up" -> input (Input.Button_up (x, y, Left, mods))
        | "right-up" -> input (Input.Button_up (x, y, Right, mods))
        | _ -> ())
     | _ -> ())
  | _ -> ()

let drain_events e =
  (* Shell-queued model actions go to the focused window (falling back
     to the first, e.g. headless where no focus events arrive). *)
  (match Multi.find_focused windows with
   | Some s ->
     Queue.iter (fun a -> ignore (Lui_app.send s.driver.app a)) pending
   | None -> ());
  Queue.clear pending;
  while Sdl.poll_event (Some e) do
    handle_sdl_event e
  done

let live_resize_error = ref None

let () =
  Callback.register "lui_native_live_resize_frame" (fun id ->
    match Multi.find windows id with
    | Some s when !live_resize_error = None ->
      (try
         let w, h = Sdl.get_window_size s.driver.sdl in
         let dw, dh = drawable s in
         if dw <> s.Multi.drawable_w || dh <> s.Multi.drawable_h then begin
           (Lui_app.model s.driver.app).dimensions := (w,h);
           Terminal_app.layout_dirty := true;
           ignore (Lui_app.send s.driver.app Terminal_app.Tick);
           Multi.apply_logical_size s ~w ~h;
           apply_actions s (Multi.dispatch s (Input.Resize (w, h)));
           ignore (tick ~live_resize:true s ~t0:(perf_s ()))
         end
       with exn -> live_resize_error := Some exn)
    | _ -> ())

(* ---------- shell integration (interactive, process-wide) ---------- *)

let setup_shell () =
  Lui_shell.set_app_name "lui_window";
  ignore (Lui_shell.set_window_title "");
  let item = Lui_shell.status_item_create ~tag:1 () in
  Lui_shell.status_item_set_title item "LUI";
  let spec label id =
    Lui_shell.Item
      { Lui_shell.label = label; Lui_shell.id = id;
        enabled = true; checked = false } in
  Lui_shell.status_item_set_menu item
    (Some
       (Lui_shell.menu ~title:"lui_window"
          [ spec "show toast" 1;
            spec "notify" 2;
            spec "copy stats" 3;
            spec "dump a11y" 4;
            Lui_shell.Separator;
            spec "quit" 9 ]));
  Lui_shell.set_menu_handler
    (Some
       (fun id ->
          let post action =
            Queue.add action pending;
            Option.iter (fun (s : surf) -> Sdl.push_expose_event s.driver.sdl)
              (Multi.find_focused windows)
          in
          match id with
          | 1 -> post (Terminal_app.Open Terminal_app.P_toast)
          | 2 -> post Terminal_app.Req_notify
          | 3 -> post Terminal_app.Req_clipboard
          | 4 -> post Terminal_app.Req_a11y
          | 9 -> Sdl.push_quit_event ()
          | _ -> ()))

(* ---------- main ---------- *)

(* SDL waits for its event queue, not for Unix fds. Use a private event
   (not Exposed, which forces a redundant paint) solely to end that wait. *)
let with_session_wakes loop =
  if !headless then loop ignore else
  let module Raw = Sdl3.Sdl in
  let typ = Raw.Event.registers 1 in
  if typ < Raw.event_user || typ >= Raw.event_last then
    failwith "could not register session wake event";
  let event = Raw.Event.create ~typ () in
  Mlwin.Socket_wake.with_monitor ~notify:(fun () -> ignore (Raw.Event.push event))
    (fun arm -> loop (fun () -> Terminal_app.arm_session_wakes arm))

let () =
  let args = List.tl (Array.to_list Sys.argv) in
  (match args with ["--resume-exec";file] ->
     (try Session_server.Resume.exec_once file with _ ->
       (* Never display argv or a diagnostic containing unescaped record data. *)
       prerr_endline "mlrex: could not resume program"; exit 126)
   | _ -> ());
  if args = ["--server"] then (Session_server.run ~init_shell:Terminal_app.ensure_shell_integration (); exit 0);
  Sys.set_signal Sys.sigpipe Signal_ignore;
  match parse_args (List.filter ((<>) "--restore") args) with
  | Error msg ->
    warn "%s\nusage: mlrex --server\n   or: mlrex [--restore] [--width N] [--height N] [--headless N] [--windows N] [--drop-file PATH]"
      msg;
    exit 2
  | Ok c ->
  cfg := c;
  Terminal_app.window_px := (c.width, c.height);
  headless := Option.is_some c.headless_frames;
  if not Terminal_app.files_enabled then Session_client.isolate_headless ();
  if !headless then begin
    Unix.putenv "SDL_VIDEODRIVER" "dummy";
    let clipboard = ref None in
    Terminal_app.desktop := {
      clipboard_read = (fun () -> !clipboard);
      clipboard_write = (fun text -> clipboard := Some text; true);
      set_cursor = ignore; confirm_uri = (fun _ -> false);
      notify = (fun title body -> log "notification %S %S" title body);
      launch_uri = (fun uri -> log "link request %S" uri);
    }
  end;
  (* Renderer selection on macOS: Metal is preferred, GL on request
     (LUI_GPU=gl|opengl) or as fallback, CPU on LUI_GPU=0|cpu. *)
  let env = try Sys.getenv "LUI_GPU" with Not_found -> "" in
  use_cpu := env = "0" || env = "cpu";
  prefer_metal :=
    not !headless && not !use_cpu && env <> "gl" && env <> "opengl";
  sdl_ok (Sdl.init Sdl.Init.(video + events));
  last_activity_s := perf_s ();
  Lui_resource.set_completion_wake (fun () ->
    try Sdl.run_on_main_thread ignore with _ -> ());
  (* GL context requirements from lui_gl.mli: OpenGL 3.3 core,
     double-buffered. Attributes are hints — SDL may refuse or
     substitute, in which case Lui_gl.init fails and the no-op
     renderer exercises the loop instead. *)
  sdl_ok (Sdl.gl_set_attribute Sdl.Gl.context_major_version 3);
  sdl_ok (Sdl.gl_set_attribute Sdl.Gl.context_minor_version 3);
  sdl_ok
    (Sdl.gl_set_attribute Sdl.Gl.context_profile_mask
       Sdl.Gl.context_profile_core);
  sdl_ok (Sdl.gl_set_attribute Sdl.Gl.doublebuffer 1);
  (* The dummy video driver refuses an OpenGL window entirely, the
     CPU path does not need one, and Metal attaches its own layer to
     a plain window — the opengl flag is only set when a GL context
     will actually be created. *)
  let restored = if Terminal_app.files_enabled then restore_models () else None in
  (match restored with
   | Some (focus,ms) -> show_models ~focus ms
   | None ->
     (* Keep an unreadable/newer session for recovery instead of replacing
        it on exit. An explicit Save Session still replaces the file. *)
     if Terminal_app.files_enabled && Sys.file_exists (Filename.concat (Mlwin.Files.dir ()) "session.json")
     then autosave := false;
     show_models (List.init c.windows (fun _ ->
       let m = Terminal_app.initial () in m.dimensions := c.width,c.height; m)));
  (* A forced client exit runs no OCaml shutdown hooks. Publish the stable
     IDs before accepting input and again after each structural edit. *)
  auto_save ();
  if not !headless then setup_shell ();
  let script = Sys.getenv_opt "MLREX_SCRIPT" |> Option.fold ~none:[||]
    ~some:(fun s -> Array.of_list (String.split_on_char ',' s)) in
  let script_step = match Option.bind (Sys.getenv_opt "MLREX_SCRIPT_STEP") int_of_string_opt with
    | Some n when !headless && n > 0 -> n | _ -> 20 in
  frames_target := c.headless_frames;
  let e = Sdl.Event.create () in
  let continue () =
    (not !quit)
    && (match !frames_target with
        | Some n ->
          (* Run until the slowest window reached the target. *)
          let m = ref max_int in
          Multi.iter windows (fun s -> m := min !m s.driver.frame);
          !m < n
        | None -> Multi.count windows > 0)
  in
  with_session_wakes (fun arm_wakes ->
  while continue () do
    let t0 = perf_s () in
    drain_events e;
    (* Terminal pump: drain the shell's output into the ghostty model,
       then nudge the app so reactive rows re-render. *)
    service_session_requests ();
    let focused = if !headless then Multi.find_focused windows
      else Multi.find windows (Multi.focused windows) in
    Option.iter (fun (s:surf) -> Terminal_app.activate (Lui_app.model s.driver.app)) focused;
    let now = if !headless then !headless_elapsed +. float !iter_no *. Lazy.force simulated_dt else t0 in
    Terminal_app.reap_sessions ();
    Multi.iter windows (fun s ->
      let activity = Terminal_app.pump_window ~now
        ~focused:(Option.exists (fun f -> f == s) focused) (Lui_app.model s.driver.app) in
      if activity > 0 then begin
        if not !headless then last_activity_s := now;
        s.driver.content_dirty <- true;
        if frame_stats then log "pump_stats: time_s=%.6f activity=%d" (perf_s ()) activity
      end);
    if now -. !last_drag_tick >= 0.25 then begin
      last_drag_tick := now;
      if Terminal_app.auto_scroll_tick () then
        Multi.iter windows (fun s -> s.driver.content_dirty <- true)
    end;
    (* Synthetic drop injection fires once rects exist (iteration 1
       populated them): the pointer is moved onto the well first,
       matching where a real SDL drop would land. Multi-window runs
       additionally route a Tab into the LAST window — a deterministic
       input that proves per-window routing and diverges its scene. *)
    (match Sys.getenv_opt "MLREX_WRITE" with
     | Some bytes when not !inject_fired && Unix.gettimeofday() -. !boot_t0 > 2.0 ->
       inject_fired := true;
       Printf.eprintf "inject fire iter=%d\n%!" !iter_no;
       Terminal_app.inject_input_debug bytes
     | _ -> ());
    (if !iter_no >= 10 && (!iter_no-10) mod script_step=0 then
       let idx = (!iter_no - 10) / script_step in
       if idx < Array.length script then begin
         let act = match script.(idx) with
           | "newtab" -> Some Terminal_app.New_tab
           | "closetab" -> Some Terminal_app.Close_tab
           | "split" -> Some Terminal_app.Split_right
           | "splitdown" -> Some Terminal_app.Split_down
           | "nexttab" -> Some Terminal_app.Next_tab
           | "closepane" -> Some Terminal_app.Close_pane
           | "undo" -> Some Terminal_app.Undo_close
           | ("float" | "newfloat" | "dock" | "minimize" | "minimizeall" | "restoreall" | "layout") as tag ->
             Some (Terminal_app.cmd_action tag)
           | "palette" -> Some Terminal_app.Palette_toggle
           | "scrollup" -> Some (Terminal_app.Scroll_rows 5)
           | "scrolldown" -> Some (Terminal_app.Scroll_rows (-5))
           | "splitleft" -> Some Terminal_app.Split_left
           | "splitup" -> Some Terminal_app.Split_up
           | _ -> None
         in
         match act with
         | Some a ->
           if not !headless then last_activity_s := now;
           (match Multi.first windows with
            | Some st -> ignore (Lui_app.send st.driver.app a)
            | None -> ())
         | None -> Option.iter (fun st -> script_input st script.(idx)) (Multi.first windows)
       end);
    if !headless && !iter_no = 1 then begin
      (match Multi.first windows with
       | Some s -> inject_drops s
       | None -> ());
      if c.windows > 1 then
        match Multi.last windows with
        | Some s ->
          apply_actions s
            (Multi.dispatch s
               (Input.Key_down (Input.Tab, Input.mods_none, false)))
        | None -> ()
    end;
    (let idle_s = Float.max 0. (now -. !last_activity_s) in
     let phase = if !headless then int_of_float (Unix.gettimeofday () *. 2.)
       else if idle_s >= cursor_idle_s then -1
       else int_of_float (idle_s *. 2.) in
     if phase <> !blink_phase then begin
       blink_phase := phase;
       Terminal_app.blink_on := phase < 0 || phase mod 2 = 0;
       Multi.iter windows (fun s -> s.driver.content_dirty <- true)
     end);
    (* Wake for input or the next frame or UI timer, not a periodic poll. *)
    let wait_ms = ref Float.infinity in
    Multi.iter windows (fun s ->
        let pan_deadline = Terminal_app.service_pan_deadlines (Lui_app.model s.driver.app)
          ~now:(surface_time_s s) in
        (match tick s ~t0 with
         | Frame.Wait_ms ms -> wait_ms := Float.min !wait_ms ms
         | Frame.Present when Frame.dirty s.driver.sched || s.driver.spring_time <> None ||
                              Lui_app.model s.driver.app != s.driver.published_model ||
                              Ui.want_frame s.ui s.host ->
           wait_ms := 0.  (* arm the next display callback immediately *)
         | Frame.Present | Frame.Idle -> ());
        wait_ms := Float.min !wait_ms (1000. *. Float.max 0. (pan_deadline -. surface_time_s s));
        let now_ms = perf_s () *. 1000. in
        wait_ms :=
          Float.min !wait_ms
            (fold_wait_ms
               ~ui_deadline_ms:(Ui.next_input_deadline s.ui)
               ~clock_delay_ms:(Lui_clock.next_delay (Lui_app.clock s.driver.app))
               ~host_wants_frame:false
               ~now_ms));
    if !(Terminal_app.layout_dirty) then begin
      Terminal_app.layout_dirty := false; auto_save ()
    end;
    incr iter_no;
    if !iter_no = 2 && not !headless then Mlwin.unify ();
    (* Blink, drag and debug injection have a bounded idle interval. Pane
       traffic wakes the SDL wait independently of this heartbeat. *)
    wait_ms := Float.min !wait_ms 250.;
    (* keep the loop turning while scripted test actions remain *)
    if Array.length script > 0 && (!iter_no - 10) / script_step < Array.length script
    then wait_ms := Float.min !wait_ms 100.;
    if not !headless && continue () then begin
      (* Arm *after* the pump and input dispatch. If there are bytes left
         after a fairness budget, or bytes arrived in between, registration
         fires immediately. Never subscribe to an idle writable socket. *)
      if !wait_ms > 0. then arm_wakes ();
      Lui_metal.set_sdl_waiting true;
      let received =
        Fun.protect ~finally:(fun () -> Lui_metal.set_sdl_waiting false) (fun () ->
          if !wait_ms = Float.infinity then Sdl.wait_event (Some e)
          else Sdl.wait_event_timeout (Some e)
            (int_of_float (Float.ceil (Float.max 0. !wait_ms)))) in
      Option.iter raise !live_resize_error;
      (* Dispatch the wake event now. The very next loop drains all following
         packets before its frame decision; no second empty Cocoa pump here. *)
      if received then handle_sdl_event e
    end
  done);
  Multi.iter windows (fun s ->
      stats_report s.driver.stats
        (!(s.driver.renderer_cell)).Lui_host.name;
      log "win=%d a11y: %d nodes" s.driver.idx
        (Lui_a11y.node_count s.driver.a11y));
  (match !frames_target with
   | Some _ ->
     if c.windows = 1 then
       (match Multi.first windows with
        | Some s ->
          log "headless done: frames=%d checksum=%016Lx" s.driver.frame
            (Checksum.value s.driver.checksum)
        | None -> ())
     else
       Multi.iter windows (fun s ->
           log "win=%d done: frames=%d checksum=%016Lx" s.driver.idx
             s.driver.frame (Checksum.value s.driver.checksum))
   | None -> ());
  (* Tear down every surface, then SDL. Collect the ids first since
     [close_window] mutates the registry while iterating. *)
  auto_save ();
  let ids = ref [] in
  Multi.iter windows (fun s -> ids := s.Multi.id :: !ids);
  List.iter close_window !ids;
  Mlwin.release_cursors ();
  Sdl.quit ()

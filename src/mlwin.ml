external unify : unit -> unit = "mlwin_unify"
external move_window : float -> float -> unit = "mlwin_move_window"
external frame : unit -> float * float * float * float = "mlwin_frame"
external mouse_screen : unit -> float * float = "mlwin_mouse_screen"
external screen_max_fps : nativeint -> int = "mlwin_screen_max_fps"
external confirm_open_uri : string -> bool = "mlwin_confirm_open_uri"
external invalidate_ime_coordinates : nativeint -> unit = "mlwin_invalidate_ime_coordinates"

(* Going directly to NSCursor leaves SDL's current cursor unchanged: a
   subsequent Cocoa cursor refresh can restore the arrow mid-hover. *)
let cursors = Hashtbl.create 5
let set_cursor shape =
  let open Lui_sdl3 in
  let cursor = match Hashtbl.find_opt cursors shape with
    | Some c -> Some c
    | None ->
      let kind = System_cursor.(match shape with
        | "resize-x" -> sizewe | "resize-y" -> sizens | "ibeam" -> ibeam | "hand" -> hand
        | _ -> arrow) in
      Result.to_option (create_system_cursor kind) |> Option.map (fun c ->
        Hashtbl.add cursors shape c; c) in
  Option.iter Lui_sdl3.set_cursor cursor

let release_cursors () =
  Hashtbl.iter (fun _ c -> Lui_sdl3.destroy_cursor c) cursors;
  Hashtbl.clear cursors

module Socket_wake = struct
  external create : unit -> Unix.file_descr = "mlwin_wake_queue"
  external arm : Unix.file_descr -> Unix.file_descr -> bool -> unit = "mlwin_wake_arm"
  external wait : Unix.file_descr -> Unix.file_descr -> bool = "mlwin_wake_wait"

  let with_monitor ~notify run =
    let q = create () in
    Fun.protect ~finally:(fun () -> Unix.close q) @@ fun () ->
    Unix.set_close_on_exec q;
    let r,w = Unix.pipe ~cloexec:true () in
    Fun.protect ~finally:(fun () -> Unix.close r) @@ fun () ->
    let worker =
      try
        arm q r false;
        Domain.spawn (fun () -> while wait q r do notify () done)
      with exn -> Unix.close w; raise exn in
    (* EOF on the private pipe wakes kevent, even with no panes left. Join
       before releasing the queue or tearing down the SDL event subsystem. *)
    Fun.protect ~finally:(fun () -> Unix.close w; Domain.join worker)
      (fun () -> run (arm q))
end

(* Small local files; use the bridge's string/number codec so paths, unicode
   and escaped titles have the same representation as the rest of the UI. *)
module Files = struct
  type json = Obj of (string * json) list | Arr of json list | Str of string
            | Int of int | Num of float | Bool of bool | Null
  let invalid () = invalid_arg "invalid mlrex JSON"
  let decode s =
    let pos = ref 0 in
    let peek () =
      pos := Lui_json.skip_space s !pos;
      if !pos < String.length s then s.[!pos] else '\000' in
    let eat c = if peek () <> c then invalid (); incr pos in
    let string () =
      eat '"';
      let v, i = Lui_json.parse_string s !pos in
      pos := i; v in
    let items closing f =
      let rec loop acc =
        let acc = f () :: acc in
        if peek () = ',' then (eat ','; loop acc)
        else (eat closing; List.rev acc) in
      if peek () = closing then (eat closing; []) else loop [] in
    let rec value depth =
      if depth > 128 then invalid ();
      match peek () with
      | '{' -> eat '{'; Obj (items '}' (fun () ->
          let key = string () in eat ':'; key, value (depth + 1)))
      | '[' -> eat '['; Arr (items ']' (fun () -> value (depth + 1)))
      | 'n' -> pos := Lui_json.expect s !pos "null"; Null
      | _ ->
        let v, i = Lui_json.parse_value s !pos in pos := i;
        match v with String s -> Str s | Bool b -> Bool b | Int n -> Int n
        | Float n when Float.is_finite n -> Num n | Float _ -> invalid () in
    let v = value 0 in
    if Lui_json.skip_space s !pos <> String.length s then invalid (); v

  let encode v =
    let b = Buffer.create 256 in
    let char = Buffer.add_char b and text = Buffer.add_string b in
    let list f xs = List.iteri (fun i x -> if i > 0 then char ','; f x) xs in
    let rec add = function
      | Obj xs -> char '{'; list (fun (k,v) -> Lui_wire.add_quoted b k; char ':'; add v) xs; char '}'
      | Arr xs -> char '['; list add xs; char ']'
      | Str s -> Lui_wire.add_quoted b s | Int n -> text (string_of_int n)
      | Num n -> text (Printf.sprintf "%.17g" n)
      | Bool b' -> text (string_of_bool b') | Null -> text "null" in
    add v; char '\n'; Buffer.contents b

  let dir () = match Sys.getenv_opt "MLREX_HOME" with
    | Some d when d <> "" -> d
    | _ ->
      let home = match Sys.getenv_opt "HOME" with
        | Some h when h <> "" -> h | _ -> (Unix.getpwuid (Unix.getuid ())).pw_dir in
      Filename.concat home ".mlrex"
  let max_bytes = 4 * 1024 * 1024
  let read name =
    let path = Filename.concat (dir ()) name in
    if not (Sys.file_exists path) then None else
    Some (In_channel.with_open_bin path (fun ic ->
      let n = in_channel_length ic in
      if n > max_bytes then invalid ();
      decode (really_input_string ic n)))

  let write name value =
    let content = encode value in
    if String.length content > max_bytes then invalid ();
    let dir = dir () in
    (try Unix.mkdir dir 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
    let path, oc = Filename.open_temp_file ~temp_dir:dir ".mlrex-" ".tmp" in
    Fun.protect ~finally:(fun () ->
      close_out_noerr oc; try Sys.remove path with Sys_error _ -> ()) (fun () ->
      output_string oc content; close_out oc;
      Unix.rename path (Filename.concat dir name))

  let guarded name fallback f =
    try f () with
    | (Sys_error _ | Unix.Unix_error _ | Invalid_argument _ | Lui_json.Parse_error _ | Not_found) as e ->
      Printf.eprintf "mlrex: %s: %s\n%!" name (Printexc.to_string e); fallback
end

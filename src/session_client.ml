(* A pane owns a subscription, never a PTY or child PID. Independent streams
   let a large replay in one pane coexist with latency-sensitive live panes. *)
open Session_wire

type t = { id : string; fd : Unix.file_descr; rx : reader; tx : writer; mutable closed : bool }
let close t = if not t.closed then begin
  t.closed <- true; Unix.close t.fd; Queue.clear t.tx.q
end

let new_id = Session_wire.random_id

let connect () =
  let fd = Unix.socket ~cloexec:true PF_UNIX SOCK_STREAM 0 in
  try Unix.connect fd (ADDR_UNIX (endpoint ()));
    if not (same_user fd) then failwith "session server is not owned by this user";
    Unix.set_nonblock fd; fd
  with exn -> Unix.close fd; raise exn

let launchers = ref []
let reap () =
  launchers := List.filter (fun pid -> try fst (Unix.waitpid [WNOHANG] pid) = 0
    with Unix.Unix_error (EINTR,_,_) -> true | Unix.Unix_error (ECHILD,_,_) -> false) !launchers

let unavailable = function Unix.ENOENT | ECONNREFUSED | ECONNRESET -> true | _ -> false
let ensure () =
  private_dir ();
  try connect () with Unix.Unix_error (e,_,_) when unavailable e ->
    let null = Unix.openfile "/dev/null" [O_RDWR; O_CLOEXEC] 0 in
    let exe = Sys.executable_name in
    let pid = Fun.protect ~finally:(fun () -> Unix.close null) (fun () ->
      Unix.create_process exe [|exe;"--server"|] null null null) in
    launchers := pid :: !launchers;
    let until = Unix.gettimeofday () +. 4. in
    let rec retry () =
      try connect () with Unix.Unix_error (e,_,_) when unavailable e && Unix.gettimeofday () < until ->
        Unix.sleepf 0.01; retry () in
    retry ()

let send t msg = enqueue t.tx (encode msg)
let with_io t f = if not t.closed then
  try f () with
  | Unix.Unix_error (e,_,_) when would_block e -> ()
  | End_of_file | Invalid | Unix.Unix_error _ -> close t
let push t msg = with_io t (fun () -> send t msg; flush t.fd t.tx)

let wait fd ~write until =
  let timeout = until -. Unix.gettimeofday () in
  if timeout <= 0. then failwith "session server timed out";
  let r,w,_ = Unix.select (if write then [] else [fd]) (if write then [fd] else []) [] timeout in
  if r=[] && w=[] then failwith "session server timed out"
let drain fd tx until =
  while tx.pending > 0 do
    flush fd tx; if tx.pending > 0 then wait fd ~write:true until
  done

let open_pane ~id ~cwd ~cols ~rows ~shell =
  let open_stream fd = {id;fd;rx=reader ();tx=writer ();closed=false} in
  let probe = open_stream (ensure ()) in
  let until = Unix.gettimeofday () +. 4. in
  let rec recv t = try receive t.fd t.rx with
    | Unix.Unix_error (e,_,_) when would_block e -> wait t.fd ~write:false until; recv t in
  (* An existing v1 daemon closes an unknown hello. Negotiate before Create,
     so falling back cannot start or detach a second child. *)
  let t = try
    send probe Hello_reports; drain probe.fd probe.tx until;
    if recv probe <> Pong then raise Invalid; probe
  with
  | End_of_file | Unix.Unix_error ((EPIPE | ECONNRESET),_,_) ->
    close probe;
    let legacy = open_stream (connect ()) in send legacy Hello; legacy
  | exn -> close probe; raise exn in
  try
    send t (Create (id,cwd,cols,rows,[shell])); send t (Attach id);
    drain t.fd t.tx until;
    match recv t with
    | Attached (k,c,r,created) when k=id -> t,c,r,created
    | Error why -> failwith why | _ -> raise Invalid
  with exn -> close t; raise exn

let write t bytes = with_io t (fun () ->
  let rec loop off = if off < Bytes.length bytes then begin
    let n = min chunk (Bytes.length bytes - off) in
    send t (Write (t.id,Bytes.sub_string bytes off n)); loop (off+n)
  end in
  loop 0; flush t.fd t.tx)
let resize t ~cols ~rows = push t (Resize (t.id,cols,rows))
let poll t output = with_io t (fun () ->
  flush t.fd t.tx;
  for _ = 1 to 16 do
    match receive t.fd t.rx with
    | Output (id,s) when id=t.id -> output ~replay:false ~reports:false s
    | Report_output (id,s) when id=t.id ->
      (* A query flood must not accumulate unbounded generated input behind a
         stopped PTY. Never shed keyboard/paste bytes already queued. *)
      output ~replay:false ~reports:(t.tx.pending < max_frame) s
    | Replay (id,s) when id=t.id -> output ~replay:true ~reports:false s
    | Exited id when id=t.id -> raise End_of_file
    | _ -> raise Invalid
  done)

(* Use a separate control stream even for an exited pane: its data socket
   may already be closed, or have megabytes of paste waiting to be written. *)
let control msg =
  try
    let fd = match msg with
      (* The user can close an exited pane after its daemon has crashed.
         Route forget through the lock-holding daemon even then, rather
         than leave a command revivable via an older saved layout. *)
      | Kill id when valid_id id && Sys.file_exists (resume_path id) -> ensure ()
      | _ -> connect () in
    Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
      let tx = writer () in enqueue tx (encode Hello); enqueue tx (encode msg);
      drain fd tx (Unix.gettimeofday () +. 1.))
  with Unix.Unix_error _ | End_of_file | Failure _ -> ()

let isolate_headless () =
  let dir = Filename.temp_dir ~perms:0o700 "mlrex-headless-" "" in
  Unix.putenv "MLREX_HOME" dir;
  at_exit (fun () ->
    control Shutdown;
    List.iter (fun name -> try Unix.unlink (Filename.concat dir name)
      with Unix.Unix_error (ENOENT,_,_) -> ()) ["server.sock";"server.lock"];
    Unix.rmdir dir)

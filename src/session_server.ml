(* All PTYs belong to this process, including while no views are attached. *)
open Session_wire

external spawn : string -> int -> int -> string ->
  (string array * (string * string * string * bool)) -> Unix.file_descr * int
  = "mlpty_spawn_session"
external resize : Unix.file_descr -> int -> int -> unit = "mlpty_resize"
external foreground : Unix.file_descr -> int = "mlpty_foreground_group"

(* Consume the private OSC before the replay ring, not in each attached
   renderer. Keep only a possible prefix and a bounded body between reads. *)
module Osc7577 = struct
  let prefix = "\027]7577;"
  let limit = 8192
  type state = Text | Prefix of int | Body | Body_escape
             | Other_string of bool * bool  (* BEL terminates, preceding ESC *)
  type scanner = { mutable state : state; body : Buffer.t; mutable overflow : bool }
  let scanner () = {state=Text; body=Buffer.create 256; overflow=false}

  let filter t input len ~report ~emit =
    let literal s = emit (Bytes.unsafe_of_string s) 0 (String.length s) in
    let finish () =
      t.state <- Text;
      if not t.overflow then report (Buffer.contents t.body);
      Buffer.clear t.body in
    let rec loop i = if i < len then
      let c = Bytes.get input i in
      match t.state with
      | Text ->
        let rec span j = if j < len && Bytes.get input j <> '\027' then span (j+1) else j in
        let j = span i in
        emit input i (j-i);
        if j < len then (t.state <- Prefix 1; loop (j+1))
      | Prefix n when c = prefix.[n] ->
        if n+1 = String.length prefix then begin
          t.state <- Body; t.overflow <- false; Buffer.clear t.body
        end else t.state <- Prefix (n+1);
        loop (i+1)
      | Prefix n ->
        literal (String.sub prefix 0 n);
        if n=1 && List.mem c ['P';'^';'_';'X'] then begin
          emit input i 1; t.state <- Other_string (false,false); loop (i+1)
        end else begin
          t.state <- (if n>=2 then Other_string (true,false) else Text); loop i
        end
      | Other_string (bel,esc) ->
        (* Preserve unrelated control strings (including DCS passthrough). *)
        let rec pass j esc =
          if j = len then (t.state <- Other_string (bel,esc); emit input i (j-i))
          else let c = Bytes.get input j in
            if (bel && c='\007') || (esc && c='\\') || c='\024' || c='\026' then
              (emit input i (j+1-i); t.state <- Text; loop (j+1))
            else pass (j+1) (c='\027') in
        pass i esc
      | Body ->
        (match c with
         | '\007' -> finish ()
         | '\027' -> t.state <- Body_escape
         | '\024' | '\026' -> Buffer.clear t.body; t.state <- Text
         | _ -> if Buffer.length t.body < limit then Buffer.add_char t.body c
                else t.overflow <- true);
        loop (i+1)
      | Body_escape ->
        if c='\\' then (finish (); loop (i+1))
        else (Buffer.clear t.body; t.state <- Prefix 1; loop i)
    in loop 0

  exception Malformed
  let require ok = if not ok then raise Malformed
  let text s =
    let rec loop i = if i < String.length s then begin
      let u = String.get_utf_8_uchar s i in
      let n = Uchar.to_int (Uchar.utf_decode_uchar u) in
      require (Uchar.utf_decode_is_valid u && n >= 32 && (n < 127 || n > 159));
      loop (i + Uchar.utf_decode_length u)
    end in loop 0; s

  let decode64 s =
    let len = String.length s in
    let n = Option.value ~default:len (String.index_opt s '=') in
    require (n mod 4 <> 1 && (len=n ||
      (len mod 4=0 && len-n<=2 && String.for_all ((=) '=') (String.sub s n (len-n)))));
    let out = Buffer.create n and bits = ref 0 and acc = ref 0 in
    for i=0 to n-1 do
      let v = match s.[i] with
        | 'A'..'Z' as c -> Char.code c - 65 | 'a'..'z' as c -> Char.code c - 97 + 26
        | '0'..'9' as c -> Char.code c - 48 + 52 | '+' -> 62 | '/' -> 63
        | _ -> raise Malformed in
      acc := (!acc lsl 6) lor v; bits := !bits + 6;
      if !bits >= 8 then begin
        bits := !bits - 8; Buffer.add_char out (Char.chr (!acc lsr !bits));
        acc := !acc land ((1 lsl !bits)-1)
      end
    done;
    require (!acc=0); text (Buffer.contents out)

  let valid_exe s = s <> "" && (s.[0]='/' ||
    (s.[0]<>'-' && s<>"." && s<>".." && not (String.contains s '/')))
  let decimal s = if s="" || s.[0]='0' ||
    not (String.for_all (function '0'..'9' -> true | _ -> false) s) then None
    else int_of_string_opt s
  external mac : string -> string -> string -> bool = "mlpty_resume_mac"
  type action = Ignore | Reject of int | Clear of int * int
              | Set of int * int * string list * string option

  let verify ~token ~now ~times body =
    let len = String.length body in
    if token="" || len<69 || String.sub body (len-69) 5 <> ":mac=" then Ignore else
    let raw = String.sub body 0 (len-69) in
    if not (mac raw token (String.sub body (len-64) 64)) then Ignore else
    let pairs = String.split_on_char ':' raw |> List.map (fun pair ->
      match String.index_opt pair '=' with
      | None -> "",pair
      | Some i -> String.sub pair 0 i,String.sub pair (i+1) (String.length pair-i-1)) in
    (* No authority to invalidate a record without an unambiguous owner
       and a verifiably fresh timestamp, even after authenticating. *)
    let number key =
      match List.filter_map (fun (k,v) -> if k=key then Some v else None) pairs with
      | v::vs when List.for_all ((=) v) vs -> decimal v | _ -> None in
    match number "time",number "pid" with
    | Some time, Some pid when time >= now-60 && time <= now+60 &&
        not (Option.exists (fun accepted -> time < accepted) (Hashtbl.find_opt times pid)) ->
      (try
         let seen = Hashtbl.create 8 in
         List.iter (fun (k,v) ->
           require (k<>"" && k<>"mac" && not (Hashtbl.mem seen k) &&
             String.for_all (function 'a'..'z' -> true | _ -> false) k &&
             String.for_all (function 'a'..'z'|'A'..'Z'|'0'..'9'|'_'|'.'|','|'+'|'/'|'='|'-' -> true | _ -> false) v);
           Hashtbl.add seen k v) pairs;
         let key = Hashtbl.find_opt seen in
         Option.iter (fun v -> require (List.for_all (fun k ->
           List.mem k ["pid";"time";"mac";"argv";"clear";"cwd";"need"])
             (String.split_on_char ',' v))) (key "need");
         let cwd = Option.map (fun s -> let p = decode64 s in
           require (not (Filename.is_relative p)); p) (key "cwd") in
         match key "argv",key "clear" with
         | None, Some "1" -> Clear (pid,time)
         | Some s, None ->
           let argv = List.map decode64 (String.split_on_char ',' s) in
           require (List.length argv <= 128 && valid_exe (List.hd argv));
           Set (pid,time,argv,cwd)
         | _ -> raise Malformed
       with Malformed -> Reject pid)
    | _ -> Ignore
end

module Resume = struct
  open Mlwin.Files
  external owner : int -> int -> (int * string) option = "mlpty_resume_owner"
  type record = { uid:int; pid:int; time:int; argv:string list; cwd:string;
                  explicit:bool; first:bool }
  type held = { pid:int; start:int; mutable missing_since:float option }
  type pane = { token:string; times:(int,int) Hashtbl.t; mutable held:held option;
                scanner:Osc7577.scanner; root:int; id:string }

  external ordinary_user : unit -> bool = "mlpty_resume_unprivileged"
  let safe f fallback = try f () with
    | Unix.Unix_error _ | Sys_error _ | End_of_file | Invalid_argument _
    | Lui_json.Parse_error _ | Not_found | Osc7577.Malformed -> fallback
  let is_private st = st.Unix.st_uid = Unix.geteuid () && st.st_perm land 0o077 = 0
  let folder () = Filename.concat (dir ()) resume_dir
  let remove p = try Unix.unlink p with Unix.Unix_error (ENOENT,_,_) -> ()
  (* Validate the descriptor whose bytes are decoded, not just the path
     inspected before opening. In particular, never follow a replaced file
     or block on an unexpected FIFO in a misconfigured state directory. *)
  let read_checked p ~limit ~permitted =
    let before = Unix.lstat p in
    if before.st_kind<>S_REG then invalid ();
    let fd = Unix.openfile p [O_RDONLY; O_CLOEXEC; O_NONBLOCK] 0 in
    let ic = Unix.in_channel_of_descr fd in
    Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
      let st = Unix.fstat fd in
      if st.st_kind<>S_REG || st.st_dev<>before.st_dev || st.st_ino<>before.st_ino ||
         st.st_uid<>Unix.geteuid () || st.st_size>limit || not (permitted st) then invalid ();
      decode (really_input_string ic st.st_size))
  let enabled () = safe (fun () ->
    ordinary_user () && match read_checked (Filename.concat (dir ()) "config.json")
      ~limit:max_bytes ~permitted:(fun st -> st.st_perm land 0o022=0) with
      | Obj fields -> List.filter (fun (k,_) -> k="resume_policy") fields =
          ["resume_policy", Str "verify-mac-only"]
      | _ -> false) false
  let init () =
    let on = enabled () in
    safe (fun () ->
      let d = folder () in
      if on then (try Unix.mkdir d 0o700 with Unix.Unix_error (EEXIST,_,_) -> ());
      let st = Unix.lstat d in
      if not (is_private st && st.st_kind=S_DIR) then false else begin
        (* A handoff abandoned during startup must never be replayed. *)
        Sys.readdir d |> Array.iter (fun f ->
          if String.starts_with ~prefix:".once-" f ||
             (not on && Filename.check_suffix f ".json") then remove (Filename.concat d f));
        on
      end) false

  let json (r:record) =
    Obj ["version",Int 1; "uid",Int r.uid; "pid",Int r.pid;
      "time",Int r.time; "argv",Arr (List.map (fun s -> Str s) r.argv); "cwd",Str r.cwd;
      "explicit",Bool r.explicit; "first",Bool r.first]
  let read_record p =
    let parent = Unix.lstat (Filename.dirname p) in
    if not (is_private parent && parent.st_kind=S_DIR) then invalid ();
    let fields = match read_checked p ~limit:(64*1024)
      ~permitted:(fun st -> is_private st && st.st_nlink=1) with
      | Obj kv -> kv | _ -> invalid () in
    let field k = List.assoc k fields in
    let int k = match field k with Int n -> n | _ -> invalid ()
    and bool k = match field k with Bool b -> b | _ -> invalid ()
    and str = function Str s -> Osc7577.text s | _ -> invalid () in
    let uid = int "uid" in
    if int "version"<>1 || uid<>Unix.geteuid () || not (ordinary_user ()) then invalid ();
    let argv = match field "argv" with Arr args -> List.map str args | _ -> invalid () in
    let cwd = str (field "cwd") in
    if argv=[] || List.length argv > 128 || not (Osc7577.valid_exe (List.hd argv)) ||
       Filename.is_relative cwd then invalid ();
    {uid;pid=int "pid";time=int "time";argv;cwd;explicit=bool "explicit";first=bool "first"}

  let forget p =
    remove (resume_path p.id); p.held <- None
  let invalidate p pid = if Option.exists (fun h -> h.pid=pid) p.held then forget p
  let accept p body =
    let now = int_of_float (Unix.time ()) in
    match Osc7577.verify ~token:p.token ~now ~times:p.times body with
    | Ignore -> ()
    | Reject pid -> invalidate p pid
    | Clear (pid,time) ->
      let valid = Option.is_some (owner p.root pid) ||
        Option.exists (fun h -> h.pid=pid) p.held in
      invalidate p pid;
      if valid then Hashtbl.replace p.times pid time
    | Set (pid,time,argv,cwd) ->
      match owner p.root pid with
      | None -> invalidate p pid
      | Some (start,os_cwd) ->
        let dir = match cwd with Some d -> d | None ->
          if safe (fun () -> not (Filename.is_relative (Osc7577.text os_cwd))) false
          then os_cwd else Sys.getcwd () in
        let record = {uid=Unix.geteuid ();pid;time;argv;cwd=dir;
                      explicit=Option.is_some cwd;first=pid=p.root} in
        if safe (fun () -> write (resume_name p.id) (json record); true) false then begin
          p.held <- Some {pid;start;missing_since=None};
          Hashtbl.replace p.times pid time
        end else invalidate p pid

  let maintain p now =
    Option.iter (fun h ->
      if Option.exists (fun (start,_) -> start=h.start) (owner p.root h.pid)
      then h.missing_since <- None
      else match h.missing_since with
      | None -> h.missing_since <- Some now
      | Some since when now -. since >= 2. -> forget p
      | Some _ -> ()) p.held

  (* Atomic rename consumes the durable record *before* starting the shell.
     The helper receives only a path, never shell text or a saved environment. *)
  let take id shell args =
    let p = resume_path id in
    safe (fun () ->
      let st = Unix.lstat (folder ()) in
      if st.st_kind<>S_DIR || not (is_private st) then invalid ();
      let once = Filename.concat (Unix.realpath (folder ())) (".once-" ^ random_id ()) in
      Unix.rename p once;
      let launch = safe (fun () ->
        let r = read_record once in
        if args<>[] || not (List.mem shell ["/bin/zsh";"/bin/bash";"/bin/sh"]) then None else
        let exists = safe (fun () -> Sys.is_directory r.cwd) false in
        if r.explicit && not exists then None else
        let cwd = if exists then r.cwd else Sys.getcwd () in
        if not exists then write (Filename.concat resume_dir (Filename.basename once))
          (json {r with cwd});
        Some (once,r.first,cwd)) None in
      if launch=None then remove once;
      launch) None

  let exec_once p =
    (* Open/validate in the protected directory. Only the first unlink
       succeeds even if startup files somehow run the helper twice. *)
    if not (String.starts_with ~prefix:".once-" (Filename.basename p)) then invalid ();
    let r = read_record p in
    Unix.unlink p;
    Unix.chdir r.cwd;
    Unix.putenv "PWD" (Sys.getcwd ());
    let argv = Array.of_list r.argv and exe = List.hd r.argv in
    let env = Array.to_list (Unix.environment ()) |> List.filter (fun s ->
      not (String.starts_with ~prefix:"MLREX_RESUME_" s)) |> Array.of_list in
    let run path = Unix.execve path argv env in
    if not (Filename.is_relative exe) then run exe else
    let rec lookup = function
      | [] -> raise Not_found
      | d::ds -> try run (Filename.concat d exe) with
        | Unix.Unix_error ((ENOENT|ENOTDIR|EACCES),_,_) -> lookup ds in
    match Sys.getenv_opt "PATH" with None -> raise Not_found
    | Some path -> lookup (String.split_on_char ':' path)
end

module Ring = struct
  let limit = 10 * 1024 * 1024
  type t = { mutable data : bytes; mutable stop : int }
  let make () = {data=Bytes.create 4096; stop=0}
  let first t = max 0 (t.stop - limit)
  let blit_out t pos dst off len =
    let cap = Bytes.length t.data in
    let i = pos mod cap in
    let n = min len (cap - i) in
    Bytes.blit t.data i dst off n;
    Bytes.blit t.data 0 dst (off + n) (len - n)
  let append_at t b off len =
    let cap = Bytes.length t.data in
    if t.stop + len > cap && cap < limit then begin
      let dst = Bytes.create (min limit (max (2 * cap) (t.stop + len))) in
      Bytes.blit t.data 0 dst 0 t.stop; t.data <- dst
    end;
    let cap = Bytes.length t.data in
    let i = t.stop mod cap in
    let n = min len (cap - i) in
    Bytes.blit b off t.data i n; Bytes.blit b (off+n) t.data 0 (len - n);
    t.stop <- t.stop + len
  let append t b len = append_at t b 0 len
  let slice t pos len =
    let b = Bytes.create len in blit_out t pos b 0 len; Bytes.unsafe_to_string b
end

type shell = {
  id : string; cwd : string; created : float; history : Ring.t;
  mutable cols : int; mutable rows : int; mutable master : Unix.file_descr option;
  mutable child : int option; input : writer; mutable report_pos : int;
  resume : Resume.pane; once : string;
}
type subscription = { shell : shell; mutable pos : int; replay_end : int;
                      mutable snapshot : bytes option }
type peer = { fd : Unix.file_descr; rx : reader; tx : writer; mutable hello : bool; mutable reports : bool;
              mutable created : string option; mutable sub : subscription option }

let serve listener ~still_bound =
  let enabled = Resume.init () and helper = Unix.realpath Sys.executable_name in
  let shells = Hashtbl.create 16 and children = Hashtbl.create 16
  and peers = Hashtbl.create 16 and masters = Hashtbl.create 16 in
  let running = ref true in
  let scratch = Bytes.create chunk in
  let drop p = Hashtbl.remove peers p.fd; Unix.close p.fd in
  let close_master s =
    if s.once<>"" then Resume.safe (fun () -> Resume.remove s.once) ();
    (match s.resume.scanner.state with
     | Prefix n -> Ring.append s.history (Bytes.of_string Osc7577.prefix) n;
       s.resume.scanner.state <- Text
     | _ -> ());
    Option.iter (fun fd -> Hashtbl.remove masters fd; Unix.close fd) s.master;
    s.master <- None; Queue.clear s.input.q; s.input.pending <- 0 in
  let signal pid = try Unix.kill pid Sys.sigkill with
    | Unix.Unix_error ((ESRCH | EPERM),_,_) -> () in
  let terminate s =
    Option.iter (fun pid ->
      if fst (Unix.waitpid [WNOHANG] pid) <> 0 then begin
        Hashtbl.remove children pid; s.child <- None
      end else begin
        Option.iter (fun fd -> let pg = foreground fd in if pg > 1 then signal (-pg)) s.master;
        signal (-pid); signal pid
      end) s.child;
    close_master s in
  let reap () =
    Hashtbl.filter_map_inplace (fun pid s ->
      if fst (Unix.waitpid [WNOHANG] pid) = 0 then Some s
      else (s.child <- None; None)) children in
  let reply p msg =
    if p.tx.pending > 2 * max_frame then raise Invalid;
    enqueue p.tx (encode msg) in
  let command p = function
    | Hello when not p.hello -> p.hello <- true
    | Hello_reports when not p.hello -> p.hello <- true; p.reports <- true; reply p Pong
    | _ when not p.hello -> raise Invalid
    | Create (id,cwd,cols,rows,argv) ->
      if not (Hashtbl.mem shells id) then begin
        match argv with
        | exe :: args when not (Filename.is_relative exe || String.contains cwd '\000'
                                  || List.exists (fun s -> String.contains s '\000') argv) ->
          (try
             let token = if enabled then random_id () else "" in
             let restore = if enabled then Resume.take id exe args else None in
             let once,first,cwd,args = match restore with
               | None -> "",false,cwd,args
               | Some (file,first,dir) ->
                 (* zsh runs our one-shot precmd hook; the portable fallback
                    replaces the login shell after visible startup on the PTY. *)
                 let args = if exe="/bin/zsh" then [] else
                   ["-ilc"; {|exec "$MLREX_RESUME_HELPER" --resume-exec "$MLREX_RESUME_FILE"|}] in
                 file,first,dir,args in
             let fd,pid = spawn exe cols rows cwd (Array.of_list args,(token,once,helper,first)) in
             let resume = Resume.{token;times=Hashtbl.create 4;held=None;
                                  scanner=Osc7577.scanner ();root=pid;id} in
             let s = {id;cwd;cols;rows;created=Unix.gettimeofday ();history=Ring.make ();
                     master=Some fd;child=Some pid;input=writer ();report_pos=0;resume;once} in
             Hashtbl.add shells id s; Hashtbl.add masters fd s; Hashtbl.add children pid s;
             p.created <- Some id
           with Failure msg -> reply p (Error msg))
        | _ -> raise Invalid
      end
    | Attach id ->
      (match Hashtbl.find_opt shells id with
       | None -> reply p (Error "unknown shell")
       | Some s ->
         let start = Ring.first s.history and stop = s.history.stop in
         (* Freeze the retained prefix: PTY reads while the socket is sending
            its first replay frame can already overwrite a full ring. *)
         let snapshot = if start=stop then None else begin
           let b = Bytes.create (stop-start) in Ring.blit_out s.history start b 0 (Bytes.length b);
           Some b
         end in
         p.sub <- Some {shell=s;pos=start;replay_end=stop;snapshot};
         reply p (Attached (id,s.cols,s.rows,p.created = Some id)); p.created <- None)
    | Detach id ->
      if Option.exists (fun a -> a.shell.id=id) p.sub then p.sub <- None
    | Write (id,data) ->
      Option.iter (fun s -> if s.master <> None then begin
        if s.input.pending + String.length data > Ring.limit then raise Invalid;
        enqueue s.input (Bytes.unsafe_of_string data)
      end) (Hashtbl.find_opt shells id)
    | Resize (id,c,r) ->
      Option.iter (fun s ->
        s.cols <- c; s.rows <- r; Option.iter (fun fd -> resize fd c r) s.master)
        (Hashtbl.find_opt shells id)
    | Clear id ->
      let vt = Bytes.of_string "\x1b[2J\x1b[3J\x1b[H" in
      Option.iter (fun s -> Ring.append s.history vt (Bytes.length vt)) (Hashtbl.find_opt shells id)
    | List_sessions -> reply p (Sessions (List.of_seq (Hashtbl.to_seq_keys shells)))
    | Ping -> reply p Pong
    | Kill id ->
      if enabled then Resume.safe (fun () -> Resume.remove (resume_path id)) ();
      Option.iter terminate (Hashtbl.find_opt shells id); Hashtbl.remove shells id
    | Shutdown -> running := false
    | _ -> raise Invalid in
  (* Replay and live bytes use the same cursor. Besides the attach snapshot,
     only one output chunk per peer is staged for writing. *)
  let prepare p = match p.sub with
    | Some a when p.tx.pending = 0 ->
      let s = a.shell in
      if a.snapshot = None && a.pos < Ring.first s.history then raise End_of_file;
      if a.pos < s.history.stop then begin
        let replay = a.pos < a.replay_end in
        (* Delegate each live byte to at most one report-capable view. A
           lagging view crossing the watermark first parses its silent prefix.
           Reports are generated on the byte that *completes* a VT query. *)
        let reports = not replay && p.reports && a.pos >= s.report_pos in
        let stop = if replay then a.replay_end else if p.reports && not reports then
          s.report_pos else s.history.stop in
        let n = min chunk (stop - a.pos) in
        let data = match a.snapshot with
          | None -> Ring.slice s.history a.pos n
          | Some b -> Bytes.sub_string b (a.pos - (a.replay_end - Bytes.length b)) n in
        reply p (if replay then Replay (s.id,data) else if reports then Report_output (s.id,data)
                 else Output (s.id,data));
        if reports then s.report_pos <- a.pos + n;
        a.pos <- a.pos + n; if a.pos = a.replay_end then a.snapshot <- None
      end else if s.master = None then (reply p (Exited s.id); p.sub <- None)
    | _ -> () in
  let peer_io p f = try f () with
    | Unix.Unix_error (e,_,_) when would_block e -> ()
    | End_of_file | Invalid | Unix.Unix_error _ -> drop p in
  let master_io s f = try f () with
    | Unix.Unix_error (e,_,_) when would_block e -> ()
    | End_of_file | Unix.Unix_error _ -> close_master s in
  let accept () =
    try
      let fd,_ = Unix.accept ~cloexec:true listener in
      if not (same_user fd) then Unix.close fd else begin
        Unix.set_nonblock fd;
        Hashtbl.add peers fd {fd;rx=reader ();tx=writer ();hello=false;reports=false;created=None;sub=None}
      end
    with Unix.Unix_error (e,_,_) when would_block e || e=ECONNABORTED || e=ECONNRESET
                                      || e=EMFILE || e=ENFILE -> () in
  let last_check = ref 0. in
  let step () =
    let read = ref [listener] and write = ref [] in
    let input_ready p = not (Option.exists (fun a -> a.shell.input.pending >= max_frame) p.sub) in
    (* Do not remove peers while traversing the table. *)
    List.iter (fun p -> peer_io p (fun () ->
      prepare p; if input_ready p then read := p.fd :: !read;
      if p.tx.pending > 0 then write := p.fd :: !write))
      (List.of_seq (Hashtbl.to_seq_values peers));
    Hashtbl.iter (fun fd s -> read := fd :: !read;
      if s.input.pending > 0 then write := fd :: !write) masters;
    let r,w,_ = Unix.select !read !write [] 0.5 in
    List.iter (fun fd -> match Hashtbl.find_opt peers fd with
      | Some p -> peer_io p (fun () -> flush fd p.tx)
      | None -> Option.iter (fun s -> master_io s (fun () -> flush fd s.input))
                  (Hashtbl.find_opt masters fd)) w;
    List.iter (fun fd -> match Hashtbl.find_opt peers fd with
      | Some p -> peer_io p (fun () ->
        for _ = 1 to 16 do if input_ready p then command p (receive fd p.rx) done)
      | None -> Option.iter (fun s -> master_io s (fun () ->
          let n = Unix.read fd scratch 0 chunk in
          if n = 0 then raise End_of_file;
          Osc7577.filter s.resume.scanner scratch n
            ~report:(fun body -> if enabled then Resume.safe (fun () -> Resume.accept s.resume body) ())
            ~emit:(Ring.append_at s.history))) (Hashtbl.find_opt masters fd)) r;
    if List.mem listener r then accept ();
    let now = Unix.gettimeofday () in
    if now -. !last_check >= 0.25 then begin
      last_check := now; reap ();
      if enabled then Hashtbl.iter (fun _ s -> Resume.safe (fun () -> Resume.maintain s.resume now) ()) shells;
      (* Removed temporary homes should not leave unreachable daemons. *)
      if not (still_bound ()) then running := false
    end in
  Sys.set_signal Sys.sigterm (Signal_handle (fun _ -> running := false));
  Sys.set_signal Sys.sigint (Signal_handle (fun _ -> running := false));
  Fun.protect ~finally:(fun () -> Hashtbl.iter (fun _ s -> terminate s) shells;
    Hashtbl.iter (fun fd _ -> Unix.close fd) peers) (fun () ->
    while !running do
      try step () with Unix.Unix_error (EINTR,_,_) -> ()
    done)

let run ~init_shell () =
  (* Auto-spawn starts a new executable with /dev/null stdio. Leave the
     client's controlling terminal/session before opening a PTY. *)
  (try ignore (Unix.setsid ()) with Unix.Unix_error (EPERM,_,_) -> ());
  Sys.set_signal Sys.sigpipe Signal_ignore;
  Sys.set_signal Sys.sigchld Signal_default;
  private_dir ();
  let path = endpoint () in
  let lock = Unix.openfile (Filename.concat (Mlwin.Files.dir ()) "server.lock")
    [O_CREAT; O_RDWR; O_CLOEXEC] 0o600 in
  Fun.protect ~finally:(fun () -> Unix.close lock) (fun () ->
    (* Only the lock holder may unlink a stale socket. Concurrent launchers
       that lose this race simply leave the winning daemon alone. *)
    match Unix.lockf lock F_TLOCK 0 with
    | exception Unix.Unix_error ((EAGAIN | EACCES),_,_) -> ()
    | () ->
      (match Unix.lstat path with
       | st when st.st_kind = S_SOCK -> Unix.unlink path
       | _ -> failwith "server.sock is not a socket"
       | exception Unix.Unix_error (ENOENT,_,_) -> ());
      let fd = Unix.socket ~cloexec:true PF_UNIX SOCK_STREAM 0 in
      Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
        let mask = Unix.umask 0o177 in
        Fun.protect ~finally:(fun () -> ignore (Unix.umask mask))
          (fun () -> Unix.bind fd (ADDR_UNIX path));
        let bound = Unix.lstat path in
        let still_bound () = match Unix.lstat path with
          | st -> st.st_ino = bound.st_ino && st.st_dev = bound.st_dev
          | exception Unix.Unix_error (ENOENT,_,_) -> false in
        Fun.protect ~finally:(fun () -> if still_bound () then
            try Unix.unlink path with Unix.Unix_error (ENOENT,_,_) -> ())
          (fun () -> Unix.set_nonblock fd; Unix.listen fd 32; init_shell (); serve fd ~still_bound)))

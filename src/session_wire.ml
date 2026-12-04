(* Local protocol. No Marshal, text encoding, or assumptions about Unix
   stream packet boundaries. Strings (including terminal I/O) are byte strings. *)
type msg =
  | Hello | Hello_reports | Create of string * string * int * int * string list
  | Attach of string | Attached of string * int * int * bool
  | Write of string * string | Resize of string * int * int
  | Replay of string * string | Output of string * string | Report_output of string * string
  | Detach of string | List_sessions | Sessions of string list
  | Kill of string | Exited of string | Ping | Pong | Shutdown
  | Error of string | Clear of string

exception Invalid
let max_frame = 1024 * 1024
let chunk = 65536
let valid_id s = String.length s > 0 && String.length s <= 64 &&
  String.for_all (function 'a'..'z' | 'A'..'Z' | '0'..'9' | '-' | '_' -> true | _ -> false) s

let random_id () = In_channel.with_open_bin "/dev/urandom" (fun ic ->
  let b = really_input_string ic 16 in
  String.init 32 (fun i ->
    let v = Char.code b.[i/2] in "0123456789abcdef".[if i mod 2 = 0 then v lsr 4 else v land 15]))

let encode msg =
  let b = Buffer.create 128 in
  let tag = Buffer.add_char b in
  let int n = Buffer.add_int32_be b (Int32.of_int n) in
  let str s = int (String.length s); Buffer.add_string b s in
  let strs xs = int (List.length xs); List.iter str xs in
  let size c r = int c; int r in
  (match msg with
   | Hello -> tag 'H'; int 1 | Hello_reports -> tag 'H'; int 2
   | Create (id,cwd,c,r,argv) -> tag 'C'; str id; str cwd; size c r; strs argv
   | Attach id -> tag 'A'; str id
   | Attached (id,c,r,created) -> tag 'a'; str id; size c r; int (Bool.to_int created)
   | Write (id,s) -> tag 'W'; str id; str s
   | Resize (id,c,r) -> tag 'Z'; str id; size c r
   | Replay (id,s) -> tag 'R'; str id; str s
   | Output (id,s) -> tag 'O'; str id; str s
   | Report_output (id,s) -> tag 'o'; str id; str s
   | Detach id -> tag 'D'; str id | Clear id -> tag 'F'; str id
   | List_sessions -> tag 'L' | Sessions ids -> tag 'l'; strs ids
   | Kill id -> tag 'K'; str id | Exited id -> tag 'X'; str id
   | Ping -> tag 'P' | Pong -> tag 'p' | Shutdown -> tag 'Q' | Error s -> tag 'E'; str s);
  let len = Buffer.length b in
  if len > max_frame then raise Invalid;
  let frame = Bytes.create (4 + len) in
  Bytes.set_int32_be frame 0 (Int32.of_int len);
  Buffer.blit b 0 frame 4 len; frame

let decode b =
  let pos = ref 1 and len = Bytes.length b in
  let take n =
    if n < 0 || n > len - !pos then raise Invalid;
    let off = !pos in pos := off + n; off in
  let int () = Int32.to_int (Bytes.get_int32_be b (take 4)) in
  let str () = let n = int () in Bytes.sub_string b (take n) n in
  let id () = let s = str () in if valid_id s then s else raise Invalid in
  let strs max = let n = int () in if n < 0 || n > max then raise Invalid;
    List.init n (fun _ -> str ()) in
  let dim () = let n = int () in if n < 1 || n > 65535 then raise Invalid; n in
  let size () = let c = dim () in let r = dim () in c,r in
  let data f = let k = id () in f k (str ()) in
  let v = match Bytes.get b 0 with
    | 'H' -> (match int () with 1 -> Hello | 2 -> Hello_reports | _ -> raise Invalid)
    | 'C' -> let k = id () in let cwd = str () in let c,r = size () in
      Create (k,cwd,c,r,strs 129)
    | 'A' -> Attach (id ())
    | 'a' -> let k = id () in let c,r = size () in Attached (k,c,r,int () <> 0)
    | 'W' -> data (fun k s -> Write (k,s)) | 'Z' -> let k = id () in
      let c,r = size () in Resize (k,c,r)
    | 'R' -> data (fun k s -> Replay (k,s)) | 'O' -> data (fun k s -> Output (k,s))
    | 'o' -> data (fun k s -> Report_output (k,s))
    | 'D' -> Detach (id ()) | 'F' -> Clear (id ()) | 'L' -> List_sessions | 'l' -> Sessions (strs 65536)
    | 'K' -> Kill (id ()) | 'X' -> Exited (id ())
    | 'P' -> Ping | 'p' -> Pong | 'Q' -> Shutdown | 'E' -> Error (str ())
    | _ -> raise Invalid in
  if !pos <> len then raise Invalid; v

let would_block = function Unix.EAGAIN | EWOULDBLOCK | EINTR -> true | _ -> false

(* One frame at a time: never over-read the synchronous startup reply into
   the asynchronous replay stream. Partial headers/payloads survive EAGAIN. *)
type reader = { mutable header : bool; mutable buf : bytes; mutable used : int }
let reader () = {header=true; buf=Bytes.create 4; used=0}
let rec receive fd r =
  let n = Unix.read fd r.buf r.used (Bytes.length r.buf - r.used) in
  if n = 0 then raise End_of_file;
  r.used <- r.used + n;
  if r.used < Bytes.length r.buf then receive fd r else begin
    let b = r.buf in
    if r.header then begin
      let n = Int32.to_int (Bytes.get_int32_be b 0) in
      if n <= 0 || n > max_frame then raise Invalid;
      r.buf <- Bytes.create n; r.used <- 0; r.header <- false;
      receive fd r
    end else begin
      r.buf <- Bytes.create 4; r.used <- 0; r.header <- true; decode b
    end
  end

(* Partial writes on both socket and PTY keep their exact byte offset. *)
type writer = { q : bytes Queue.t; mutable offset : int; mutable pending : int }
let writer () = {q=Queue.create (); offset=0; pending=0}
let enqueue w b = if Bytes.length b <> 0 then begin
  Queue.add b w.q; w.pending <- w.pending + Bytes.length b
end
let flush fd w =
  let rec loop budget = if budget > 0 && w.pending > 0 then begin
    let b = Queue.peek w.q in
    let n = Unix.single_write fd b w.offset (min budget (Bytes.length b - w.offset)) in
    if n = 0 then raise End_of_file;
    w.pending <- w.pending - n; w.offset <- w.offset + n;
    if w.offset = Bytes.length b then (ignore (Queue.take w.q); w.offset <- 0);
    loop (budget - n)
  end in
  try loop (4 * chunk) with Unix.Unix_error (e,_,_) when would_block e -> ()

let endpoint () = Filename.concat (Mlwin.Files.dir ()) "server.sock"
let resume_dir = "resume"
let resume_name id = Filename.concat resume_dir (id ^ ".json")
let resume_path id = Filename.concat (Mlwin.Files.dir ()) (resume_name id)
external same_user : Unix.file_descr -> bool = "mlpty_same_user"
let private_dir () =
  let dir = Mlwin.Files.dir () in
  (try Unix.mkdir dir 0o700 with Unix.Unix_error (EEXIST,_,_) -> ());
  let st = Unix.lstat dir in
  if st.st_kind <> Unix.S_DIR || st.st_uid <> Unix.getuid () || st.st_perm land 0o022 <> 0
  then failwith "mlrex state directory must be owned by you and not writable by others"

let () =
  let shell = try Sys.getenv "SHELL" with Not_found -> "/bin/zsh" in
  let fd, pid = Mlterm.Pty.spawn ~shell ~cols:100 ~rows:30 in
  ignore pid;
  let t = Mlterm.create ~cols:100 ~rows:30 in
  for _ = 1 to 20 do
    let data = Mlterm.Pty.read fd 65536 in
    if String.length data > 0 then Mlterm.write t (Bytes.of_string data);
    Unix.sleepf 0.1
  done;
  let nonempty = ref 0 in
  for y = 0 to 29 do
    let row = Mlterm.row t y in
    let len = Array.length row in
    let text = Array.to_list row |> List.map (fun c -> c.Mlterm.text) |> String.concat "" in
    if String.trim text <> "" then begin
      incr nonempty;
      Printf.printf "row%02d len=%d [%s]\n" y len (String.trim text)
    end else if y < 3 then
      Printf.printf "row%02d len=%d EMPTY\n" y len
  done;
  Printf.printf "nonempty rows: %d\n" !nonempty;
  Mlterm.Pty.close fd

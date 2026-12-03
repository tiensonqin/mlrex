let () =
  let shell = try Sys.getenv "SHELL" with Not_found -> "/bin/zsh" in
  let fd, pid = Mlterm.Pty.spawn ~shell ~cols:80 ~rows:24 in
  Printf.printf "spawned pid=%d fd=%d\n" pid fd;
  (* pump output for ~2 seconds, then send a command *)
  let t = Mlterm.create ~cols:80 ~rows:24 in
  let pump () =
    let data = Mlterm.Pty.read fd 65536 in
    if String.length data > 0 then Mlterm.write t (Bytes.of_string data)
  in
  for _ = 1 to 20 do pump (); Unix.sleepf 0.1 done;
  ignore (Mlterm.Pty.write fd (Bytes.of_string "echo pty-test-ok\n"));
  for _ = 1 to 20 do pump (); Unix.sleepf 0.1 done;
  let found = ref false in
  for y = 0 to 23 do
    let row = Mlterm.row t y in
    let text = Array.to_list row |> List.map (fun c -> c.Mlterm.text) |> String.concat "" in
    if String.length (String.trim text) > 0 then Printf.printf "row%02d: %s\n" y (String.trim text);
    if try ignore (Str.search_forward (Str.regexp "pty-test-ok") text 0); true with Not_found -> false then found := true
  done;
  Printf.printf "pty roundtrip: %s\n" (if !found then "OK" else "MISSING");
  Mlterm.Pty.close fd

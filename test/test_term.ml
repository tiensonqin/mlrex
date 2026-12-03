let () =
  let t = Mlterm.create ~cols:80 ~rows:24 in
  Mlterm.write t (Bytes.of_string "hello world\r\n\x1b[1;31mred\x1b[0m done\r\n");
  let cols, rows = Mlterm.size t in
  Printf.printf "size: %dx%d\n" cols rows;
  let cx, cy = Mlterm.cursor t in
  Printf.printf "cursor: %d,%d\n" cx cy;
  let row0 = Mlterm.row t 0 in
  let text = Array.to_list row0 |> List.map (fun c -> c.Mlterm.text) |> String.concat "" in
  Printf.printf "row0: [%s]\n" (String.trim text);
  let row1 = Mlterm.row t 1 in
  Array.iteri (fun i c ->
    if c.Mlterm.text <> " " && i < 10 then
      Printf.printf "  cell%d text=%S fg_tag=%d fg=%x attrs=%d\n" i c.text c.fg_tag c.fg c.attrs) row1;
  print_endline "OK"

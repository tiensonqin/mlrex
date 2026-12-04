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
  let t = Mlterm.create ~cols:12 ~rows:3 in
  let write s = Mlterm.write t (Bytes.of_string s) in
  write "zero\r\none\r\ntwo\r\n三四Z\r\nfour";
  let total, offset, len = Mlterm.scrollbar t in
  assert ((total, offset, len) = (5, 2, 3));
  let r = Mlterm.row t 1 in
  assert (Array.map (fun c -> c.Mlterm.wide) (Array.sub r 0 5) = [|1;2;1;2;0|]);
  assert (r.(1).text = "" && r.(4).text = "Z");
  Mlterm.scroll_delta t (-1);
  assert (Mlterm.scrollbar t = (5, 1, 3));
  assert (Mlterm.screen_text t 0 1 4 3 = "one\ntwo\n三四Z");
  assert (Mlterm.scrollbar t = (5, 1, 3));
  Mlterm.scroll_bottom t;
  assert (Mlterm.scrollbar t = (5, 2, 3));
  assert (Mlterm.paste_text t "a\nb" = "a\nb");
  write "\x1b[?2004h";
  assert (Mlterm.paste_text t "a\nb" = "\x1b[200~a\nb\x1b[201~");
  let enc = Mlterm.mouse_encoder_create () in
  let mouse action button x = Mlterm.mouse_encode enc t ~action ~button ~x ~y:1 ~mods:0 in
  assert (not (Mlterm.mouse_tracking t) && mouse 0 1 1 = "");
  write "\x1b[?1002h\x1b[?1006h";
  assert (Mlterm.mouse_tracking t);
  assert (mouse 0 1 1 = "\x1b[<0;2;2M");
  assert (mouse 2 1 2 = "\x1b[<32;3;2M");
  assert (mouse 1 1 2 = "\x1b[<0;3;2m");
  assert (mouse 0 4 2 = "\x1b[<64;3;2M");
  write "\r\x1b]8;;https://example.org\x07link\x1b]8;;\x07";
  assert (Mlterm.hyperlink_uri t ~x:1 ~y:2 = "https://example.org");
  write "\x1b]133;C\x07\x1b]133;A\x07\x1b]777;notify;build;all ";
  write "tests passed\x1b\\";
  assert (Mlterm.take_effects t = ("CA","build","all tests passed"));
  write "\x1b]9;ready\x07";
  assert (Mlterm.take_effects t = ("","","ready"));
  assert (Mlterm.take_effects t = ("","",""));
  let history = Mlterm.create ~cols:80 ~rows:24 in
  Mlterm.set_scrollback_lines history 16;
  for _ = 1 to 3000 do Mlterm.write history (Bytes.of_string "text\r\n") done;
  let retained,_,_ = Mlterm.scrollbar history in
  (* Pruning is by complete pages, not individual rows. *)
  assert (24 <= retained && retained < 1000);
  print_endline "OK: scrollback, CJK grid, paste, mouse reports, OSC8 and shell/notification effects"

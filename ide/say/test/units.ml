(* What needs no terminal: the wrapping of text, the keys, and the picture at every size. *)
open Box

let failed = ref 0
let check name ok = if not ok then (incr failed; print_endline ("FAIL " ^ name))
let texts width s = let t = Edit.of_string s in Array.to_list (Array.map (Edit.row_text t) (Edit.rows ~width t))
let keys s = fst (Keys.parse ~final:true s)

(* text from a fixed seed: words, line ends, wide characters, spaces *)
let samples =
  let st = Random.State.make [| 7 |] in
  let pieces = [| "a"; "word "; "longerword"; " "; "\n"; "日本"; "é"; "🙂"; "  " |] in
  List.init 300 (fun _ -> String.concat "" (List.init (Random.State.int st 25) (fun _ -> pieces.(Random.State.int st 9))))

let () =
  check "words" (texts 9 "one two three" = [ "one two "; "three" ]);
  check "long word" (texts 4 "abcdefghij" = [ "abcd"; "efgh"; "ij" ]);
  check "lines" (texts 9 "a\n\nb\n" = [ "a"; ""; "b"; "" ]);
  check "empty" (texts 9 "" = [ "" ]);
  check "clean" (Edit.to_string (Edit.of_string "a\r\nb\rc\td\x1b[31m\x07\xc2\x9b\xff") = "a\nb\nc    d[31m\xef\xbf\xbd");
  check "width" (Edit.cells "日本é" = 5);
  List.iter
    (fun s ->
      List.iter
        (fun width ->
          let t = Edit.of_string s in
          let rows = Edit.rows ~width t in
          Array.iteri
            (fun i (r : Edit.row) ->
              let row = Edit.row_text t r in
              (* spaces may hang over the edge *)
              let rec trim s = if s <> "" && s.[String.length s - 1] = ' ' then trim (String.sub s 0 (String.length s - 1)) else s in
              check "row too wide" (Edit.cells (trim row) <= width);
              if i > 0 then check "gap between rows" (let g = r.first - rows.(i - 1).last in g = 0 || g = 1))
            rows;
          check "last row" (rows.(Array.length rows - 1).last = Edit.length t);
          for h = 1 to 12 do
            let view = { View.name = "x\x1by"; about = "z"; status = "s\nt"; idea = "do \x1b this " ^ s; text = t; note = None } in
            let picture, (x, y) = View.draw ~size:(width, h) view in
            check "cursor in the box" (x >= 0 && x < max 10 width && y >= 0 && y < max 3 h);
            check "height" (Notty.I.height picture = max 3 h)
          done;
          (* a click on the cursor leaves it there, wherever it is *)
          List.iter
            (fun m ->
              let view = { View.name = "x"; about = ""; status = "s"; idea = ""; text = Edit.move ~width m t; note = None } in
              List.iter
                (fun h ->
                  let size = (width + 5, h) in
                  let (_, at) = View.draw ~size view in
                  let again = View.click ~size at view in
                  if fst at < width + 4 then check "click on the cursor" (snd (View.draw ~size { view with text = again }) = at))
                [ 3; 6; 9 ])
            Edit.[ Up; Left; Home; Word_left ];
          ignore (List.fold_left (fun t m -> Edit.move ~width m t) t Edit.[ Up; Up; Left; Down; Home; Up; Word_left; Down; End; Down; Word_right; Up ]))
        [ 5; 12; 40 ])
    samples;
  check "enter" (keys "\r\x1b[13u" = [ Enter; Enter ]);
  check "tab" (keys "\t\x1b[9u\x1b[9;2u\x1b[Z" = [ Tab; Tab ]);
  check "new line" (keys "\n\x1b[13;2u\x1b\r\x1b[106;5u" = [ New_line; New_line; New_line; New_line ]);
  check "caps lock" (keys "\x1b[13;65u" = [ Enter ]);
  check "arrows" (keys "\x1b[A\x1bOB\x1b[1;5D" = [ Move Up; Move Down; Move Word_left ]);
  check "clicks" (keys "\x1b[<0;4;2M\x1b[<0;4;2m\x1b[<64;4;2M\x1b[<2;4;2M\x1b[<0;4M\x1b[<M" = [ Click (3, 1) ]);
  let put s row cell = let t = Edit.place ~width:9 ~row ~cell (Edit.of_string s) in Edit.to_string (Edit.insert "|" t) in
  check "click in a word" (put "one two three" 0 5 = "one t|wo three");
  check "click past a row" (put "one two three" 0 99 = "one two| three" && put "ab\ncd" 0 99 = "ab|\ncd");
  check "click below" (put "ab\ncd" 7 0 = "ab\ncd|");
  check "click on half a wide one" (put "日本" 0 1 = "|日本" && put "日本" 0 2 = "日|本");
  check "ignored" (keys "\x1b[I\x1b[99;1u\x1b[5~" = []);
  (* cut anywhere, the keys are the same *)
  let input = "ab€\x1b[1;5D\x1b[200~x\ry\x1b[201~\x1bb🙂\r" in
  let join = List.fold_left (fun acc k -> match (acc, k) with Keys.Text a :: r, Keys.Text b -> Keys.Text (a ^ b) :: r | _ -> k :: acc) [] in
  let whole = join (keys input) in
  for i = 1 to String.length input - 1 do
    let k1, rest = Keys.parse ~final:false (String.sub input 0 i) in
    let k2, left = Keys.parse ~final:false (rest ^ String.sub input i (String.length input - i)) in
    check (Printf.sprintf "cut at %d" i) (left = "" && join (k1 @ k2) = whole)
  done;
  if !failed > 0 then exit 1 else print_endline "units: all passed"

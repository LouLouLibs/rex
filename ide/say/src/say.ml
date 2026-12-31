(* The box for a message to an agent, in a floating pane: say DIR FILE

   FILE has the agent's name, its state, what it said last and the message it suggests, a line each, and then a draft; it is removed. Not as
   arguments: anyone on the machine can read those.

   It never types into the agent itself. Enter leaves the text in DIR/send; the dashboard (../../init.lua) takes it by
   renaming it, checks the agent's screen, sends it, and answers in DIR/reply: "ok", or why nothing was sent. Then the
   text is still here. *)
open Box

let wait = 15. (* seconds for the dashboard to take the text *)

type outcome = Sent | Refused of string

let read path = In_channel.with_open_bin path In_channel.input_all
let write path s = Out_channel.with_open_bin path (fun f -> output_string f s)
let read_opt path = try Some (read path) with Sys_error _ -> None
let remove path = try Unix.unlink path; true with Unix.Unix_error _ -> false

let rec write_all s i =
  if i < String.length s then
    match Unix.write_substring Unix.stdout s i (String.length s - i) with
    | n -> write_all s (i + n)
    | exception Unix.Unix_error (EINTR, _, _) -> write_all s i

let out s = write_all s 0

(* TIOCGWINSZ is not in the standard library; notty's one-line stub is. *)
let size () = Option.value ~default:(80, 11) (Notty_unix.winsize Unix.stdout)

let show ?(waiting = false) view =
  let ((columns, rows) as size) = size () in
  let picture, (x, y) = View.draw ~size view in
  let b = Buffer.create 4096 in
  Buffer.add_string b "\x1b[?25l\x1b[H";
  Notty.Render.to_buffer b Notty.Cap.ansi (0, 0) (columns, rows) picture;
  if not waiting then Printf.bprintf b "\x1b[%d;%dH\x1b[?25h" (y + 1) (x + 1);
  out (Buffer.contents b)

(* Hands the text over and waits for the verdict. *)
let send dir text =
  let send = dir ^ "/send" and reply = dir ^ "/reply" in
  ignore (remove reply);
  write (dir ^ "/new") (Edit.to_string text);
  Unix.rename (dir ^ "/new") send;
  let start = Unix.gettimeofday () in
  let rec poll () =
    match read_opt reply with
    | Some "ok" -> Sent
    | Some why -> Refused ("nothing sent: " ^ why)
    | None ->
        let late = Unix.gettimeofday () -. start in
        (* still there: nobody took it, and now nobody can *)
        if late > wait && remove send then Refused "nothing sent: the dashboard does not answer (is it still open?)"
        else if late > 2. *. wait then Refused "no answer: it may have been sent, look at the agent's screen first"
        else (
          (try Unix.sleepf 0.1 with Unix.Unix_error (EINTR, _, _) -> ());
          poll ())
  in
  poll ()

type state = { view : View.t; sure : bool (* esc was pressed once *) }
type step = Go_on of state | Close

let press ~dir ~draft key { view; sure } =
  let width = View.text_width (fst (size ())) in
  let text t = Go_on { view = { view with text = t; note = None }; sure = false } in
  let note n = Go_on { view = { view with note = Some n }; sure = false } in
  match (key : Keys.t) with
  | Tab | Move Right when Edit.length view.text = 0 && view.idea <> "" -> text (Edit.of_string view.idea)
  | Text s | Paste s -> text (Edit.insert s view.text)
  | New_line -> text (Edit.insert "\n" view.text)
  | Move m -> text (Edit.move ~width m view.text)
  | Click (x, y) -> text (View.click ~size:(size ()) (x, y) view)
  | Delete m -> text (Edit.delete m view.text)
  | Tab -> text view.text
  | Enter when Edit.length view.text = 0 && view.idea <> "" -> note "tab first takes the suggestion, then enter sends it"
  | Enter when Edit.is_blank view.text -> note "nothing written yet"
  | Enter -> (
      show ~waiting:true { view with note = Some "sending..." };
      match send dir view.text with Sent -> Close | Refused why -> note why)
  | Esc when Edit.length view.text = 0 || Edit.equal_text view.text draft || Edit.equal_text view.text (Edit.of_string view.idea) || sure -> Close
  | Esc -> Go_on { view = { view with note = Some "esc again throws this text away" }; sure = true }

let rec loop ~dir ~draft pending state =
  show state.view;
  let timeout = if Keys.ambiguous pending then 0.05 else -1. in
  let chunk = Bytes.create 65536 in
  match Unix.select [ Unix.stdin ] [] [] timeout with
  | exception Unix.Unix_error (EINTR, _, _) -> loop ~dir ~draft pending state (* the pane has a new size *)
  | ready, _, _ -> (
      match if ready = [] then None else Some (Unix.read Unix.stdin chunk 0 (Bytes.length chunk)) with
      | Some 0 -> ()
      | got ->
          let input = pending ^ match got with Some n -> Bytes.sub_string chunk 0 n | None -> "" in
          let keys, rest = Keys.parse ~final:(got = None) input in
          let rec each state = function
            | [] -> loop ~dir ~draft rest state
            | key :: keys -> ( match press ~dir ~draft key state with Close -> () | Go_on state -> each state keys)
          in
          each state keys)

let clear_away dir =
  (try Array.iter (fun f -> ignore (remove (Filename.concat dir f))) (Sys.readdir dir) with Sys_error _ -> ());
  try Unix.rmdir dir with Unix.Unix_error _ -> ()

let raw old =
  { old with Unix.c_ignbrk = false; c_brkint = false; c_parmrk = false; c_istrip = false; c_inlcr = false; c_igncr = false;
    c_icrnl = false; c_ixon = false; c_opost = false; c_echo = false; c_echonl = false; c_icanon = false; c_isig = false;
    c_vmin = 1; c_vtime = 0 }

(* What to show, and the draft. *)
let from_file file =
  let s = read file in
  ignore (remove file);
  match String.split_on_char '\n' s with
  | name :: about :: status :: idea :: draft -> (name, about, status, idea, String.concat "\n" draft)
  | _ -> ("", "", "", "", "")

let run dir (name, about, status, idea, draft) =
      let stop = Sys.Signal_handle (fun _ -> raise Exit) in
      List.iter (fun s -> Sys.set_signal s stop) [ Sys.sighup; Sys.sigterm ];
      Sys.set_signal Sys.sigwinch (Signal_handle ignore);
      ignore (Unix.umask 0o077);
      Unix.mkdir dir 0o700;
      (try Fun.protect ~finally:(fun () -> clear_away dir) @@ fun () ->
      let draft = if draft = "" then Edit.empty else Edit.of_string draft in
      let old = Unix.tcgetattr Unix.stdin in
      let restore () =
        try
          out "\x1b[?1006l\x1b[?1000l\x1b[<u\x1b[?2004l\x1b[?1049l\x1b[?25h";
          Unix.tcsetattr Unix.stdin TCSADRAIN old
        with Unix.Unix_error _ -> ()
      in
      Fun.protect ~finally:restore @@ fun () ->
      Unix.tcsetattr Unix.stdin TCSAFLUSH (raw old);
      write (dir ^ "/pid") (string_of_int (Unix.getpid ()));
      let title = String.map (fun c -> if c = '\n' then ' ' else c) (Edit.to_string (Edit.of_string name)) in
      out ("\x1b]2;Message to " ^ title ^ "\x07\x1b[?1049h\x1b[2J\x1b[?2004h\x1b[>1u\x1b[?1000h\x1b[?1006h");
      loop ~dir ~draft "" { view = { name; about; status; idea; text = draft; note = None }; sure = false }
      with Exit -> ())

let () =
  match Array.to_list Sys.argv with
  | [ _; dir; file ] -> run dir (from_file file)
  | _ ->
      prerr_endline "usage: say DIR FILE";
      exit 2

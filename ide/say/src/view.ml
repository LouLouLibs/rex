open Notty
open Notty.Infix

type t = { name : string; about : string; status : string; idea : string; text : Edit.t; note : string option }

let orange = A.(fg (rgb_888 ~r:255 ~g:175 ~b:95))
let amber = A.(fg (rgb_888 ~r:255 ~g:175 ~b:0))
let gray = A.(fg (rgb_888 ~r:118 ~g:118 ~b:118))
let text_width columns = max 5 (columns - 5)

(* Names and screens come from elsewhere: they go through Edit, which drops what a terminal would act on. *)
let line attr s =
  let s = Edit.to_string (Edit.of_string s) in
  I.string attr (String.map (fun c -> if c = '\n' then ' ' else c) s)

let fit w image = if I.width image <= w then image else I.hsnap ~align:`Left (max 0 (w - 1)) image <|> I.string gray "…"

(* How many rows are above the text, how many it has, and which of its own is the first in view. *)
let layout ~columns ~height t =
  let above = 1 + (if t.status <> "" && height >= 7 then 1 else 0) + if height >= 6 then 1 else 0 in
  let room = max 1 (height - above - 1) in
  let rows = Edit.rows ~width:(text_width columns) t.text in
  let y, _ = Edit.cursor rows t.text in
  (above, room, max 0 (min (y - (room / 2)) (Array.length rows - room)))

let at_least (columns, height) = (max columns 10, max height 3)

let click ~size (x, y) t =
  let columns, height = at_least size in
  let above, room, top = layout ~columns ~height t in
  if y < above || y >= above + room then t.text else Edit.place ~width:(text_width columns) ~row:(top + y - above) ~cell:(x - 3) t.text

let draw ~size t =
  let columns, height = at_least size in
  let title = line A.(orange ++ st bold) ("To " ^ t.name) <|> if t.about = "" then I.empty else line gray ("  ·  " ^ t.about) in
  let head =
    [ title ] @ (if t.status <> "" && height >= 7 then [ line gray t.status ] else []) @ if height >= 6 then [ I.void 0 1 ] else []
  in
  let above, room, top = layout ~columns ~height t in
  let rows = Edit.rows ~width:(text_width columns) t.text in
  let y, x = Edit.cursor rows t.text in
  let idea = if Edit.length t.text = 0 then Edit.of_string t.idea else Edit.empty in
  let ideas = Edit.rows ~width:(text_width columns) idea in
  let row i =
    if Edit.length idea > 0 then
      if i >= Array.length ideas then I.void 0 1
      else I.string orange (if i = 0 then "❯" else " ") <|> I.void 1 1 <|> I.string gray (Edit.row_text idea ideas.(i))
    else if i >= Array.length rows then I.void 0 1
    else
      let mark = if i = 0 then "❯" else if i = top then "↑" else " " in
      I.string orange mark <|> I.void 1 1 <|> I.string A.empty (Edit.row_text t.text rows.(i))
  in
  let foot =
    match t.note with
    | Some n -> line amber n
    | None when Edit.length idea > 0 -> line gray "tab use this suggestion   or type your own   esc close"
    | None -> line gray "enter send   shift+enter or ctrl+j new line   esc close"
  in
  let lines = List.map (fit (columns - 2)) head @ List.init room (fun i -> row (top + i)) @ [ fit (columns - 2) foot ] in
  let picture = I.vcat (List.map (fun l -> I.void 1 1 <|> l) lines) in
  (I.vsnap ~align:`Top height picture, (min (3 + x) (columns - 1), min (above + y - top) (height - 1)))

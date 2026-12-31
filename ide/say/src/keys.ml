type t = Text of string | Paste of string | Enter | Tab | New_line | Esc | Move of Edit.motion | Delete of Edit.motion | Click of int * int

let paste_start = "\x1b[200~"
let paste_end = "\x1b[201~"
let starts ~at p s = at + String.length p <= String.length s && String.sub s at (String.length p) = p
let ambiguous s = s = "\x1b"

let find ~from p s =
  let rec go i = if i + String.length p > String.length s then None else if starts ~at:i p s then Some i else go (i + 1) in
  go from

let ctrl = function
  | 'a' -> Some (Move Home)
  | 'e' -> Some (Move End)
  | 'b' -> Some (Move Left)
  | 'f' -> Some (Move Right)
  | 'p' -> Some (Move Up)
  | 'n' -> Some (Move Down)
  | 'h' -> Some (Delete Left)
  | 'd' -> Some (Delete Right)
  | 'w' -> Some (Delete Word_left)
  | 'u' -> Some (Delete Home)
  | 'k' -> Some (Delete End)
  | 'j' -> Some New_line
  | 'm' -> Some Enter
  | 'i' -> Some Tab
  | 'c' -> Some Esc
  | _ -> None

let alt = function
  | '\r' | '\n' -> Some New_line
  | 'b' -> Some (Move Word_left)
  | 'f' -> Some (Move Word_right)
  | '\x7f' -> Some (Delete Word_left)
  | '\x1b' -> Some Esc
  | _ -> None

(* ESC [ numbers letter. The second number holds the modifiers, plus one: 1 shift, 2 alt, 4 ctrl. *)
let sequence params last =
  let number s = Option.value ~default:1 (int_of_string_opt (List.hd (String.split_on_char ':' s))) in
  let numbers = if params = "" then [] else List.map number (String.split_on_char ';' params) in
  let code = match numbers with n :: _ -> n | [] -> 1 in
  let mods = match numbers with _ :: m :: _ -> (m - 1) land lnot 192 (* caps lock, num lock *) | _ -> 0 in
  let moved m far = Some (Move (if mods <> 0 then far else m)) in
  match (last, code) with
  | 'u', 13 -> Some (if mods <> 0 then New_line else Enter)
  | 'u', 27 -> Some Esc
  | 'u', 9 when mods = 0 -> Some Tab
  | 'u', 127 -> Some (Delete (if mods <> 0 then Word_left else Left))
  | 'u', c when c < 128 && mods land 4 <> 0 -> ctrl (Char.lowercase_ascii (Char.chr (max 0 c)))
  | 'u', c when c < 128 && mods land 2 <> 0 -> alt (Char.lowercase_ascii (Char.chr (max 0 c)))
  | 'A', _ -> Some (Move Up)
  | 'B', _ -> Some (Move Down)
  | 'C', _ -> moved Right Word_right
  | 'D', _ -> moved Left Word_left
  | 'H', _ | '~', (1 | 7) -> Some (Move Home)
  | 'F', _ | '~', (4 | 8) -> Some (Move End)
  | '~', 3 -> Some (Delete Right)
  | _ -> None

(* ESC [ < button ; column ; row M when a button goes down, m when it is let go. 0 is the left one; shift, alt and ctrl add to it. *)
let mouse params last =
  match (last, List.map int_of_string_opt (String.split_on_char ';' params)) with
  | 'M', [ Some 0; Some x; Some y ] -> Some (Click (x - 1, y - 1))
  | _ -> None

(* One key that starts with an escape: what it means, if anything, and where it ends; None when it is not complete. *)
let escape s i =
  let n = String.length s in
  if i + 1 >= n then None
  else
    match s.[i + 1] with
    | '[' ->
        let rec last j = if j >= n then None else if s.[j] >= '\x40' && s.[j] <= '\x7e' then Some j else last (j + 1) in
        let meaning j =
          if s.[i + 2] = '<' then mouse (String.sub s (i + 3) (j - i - 3)) s.[j] else sequence (String.sub s (i + 2) (j - i - 2)) s.[j]
        in
        Option.map (fun j -> (meaning j, j + 1)) (last (i + 2))
    | 'O' -> if i + 2 >= n then None else Some (sequence "" s.[i + 2], i + 3)
    | c -> Some (alt c, i + 2)

(* Where the last whole UTF-8 character ends: the rest of a cut one is still to come. *)
let whole s a b =
  let rec lead i k = if k = 0 || i < a then b else if Char.code s.[i] land 0xc0 = 0x80 then lead (i - 1) (k - 1) else i in
  let i = lead (b - 1) 3 in
  if i >= b then b
  else
    let need = match s.[i] with '\xc0' .. '\xdf' -> 2 | '\xe0' .. '\xef' -> 3 | '\xf0' .. '\xf7' -> 4 | _ -> 1 in
    if i + need > b then i else b

let parse ~final s =
  let n = String.length s in
  let rec go i acc =
    let next key j = go j (match key with Some k -> k :: acc | None -> acc) in
    let wait () = (List.rev acc, String.sub s i (n - i)) in
    if i >= n then (List.rev acc, "")
    else
      match s.[i] with
      | '\x1b' when starts ~at:i paste_start s -> (
          let from = i + String.length paste_start in
          match find ~from paste_end s with
          | Some e -> next (Some (Paste (String.sub s from (e - from)))) (e + String.length paste_end)
          | None -> wait ())
      | '\x1b' -> (
          match escape s i with
          | Some (key, j) -> next key j
          | None when final && i + 1 = n -> next (Some Esc) n
          | None -> wait ())
      | '\r' -> next (Some Enter) (i + 1)
      | '\n' -> next (Some New_line) (i + 1)
      | '\x7f' -> next (Some (Delete Left)) (i + 1)
      | '\x00' .. '\x1f' as c -> next (ctrl (Char.chr (Char.code c + 96))) (i + 1)
      | _ ->
          let rec plain j = if j < n && s.[j] >= ' ' && s.[j] <> '\x7f' then plain (j + 1) else j in
          let e = plain i in
          let e' = if e = n && not final then whole s i e else e in
          if e' = i then wait () else next (Some (Text (String.sub s i (e' - i)))) e'
  in
  go 0 []

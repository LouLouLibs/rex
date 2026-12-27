(* The text is an array of UTF-8 characters: a message is short, and every position is then a plain index. *)
type t = { text : string array; pos : int }

type motion = Left | Right | Up | Down | Home | End | Word_left | Word_right
type row = { first : int; last : int }

let empty = { text = [||]; pos = 0 }
let length t = Array.length t.text
let to_string t = String.concat "" (Array.to_list t.text)
let equal_text a b = a.text = b.text
let is_space c = c = " " || c = "\n" || c = "\xc2\xa0"
let is_blank t = Array.for_all is_space t.text

let cells s = if s = "\n" then 0 else Notty.I.width (Notty.I.string Notty.A.empty s)

(* The characters of a string; bytes that are not UTF-8 become U+FFFD. *)
let characters s =
  let rec go i acc =
    if i >= String.length s then List.rev acc
    else
      let d = String.get_utf_8_uchar s i in
      let b = Buffer.create 4 in
      Buffer.add_utf_8_uchar b (Uchar.utf_decode_uchar d);
      go (i + Uchar.utf_decode_length d) (Buffer.contents b :: acc)
  in
  go 0 []

let is_control c =
  match c.[0] with
  | '\x00' .. '\x1f' | '\x7f' -> true
  | '\xc2' -> c.[1] < '\xa0'
  | _ -> false

let rec clean = function
  | "\r" :: "\n" :: rest | "\r" :: rest | "\n" :: rest -> "\n" :: clean rest
  | "\t" :: rest -> " " :: " " :: " " :: " " :: clean rest
  | c :: rest when is_control c -> clean rest
  | c :: rest -> c :: clean rest
  | [] -> []

let slice t a b = Array.sub t.text a (b - a)

let insert s t =
  let piece = Array.of_list (clean (characters s)) in
  { text = Array.concat [ slice t 0 t.pos; piece; slice t t.pos (length t) ]; pos = t.pos + Array.length piece }

let of_string s = insert s empty

let rows ~width t =
  let n = length t in
  let rec go i first used space acc =
    if i = n then List.rev ({ first; last = n } :: acc)
    else
      let c = t.text.(i) in
      if c = "\n" then go (i + 1) (i + 1) 0 None ({ first; last = i } :: acc)
      else
        let w = cells c in
        if used + w > width && c <> " " && i > first then
          let cut = match space with Some s when s > first -> s | _ -> i in
          let moved = Array.fold_left (fun sum c -> sum + cells c) 0 (slice t cut i) in
          go i cut moved None ({ first; last = cut } :: acc)
        else go (i + 1) first (used + w) (if c = " " then Some (i + 1) else space) acc
  in
  Array.of_list (go 0 0 0 None [])

let row_of rows pos =
  let rec go i = if i > 0 && rows.(i).first > pos then go (i - 1) else i in
  go (Array.length rows - 1)

let cursor rows t =
  let y = row_of rows t.pos in
  (y, Array.fold_left (fun sum c -> sum + cells c) 0 (slice t rows.(y).first t.pos))

let row_text t r = String.concat "" (Array.to_list (slice t r.first r.last))

let rec back_while p t i = if i > 0 && p t.text.(i - 1) then back_while p t (i - 1) else i
let rec on_while p t i = if i < length t && p t.text.(i) then on_while p t (i + 1) else i
let in_line c = c <> "\n"
let in_word c = not (is_space c)

(* Where a row ends for the cursor: a row broken between words ends before the next one starts. *)
let row_end rows y t = let r = rows.(y) in if y = Array.length rows - 1 || t.text.(r.last) = "\n" then r.last else r.last - 1

let place ~width ~row ~cell t =
  let rows = rows ~width t in
  if row >= Array.length rows then { t with pos = length t }
  else
    let y = max 0 row in
    let stop = row_end rows y t in
    let rec go i left = if i >= stop || left < cells t.text.(i) then i else go (i + 1) (left - cells t.text.(i)) in
    { t with pos = go rows.(y).first (max 0 cell) }

let vertical ~width d t =
  let rows = rows ~width t in
  let y = row_of rows t.pos in
  match y + d with
  | y' when y' < 0 -> 0
  | y' when y' >= Array.length rows -> length t
  | y' ->
      min (rows.(y').first + t.pos - rows.(y).first) (row_end rows y' t)

let target ~width m t =
  match m with
  | Left -> max 0 (t.pos - 1)
  | Right -> min (length t) (t.pos + 1)
  | Home -> back_while in_line t t.pos
  | End -> on_while in_line t t.pos
  | Word_left -> back_while in_word t (back_while is_space t t.pos)
  | Word_right -> on_while in_word t (on_while is_space t t.pos)
  | Up -> vertical ~width (-1) t
  | Down -> vertical ~width 1 t

let move ~width m t = { t with pos = target ~width m t }

let delete m t =
  let p = target ~width:max_int m t in
  let a = min p t.pos and b = max p t.pos in
  { text = Array.append (slice t 0 a) (slice t b (length t)); pos = a }

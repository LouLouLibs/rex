(** The text being written and the place of the cursor in it. Nothing here touches the terminal. *)

type t

val empty : t
val of_string : string -> t
val to_string : t -> string
val length : t -> int
val equal_text : t -> t -> bool

val is_blank : t -> bool
(** Nothing but spaces and line ends. *)

type motion =
  | Left
  | Right
  | Up
  | Down
  | Home
  | End
  | Word_left
  | Word_right

val insert : string -> t -> t
(** Puts text in at the cursor. Line ends become [\n], tabs four spaces; other control characters are dropped, so what
    was pasted can never act on a terminal. *)

val move : width:int -> motion -> t -> t
(** [width] is the number of cells in a row: up and down go by rows on the screen, not by lines of the text. *)

val place : width:int -> row:int -> cell:int -> t -> t
(** Puts the cursor where someone clicked: before the character at that cell, or at the end of a shorter row. *)

val delete : motion -> t -> t
(** Deletes from the cursor to where [Left], [Right], [Home], [End], [Word_left] or [Word_right] would take it. *)

type row = { first : int; last : int }
(** Characters [first] up to, not including, [last]. *)

val rows : width:int -> t -> row array
(** The text in rows of at most [width] cells, broken between words. Never empty. *)

val cursor : row array -> t -> int * int
(** The row the cursor is in, and the cells to the left of it there. *)

val row_text : t -> row -> string

val cells : string -> int
(** How wide a string is on the screen. *)

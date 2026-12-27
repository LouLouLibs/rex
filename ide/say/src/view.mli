(** What the box looks like. *)

type t = {
  name : string;  (** the agent *)
  about : string;
  status : string;  (** what it said last *)
  text : Edit.t;
  note : string option;  (** takes the place of the keys at the bottom *)
}

val text_width : int -> int
(** Cells for the text in a box of that many columns. *)

val draw : size:int * int -> t -> Notty.image * (int * int)
(** The picture, and the column and row of the cursor, from 0. [size] is columns, rows. *)

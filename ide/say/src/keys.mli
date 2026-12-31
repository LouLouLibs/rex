(** From what the terminal sends to what it means. Understands plain keys, the Kitty keyboard protocol (which tells
    shift+enter from enter) and pastes. *)

type t =
  | Text of string  (** typed *)
  | Paste of string
  | Enter
  | Tab
  | New_line
  | Esc
  | Move of Edit.motion
  | Delete of Edit.motion
  | Click of int * int  (** column and row, from 0 *)

val parse : final:bool -> string -> t list * string
(** The keys in the input, and what is left: the start of a key or a paste whose end has not come yet. Wait for the rest,
    unless it is {!ambiguous}. [final] says that nothing more came for a while. *)

val ambiguous : string -> bool
(** A lone escape: the Esc key, or the start of another one. Only time can tell. *)

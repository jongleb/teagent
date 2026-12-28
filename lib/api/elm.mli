(** The Elm of a generated module, as values printed in one place. *)

type typ =
  | Unit
  | Applied of string * typ list  (** A type and its arguments, as [Int] or [Maybe Int]. *)
  | Fields of (string * typ) list
  | Arrow of typ * typ

type expression =
  | Name of string
  | Record of (string * expression) list
  | Call of { name : string; argument : expression }  (** A call the runtime answers, by its name. *)

(** One alternative of a custom type: its constructor and what that carries. *)
type variant = string * typ list

type declaration =
  | Custom of { name : string; variants : variant * variant list }
  | Alias of { name : string; typ : typ }
  | Value of { name : string; typ : typ; parameters : string list; body : expression }

type import = { from : string; exposed : string * string list }

(** A module that exposes everything it declares. *)
type t = { name : string; imports : import list; declarations : declaration * declaration list }

val named : [ `Lower | `Upper ] -> string -> string
val free : taken:string list -> string -> string
val distinct : taken:string list -> string list -> string list
val annotated : string -> typ -> string
val declared : declaration -> string
val printed : t -> string

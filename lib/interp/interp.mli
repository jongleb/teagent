(** Why a program stopped. *)
type error =
  | Budget_exhausted  (** The program took more steps than it was given; copying 8 items or 64 bytes is one. *)
  | Crashed of string  (** The program itself failed, as [modBy 0] does. *)
  | Stuck of string  (** Unsupported IR or values that do not fit the IR indicate a pipeline bug. *)
  | Too_large of string  (** It made more text than its space, or handed out a value larger than it. *)

(** How many steps a loaded program may take. *)
type budget =
  | Total of int  (** Shared by every call into the program; it only goes down. *)
  | Each of int  (** Given afresh to every [main], [lookup] and [apply], as for a view drawn again. *)

(** A loaded program with its remaining step budget and space: the bytes it may make by appending
    text and lists in the same span as its steps, and the most any value it hands out may take. *)
type t

val load : budget:budget -> ?space:int -> Lang.t list -> t
val main : t -> (Value.task, [> `Interp of error ]) result
val lookup :
  t -> Value.global -> (Value.t, [> `Interp of error | `Undeclared of Value.global ]) result
val apply : t -> Value.closure -> Value.t -> (Value.t, [> `Interp of error ]) result
val fits : t -> what:string -> Value.t -> (Value.t, [> `Interp of error ]) result
val spent : t -> int
val used : t -> int

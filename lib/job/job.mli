(** How much a job and everything under it may spend. *)
module Quota : sig
  type t = private {
    steps : int;  (** Interpreter steps. *)
    tokens : int;  (** Tokens of model replies, read and written. *)
    seconds : int;  (** Seconds from the job's start. *)
    shells : int;  (** Shell commands. *)
  }

  val unlimited : t
  val of_limits : steps:int -> tokens:int -> seconds:int -> shells:int -> (t, string) result
end

(** What a job counts against its quota as it goes. *)
type counted = Steps | Tokens | Shells

(** Why a job ended. *)
type ending =
  | Killed of string  (** [kill] on it or on a job above it, with the reason given. *)
  | Spent of counted  (** It or a job above it went past its quota of this. *)
  | Overtime  (** It or a job above it ran past its seconds. *)

(** A node of the job tree: an OS, a quota, and the jobs under it. *)
type t

val root : clock:(float -> unit Lwt.t) -> Os.t -> Quota.t -> t
val child : t -> Os.t -> Quota.t -> (t, string) result
val os : t -> Os.t
val kill : t -> string -> unit
val ended : t -> ending Lwt.t
val charge : t -> counted -> int -> unit
val left : t -> counted -> int

(** An amount set aside in a job and every job above it, until it is spent. *)
type held

val hold : t -> counted -> least:int -> most:int -> (held, ending) result
val held : held -> int
val spend : held -> int -> unit
val explained : ending -> string

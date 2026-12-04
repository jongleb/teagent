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
  | Exhausted of counted
      (** It is a donation, and it went past what it was given of this; the job that gave it goes on. *)
  | Overtime  (** It or a job above it ran past its seconds. *)

(** Where a job's journal of server calls goes. *)
module Journal : sig
  type t

  val unkept : t
  val kept : (Driver.event -> unit Lwt.t) -> t
  val replayed : Driver.event list -> t
end

(** What a job's journal says about a server call. *)
type recall =
  | Live  (** The journal is not a replay: make the call. *)
  | Answered of (Value.t, Value.t) result  (** The call's result, taken from the replayed journal. *)
  | Ended of ending  (** The replayed journal says the job was killed here; it now is. *)

(** A node of the job tree: an OS, a quota, a journal, and the jobs under it. *)
type t

val root : clock:(float -> unit Lwt.t) -> journal:Journal.t -> Os.t -> Quota.t -> t
val child : t -> journal:Journal.t -> Os.t -> Quota.t -> (t, string) result
val os : t -> Os.t
val kill : t -> string -> unit
val ended : t -> ending Lwt.t
val charge : t -> counted -> int -> unit
val left : t -> counted -> int
val donated : t -> Quota.t -> (t, string) result

val logged : t -> Driver.event -> unit Lwt.t
val recalled : t -> Value.tool -> recall

(** An amount set aside in a job and every job above it, until it is spent. *)
type held

val hold : t -> counted -> least:int -> most:int -> (held, ending) result
val held : held -> int
val spend : held -> int -> unit
val explained : ending -> string

(** A long-lived program: its model now, and the functions that move it on. *)
type t

(** A source the program listens to, and the task that turns its news into one message. *)
type listening = { source : string; task : Value.task }

(** What a call of a program can do, known before it runs. *)
type power =
  | Reads  (** It only reads. *)
  | Sends  (** It sends data out to a host. *)
  | Changes  (** It changes files, runs a command, or acts on the world outside. *)
  | Asks  (** It asks the person a question. *)

type error = [ `Interp of Interp.error | `Undeclared of Value.global | `Live of string ]

val started : Interp.t -> Value.global -> (t * Value.task list, [> error ]) result
val drawn : t -> (Value.t, [> error ]) result
val updated : t -> Value.t -> (t * Value.task list, [> error ]) result
val listening : t -> (listening list, [> error ]) result
val message : t -> view:Value.t -> Wire.step list -> Value.t list -> (Value.t, [> error ]) result
val powers : devices:Device.t list -> Lang.t list -> (Lang.call * power) list

(** A program that answers a scheme ([Scheme.server]): its model now, and its [answer]. *)
module Server : sig
  type t

  (** What a server's answer or update gives the request it serves. *)
  type reply =
    | Answer of Scheme.response
    | Wait  (** No response yet: [update] gives it for the request's key, once a task brings it. *)

  val started : Interp.t -> Value.global -> (t, [> error ]) result
  val scheme : t -> string
  val answered : t -> key:int -> Scheme.request -> (reply * t * Value.task list, [> error ]) result
  val updated : t -> Value.t -> ((int * Scheme.response) list * t * Value.task list, [> error ]) result
end

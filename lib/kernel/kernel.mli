(** A right a handle can carry. *)
module Right : sig
  type t =
    | Read  (** Read files and search them. *)
    | Write  (** Write and edit files. *)
    | Exec  (** Run commands. *)
    | Call  (** Make the calls of a server. *)

  val name : t -> string
  val of_name : string -> t option
end

(** What a handle reaches. *)
module Object : sig
  type t =
    | Project  (** Every file of the project. *)
    | Under of Tools.Path.t  (** The files under one directory of the project or of a bound root. *)
    | Shell  (** The session's shell. *)
    | Server of string  (** A server the host implements, such as [model]; its calls are [name.*]. *)
end

(** An object with the rights to it. Holding one is the only way to act on it. *)
module Handle : sig
  type t = private { reaches : Object.t; rights : Right.t list  (** Sorted, each once. *) }

  val granted : Object.t -> Right.t list -> t
  val duplicate : Right.t list -> t -> t
  val derived : from:t -> t -> (t, string) result
end

(** The handles one OS grants by name, numbered from 1 in order, and the roots it binds. *)
module Table : sig
  type t

  val empty : t
  val of_named : bound:string list -> (string * Handle.t) list -> t
  val named : t -> (string * Handle.t) list
  val ambient : t -> string -> (string, string) result
  val merged : t -> string -> (string, string) result
  val reached : t -> number:int -> presented:Right.t list -> Right.t -> (Object.t, string) result
end

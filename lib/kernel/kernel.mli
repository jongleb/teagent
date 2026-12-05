(** A right a handle can carry. *)
module Right : sig
  type t =
    | Read  (** Read files and search them. *)
    | Write  (** Write and edit files. *)
    | Exec  (** Run commands. *)
    | Call  (** Make the calls of a server. *)
    | Send  (** Send messages through a channel end. *)
    | Receive  (** Take the messages that reach a channel end. *)

  val name : t -> string
  val of_name : string -> t option
end

(** One end of a channel; what one end sends, the other receives. *)
module End : sig
  (** A channel, by who opened it. *)
  type channel =
    | Made of int  (** Opened by a program, whose process numbered its first end so. *)
    | Hosted of { name : string; protocol : string }
        (** Opened by the host; [protocol] is the Elm type of its messages. *)

  (** Which of a channel's two ends. *)
  type side = First | Second

  type t = { channel : channel; side : side }
end

(** What a handle reaches. *)
module Object : sig
  type t =
    | Project  (** Every file of the project. *)
    | Under of Tools.Path.t  (** The files under one directory of the project or of a bound root. *)
    | Shell  (** The session's shell. *)
    | Machine of Tools.Path.t
        (** The commands of the machine that serves this root, each in a copy of its files. *)
    | Server of string  (** A server the host implements, such as [model]; its calls are [name.*]. *)
    | End of End.t  (** One end of a channel; its calls are [send] and [receive]. *)
end

(** An object with the rights to it. Holding one is the only way to act on it. *)
module Handle : sig
  type t = private { reaches : Object.t; rights : Right.t list  (** Sorted, each once. *) }

  val granted : Object.t -> Right.t list -> t
  val derived : from:t -> t -> (t, string) result
end

(** The handles one OS grants by name, and the roots it binds. *)
module Table : sig
  type t

  val empty : t
  val of_named : bound:string list -> (string * Handle.t) list -> t
  val named : t -> (string * Handle.t) list
end

(** The handles one running program holds: the OS's, numbered from 1 in order, then the channel
    ends, copies and received handles it made, numbered on. A spawned child starts with its
    parent's, and what it makes ends with it; a number is never given twice. *)
module Process : sig
  type t

  val of_table : Table.t -> t
  val ambient : t -> string -> (string, string) result
  val merged : t -> string -> (string, string) result
  val reached : t -> number:int -> presented:Right.t list -> Right.t -> (Object.t, string) result
  val narrowed : t -> number:int -> presented:Right.t list -> Right.t list -> (string * Handle.t, string) result
  val next : t -> int
  val holding : t -> (string * Handle.t) list -> unit
  val entered : t -> unit
  val left : t -> unit
end

(** The messages waiting at the channel ends one host serves, kept outside every program. *)
module Channels : sig
  type 'message t

  val make : unit -> 'message t
  val opened : 'message t -> End.channel -> unit
  val sent : 'message t -> End.t -> 'message -> unit
  val received : 'message t -> End.t -> 'message Lwt.t
end

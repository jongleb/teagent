(** A driver: an Elm module that wraps [Agent.call] in typed functions, and the code that answers
    those calls. *)
type t =
  | Fetch  (** [Fetch.get] and [Fetch.post] over the hosts granted with [--net]. *)
  | Model  (** [Model.judge]: the model teagent runs with picks one of the answers a program gives. *)
  | Held_model  (** [Model.judge] through a handle on the model server. *)
  | Person  (** [Person.ask]: the person picks one of the answers a program gives. *)
  | Held_person  (** [Person.ask] through a handle on the person server. *)
  | Held_fetch  (** [Fetch.get] and [Fetch.post] through a handle on the fetch server. *)
  | Catalog  (** [Catalog.search]: finds the calls of the APIs by words, with their types. *)
  | Api of Api.t  (** A module of typed calls to an HTTP API the person described. *)
  | Hosted of hosted  (** A module the host wrote, whose calls the host answers. *)

(** A host's module: each call it makes, with its class. *)
and hosted = private { name : string; source : string; calls : (string * Value.class_) list }

(** Whether the person lets an irreversible call go ahead. *)
type consent = Agrees | Declines

(** What the person is asked before a call. *)
type question =
  | Plain of string  (** A host may answer it as the person answered it before. *)
  | Steered of { question : string; by : string list }
      (** The call follows text from outside, which may carry instructions; [by] are the calls
          that brought it. Only the person answers it, every time. *)

val text : question -> string

val all : t list
val source : t -> string
val declared : t list -> string -> Value.class_ option
val class_of : t list -> name:string -> Value.t -> Value.class_
val hosted : name:string -> source:string -> calls:(string * Value.class_) list -> (t, string) result
val refused : name:string -> string -> Value.t
val unreachable : name:string -> string -> Value.t
val fetched : hosts:string list -> name:string -> Value.t -> (Value.t, Value.t) result Lwt.t
val perform : Tools.t -> name:string -> Value.t -> (Value.t, Value.t) result Lwt.t
val searched : Api.t list -> string -> string
val judged :
  (system:string -> Llm.message list -> (Llm.reply, [ `Llm of Llm.error ]) result Lwt.t) ->
  Value.t ->
  (Value.t, Value.t) result Lwt.t

val asked :
  (question:string -> string list -> string option Lwt.t) -> Value.t -> (Value.t, Value.t) result Lwt.t

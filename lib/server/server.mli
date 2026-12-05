(** The model as a server the host implements: each turn is held against a job's tokens, charged
    what it used, and ended when the job ends. *)
module Model : sig
  type t

  val served :
    longest:int ->
    cache_life:float ->
    clock:(unit -> float) ->
    (system:string -> limit:int -> Llm.message list -> (Llm.reply, [ `Llm of Llm.error ]) result Lwt.t) ->
    t

  val of_llm : clock:(unit -> float) -> Llm.t -> t

  val turn :
    t ->
    Job.t ->
    system:string ->
    Llm.message list ->
    (Llm.reply, [ `Llm of Llm.error | `Killed of string | `Exhausted of Job.counted ]) result Lwt.t

  val asking : t -> Job.t -> system:string -> Llm.message list -> (Llm.reply, [> `Llm of Llm.error ]) result Lwt.t
end

(** A scheme the host serves with a program's [Scheme.server]: its model kept between requests, each
    request's steps charged to a job, and nothing answered once the job ends. *)
module Program : sig
  type t

  (** How a server's tasks run: a handler under its manifest's ceiling, with the journal, and the
      handles the tasks hold. *)
  type tasks = { handler : Handler.Overlay.t Handler.t; process : Kernel.Process.t }

  val started : ?tasks:tasks -> Interp.t -> Value.global -> Job.t -> (t, [> Live.error ]) result
  val scheme : t -> string
  val answered : t -> Scheme.request -> Scheme.response Lwt.t
end

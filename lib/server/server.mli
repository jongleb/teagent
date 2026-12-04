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

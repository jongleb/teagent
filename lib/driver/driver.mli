(** What the user decided about staged changes. *)
type decision = Apply | Discard

(** What happened during a session, in order; replaying its log reproduces it exactly. *)
type event =
  | Wrote of string  (** A reply of the model that carries a program. *)
  | Refused of string  (** The compiler's report, sent back to the model. *)
  | Performed of {
      tool : Value.tool;
      result : (Value.t, Value.t) result;
      staged : Tools.change list;  (** What the tool added to the staged changes. *)
      unkept : Tools.unkept list;  (** What its command wrote that was not staged; never logged. *)
    }
  | Deferred of Value.tool  (** The handler held the tool back until the changes are settled. *)
  | Exhausted of Value.tool  (** The budget of tool calls ran out at this tool. *)
  | Staged of string  (** The diff of the changes waiting for approval. *)
  | Decided of decision
  | Held of { diff : string; decision : decision }
      (** Changes to files that run outside the sandbox, shown apart, and the person's answer. *)
  | Exposed of { summary : string; decision : decision }
      (** A program that can read the project, take in outside text and send data out, shown
          to the person before it ran, and their answer. *)
  | Committed of (Tools.Path.t list, string) result  (** The paths written, or why none were. *)
  | Ran of string  (** What the program returned, as the model sees it. *)
  | Guessed of string  (** A reply without a program before any program ran; sent back once. *)
  | Answered of string  (** The model's final reply, without a program. *)
  | Filled of { hole : string; reply : string }  (** A reply with the code for a reached hole. *)
  | Saved of { name : string; source : string }  (** A module an agent kept for later programs. *)
  | Aimed of string  (** The goal an agent named for the program it sent next. *)
  | Ended of string  (** Why the session ended without an answer. *)
  | Killed of string  (** The job the session ran in was killed, and why; one per process left open. *)

(** Why a session ended without an answer. *)
type stop =
  | Llm_failed of Llm.error
  | Never_compiled of string  (** The last report, after every allowed round failed. *)
  | Discarded  (** The user did not apply the changes. *)
  | Too_many_programs
  | Unanswered  (** The model had no reply after the last run. *)
  | Open_hole of string  (** The model sent no code for the hole a run stopped at: its question. *)
  | Cancelled  (** Stopped from outside. *)
  | Killed of string  (** The job the session ran in was killed, and why. *)
  | Crashed of string  (** Something the session ran on raised this; it ended there. *)

(** How a session ended, and how many compile rounds each program took. *)
type report = { ending : (string, stop) result; rounds : int list }

(** Everything a session touches outside itself: the model, the person, the tools, the disk. *)
type world = {
  ask : system:string -> Llm.message list -> (Llm.reply, [ `Llm of Llm.error | `Silent ]) result Lwt.t;
      (** [`Silent] when no reply will come, as when a person runs a program by hand. *)
  approve : Tools.change list -> decision Lwt.t;  (** Shown to the person as a [Staged] diff. *)
  person : Device.question -> Device.consent Lwt.t;  (** Asked before an irreversible call. *)
  handler : Handler.Overlay.t Handler.t;  (** The tools; the OS boots its layers around them. *)
  commit : Tools.change list -> (unit, [ `Tools of Tools.error ]) result Lwt.t;
  keep : name:string -> string -> (unit, [ `Tools of Tools.error ]) result Lwt.t;
  os : Os.t;  (** What the programs of this session may call, and how the tools are booted. *)
  recorded : event list;  (** An earlier run of the session: it answers first, until this one strays. *)
}

(** What the host's last program did, for the host to write the next one. *)
type previous =
  | Begun  (** No program ran yet. *)
  | Rejected of string  (** It did not compile: the compiler's report. *)
  | Returned of string  (** It ran: what it returned, as the model would see it. *)

(** What the host writes next. *)
type authored =
  | Program of string  (** The source of the next program. *)
  | Answer of string  (** No program: the session ends with this answer. *)

val explained : stop -> string

val solve :
  ?fuel:Run.fuel ->
  ?author:(previous -> authored Lwt.t) ->
  world ->
  on:(event -> unit Lwt.t) ->
  string ->
  report Lwt.t
val replayed : Os.t -> event list -> world
val undone : event list -> Tools.change list
val event_to_json : event -> Yojson.Safe.t
val event_of_json : Yojson.Safe.t -> (event, string) result

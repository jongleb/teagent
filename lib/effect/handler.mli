module Overlay : sig
  (** Writes staged over a workspace and not yet on disk; keeping an old value is a fork. *)
  type t

  val empty : t
  val changes : t -> Tools.change list
  val since : t -> t -> Tools.change list
  val notes : t -> t -> Tools.note list
  val after : t -> Value.tool -> Tools.change list -> t
  val diff : Tools.change list -> string

  (** A run of changed lines with up to three unchanged ones around it; the starts are a unified
      diff's line numbers. *)
  type hunk = { old_start : int; new_start : int; lines : line list }

  (** One line of a hunk. *)
  and line = Kept of string | Removed of string | Added of string

  val hunks : Tools.change -> hunk list
end

(** What a handler did with one tool. *)
type 'state step =
  | Performed of (Value.t, Value.t) result * 'state
      (** [Error] carries the [IoErr] value the program sees. *)
  | Blocked  (** The handler will not perform the tool now. *)
  | Exhausted  (** The OS's budget of tool calls is spent; the program ends at this tool. *)

(** What performs the tools of a task, threading its own state. *)
type 'state t = { perform : Value.tool -> Value.source list -> 'state -> 'state step Lwt.t }
(** [perform tool sources]: [sources] are where the content of the call's arguments, or the
    choice to make it, came from. *)

(** How far a task got. *)
type outcome =
  | Finished of (Value.t, [ `Failed of Value.t | `Interp of Interp.error | `Exhausted ]) result
  | Stopped of Value.task  (** The rest of the task, starting at the blocked tool. *)
  | Reached of Value.hole  (** A hole the agent has to fill before the program can go on. *)

(** How a staged handler runs shell commands. *)
type shell =
  | Open  (** In the workspace itself, and only when nothing is staged. *)
  | Contained  (** In a sandboxed clone that sees the staged changes; its writes are staged. *)
  | Disabled  (** Never; the program sees exit code 126. *)

val shells : (string * shell) list
val class_of : Device.t list -> Value.tool -> Value.class_

val answering : (name:string -> Value.t -> (Value.t, Value.t) result Lwt.t) -> unit t
val run : Tools.t -> unit t
val staged : Tools.t -> shell -> Overlay.t t
val judging :
  (system:string -> Llm.message list -> (Llm.reply, [ `Llm of Llm.error ]) result Lwt.t) -> 'state t -> 'state t

val asking : (question:string -> string list -> string option Lwt.t) -> 'state t -> 'state t
val channelled : Value.t Kernel.Channels.t -> 'state t -> 'state t

(** How a supervised server comes back after it fails. *)
type restart =
  | Never  (** It stays down, and its calls fail with why. *)
  | Up_to of int  (** It is started again after each failure, at most this many times. *)

val supervised : name:string -> restart -> (unit -> 'state t) -> 'state t -> 'state t

(** The layers an OS boots around the tools, outermost first. *)
module Boot : sig
  (** One wrapper around the handler inside it. *)
  type layer =
    | Budget of int  (** Lets this many calls that reach it be performed in a run; then [Exhausted]. *)
    | Policy  (** Asks the person before an irreversible call. *)
    | Journal  (** Logs each call that reaches it; a replay answers here from the log. *)

  (** One [Journal] outside one [Policy], so the log holds every answer of the person; at most
      one [Budget]. *)
  type t = private layer list

  val standard : t
  val of_layers : layer list -> (t, string) result

  val narrowed : t -> t -> t
end

(** What the person's rules say about one call, before teagent's own checks. *)
type verdict =
  | Allow  (** No more than teagent's own checks. *)
  | Ask of string  (** Ask the person this first. *)
  | Deny of string  (** Refuse, with this reason, without asking. *)

(** What a program's manifest grants; [ceiled] refuses every other call before any layer. *)
module Ceiling : sig
  (** How far a grant reaches. *)
  type access =
    | Reads  (** Only the calls whose class is [Pure]. *)
    | Acts  (** Every call it covers; the layers inside still ask before an irreversible one. *)

  (** One thing a manifest grants. *)
  type grant =
    | Module of { name : string; access : access }  (** The calls [name.*], such as [jira]'s. *)
    | Call of string  (** One call by its full name, such as [jira.getJiraIssue]. *)
    | Files of access  (** [read] and [grep]; with [Acts], [write] and [edit] too. *)
    | Commands  (** [shell]. *)
    | Hosts of string list
        (** [fetch.get] and [fetch.post] to these hosts, a [*.] entry covering the names under it. *)
end

val ceiled : Ceiling.grant list -> class_of:(Value.tool -> Value.class_) -> 'state t -> 'state t

(** Where text from outside comes from, beside [fetch]: a call steered by it asks the person. *)
type outside =
  | Answers of string  (** What the calls of this driver answer, such as [jira]. *)
  | Root of string  (** The files of this served root, read or searched, such as [work]. *)

val booted :
  ?untrusted:outside list ->
  Boot.t ->
  class_of:(Value.tool -> Value.class_) ->
  rules:(Value.tool -> Value.source list -> verdict) ->
  person:(Device.question -> Device.consent Lwt.t) ->
  journal:('state t -> 'state t) ->
  'state t ->
  'state t
val interpret :
  Kernel.Process.t -> 'state t -> Interp.t -> 'state -> Value.task -> (outcome * 'state) Lwt.t

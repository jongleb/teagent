(** A program on its way to a value: its source, and what its tools returned so far. *)
type t

(** A hole a run reached and code can fill. *)
type hole

(** One tool the run performed, with what it returned and staged. *)
type step = {
  tool : Value.tool;
  result : (Value.t, Value.t) result;
  staged : Tools.change list;  (** What it added to the changes to apply. *)
  unkept : Tools.unkept list;  (** What its command wrote that was not staged. *)
  after : Handler.Overlay.t;  (** The whole overlay after it, scratch included. *)
}

(** Where a run stopped. *)
type outcome =
  | Finished of (Value.t, [ `Failed of Value.t | `Interp of Interp.error | `Exhausted ]) result
  | Reached of hole  (** [filled] gives the run that goes on from it. *)
  | Unfillable of string  (** Why the hole it reached cannot be filled. *)

val compiled : Lang.Calls.t -> string -> (t, string) result
val calls : t -> Lang.call list

(** How many interpreter steps a run may take, and where the steps it took are charged. *)
type fuel = { left : unit -> int; burnt : int -> unit }

val unmetered : fuel

val run :
  t ->
  fuel:fuel ->
  space:int ->
  seen:Value.source list ->
  Handler.Overlay.t Handler.t ->
  settle:(Handler.Overlay.t -> (unit, 'e) result Lwt.t) ->
  (outcome * Handler.Overlay.t, 'e) result Lwt.t

val stopped : [ `Interp of Interp.error | `Exhausted ] -> string
val description : hole -> string
val question : hole -> string
val performed : hole -> step list
val filled : hole -> string -> (t, string) result

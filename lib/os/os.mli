(** A call an OS can offer an agent. *)
type call =
  | Bash
  | Read
  | Write
  | Edit
  | Grep
  | Run  (** A Dartea program; it sees only the other calls this OS offers. *)
  | Fetch  (** The [Fetch] module of programs, over the hosts granted with [--net]. *)
  | Model  (** The [Model] module of programs: the model teagent runs with judges a question. *)
  | Person  (** The [Person] module of programs: the person picks an answer to a question. *)

val calls : (string * call) list

(** What one task may do. Only [granted] gives rights; every other function returns an OS no
    wider than the one it takes. *)
type t

val granted : ?apis:Api.t list -> string -> net:string list -> t
val taught : Lang.Skill.t list -> t -> t
val learned : Lang.Skill.t -> t -> (t, string) result
val ruled : Lang.Skill.t -> t -> (t, string) result
val only : call list -> t -> t
val mounting : (Tools.Path.t * Tools.mount) list -> t -> t
val reading : string list -> t -> t
val reaching : string list -> t -> t
val narrowed : Yojson.Safe.t -> t -> (t, string) result
val binding : string -> string -> t -> (t * Tools.Path.t, string) result
val serving : string -> (caller:Scheme.caller -> Scheme.request -> Scheme.response Lwt.t) -> t -> (t * Tools.Path.t, string) result
val rooting : Tools.Root.t -> t -> (t * Tools.Path.t, string) result
val calling : Scheme.caller -> t -> t
val granting : (string * Kernel.Handle.t) list -> t -> (t, string) result
val keeping : string list -> t -> t
val withholding : Tools.withheld list -> t -> t
val spaced : int -> t -> t
val untrusting : string list -> t -> t
val untrusted : t -> Handler.outside list
val moved : string -> t -> (t, string) result
val within : parent:t -> t -> (t, string) result

(** What an OS allows, to read; building one this way gives no OS. *)
type view = {
  offers : call list;
  mounts : (Tools.Path.t * Tools.mount) list;
  reads : Tools.reads;
  net : string list;
  boot : Handler.Boot.t;  (** The layers around the tools; a narrower OS only lowers the budget. *)
  seconds : int;  (** How long one command may run; a narrower OS only lowers it. *)
  space : int;  (** The bytes one program may make and hand out, 64 MiB unless the host sets it; a narrower OS only lowers it. *)
  apis : Api.t list;  (** HTTP APIs the person described; programs call them with types. *)
  handles : (string * Kernel.Handle.t) list;  (** Named in the Agent module, numbered from 1 in order. *)
}

val view : t -> view
val workspace : t -> Tools.t
val table : t -> Lang.Calls.t
val manual : t -> string

(** The three legs of a leak in one program, each with the calls that give it. *)
type exposure = {
  reads : string list;  (** Calls that read the project. *)
  inward : string list;  (** Calls that bring in text the model did not write. *)
  outward : string list;  (** Calls that send data out. *)
}

val class_of : t -> Value.tool -> Value.class_
val exposure : t -> Lang.call list -> exposure option
val decided : t -> Value.tool list -> Value.tool -> Value.source list -> Handler.verdict
val abi : int
val image : t -> string
val replays : abi:int -> image:string -> t -> (t, string) result

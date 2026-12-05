(** The directory the agent works in, with what it may not touch; every path is relative to it. *)
type t

type error =
  | Not_found of string  (** No such file. *)
  | Denied of string  (** The path leaves the workspace, belongs to its tooling, or is not readable. *)
  | Conflict of string  (** The file is there, but the change does not fit it. *)
  | Unavailable of string  (** A served root cannot be reached now; asking later may work. *)

(** Where a written path or glob points: the project, or [/name/...] a root the host binds. *)
val place : string -> [ `Project | `Root of string ]

(** A relative, normalized path inside the workspace and outside its tooling folders, at any
    depth, or [/name/...] the same inside a bound root. [runner] names what runs or obeys the
    file outside the sandbox after the session, such as git hooks, CI or other coding agents. *)
module Path : sig
  type t = private string

  val of_string : string -> (t, [> `Tools of error ]) result
  val of_rooted : string -> (t, [> `Tools of error ]) result
  val runner : t -> string option
end

(** Where a contained shell may read files, besides the system and its own copy. *)
type reads =
  | Anywhere  (** Every file the user can, except the project itself and well-known secrets. *)
  | Within of string list  (** Only under these absolute paths. *)

(** What a path of the workspace is to the agent; a path no mount covers is staged and applied. *)
type mount =
  | Hidden  (** Neither readable nor writable, and absent from the shell's copy. *)
  | Readonly  (** Readable, never written. *)
  | Scratch  (** Read and written during the session; never applied to the project. *)

(** What the user keeps from the agent; it only ever narrows what the agent can do. *)
type limits = {
  mounts : (Path.t * mount) list;  (** Where several cover a path, the strictest holds. *)
  reads : reads;
  net : string list;  (** Hosts a contained command may reach through the proxy, such as [*.npmjs.org]. *)
  seconds : int;  (** How long a command may run, by the clock and in CPU time per process. *)
  apis : Api.t list;  (** HTTP APIs programs call with types; each is its own grant. *)
}

(** Files outside the project that the host binds under a name, a directory or a server; paths in it are [/name/...]. *)
module Root : sig
  (** A server's answers, and the versions of the files read from it. *)
  type served

  (** What a root's files are. *)
  type backing =
    | Directory of string  (** A directory of the machine. *)
    | Served of served  (** A server that answers the scheme of the root's name, told who asks. *)

  type t = private { name : string; backing : backing }

  val path : t -> Path.t
  val same : t -> t -> bool
end

(** A path of the host's own state that no tool reaches, but for the paths under it in [except]. *)
type withheld = { path : Path.t; except : Path.t list  (** Each relative to [path]. *) }

val at : string -> t
val rooted : t -> name:string -> string -> (Root.t, string) result
val served : name:string -> (caller:Scheme.caller -> Scheme.request -> Scheme.response Lwt.t) -> (Root.t, string) result
val calling : Scheme.caller -> t -> t
val unbound : t -> string -> (string, string) result
val binding : Root.t list -> t -> t
val withholding : withheld list -> t -> t
val limited : limits -> t -> t
val mounting : (Path.t * mount) list -> t -> t
val mounted : t -> Path.t -> mount option

(** One line that matched a search. *)
type found = { path : string; line : int; text : string }

(** What a shell command printed, stdout and stderr together, and its exit code. *)
type ran = { out : string; code : int }

(** New content for a file, and what the file held when it was first staged. *)
type change = {
  path : Path.t;
  before : string option;  (** [None]: the file did not exist. *)
  after : string option;  (** [None]: the file is deleted. *)
}

val read : t -> Path.t -> (string, [> `Tools of error ]) result Lwt.t
val write : t -> Path.t -> string -> (unit, [> `Tools of error ]) result Lwt.t
val keep : t -> name:string -> string -> (unit, [> `Tools of error ]) result Lwt.t

val edit :
  t -> Path.t -> old:string -> new_:string -> (unit, [> `Tools of error ]) result Lwt.t

val replaced :
  Path.t -> old:string -> new_:string -> string -> (string, [> `Tools of error ]) result

(** What teagent says about a call apart from its result. *)
type note =
  | Dotted of string  (** A file a command wrote whose name starts with a dot; not staged. *)
  | Ignored of string  (** A file a command wrote that git ignores, as it does build output; not staged. *)
  | Cut of { glob : string; why : string }  (** A served root stopped a search before the end. *)

val grep : t -> pattern:string -> glob:string -> (found list * note list, [> `Tools of error ]) result Lwt.t
val search : pattern:string -> glob:string -> path:string -> string -> found list
val shell : t -> string -> ran Lwt.t

val contained : t -> change list -> string -> (ran * change list * note list) Lwt.t
val remote : t -> Path.t -> string -> change list -> (ran * change list, [> `Tools of error ]) result Lwt.t
val noted : note list -> string list

val commit : t -> change list -> (unit, [> `Tools of error ]) result Lwt.t
val redacted : string -> string
val revealed : string -> string
val runner : change -> string option

(** What a server answered: the HTTP status and the body. *)
type fetched = { status : int; body : string }

(** What a fetch asks the server for. *)
type request =
  | Get
  | Post of string  (** The body sent. *)

val apis : t -> Api.t list
val api : t -> string -> Api.t option

val requested :
  Api.t ->
  Api.meth ->
  target:string ->
  body:string option ->
  (fetched, [> `Unset of string | `Unreachable of string ]) result Lwt.t

val hosts : t -> string list
val aimed : hosts:string list -> string -> (string, [> `Not_granted of string | `Unreachable of string ]) result

val fetch :
  hosts:string list ->
  request ->
  string ->
  (fetched, [> `Not_granted of string | `Unreachable of string ]) result Lwt.t

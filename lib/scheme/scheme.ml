(** Whether an entry of a folder is a file or a folder. *)
type kind = File | Folder

(** One entry of a folder: its name in the folder, its kind and its size in bytes, 0 for a folder. *)
type entry = { name : string; kind : kind; size : int }

(** A line a search found: the file's path under the scheme, the line's number from 1, its text. *)
type found = { path : string; line : int; text : string }

(** Who asks a server: the name the host gave the OS the call runs in, or no name. *)
type caller = Unnamed | Named of string

(** A file's new text, or [None] to remove it. *)
type written = { path : string; text : string option }

(** A file a command changed in its copy: what it held before, and after; [None] for no file. *)
type changed = { path : string; before : string option; after : string option }

(** What is asked of a server, by a path under its scheme, [""] for its root. *)
type request =
  | List of string  (** The entries of a folder. *)
  | Read of string  (** A file's text. *)
  | Write of { path : string; text : string }  (** A file's whole text. *)
  | Remove of string
  | Search of { pattern : string; glob : string }
      (** The lines that match [pattern] in the files [glob] names, both as teagent's [grep] takes them. *)
  | Stat of string  (** A file's version, to tell whether it changed. *)
  | Commit of written list  (** Writes and removals to apply all together, or none of them. *)
  | Run of {
      command : string;
      folder : string;  (** Where the command starts. *)
      staged : written list;  (** Written over the copy first, as the program sees the files. *)
      hidden : string list;  (** Taken out of the copy. *)
      hosts : string list;  (** The only hosts it may reach; none, no network. *)
      seconds : int;  (** How long it may run. *)
    }  (** A command to run with [sh] in a copy of the root's files, which the server then drops. *)

(** What a server answers. *)
type response =
  | Listing of entry list
  | Contents of { text : string; version : string option }
      (** A file's text, and the version [Stat] would give for it, if the server keeps one. *)
  | Done  (** The write or the removal is done. *)
  | Found of found list
  | Ran of { out : string; code : int; changed : changed list }
      (** What a command printed, its exit code, and the files it changed in its copy. *)
  | Cut of { found : found list; why : string }  (** The lines a search found before it stopped early, and why it stopped. *)
  | Stated of string  (** The file's version now. *)
  | Missing of string  (** Nothing is at this path. *)
  | Refused of string  (** The server does not allow it, and why. *)
  | Unsupported  (** The server does not answer this kind of request; teagent does without it. *)
  | Unavailable of string  (** The server cannot be reached now, and why; asking later may work. *)

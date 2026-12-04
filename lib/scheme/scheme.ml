(** Whether an entry of a folder is a file or a folder. *)
type kind = File | Folder

(** One entry of a folder: its name in the folder, its kind and its size in bytes, 0 for a folder. *)
type entry = { name : string; kind : kind; size : int }

(** What is asked of a server, by a path under its scheme, [""] for its root. *)
type request =
  | List of string  (** The entries of a folder. *)
  | Read of string  (** A file's text. *)
  | Write of { path : string; text : string }  (** A file's whole text. *)
  | Remove of string

(** What a server answers. *)
type response =
  | Listing of entry list
  | Contents of string
  | Done  (** The write or the removal is done. *)
  | Missing of string  (** Nothing is at this path. *)
  | Refused of string  (** The server does not allow it, and why. *)

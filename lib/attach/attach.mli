(** What a client attached to a running kernel asks of it. *)
type request =
  | Jobs  (** The job tree as it stands. *)
  | Follow of int
      (** What the job so numbered and every job under it heard: what is still kept, then each new
          thing as it happens, until the job ends. *)
  | Kill of { job : int; reason : string }

val request_of_words : string list -> (request, string) result

(** Serves the jobs under [root] on a Unix socket at [socket], readable only by this user, for
    as long as the process lives. *)
val served : Job.t -> socket:string -> unit Lwt.t

(** Asks the kernel at [socket], handing each line of the answer to [on] as it comes. *)
val attached : socket:string -> request -> on:(Yojson.Safe.t -> unit Lwt.t) -> (unit, string) result Lwt.t

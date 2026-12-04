open Lwt.Syntax

type request = Jobs | Follow of int | Kill of { job : int; reason : string }

let request_of_words words =
  let numbered job asked =
    Option.fold ~none:(Error ("not a job number: " ^ job)) ~some:(fun job -> Ok (asked job)) (int_of_string_opt job)
  in
  match words with
  | [] | [ "jobs" ] -> Ok Jobs
  | [ "follow"; job ] -> numbered job (fun job -> Follow job)
  | "kill" :: job :: reason ->
      numbered job (fun job ->
          Kill { job; reason = (match reason with [] -> "killed from outside" | words -> String.concat " " words) })
  | _ -> Error "ask for jobs, follow JOB, or kill JOB [REASON]"

let served root ~socket =
  Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
  let kept = Queue.create () and above = Hashtbl.create 64 and followers = ref [] in
  let rec placed (seen : Job.seen) parent =
    Hashtbl.replace above seen.number parent;
    List.iter (fun below -> placed below (Some seen.number)) seen.below
  in
  placed (Job.seen root) None;
  let rec under job number =
    number = job || Option.fold ~none:false ~some:(under job) (Option.join (Hashtbl.find_opt above number))
  in
  Job.watching root (fun number happening ->
      (match happening with Began { above = parent; _ } -> Hashtbl.replace above number parent | _ -> ());
      Queue.push (number, happening) kept;
      (match Queue.length kept > 10_000 with true -> ignore (Queue.pop kept) | false -> ());
      List.iter (fun (job, push) -> match under job number with true -> push (Some (number, happening)) | false -> ()) !followers;
      match happening with
      | Finished _ ->
          let ended, going = List.partition (fun (job, _) -> job = number) !followers in
          followers := going;
          List.iter (fun (_, push) -> push None) ended
      | Began _ | Tasked _ | Forked _ | Heard _ -> ());
  let past : Job.ending -> _ = function
    | Spent { over; _ } | Exhausted { over; _ } when over > 0 -> [ ("over", `Int over) ]
    | Killed _ | Spent _ | Exhausted _ | Overtime -> []
  in
  let happened (number, (happening : Job.happening)) =
    `Assoc
      (("job", `Int number)
      ::
      (match happening with
      | Began { name; above } ->
          [ ("began", `Assoc [ ("name", `String name); ("above", Option.fold ~none:`Null ~some:(fun job -> `Int job) above) ]) ]
      | Tasked task -> [ ("tasked", `String task) ]
      | Forked { process; parent } -> [ ("forked", `Assoc [ ("process", `Int process); ("parent", `Int parent) ]) ]
      | Heard { process; event } -> [ ("process", `Int process); ("event", Driver.event_to_json event) ]
      | Finished ending -> ("finished", `String (Job.explained ending)) :: past ending))
  in
  let rec tree (seen : Job.seen) =
    let limited limit = match limit with limit when limit = max_int -> `Null | limit -> `Int limit in
    `Assoc
      ([
        ("job", `Int seen.number);
        ("name", `String seen.name);
        ( "quota",
          `Assoc
            [
              ("steps", limited seen.quota.steps);
              ("tokens", limited seen.quota.tokens);
              ("seconds", limited seen.quota.seconds);
              ("shells", limited seen.quota.shells);
            ] );
        ( "used",
          `Assoc
            (List.map
               (fun (counted, amount) ->
                 ((match (counted : Job.counted) with Steps -> "steps" | Tokens -> "tokens" | Shells -> "shells"), `Int amount))
               seen.used) );
        ("ending", Option.fold ~none:`Null ~some:(fun ending -> `String (Job.explained ending)) seen.ending);
        ("tasks", `List (List.map (fun task -> `String task) seen.tasks));
        ("below", `List (List.map tree seen.below));
      ]
      @ Option.fold ~none:[] ~some:past seen.ending)
  in
  let answered client =
    let input = Lwt_io.of_fd ~mode:Input client and output = Lwt_io.of_fd ~mode:Output client in
    let line json =
      let* () = Lwt_io.write_line output (Yojson.Safe.to_string json) in
      Lwt_io.flush output
    in
    let refused reason = line (`Assoc [ ("error", `String reason) ]) in
    let* asked = Lwt_io.read_line_opt input in
    match
      Option.map
        (fun asked ->
          match Yojson.Safe.from_string asked with
          | `Assoc [ ("jobs", `Null) ] -> Ok Jobs
          | `Assoc [ ("follow", `Int job) ] -> Ok (Follow job)
          | `Assoc [ ("kill", `Int job); ("reason", `String reason) ] -> Ok (Kill { job; reason })
          | _ | (exception Yojson.Json_error _) -> Error ("not a request: " ^ asked))
        asked
    with
    | None -> Lwt.return_unit
    | Some (Error reason) -> refused reason
    | Some (Ok Jobs) -> line (tree (Job.seen root))
    | Some (Ok (Kill { job; reason })) -> (
        match Job.found root job with
        | None -> refused (Printf.sprintf "no job %d runs under this kernel" job)
        | Some found ->
            let+ () = line (`Assoc [ ("killed", `Int job) ]) in
            Job.kill found reason)
    | Some (Ok (Follow job)) -> (
        match Job.found root job with
        | None -> refused (Printf.sprintf "no job %d runs under this kernel" job)
        | Some found ->
            let earlier = Queue.fold (fun earlier (number, happening) -> match under job number with true -> (number, happening) :: earlier | false -> earlier) [] kept in
            let later, push = Lwt_stream.create () in
            (match (Job.seen found).ending with
            | Some _ -> push None
            | None -> followers := (job, push) :: !followers);
            Lwt.finalize
              (fun () ->
                let* () = Lwt_list.iter_s (fun entry -> line (happened entry)) (List.rev earlier) in
                Lwt_stream.iter_s (fun entry -> line (happened entry)) later)
              (fun () ->
                followers := List.filter (fun (_, other) -> other != push) !followers;
                Lwt.return_unit))
  in
  (match Unix.lstat socket with
  | { st_kind = S_SOCK; _ } -> Unix.unlink socket
  | _ -> ()
  | exception Unix.Unix_error (ENOENT, _, _) -> ());
  let listening = Lwt_unix.socket PF_UNIX SOCK_STREAM 0 in
  let mask = Unix.umask 0o077 in
  let* () = Lwt.finalize (fun () -> Lwt_unix.bind listening (ADDR_UNIX socket)) (fun () -> Lwt.return (ignore (Unix.umask mask))) in
  Lwt_unix.listen listening 8;
  let rec accepted () =
    let* client, _ = Lwt_unix.accept listening in
    Lwt.async (fun () ->
        Lwt.catch
          (fun () -> Lwt.finalize (fun () -> answered client) (fun () -> Lwt_unix.close client))
          (fun _ -> Lwt.return_unit));
    accepted ()
  in
  accepted ()

let attached ~socket request ~on =
  let client = Lwt_unix.socket PF_UNIX SOCK_STREAM 0 in
  Lwt.catch
    (fun () ->
      Lwt.finalize
        (fun () ->
          let* () = Lwt_unix.connect client (ADDR_UNIX socket) in
          let input = Lwt_io.of_fd ~mode:Input client and output = Lwt_io.of_fd ~mode:Output client in
          let* () =
            Lwt_io.write_line output
              (Yojson.Safe.to_string
                 (match request with
                 | Jobs -> `Assoc [ ("jobs", `Null) ]
                 | Follow job -> `Assoc [ ("follow", `Int job) ]
                 | Kill { job; reason } -> `Assoc [ ("kill", `Int job); ("reason", `String reason) ]))
          in
          let* () = Lwt_io.flush output in
          let rec read () =
            let* line = Lwt_io.read_line_opt input in
            match line with
            | None -> Lwt.return (Ok ())
            | Some line ->
                let* () = on (Yojson.Safe.from_string line) in
                read ()
          in
          read ())
        (fun () -> Lwt_unix.close client))
    (function
      | Unix.Unix_error (error, _, _) ->
          Lwt.return (Error ("no kernel answers at " ^ socket ^ ": " ^ Unix.error_message error))
      | Yojson.Json_error reason -> Lwt.return (Error ("the kernel answered something else: " ^ reason))
      | other -> Lwt.reraise other)

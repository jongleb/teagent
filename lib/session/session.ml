open Lwt.Syntax

type agent = Main | Spawned of { id : int; parent : agent }
type touched = { read : Tools.Path.t list; changed : Tools.Path.t list }
type file = { change : Tools.change; hunks : Handler.Overlay.hunk list }
type happened =
  | Logged of Driver.event
  | Began of int
  | Merged of int
  | Proposed of file list
  | Asking of { question : string; answers : string list }

type event = {
  agent : agent;
  step : string option;
  spent : Llm.usage;
  touched : touched;
  happened : happened;
}

let driven job (world : Driver.world) ?author ~skipped ~on ~cancelled task =
  Job.tasked job task;
  let current = ref Main and count = ref 0 and step = ref None and spent = ref Llm.unused in
  let left = ref [] and logged = ref 0 in
  let nothing = { read = []; changed = [] } in
  let until = Lwt.choose [ Lwt.no_cancel cancelled; Lwt.map ignore (Lwt.no_cancel (Job.ended job)) ] in
  let stopped () =
    match (Lwt.state (Job.ended job), Lwt.state cancelled) with
    | Return ending, _ -> `Killed (Job.explained ending)
    | (Sleep | Fail _), Return () -> `Cancelled
    | (Sleep | Fail _), (Sleep | Fail _) -> `Going
  in
  let going () =
    (match List.nth_opt world.recorded !logged with
    | Some (Killed reason) -> Job.kill job reason
    | Some _ | None -> ());
    match stopped () with `Going -> `Going | `Killed _ | `Cancelled -> `Stopped
  in
  let delivered happened =
    on { agent = !current; step = !step; spent = !spent; touched = nothing; happened }
  in
  let emitted touched happened =
    if Trace_core.enabled () then
      Trace_core.message "session.event" ~data:(fun () ->
          [
            ( "agent",
              `String (match !current with Main -> "main" | Spawned { id; _ } -> "spawned " ^ string_of_int id) );
            ( "kind",
              `String
                (match happened with
                | Logged event -> (
                    match Driver.event_to_json event with `Assoc [ (kind, _) ] -> kind | _ -> "logged")
                | Began _ -> "began"
                | Merged _ -> "merged"
                | Proposed _ -> "proposed"
                | Asking _ -> "asking") );
            ("step", Option.fold ~none:`None ~some:(fun step -> `String step) !step);
            ("tokens_in", `Int !spent.input);
            ("tokens_out", `Int !spent.output);
          ]);
    let told () =
      match !logged >= skipped with
      | true ->
          let process = function Main -> 0 | Spawned { id; _ } -> id in
          (match happened with
          | Logged event -> Job.heard job (Heard { process = process !current; event })
          | Began child -> Job.heard job (Forked { process = child; parent = process !current })
          | Merged _ | Proposed _ | Asking _ -> ());
          on { agent = !current; step = !step; spent = !spent; touched; happened }
      | false -> Lwt.return_unit
    in
    match (happened, going ()) with
    | (Logged _ | Proposed _ | Asking _), `Stopped -> Lwt.fail Lwt.Canceled
    | Logged _, `Going ->
        let+ () = told () in
        incr logged
    | (Proposed _ | Asking _), `Going | (Began _ | Merged _), _ -> told ()
  in
  let listed (value : Value.t) =
    match value with
    | V_list rows ->
        List.sort_uniq String.compare
          (List.filter_map
             (function
               | Value.V_record fields -> (
                   match List.assoc_opt "path" fields with Some (V_string path) -> Some path | _ -> None)
               | _ -> None)
             rows)
    | _ -> []
  in
  let stopping call =
    match going () with
    | `Stopped -> Lwt.fail Lwt.Canceled
    | `Going -> Lwt.pick [ call (); Lwt.bind (Lwt.no_cancel until) (fun _ -> Lwt.fail Lwt.Canceled) ]
  in
  let observed (event : Driver.event) =
    match event with
    | Performed { tool; result; staged; _ } -> (
        let read =
          match (tool, result) with
          | Read path, Ok _ -> [ path ]
          | Grep _, Ok found -> listed found
          | _ -> []
        in
        let* () =
          emitted
            {
              read = List.filter_map (fun path -> Result.to_option (Tools.Path.of_rooted path)) read;
              changed = List.sort_uniq compare (List.map (fun (change : Tools.change) -> change.path) staged);
            }
            (Logged event)
        in
        match (tool, result, !current) with
        | Enter _, Ok _, _ ->
            incr count;
            let+ () = emitted nothing (Began !count) in
            current := Spawned { id = !count; parent = !current }
        | Leave, result, Spawned { id; parent } ->
            left := !left @ [ (id, Result.fold ~ok:listed ~error:(fun _ -> []) result) ];
            current := parent;
            Lwt.return_unit
        | Merge patches, Ok _, _ ->
            let files = List.sort_uniq String.compare (List.map (fun (patch : Value.patch) -> patch.file) patches) in
            Option.fold ~none:Lwt.return_unit
              ~some:(fun (id, _) ->
                left := List.remove_assoc id !left;
                emitted nothing (Merged id))
              (List.find_opt (fun (_, paths) -> List.equal String.equal paths files) !left)
        | _ -> Lwt.return_unit)
    | Ran _ ->
        current := Main;
        emitted nothing (Logged event)
    | Wrote reply ->
        let rec said = function
          | [] -> None
          | line :: _ when String.starts_with ~prefix:"```" line -> None
          | "" :: rest -> said rest
          | line :: _ -> Some line
        in
        Option.iter (fun line -> step := Some line) (said (List.map String.trim (String.split_on_char '\n' reply)));
        emitted nothing (Logged event)
    | Aimed goal | Filled { hole = goal; _ } ->
        step := Some goal;
        emitted nothing (Logged event)
    | Refused _ | Deferred _ | Exhausted _ | Staged _ | Decided _ | Held _ | Exposed _ | Committed _
    | Guessed _ | Answered _ | Saved _ | Ended _ | Killed _ ->
        emitted nothing (Logged event)
  in
  let watched =
    {
      world with
      ask =
        (fun ~system history ->
          Lwt.map
            (Result.map (fun (reply : Llm.reply) ->
                 spent := Llm.added !spent reply.usage;
                 reply))
            (stopping (fun () -> world.ask ~system history)));
      approve =
        (fun changes ->
          let* () =
            emitted nothing
              (Proposed (List.map (fun change -> { change; hunks = Handler.Overlay.hunks change }) changes))
          in
          stopping (fun () -> world.approve changes));
      person = (fun question -> stopping (fun () -> world.person question));
      handler =
        {
          perform =
            (fun tool sources state ->
              let* () =
                match tool with
                | Call
                    {
                      name = "person.ask";
                      argument = V_record [ ("answers", V_list answers); ("question", V_string question) ];
                    } ->
                    emitted nothing
                      (Asking
                         {
                           question;
                           answers =
                             List.filter_map (function Value.V_string answer -> Some answer | _ -> None) answers;
                         })
                | _ -> Lwt.return_unit
              in
              (match tool with
              | Shell _ | Run _ -> Job.charge job Shells 1
              | Read _ | Write _ | Edit _ | Grep _ | Call _ | Enter _ | Leave | Merge _ | Open _ | Duplicate _ | Send _
              | Receive _ ->
                  ());
              stopping (fun () -> world.handler.perform tool sources state));
        };
      keep = (fun ~name source -> stopping (fun () -> world.keep ~name source));
      commit =
        (fun changes ->
          match going () with `Going -> world.commit changes | `Stopped -> Lwt.fail Lwt.Canceled);
    }
  in
  Lwt.catch
    (fun () ->
      Driver.solve
        ~fuel:
          {
            left =
              (fun () ->
                match Job.left job Steps with left when left >= 10_000_000 -> left | left -> left + 1);
            burnt = Job.charge job Steps;
          }
        ?author:(Option.map (fun author previous -> stopping (fun () -> author previous)) author)
        watched ~on:observed task)
    (function
      | Lwt.Canceled -> (
          match stopped () with
          | `Killed reason ->
              let rec settled (agent : agent) =
                let* () = delivered (Logged (Killed reason)) in
                match agent with
                | Main -> Lwt.return { Driver.ending = Error (Killed reason); rounds = [] }
                | Spawned { parent; _ } ->
                    current := parent;
                    settled parent
              in
              settled !current
          | `Cancelled | `Going ->
              let+ () = delivered (Logged (Ended (Driver.explained Cancelled))) in
              { Driver.ending = Error Cancelled; rounds = [] })
      | problem ->
          let reason = Printexc.to_string problem in
          let+ () = delivered (Logged (Ended (Driver.explained (Crashed reason)))) in
          { Driver.ending = Error (Crashed reason); rounds = [] })

let resuming resumed (world : Driver.world) =
  let rec unstopped = function
    | (Driver.Ended _ | Killed _) :: rest -> unstopped rest
    | kept -> kept
  in
  Option.fold ~none:(world, 0)
    ~some:(fun log ->
      let kept = List.rev (unstopped (List.rev log)) in
      ({ world with recorded = kept }, List.length kept))
    resumed

let solve ?resumed ?author world ~on ~cancelled task =
  let world, skipped = resuming resumed world in
  driven
    (Job.root ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept world.Driver.os Job.Quota.unlimited)
    world ?author ~skipped ~on ~cancelled task

let within ?resumed ?author job world ~on task =
  let world, skipped = resuming resumed world in
  driven job { world with os = Job.os job } ?author ~skipped ~on ~cancelled:(fst (Lwt.wait ())) task

let forked log ~replies =
  let rec kept seen = function
    | [] -> []
    | (Driver.Wrote _ | Guessed _ | Answered _ | Filled _) :: _ when seen = replies -> []
    | ((Driver.Wrote _ | Guessed _ | Answered _ | Filled _) as event) :: rest -> event :: kept (seen + 1) rest
    | event :: rest -> event :: kept seen rest
  in
  kept 0 log

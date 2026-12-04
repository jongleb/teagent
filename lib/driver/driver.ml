open Lwt.Syntax

type decision = Apply | Discard

type event =
  | Wrote of string
  | Refused of string
  | Performed of {
      tool : Value.tool;
      result : (Value.t, Value.t) result;
      staged : Tools.change list;
      unkept : Tools.unkept list;
    }
  | Deferred of Value.tool
  | Exhausted of Value.tool
  | Staged of string
  | Decided of decision
  | Held of { diff : string; decision : decision }
  | Exposed of { summary : string; decision : decision }
  | Committed of (Tools.Path.t list, string) result
  | Ran of string
  | Guessed of string
  | Answered of string
  | Filled of { hole : string; reply : string }
  | Saved of { name : string; source : string }
  | Aimed of string
  | Ended of string
  | Killed of string

type stop =
  | Llm_failed of Llm.error
  | Never_compiled of string
  | Discarded
  | Too_many_programs
  | Unanswered
  | Open_hole of string
  | Cancelled
  | Killed of string
  | Crashed of string

type report = { ending : (string, stop) result; rounds : int list }

type world = {
  ask : system:string -> Llm.message list -> (Llm.reply, [ `Llm of Llm.error | `Silent ]) result Lwt.t;
  approve : Tools.change list -> decision Lwt.t;
  person : Device.question -> Device.consent Lwt.t;
  handler : Handler.Overlay.t Handler.t;
  commit : Tools.change list -> (unit, [ `Tools of Tools.error ]) result Lwt.t;
  keep : name:string -> string -> (unit, [ `Tools of Tools.error ]) result Lwt.t;
  os : Os.t;
  recorded : event list;
}

let explained = function
  | Llm_failed problem -> Llm.explained problem
  | Never_compiled _ -> "The program still did not compile after 4 rounds."
  | Discarded -> "Stopped: the changes were not applied."
  | Too_many_programs -> "Stopped after 8 programs without an answer."
  | Unanswered -> "Stopped: no reply came after the last run."
  | Open_hole question -> question
  | Cancelled -> "Stopped from outside."
  | Killed reason -> reason
  | Crashed reason -> "The session failed: " ^ reason

type previous = Begun | Rejected of string | Returned of string
type authored = Program of string | Answer of string

let solve ?(fuel = Run.unmetered) ?author world ~on task =
  let os = ref world.os in
  let queued pick = ref (List.filter_map pick world.recorded) in
  let next queue =
    match !queue with
    | first :: rest ->
        queue := rest;
        Some first
    | [] -> None
  in
  let replies =
    queued (function
      | Wrote text | Guessed text | Answered text | Filled { reply = text; _ } -> Some text
      | _ -> None)
  in
  let steps =
    queued (function
      | Performed { tool; result; staged; _ } -> Some (tool, `Performed (result, staged))
      | Deferred tool -> Some (tool, `Deferred)
      | Exhausted tool -> Some (tool, `Exhausted)
      | _ -> None)
  in
  let decisions = queued (function Decided decision -> Some decision | _ -> None) in
  let holds = queued (function Held { decision; _ } -> Some decision | _ -> None) in
  let exposures = queued (function Exposed { decision; _ } -> Some decision | _ -> None) in
  let commits = queued (function Committed outcome -> Some outcome | _ -> None) in
  let ask ~system history =
    match next replies with
    | Some reply -> Lwt.return (Ok reply)
    | None -> Lwt.map (Result.map (fun (reply : Llm.reply) -> reply.text)) (world.ask ~system history)
  in
  let approve changes =
    match next decisions with
    | Some decision -> Lwt.return decision
    | None -> world.approve changes
  in
  let commit changes =
    match next commits with
    | Some (Ok _) -> Lwt.return (Ok ())
    | Some (Error reason) -> Lwt.return (Error (`Tools (Tools.Conflict reason)))
    | None -> world.commit changes
  in
  let system =
    lazy
    (String.concat "\n\n"
      ([
         "You are teagent, a coding agent. You act only by writing a program in Dartea, a \
          dialect of Elm. The harness typechecks it, runs it in the user's workspace, and \
          shows you the value of `main`.";
         "How to reply:\n\
          - Reply with exactly one ```elm code block holding the whole program.\n\
          - Look before you answer: write a program that reads or searches first.\n\
          - When the compiler reports an error, change the program and send all of it again.\n\
          - When the task is done, reply in plain text without a code block, and state the \
          facts you found: names, paths, numbers.\n\
          - To keep a module that worked for later tasks, reply with one ```elm block holding \
          that module, `module Name exposing (...)` with its imports; teagent typechecks it, \
          saves it, and later programs import it by name.";
         Os.manual world.os;
         "## The modules\n\nAgent, and drivers such as Fetch, which a program imports by name \
          (`import Fetch`):\n\n```elm\n"
         ^ Lang.Calls.source (Os.table world.os) ^ "```";
         "The examples below show the style only. Each solves a different task from yours; \
          write a new program for your task instead of copying one.";
       ]
      @ List.map (fun example -> "An example program:\n\n```elm\n" ^ example ^ "```") Examples.all))
  in
  let performed = ref [] and unkept = ref [] in
  let watched =
    Handler.booted ~untrusted:(Os.untrusted world.os) (Os.view world.os).boot ~class_of:(Os.class_of world.os)
      ~rules:(fun tool sources -> Os.decided world.os !performed tool sources)
      ~person:world.person
      ~journal:(fun (inner : Handler.Overlay.t Handler.t) ->
        {
          perform =
            (fun tool sources overlay ->
              let* step =
                match next steps with
                | Some (recorded, `Performed (result, staged)) when recorded = tool -> (
                    match tool with
                    | Open _ | Send { through = { channel = Made _; _ }; _ } | Receive { channel = Made _; _ } ->
                        inner.perform tool sources overlay
                    | Read _ | Write _ | Edit _ | Grep _ | Shell _ | Call _ | Enter _ | Leave | Merge _ | Duplicate _
                    | Send _ | Receive _ ->
                        Lwt.return (Handler.Performed (result, Handler.Overlay.after overlay tool staged)))
                | Some (recorded, `Deferred) when recorded = tool -> Lwt.return Handler.Blocked
                | Some (recorded, `Exhausted) when recorded = tool -> Lwt.return Handler.Exhausted
                | Some _ ->
                    replies := [];
                    steps := [];
                    decisions := [];
                    holds := [];
                    exposures := [];
                    commits := [];
                    inner.perform tool sources overlay
                | None -> inner.perform tool sources overlay
              in
              let* () =
                on
                  (match step with
                  | Handler.Performed (result, after) ->
                      performed := tool :: !performed;
                      let left = Handler.Overlay.unkept overlay after in
                      unkept := !unkept @ left;
                      Performed { tool; result; staged = Handler.Overlay.since overlay after; unkept = left }
                  | Handler.Blocked -> Deferred tool
                  | Handler.Exhausted -> Exhausted tool)
              in
              Lwt.return step);
        })
      world.handler
  in
  let program_in reply =
    let opening = "```elm\n" in
    let rec found from =
      if from + String.length opening > String.length reply then None
      else if String.equal (String.sub reply from (String.length opening)) opening then
        let start = from + String.length opening in
        let rec closing at =
          if at + 3 > String.length reply then None
          else if String.equal (String.sub reply at 3) "```" then
            Some (String.sub reply start (at - start))
          else closing (at + 1)
        in
        closing start
      else found (from + 1)
    in
    found 0
  in
  let shown value =
    let value, images = Value.pictured value in
    let text = Tools.redacted (Value.to_elm value) and limit = 20_000 in
    ( (if String.length text <= limit then text
       else Printf.sprintf "%s… (%d more characters cut)" (String.sub text 0 limit) (String.length text - limit)),
      images )
  in
  let settled overlay =
    let outside, inside =
      List.partition
        (fun (change : Tools.change) -> Option.is_some (Tools.runner change))
        (Handler.Overlay.changes overlay)
    in
    let* decision =
      match inside with
      | [] -> Lwt.return Apply
      | _ :: _ ->
          let diff = Handler.Overlay.diff inside in
          let* () = on (Staged diff) in
          let* decision = approve inside in
          let+ () = on (Decided decision) in
          decision
    in
    match decision with
    | Discard -> Lwt.return (Error `Discarded)
    | Apply -> (
        let* held =
          match outside with
          | [] -> Lwt.return Apply
          | _ :: _ -> (
              let diff = Handler.Overlay.diff outside in
              let* decision =
                match next holds with
                | Some decision -> Lwt.return decision
                | None ->
                    Lwt.map
                      (function Device.Agrees -> Apply | Declines -> Discard)
                      (world.person
                         (Plain
                            ("write files that run outside the sandbox after this session:\n"
                            ^ String.concat "\n"
                                (List.filter_map
                                   (fun (change : Tools.change) ->
                                     Option.map
                                       (fun runner -> "  " ^ (change.path :> string) ^ ", run by " ^ runner)
                                       (Tools.runner change))
                                   outside)
                            ^ "\n\n" ^ diff)))
              in
              let+ () = on (Held { diff; decision }) in
              decision)
        in
        let kept, withheld =
          match held with Apply -> (inside @ outside, []) | Discard -> (inside, outside)
        in
        let paths = List.map (fun (change : Tools.change) -> change.path) in
        match kept with
        | [] -> Lwt.return (Ok (paths withheld))
        | _ :: _ ->
            let* committed = commit kept in
            let applied =
              Result.map_error
                (fun (`Tools (Tools.Not_found reason | Denied reason | Conflict reason | Unavailable reason)) ->
                  `Conflicted reason)
                committed
            in
            let* () =
              on
                (Committed
                   (Result.fold
                      ~ok:(fun () -> Ok (paths kept))
                      ~error:(fun (`Conflicted reason) -> Error reason)
                      applied))
            in
            Lwt.return (Result.map (fun () -> paths withheld) applied))
  in
  let cleared run =
    match Os.exposure world.os (Run.calls run) with
    | None -> Lwt.return (Ok run)
    | Some { reads; inward; outward } -> (
        let summary =
          Printf.sprintf
            "read the project (%s), take in text from outside (%s) and send data out (%s)"
            (String.concat ", " reads) (String.concat ", " inward) (String.concat ", " outward)
        in
        let* decision =
          match next exposures with
          | Some decision -> Lwt.return decision
          | None ->
              Lwt.map
                (function Device.Agrees -> Apply | Declines -> Discard)
                (world.person (Plain summary))
        in
        let+ () = on (Exposed { summary; decision }) in
        match decision with
        | Apply -> Ok run
        | Discard ->
            Error
              ("The person did not let this program " ^ summary
             ^ ". A program that does all three can leak the project, so it needs their yes. \
                Do the task without one of the three, or tell the person to run teagent with \
                --ask."))
  in
  let executed history run =
    let refused history = function
      | `Discarded -> Error Discarded
      | `Conflicted reason -> Ok (history, "The changes could not be applied: " ^ reason, [])
    in
    let rec ran history run =
      unkept := [];
      let* went =
        Run.run run ~fuel ~space:(Os.view !os).space ~seen:(List.concat_map Value.sources !performed) watched ~settle:(fun overlay -> Lwt.map (Result.map ignore) (settled overlay))
      in
      match went with
      | Error problem -> Lwt.return (refused history problem)
      | Ok (outcome, overlay) -> (
          let dropped ?(images = []) history text =
            Lwt.return
              (Ok
                 ( history,
                   (match Handler.Overlay.changes overlay with
                   | [] -> text
                   | _ :: _ -> text ^ "\n\nmain did not succeed, so nothing it changed was written."),
                   images ))
          in
          let finished history (text, images) =
            Lwt.map
              (Result.fold
                 ~ok:(fun withheld ->
                   Ok
                     ( history,
                       String.concat "\n\n" (("main finished with:\n" ^ text) :: Tools.noted !unkept)
                       ^ (match withheld with
                       | [] -> ""
                       | _ :: _ ->
                           "\n\nNot written, because other programs run them outside the \
                              sandbox and the person did not allow it: "
                           ^ String.concat ", "
                               (List.map (fun (path : Tools.Path.t) -> (path :> string)) withheld)),
                       images ))
                 ~error:(refused history))
              (settled overlay)
          in
          match outcome with
          | Finished (Ok value) -> finished history (shown value)
          | Finished (Error (`Failed value)) ->
              let text, images = shown value in
              dropped ~images history ("main failed with:\n" ^ text)
          | Finished (Error ((`Interp _ | `Exhausted) as stop)) -> dropped history (Run.stopped stop)
          | Unfillable reason -> dropped history reason
          | Reached hole ->
              let rec asked history round =
                let* reply = ask ~system:(Lazy.force system) history in
                match reply with
                | Error (`Llm problem) -> Lwt.return (Error (Llm_failed problem))
                | Error `Silent -> Lwt.return (Error (Open_hole (Run.question hole)))
                | Ok text -> (
                    let* () = on (Filled { hole = Run.description hole; reply = text }) in
                    let history = history @ [ { Llm.role = Assistant; parts = [ Text text ] } ] in
                    let again problem =
                      match round >= 4 with
                      | true ->
                          dropped history
                            ("main stopped at the hole "
                            ^ Value.to_elm (V_string (Run.description hole))
                            ^ ": none of 4 replies for it compiled.")
                      | false ->
                          asked
                            (history
                            @ [
                                {
                                  Llm.role = User;
                                  parts = [ Text (problem ^ "\n\nSend the expression for the hole again.") ];
                                };
                              ])
                            (round + 1)
                    in
                    match program_in text with
                    | None -> again "Reply with one ```elm block holding only the expression."
                    | Some code -> (
                        match Run.filled hole code with
                        | Ok run -> (
                            let* cleared = cleared run in
                            match cleared with
                            | Ok run -> ran history run
                            | Error refusal -> again refusal)
                        | Error report ->
                            let* () = on (Refused report) in
                            again ("That code does not compile in place of the hole:\n\n" ^ report)))
              in
              asked
                (history
                @ [
                    {
                      Llm.role = User;
                      parts =
                        [ Text (Run.question hole ^ "\n\nReply with one ```elm block holding only that expression.") ];
                    };
                  ])
                1)
    in
    ran history run
  in
  let rec conversation history rounds runs nudged =
    match List.length rounds >= 8 with
    | true -> Lwt.return { ending = Error Too_many_programs; rounds = List.rev rounds }
    | false -> replied history rounds runs nudged 1 None
  and replied history rounds runs nudged round previous =
    let* reply = ask ~system:(Lazy.force system) history in
    match reply with
    | Error (`Llm problem) ->
        Lwt.return { ending = Error (Llm_failed problem); rounds = List.rev rounds }
    | Error `Silent -> Lwt.return { ending = Error Unanswered; rounds = List.rev rounds }
    | Ok text -> (
        match (program_in text, rounds, nudged) with
        | None, [], `Not_nudged ->
            let* () = on (Guessed text) in
            replied
              (history
              @ [
                  { Llm.role = Assistant; parts = [ Text text ] };
                  {
                    Llm.role = User;
                    parts =
                      [
                        Text
                          "You have not looked at the workspace yet, so that answer is a guess. \
                           Write a program that finds out, then answer from what it returns.";
                      ];
                  };
                ])
              rounds runs `Nudged round previous
        | None, _, _ ->
            let* () = on (Answered text) in
            Lwt.return { ending = Ok text; rounds = List.rev rounds }
        | Some source, _, _ -> (
            let* () = on (Wrote text) in
            let history = history @ [ { Llm.role = Assistant; parts = [ Text text ] } ] in
            match Lang.module_name source with
            | Some "Main" | None -> (
            match Run.compiled (Os.table !os) source with
            | Error report when round >= 4 ->
                let* () = on (Refused report) in
                Lwt.return { ending = Error (Never_compiled report); rounds = List.rev rounds }
            | Error report ->
                let* () = on (Refused report) in
                replied
                  (history
                  @ [
                      {
                        Llm.role = User;
                        parts =
                          [
                            Text
                              ((match previous with
                               | Some earlier when String.equal earlier source ->
                                   "This is the same program you sent before, so the compiler \
                                    rejects it the same way. Change it.\n\n"
                               | Some _ | None -> "")
                              ^ "The program does not compile:\n\n" ^ report
                              ^ "\n\nSend the whole corrected program.");
                          ];
                      };
                    ])
                  rounds runs nudged (round + 1) (Some source)
            | Ok run -> (
                let* result =
                  let* cleared = cleared run in
                  match cleared with
                  | Ok run -> executed history run
                  | Error refusal -> Lwt.return (Ok (history, refusal, []))
                in
                match result with
                | Error stop -> Lwt.return { ending = Error stop; rounds = List.rev (round :: rounds) }
                | Ok (history, result, images) ->
                    let* () = on (Ran result) in
                    conversation
                      (history
                      @ [
                          {
                            Llm.role = User;
                            parts =
                              Text
                                (result
                                ^ Option.fold
                                    ~none:
                                      "\n\nIf the task is done, reply in plain text without a \
                                       program, and state the facts you found: names, paths, \
                                       numbers. Otherwise send the next program."
                                    ~some:(fun _ ->
                                      "\n\nYou already ran this same program and got this same \
                                       result, so running it again will not help. The task is:\n\n"
                                      ^ task
                                      ^ "\n\nWrite a different program, or answer in plain text \
                                         from what you found.")
                                    (List.find_opt (fun run -> run = (source, result)) runs))
                              :: List.map (fun ({ media; data } : Value.image) -> Llm.Image { media; data }) images;
                          };
                        ])
                      (round :: rounds) ((source, result) :: runs) nudged))
            | Some name ->
                let* note =
                  match Result.bind (Lang.Skill.of_source ~name source) (fun skill -> Os.learned skill !os) with
                  | Error report -> Lwt.return ("Not saved:\n\n" ^ report)
                  | Ok learned -> (
                      let* kept = world.keep ~name source in
                      match kept with
                      | Error (`Tools (Tools.Denied reason | Not_found reason | Conflict reason | Unavailable reason)) ->
                          Lwt.return ("Not saved: " ^ reason)
                      | Ok () ->
                          os := learned;
                          let+ () = on (Saved { name; source }) in
                          "Saved " ^ name ^ ". Programs import it with `import " ^ name
                          ^ "`, in this session and later ones.")
                in
                conversation (history @ [ { Llm.role = User; parts = [ Text note ] } ]) (round :: rounds) runs nudged))
  in
  let rec written author previous rounds =
    let* authored =
      match next replies with
      | Some text -> Lwt.return (Option.fold ~none:(Answer text) ~some:(fun source -> Program source) (program_in text))
      | None -> author previous
    in
    match authored with
    | Answer text ->
        let+ () = on (Answered text) in
        { ending = Ok text; rounds = List.rev rounds }
    | Program source -> (
        let* () = on (Wrote ("```elm\n" ^ source ^ "```\n")) in
        match Run.compiled (Os.table !os) source with
        | Error report ->
            let* () = on (Refused report) in
            written author (Rejected report) (1 :: rounds)
        | Ok run -> (
            let* result =
              let* cleared = cleared run in
              match cleared with
              | Ok run -> executed [ { Llm.role = User; parts = [ Text task ] } ] run
              | Error refusal -> Lwt.return (Ok ([], refusal, []))
            in
            match result with
            | Error stop -> Lwt.return { ending = Error stop; rounds = List.rev (1 :: rounds) }
            | Ok (_, result, _) ->
                let* () = on (Ran result) in
                written author (Returned result) (1 :: rounds)))
  in
  let* report =
    match author with
    | None -> conversation [ { Llm.role = User; parts = [ Text task ] } ] [] [] `Not_nudged
    | Some author -> written author Begun []
  in
  let+ () = match report.ending with Error stop -> on (Ended (explained stop)) | Ok _ -> Lwt.return_unit in
  report

let replayed os recorded =
  {
    os;
    recorded;
    ask = (fun ~system:_ _ -> Lwt.return (Error (`Llm (Llm.Transport "the log has no more replies"))));
    approve = (fun _ -> Lwt.return Discard);
    person = (fun _ -> Lwt.return Device.Declines);
    handler =
      Handler.channelled (Kernel.Channels.make ())
        {
          perform =
            (fun _ _ overlay ->
              Lwt.return (Handler.Performed (Error (Value.V_string "the log has no such tool here"), overlay)));
        };
    commit = (fun _ -> Lwt.return (Error (`Tools (Tools.Conflict "the log has no commit here"))));
    keep = (fun ~name:_ _ -> Lwt.return (Ok ()));
  }

let undone events =
  let committed, _ =
    List.fold_left
      (fun (committed, overlay) event ->
        match event with
        | Performed { tool; staged; _ } -> (committed, Handler.Overlay.after overlay tool staged)
        | Committed (Ok paths) ->
            ( committed
              @ List.filter
                  (fun (change : Tools.change) -> List.mem change.path paths)
                  (Handler.Overlay.changes overlay),
              Handler.Overlay.empty )
        | Committed (Error _) | Decided Discard -> (committed, Handler.Overlay.empty)
        | Wrote _ | Refused _ | Deferred _ | Exhausted _ | Staged _ | Decided Apply | Held _
        | Exposed _ | Ran _ | Guessed _
        | Answered _ | Filled _ | Saved _ | Aimed _ | Ended _ | Killed _ ->
            (committed, overlay))
      ([], Handler.Overlay.empty) events
  in
  let spans =
    List.fold_left
      (fun spans (change : Tools.change) ->
        let key = (change.path :> string) in
        match List.assoc_opt key spans with
        | Some (path, before, _) -> (key, (path, before, change.after)) :: List.remove_assoc key spans
        | None -> (key, (change.path, change.before, change.after)) :: spans)
      [] committed
  in
  List.filter_map
    (fun (_, (path, before, after)) ->
      match Option.equal String.equal before after with
      | true -> None
      | false -> Some { Tools.path; before = after; after = before })
    (List.sort (fun (one, _) (other, _) -> String.compare one other) spans)

let event_to_json event : Yojson.Safe.t =
  let text tag body = `Assoc [ (tag, `String body) ] in
  match event with
  | Wrote reply -> text "wrote" reply
  | Refused report -> text "refused" report
  | Staged diff -> text "staged" diff
  | Ran result -> text "ran" result
  | Guessed reply -> text "guessed" reply
  | Answered reply -> text "answered" reply
  | Filled { hole; reply } ->
      `Assoc [ ("filled", `Assoc [ ("hole", `String hole); ("reply", `String reply) ]) ]
  | Saved { name; source } ->
      `Assoc [ ("saved", `Assoc [ ("name", `String name); ("source", `String source) ]) ]
  | Aimed goal -> text "aimed" goal
  | Ended reason -> text "ended" reason
  | Killed reason -> text "killed" reason
  | Decided Apply -> text "decided" "apply"
  | Decided Discard -> text "decided" "discard"
  | Held { diff; decision } ->
      `Assoc
        [
          ( "held",
            `Assoc
              [
                ("diff", `String diff);
                ("decision", `String (match decision with Apply -> "apply" | Discard -> "discard"));
              ] );
        ]
  | Exposed { summary; decision } ->
      `Assoc
        [
          ( "exposed",
            `Assoc
              [
                ("summary", `String summary);
                ("decision", `String (match decision with Apply -> "apply" | Discard -> "discard"));
              ] );
        ]
  | Committed (Ok paths) ->
      `Assoc [ ("committed", `List (List.map (fun (path : Tools.Path.t) -> `String (path :> string)) paths)) ]
  | Committed (Error reason) -> text "committed" reason
  | Deferred tool -> `Assoc [ ("deferred", Value.tool_to_json tool) ]
  | Exhausted tool -> `Assoc [ ("exhausted", Value.tool_to_json tool) ]
  | Performed { tool; result; staged; _ } ->
      `Assoc
        [
          ( "performed",
            `Assoc
              [
                ("tool", Value.tool_to_json tool);
                ( "result",
                  match result with
                  | Ok value -> `Assoc [ ("ok", Value.to_json value) ]
                  | Error value -> `Assoc [ ("error", Value.to_json value) ] );
                ( "staged",
                  `List
                    (List.map
                       (fun ({ path; before; after } : Tools.change) ->
                         `Assoc
                           [
                             ("path", `String (path :> string));
                             ( "before",
                               Option.fold ~none:`Null ~some:(fun text -> `String text) before );
                             ( "after",
                               Option.fold ~none:`Null ~some:(fun text -> `String text) after );
                           ])
                       staged) );
              ] );
        ]

let event_of_json (json : Yojson.Safe.t) =
  match json with
  | `Assoc [ ("wrote", `String reply) ] -> Ok (Wrote reply)
  | `Assoc [ ("refused", `String report) ] -> Ok (Refused report)
  | `Assoc [ ("staged", `String diff) ] -> Ok (Staged diff)
  | `Assoc [ ("ran", `String result) ] -> Ok (Ran result)
  | `Assoc [ ("guessed", `String reply) ] -> Ok (Guessed reply)
  | `Assoc [ ("answered", `String reply) ] -> Ok (Answered reply)
  | `Assoc [ ("filled", `Assoc [ ("hole", `String hole); ("reply", `String reply) ]) ] ->
      Ok (Filled { hole; reply })
  | `Assoc [ ("saved", `Assoc [ ("name", `String name); ("source", `String source) ]) ] ->
      Ok (Saved { name; source })
  | `Assoc [ ("aimed", `String goal) ] -> Ok (Aimed goal)
  | `Assoc [ ("ended", `String reason) ] -> Ok (Ended reason)
  | `Assoc [ ("killed", `String reason) ] -> Ok (Killed reason)
  | `Assoc [ ("decided", `String "apply") ] -> Ok (Decided Apply)
  | `Assoc [ ("decided", `String "discard") ] -> Ok (Decided Discard)
  | `Assoc [ ("held", `Assoc [ ("diff", `String diff); ("decision", `String "apply") ]) ] ->
      Ok (Held { diff; decision = Apply })
  | `Assoc [ ("held", `Assoc [ ("diff", `String diff); ("decision", `String "discard") ]) ] ->
      Ok (Held { diff; decision = Discard })
  | `Assoc [ ("exposed", `Assoc [ ("summary", `String summary); ("decision", `String "apply") ]) ] ->
      Ok (Exposed { summary; decision = Apply })
  | `Assoc [ ("exposed", `Assoc [ ("summary", `String summary); ("decision", `String "discard") ]) ]
    ->
      Ok (Exposed { summary; decision = Discard })
  | `Assoc [ ("committed", `List paths) ] ->
      Result.map
        (fun paths -> Committed (Ok paths))
        (List.fold_right
           (fun path collected ->
             Result.bind collected (fun rest ->
                 match path with
                 | `String text ->
                     Result.map_error
                       (fun _ -> "not a recorded path: " ^ text)
                       (Result.map (fun path -> path :: rest) (Tools.Path.of_rooted text))
                 | other -> Error ("not a recorded path: " ^ Yojson.Safe.to_string other)))
           paths (Ok []))
  | `Assoc [ ("committed", `String reason) ] -> Ok (Committed (Error reason))
  | `Assoc [ ("deferred", tool) ] -> Result.map (fun tool -> Deferred tool) (Value.tool_of_json tool)
  | `Assoc [ ("exhausted", tool) ] -> Result.map (fun tool -> Exhausted tool) (Value.tool_of_json tool)
  | `Assoc
      [ ("performed", `Assoc [ ("tool", tool); ("result", result); ("staged", `List staged) ]) ]
    ->
      Result.bind (Value.tool_of_json tool) (fun tool ->
          Result.bind
            (match result with
            | `Assoc [ ("ok", value) ] -> Result.map Result.ok (Value.of_json value)
            | `Assoc [ ("error", value) ] -> Result.map Result.error (Value.of_json value)
            | other -> Error ("not a recorded result: " ^ Yojson.Safe.to_string other))
            (fun result ->
              Result.map
                (fun staged -> Performed { tool; result; staged; unkept = [] })
                (List.fold_right
                   (fun change collected ->
                     Result.bind collected (fun rest ->
                         let text = function
                           | `Null -> Ok None
                           | `String content -> Ok (Some content)
                           | _ -> Error ("not a recorded change: " ^ Yojson.Safe.to_string change)
                         in
                         match change with
                         | `Assoc [ ("path", `String path); ("before", before); ("after", after) ] -> (
                             match (Tools.Path.of_rooted path, text before, text after) with
                             | Ok path, Ok before, Ok after ->
                                 Ok ({ Tools.path; before; after } :: rest)
                             | Error _, _, _ ->
                                 Error ("not a recorded change: " ^ Yojson.Safe.to_string change)
                             | Ok _, (Error _ as failure), _ | Ok _, Ok _, (Error _ as failure) ->
                                 failure)
                         | _ -> Error ("not a recorded change: " ^ Yojson.Safe.to_string change)))
                   staged (Ok []))))
  | other -> Error ("not a recorded event: " ^ Yojson.Safe.to_string other)

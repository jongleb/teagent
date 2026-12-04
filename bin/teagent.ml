let () =
  let directory = ref (Sys.getcwd ()) in
  let model = ref None in
  let effort = ref Llm.High in
  let openai = ref None in
  let approval = ref `Auto in
  let shell = ref Handler.Contained in
  let mode = ref `Fresh in
  let words = ref [] in
  let net = ref [] in
  let trace = ref `Brief in
  Arg.parse
    [
      ( "-C",
        Arg.String
          (fun folder ->
            directory :=
              match Filename.is_relative folder with
              | true -> Filename.concat (Sys.getcwd ()) folder
              | false -> folder),
        "DIR  Work in DIR (default: the current directory)" );
      ( "--model",
        Arg.String (fun id -> model := Some id),
        "ID  The model (default: claude-opus-5-5)" );
      ( "--effort",
        Arg.Symbol
          ( List.map fst Llm.efforts,
            fun level -> Option.iter (fun level -> effort := level) (List.assoc_opt level Llm.efforts)
          ),
        "  How hard an Anthropic model thinks (default: high)" );
      ( "--openai",
        Arg.String (fun url -> openai := Some url),
        "URL  Use an OpenAI-compatible server at URL, e.g. http://localhost:8080/v1" );
      ("--ask", Arg.Unit (fun () -> approval := `Ask), "  Ask before writing changes");
      ("--dry-run", Arg.Unit (fun () -> approval := `Dry), "  Show the changes, write nothing");
      ( "--shell",
        Arg.Symbol
          ( List.map fst Handler.shells,
            fun shape -> Option.iter (fun shape -> shell := shape) (List.assoc_opt shape Handler.shells)
          ),
        "  contained: a sandboxed clone, no network, writes staged (default); open: the \
         workspace itself; off: never" );
      ( "--undo",
        Arg.String (fun file -> mode := `Undo file),
        "FILE  Put back every file a session changed, unless you changed it since" );
      ( "--replay",
        Arg.String (fun file -> mode := `Replay file),
        "FILE  Replay a session log without the model or the disk, and check it matches" );
      ( "--resume",
        Arg.String (fun file -> mode := `Resume file),
        "FILE  Continue a session from its log: replay what it holds, then go on live" );
      ( "--exec",
        Arg.String (fun file -> mode := `Exec file),
        "FILE  Run a Dartea program you wrote, with no model" );
      ( "--fill",
        (let log = ref "" in
         Arg.Tuple
           [ Arg.Set_string log; Arg.String (fun file -> mode := `Fill (!log, file)) ]),
        "LOG FILE  Give the code in FILE to the hole the --exec run logged in LOG stopped at" );
      ( "--net",
        Arg.String (fun host -> net := String.lowercase_ascii host :: !net),
        "HOST  Let contained commands reach HOST, or every name under it as *.HOST; repeat it" );
      ( "--trace",
        Arg.Unit (fun () -> trace := `Full),
        "  With --exec, print the program, every call and its result, and the diff" );
      ( "--version",
        Arg.Unit
          (fun () ->
            print_endline Version.number;
            exit 0),
        "  Print the version and exit" );
      ( "--attach",
        Arg.String (fun socket -> mode := `Attach socket),
        "SESSION  Look at a running session or MCP server, by its number or socket: [jobs | follow JOB | kill JOB \
         [REASON]]" );
      ( "--mcp",
        Arg.Unit (fun () -> mode := `Mcp),
        "  Serve bash, read, write, edit, grep, run, fill and save to another agent over MCP (stdio)" );
    ]
    (fun word -> words := word :: !words)
    "teagent [options] TASK...";
  let failed reason =
    prerr_endline reason;
    exit 2
  in
  let profiled () =
    let file = List.fold_left Filename.concat !directory [ ".teagent"; "profile.json" ] in
    let granted =
      let folder = List.fold_left Filename.concat !directory [ ".teagent"; "skills" ] in
      Os.taught
        (match Sys.readdir folder with
        | exception Sys_error _ -> []
        | names ->
            List.filter_map
              (fun name ->
                Option.map
                  (fun skill ->
                    let file = Filename.concat folder name in
                    Result.fold ~ok:Fun.id
                      ~error:(fun reason -> failed (file ^ ": " ^ reason))
                      (Lang.Skill.of_source ~name:skill
                         (In_channel.with_open_text file In_channel.input_all)))
                  (Filename.chop_suffix_opt ~suffix:".elm" name))
              (List.sort String.compare (Array.to_list names)))
        (Os.granted !directory ~net:(List.rev !net)
           ~apis:
             (let file = List.fold_left Filename.concat !directory [ ".teagent"; "apis.json" ] in
              match Yojson.Safe.from_file file with
              | exception Sys_error _ -> []
              | exception Yojson.Json_error reason -> failed (file ^ ": " ^ reason)
              | `Assoc entries ->
                  List.map
                    (fun (name, entry) ->
                      let field key =
                        match entry with
                        | `Assoc fields -> (
                            match List.assoc_opt key fields with Some (`String value) -> Some value | _ -> None)
                        | _ -> None
                      in
                      let spec =
                        List.fold_left Filename.concat !directory
                          [ ".teagent"; "apis"; Option.value ~default:(name ^ ".json") (field "spec") ]
                      in
                      Result.fold ~ok:Fun.id
                        ~error:(fun reason -> failed (file ^ ": " ^ name ^ ": " ^ reason))
                        (match Yojson.Safe.from_file spec with
                        | exception Sys_error reason -> Error reason
                        | exception Yojson.Json_error reason -> Error (spec ^ ": " ^ reason)
                        | document ->
                            Api.parsed ~name ~base:(field "base") ~token:(field "token")
                              ~only:
                                (match entry with
                                | `Assoc fields -> (
                                    match List.assoc_opt "operations" fields with
                                    | Some (`List keys) ->
                                        List.filter_map (function `String key -> Some key | _ -> None) keys
                                    | _ -> [])
                                | _ -> [])
                              document))
                    entries
              | _ -> failed (file ^ ": it is not a JSON object of APIs by name")))
    in
    let granted =
      let file = List.fold_left Filename.concat !directory [ ".teagent"; "rules.elm" ] in
      match In_channel.with_open_text file In_channel.input_all with
      | exception Sys_error _ -> granted
      | source ->
          Result.fold ~ok:Fun.id
            ~error:(fun reason -> failed (file ^ ": " ^ reason))
            (Result.bind (Lang.Skill.of_source ~name:"Rules" source) (fun rules ->
                 Os.ruled rules granted))
    in
    let narrowed =
      match Sys.file_exists file with
      | false -> granted
      | true ->
          Result.fold ~ok:Fun.id
            ~error:(fun reason -> failed (file ^ ": " ^ reason))
            (match Yojson.Safe.from_file file with
            | json -> Os.narrowed json granted
            | exception Yojson.Json_error reason -> Error reason)
    in
    let folder = List.fold_left Filename.concat !directory [ ".teagent"; "saved" ] in
    List.fold_left
      (fun os name ->
        Option.fold ~none:os
          ~some:(fun module_name ->
            let file = Filename.concat folder name in
            Result.fold ~ok:Fun.id
              ~error:(fun reason ->
                prerr_endline (file ^ " is not installed:\n" ^ reason);
                os)
              (Result.bind
                 (Lang.Skill.of_source ~name:module_name
                    (In_channel.with_open_text file In_channel.input_all))
                 (fun skill -> Os.learned skill os)))
          (Filename.chop_suffix_opt ~suffix:".elm" name))
      (match (!approval, !mode) with
      | `Ask, `Mcp | (`Auto | `Dry), _ ->
          Os.only (List.filter (fun call -> call <> Os.Person) (List.map snd Os.calls)) narrowed
      | `Ask, _ -> narrowed)
      (match Sys.readdir folder with
      | exception Sys_error _ -> []
      | names -> List.sort String.compare (Array.to_list names))
  in
  let section title body = Lwt.return (Printf.printf "\n── %s ──\n%s\n%!" title body) in
  let printed os (event : Driver.event) =
    match (event, !mode, !trace, !approval) with
    | Staged _, (`Exec _ | `Fill _), `Brief, (`Auto | `Ask)
    | ( ( Wrote _ | Performed _ | Deferred _ | Decided _ | Guessed _ | Answered _ | Filled _ | Ended _ | Killed _ ),
        (`Exec _ | `Fill _),
        `Brief,
        _ ) ->
        Lwt.return_unit
    | _ -> (
    match event with
    | Wrote reply -> section "program" reply
    | Refused report -> section "compiler" report
    | Performed { tool; result; _ } ->
        let shown = Value.to_elm (Result.fold ~ok:Fun.id ~error:Fun.id result) in
        section
          ((match Os.class_of os tool with
           | Pure -> "pure "
           | Staged -> "staged "
           | Contained -> "contained "
           | Egress _ -> "egress "
           | Irreversible _ -> "irreversible ")
          ^ Yojson.Safe.to_string (Value.tool_to_json tool))
          (if String.length shown <= 2_000 then shown
           else String.sub shown 0 2_000 ^ "… (cut)")
    | Deferred tool ->
        section "deferred until the changes are settled"
          (Yojson.Safe.to_string (Value.tool_to_json tool))
    | Exhausted tool ->
        section "stopped: no tool calls left in the budget" (Yojson.Safe.to_string (Value.tool_to_json tool))
    | Staged diff -> section "changes" diff
    | Decided Apply -> section "decision" "apply"
    | Decided Discard -> section "decision" "discard"
    | Exposed { summary; decision } ->
        section
          ("program that can leak: " ^ match decision with Apply -> "allowed" | Discard -> "refused")
          summary
    | Held { diff; decision } ->
        section
          ("files run outside the sandbox: "
          ^ match decision with Apply -> "allowed" | Discard -> "not written")
          diff
    | Committed (Ok paths) ->
        section "commit"
          ("written: " ^ String.concat ", " (List.map (fun (path : Tools.Path.t) -> (path :> string)) paths))
    | Committed (Error reason) -> section "commit" ("refused: " ^ reason)
    | Ran result -> section "result" result
    | Guessed reply -> section "guess, sent back" reply
    | Answered reply -> section "answer" reply
    | Filled { hole; reply } -> section ("hole " ^ Value.to_elm (V_string hole)) reply
    | Saved { name; source } -> section ("saved " ^ name) source
    | Aimed goal -> section "goal" goal
    | Ended reason -> section "stopped" reason
    | Killed reason -> section "killed" reason)
  in
  let loaded file =
    match In_channel.with_open_text file In_channel.input_lines with
    | exception Sys_error reason -> failed reason
    | [] -> failed (file ^ " is empty.")
    | header :: lines -> (
        match
          match Yojson.Safe.from_string header with
          | `Assoc fields -> (
              match
                ( List.assoc_opt "task" fields,
                  List.assoc_opt "directory" fields,
                  List.assoc_opt "abi" fields,
                  List.assoc_opt "image" fields )
              with
              | Some (`String task), place, Some (`Int abi), Some (`String image) ->
                  Result.map
                    (fun events ->
                      ( task,
                        (match place with Some (`String place) -> Some place | _ -> None),
                        (abi, image),
                        events ))
                    (List.fold_right
                       (fun line collected ->
                         Result.bind collected (fun rest ->
                             match Yojson.Safe.from_string line with
                             | json ->
                                 Result.map (fun event -> event :: rest)
                                   (Driver.event_of_json json)
                             | exception Yojson.Json_error reason -> Error reason))
                       lines (Ok []))
              | Some (`String _), _, _, _ ->
                  Error "the log was written before logs named their ABI and image"
              | _ -> Error "the first line does not name the task")
          | _ -> Error "the first line does not name the task"
          | exception Yojson.Json_error reason -> Error reason
        with
        | Ok loaded -> loaded
        | Error reason -> failed (file ^ ": " ^ reason))
  in
  let approved _ =
    match !approval with
    | `Auto -> Lwt.return Driver.Apply
    | `Dry -> Lwt.return Driver.Discard
    | `Ask -> (
        print_string "Apply these changes? [y/N] ";
        flush stdout;
        match
          String.lowercase_ascii
            (String.trim (Option.value ~default:"" (In_channel.input_line stdin)))
        with
        | "y" | "yes" -> Lwt.return Driver.Apply
        | _ -> Lwt.return Driver.Discard)
  in
  let person what =
    match !approval with
    | `Auto | `Dry -> Lwt.return Device.Declines
    | `Ask -> (
        Printf.printf "\nThe program wants to %s\nAllow it? [y/N] " (Device.text what);
        flush stdout;
        match
          String.lowercase_ascii
            (String.trim (Option.value ~default:"" (In_channel.input_line stdin)))
        with
        | "y" | "yes" -> Lwt.return Device.Agrees
        | _ -> Lwt.return Device.Declines)
  in
  let asked ~question answers =
    Printf.printf "\nThe program asks: %s\n%s\nAnswer with a number: " question
      (String.concat "\n" (List.mapi (fun index answer -> Printf.sprintf "  %d. %s" (index + 1) answer) answers));
    flush stdout;
    Lwt.return
      (Option.bind
         (int_of_string_opt (String.trim (Option.value ~default:"" (In_channel.input_line stdin))))
         (fun number -> List.nth_opt answers (number - 1)))
  in
  let profiled_as (abi, image) =
    match Os.replays ~abi ~image (profiled ()) with
    | Ok os -> os
    | Error reason ->
        failed
          ("The log cannot be replayed: " ^ reason
         ^ ".\nUse the same profile, skills, --net hosts and --ask as the session did.")
  in
  let tooled os =
    Result.fold
      ~ok:(fun provider -> Handler.asking asked (Handler.judging (Llm.answered provider ~limit:Llm.longest) (Handler.channelled (Kernel.Channels.make ()) (Handler.staged (Os.workspace os) !shell))))
      ~error:(fun _ -> Handler.asking asked (Handler.channelled (Kernel.Channels.make ()) (Handler.staged (Os.workspace os) !shell)))
      (Llm.configured ~model:!model ~effort:!effort ~openai:!openai)
  in
  let live os =
    match Llm.configured ~model:!model ~effort:!effort ~openai:!openai with
    | Error reason -> failed reason
    | Ok provider ->
        {
          Driver.ask = (fun ~system history -> Llm.answered provider ~limit:Llm.longest ~system history);
          approve = approved;
          person;
          handler = Handler.asking asked (Handler.judging (Llm.answered provider ~limit:Llm.longest) (Handler.channelled (Kernel.Channels.make ()) (Handler.staged (Os.workspace os) !shell)));
          commit = Tools.commit (Os.workspace os);
          keep = Tools.keep (Os.workspace os);
          os;
          recorded = [];
        }
  in
  let held = ref 0 and ran = ref "" in
  let sessions = List.fold_left Filename.concat (Sys.getenv "HOME") [ ".teagent"; "sessions" ] in
  let attachable ~name log os =
    let root = Job.root ~name ~clock:Lwt_unix.sleep ~journal:Job.Journal.unkept os Job.Quota.unlimited in
    let socket = Filename.remove_extension log ^ ".sock" in
    at_exit (fun () -> match Sys.remove socket with () -> () | exception Sys_error _ -> ());
    Lwt.async (fun () ->
        Lwt.catch
          (fun () -> Attach.served root ~socket)
          (fun error ->
            Lwt.return (prerr_endline ("Nothing can attach to this run: " ^ Printexc.to_string error))));
    root
  in
  let logged log ~skipped os world task =
    Out_channel.with_open_gen [ Open_wronly; Open_append; Open_text ] 0o600 log (fun channel ->
        let written json =
          Out_channel.output_string channel (Yojson.Safe.to_string json ^ "\n");
          Out_channel.flush channel
        in
        let seen = ref 0 in
        let report =
          Lwt_main.run
            (Session.within (attachable ~name:"session" log os) world
               ~on:(fun (event : Session.event) ->
                 match event.happened with
                 | Began _ | Merged _ | Proposed _ | Asking _ -> Lwt.return_unit
                 | Logged event -> (
                 (match event with
                 | Held { decision = Discard; _ } -> incr held
                 | Ran text -> ran := text
                 | _ -> ());
                 incr seen;
                 match (!seen > skipped, !mode) with
                 | true, _ ->
                     written (Driver.event_to_json event);
                     printed os event
                 | false, `Fill _ -> Lwt.return_unit
                 | false, _ -> printed os event))
               task)
        in
        (match (!mode, !trace) with
        | (`Exec _ | `Fill _), `Brief -> Printf.printf "\nsession log: %s\n" log
        | _ ->
            Printf.printf "\ncompile rounds per program: %s\nsession log: %s\n"
              (String.concat ", " (List.map string_of_int report.rounds))
              log);
        report)
  in
  let started task os =
    List.iter
      (fun directory ->
        match Sys.mkdir directory 0o700 with
        | () -> ()
        | exception Sys_error _ when Sys.file_exists directory -> ())
      [ Filename.dirname sessions; sessions ];
    let rec opened number =
      let log = Filename.concat sessions (Printf.sprintf "%04d.jsonl" number) in
      match Out_channel.open_gen [ Open_wronly; Open_creat; Open_excl; Open_text ] 0o600 log with
      | channel -> (log, channel)
      | exception Sys_error _ when Sys.file_exists log -> opened (number + 1)
    in
    let log, channel = opened (Array.length (Sys.readdir sessions) + 1) in
    Out_channel.output_string channel
      (Yojson.Safe.to_string
         (`Assoc
            [
              ("task", `String task);
              ("directory", `String !directory);
              ("abi", `Int Os.abi);
              ("image", `String (Os.image os));
            ])
      ^ "\n");
    Out_channel.close channel;
    log
  in
  let finished (report : Driver.report) =
    match report.ending with
    | (Ok _ | Error Unanswered) when !held > 0 ->
        prerr_endline
          "\nSome changes were not written: files that other programs run need --ask and a yes.";
        exit 3
    | Ok _ | Error Unanswered -> ()
    | Error Discarded when !approval = `Dry ->
        print_endline "\nNothing was written: this was a dry run."
    | Error stop ->
        prerr_endline (Driver.explained stop);
        exit 1
  in
  let contents file =
    match In_channel.with_open_text file In_channel.input_all with
    | exception Sys_error reason -> failed reason
    | source -> source
  in
  let by_hand log ~skipped os recorded code task =
    let replies = ref [ "```elm\n" ^ code ^ "\n```" ] in
    let report =
      logged log ~skipped os
        {
          ask =
            (fun ~system:_ _ ->
              match !replies with
              | reply :: rest ->
                  replies := rest;
                  Lwt.return (Ok { Llm.text = reply; usage = Llm.unused })
              | [] -> Lwt.return (Error `Silent));
          approve = approved;
          person;
          handler = tooled os;
          commit = Tools.commit (Os.workspace os);
          keep = Tools.keep (Os.workspace os);
          os;
          recorded;
        }
        task
    in
    match report.ending with
    | Error (Open_hole question) ->
        Printf.printf "\n%s\n\nNothing is written yet. Send the expression with: teagent --fill %s FILE\n"
          question log;
        exit 5
    | Error Discarded -> finished report
    | _ -> (
        finished report;
        match String.starts_with ~prefix:"main finished with:" !ran with
        | true -> ()
        | false ->
            prerr_endline "\nmain did not succeed, so nothing was written.";
            exit 4)
  in
  match !mode with
  | `Mcp ->
      let os = profiled () in
      let log = started "MCP session" os in
      let root = attachable ~name:"mcp" log os in
      Job.tasked root "MCP session";
      Lwt.async (fun () ->
          Lwt.map
            (fun ending ->
              prerr_endline ("teagent MCP server stops: " ^ Job.explained ending);
              exit 1)
            (Job.ended root));
      prerr_endline
        ("teagent MCP server in " ^ !directory ^ ", logging to " ^ log ^ ", attach with: teagent --attach "
        ^ Filename.remove_extension log ^ ".sock");
      Out_channel.with_open_gen [ Open_wronly; Open_append; Open_text ] 0o600 log (fun channel ->
          let output = Lwt_mutex.create () in
          let send json =
            Lwt_mutex.with_lock output (fun () ->
                Lwt.bind
                  (Lwt_io.write_line Lwt_io.stdout (Yojson.Safe.to_string json))
                  (fun () -> Lwt_io.flush Lwt_io.stdout))
          in
          let program =
            Mcp.start os (tooled os) ~send ~on:(fun event ->
                Out_channel.output_string channel
                  (Yojson.Safe.to_string (Driver.event_to_json event) ^ "\n");
                Out_channel.flush channel;
                Job.heard root (Heard { process = 0; event });
                Lwt.return_unit)
          in
          let answered json =
            Lwt.bind (Mcp.handled program json) (function
              | Some answer -> send answer
              | None -> Lwt.return_unit)
          in
          let requests, pushed = Lwt_stream.create () in
          let rec read () =
            Lwt.bind (Lwt_io.read_line_opt Lwt_io.stdin) (function
              | None ->
                  pushed None;
                  Lwt.return_unit
              | Some "" -> read ()
              | Some line ->
                  Lwt.bind
                    (match Yojson.Safe.from_string line with
                    | exception Yojson.Json_error _ ->
                        send
                          (`Assoc
                            [
                              ("jsonrpc", `String "2.0");
                              ("id", `Null);
                              ("error", `Assoc [ ("code", `Int (-32700)); ("message", `String "Parse error") ]);
                            ])
                    | `Assoc fields as json -> (
                        match List.assoc_opt "method" fields with
                        | Some _ ->
                            pushed (Some json);
                            Lwt.return_unit
                        | None -> answered json)
                    | json -> answered json)
                    read)
          in
          Lwt_main.run (Lwt.join [ read (); Lwt_stream.iter_s answered requests ]))
  | `Attach session -> (
      match Attach.request_of_words (List.rev !words) with
      | Error reason -> failed reason
      | Ok request -> (
          let refused = ref None in
          match
            Lwt_main.run
              (Attach.attached
                 ~socket:
                   (Option.fold ~none:session
                      ~some:(fun number -> Filename.concat sessions (Printf.sprintf "%04d.sock" number))
                      (int_of_string_opt session))
                 request
                 ~on:(fun json ->
                   (match json with `Assoc [ ("error", `String reason) ] -> refused := Some reason | _ -> ());
                   Lwt_io.printl (Yojson.Safe.to_string json)))
          with
          | Ok () -> Option.iter (fun _ -> exit 1) !refused
          | Error reason ->
              prerr_endline reason;
              exit 1))
  | `Undo file -> (
      let _, place, _, recorded = loaded file in
      let workspace = Option.value ~default:!directory place in
      match Driver.undone recorded with
      | [] -> print_endline "The session changed nothing, so there is nothing to undo."
      | changes -> (
          match Lwt_main.run (Tools.commit (Tools.at workspace) changes) with
          | Ok () ->
              Printf.printf "Put back %d file(s) in %s:\n%s\n" (List.length changes) workspace
                (String.concat "\n"
                   (List.map
                      (fun (change : Tools.change) ->
                        (match change.after with Some _ -> "  restored " | None -> "  removed ")
                        ^ (change.path :> string))
                      changes))
          | Error (`Tools (Not_found reason | Denied reason | Conflict reason | Unavailable reason)) ->
              prerr_endline
                ("Nothing was undone, so none of your own edits are lost. " ^ reason
               ^ "\nThese files changed after the session; undo them by hand, or keep them.");
              exit 1))
  | `Replay file -> (
      let task, _, image, recorded = loaded file in
      let replayed = ref [] and os = profiled_as image in
      let _report =
        Lwt_main.run
          (Session.within
             (Job.root ~clock:Lwt_unix.sleep ~journal:Job.Journal.unkept os Job.Quota.unlimited)
             (Driver.replayed os recorded)
             ~on:(fun (event : Session.event) ->
               match event.happened with
               | Logged event ->
                   replayed := event :: !replayed;
                   printed os event
               | Began _ | Merged _ | Proposed _ | Asking _ -> Lwt.return_unit)
             task)
      in
      let rec first index recorded replayed =
        match (recorded, replayed) with
        | [], [] -> None
        | one :: recorded, other :: replayed when one = other -> first (index + 1) recorded replayed
        | one :: _, other :: _ -> Some (index, Some one, Some other)
        | one :: _, [] -> Some (index, Some one, None)
        | [], other :: _ -> Some (index, None, Some other)
      in
      let shown =
        Option.fold ~none:"(nothing)" ~some:(fun event ->
            Yojson.Safe.to_string (Driver.event_to_json event))
      in
      match first 1 recorded (List.rev !replayed) with
      | None ->
          Printf.printf "\nThe replay matches the log: %d events, no model, no disk.\n"
            (List.length recorded)
      | Some (index, logged, again) ->
          Printf.printf "\nThe replay diverges at event %d.\nlogged:   %s\nreplayed: %s\n" index
            (shown logged) (shown again);
          exit 1)
  | `Resume file ->
      let task, place, image, recorded = loaded file in
      Option.iter (fun place -> directory := place) place;
      let os = profiled_as image in
      finished (logged file ~skipped:(List.length recorded) os { (live os) with recorded } task)
  | `Exec file -> (
      let source = contents file and os = profiled () in
      match Lang.compile (Os.table os) source with
      | Error report ->
          print_endline report;
          exit 1
      | Ok _ ->
          let task = "Run the program in " ^ file in
          by_hand (started task os) ~skipped:0 os [] source task)
  | `Fill (log, file) ->
      let task, place, image, recorded = loaded log in
      Option.iter (fun place -> directory := place) place;
      by_hand log ~skipped:(List.length recorded) (profiled_as image) recorded (contents file) task
  | `Fresh -> (
      match String.concat " " (List.rev !words) with
      | "" -> failed "Say what to do: teagent [options] TASK..."
      | task ->
          let os = profiled () in
          finished (logged (started task os) ~skipped:0 os (live os) task))

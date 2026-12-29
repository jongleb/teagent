open Lwt.Syntax

let () =
  let fresh () =
    let root = Filename.temp_dir "teagent-kernel" "" in
    List.iter (fun directory -> Sys.mkdir (Filename.concat root directory) 0o755) [ "layers"; "layers/x"; "src" ];
    List.iter
      (fun (file, text) ->
        Out_channel.with_open_text (Filename.concat root file) (fun channel -> Out_channel.output_string channel text))
      [ ("a.txt", "hello\n"); ("layers/x/w.elm", "old\n"); ("src/s.txt", "secret\n") ];
    root
  in
  let path text = Result.get_ok (Tools.Path.of_string text) in
  let handle reaches rights = Kernel.Handle.granted reaches rights in
  let layer = Kernel.Object.Under (path "layers/x") in
  let handed root =
    Result.map (Os.only [ Os.Run ])
      (Os.granting
         [ ("project", handle Project [ Read ]); ("layer", handle layer [ Read; Write ]); ("sh", handle Shell [ Exec ]) ]
         (Os.granted root ~net:[]))
  in
  let holds piece text =
    List.exists
      (fun at -> String.equal (String.sub text at (String.length piece)) piece)
      (List.init (max 0 (String.length text - String.length piece + 1)) Fun.id)
  in
  let program result body =
    "module Main exposing (main)\n\nimport Agent exposing (..)\n\n\nmain : Task IoErr " ^ result ^ "\nmain =\n    "
    ^ body ^ "\n"
  in
  let ran os source =
    Result.map
      (fun run ->
        Lwt_main.run
          (Run.run run ~fuel:Run.unmetered ~space:(Os.view os).space ~seen:[]
             (Handler.staged (Os.workspace os) Handler.Open)
             ~settle:(fun _ -> Lwt.return (Ok ()))))
      (Run.compiled (Os.table os) source)
  in
  let denied = function
    | Error (`Failed (Value.V_constr { constructor = { module_name = "Agent"; name = "Denied" }; _ })) -> true
    | Ok _ | Error (`Failed _ | `Interp _ | `Exhausted) -> false
  in
  let session_program =
    "module Main exposing (main)\n\n\
     import Agent exposing (..)\n\n\n\
     main : Task IoErr (List String)\n\
     main =\n\
    \    readIn project \"a.txt\"\n\
    \        |> andThen (\\text -> spawn [] (writeIn layer \"w.elm\" text))\n\
    \        |> andThen (\\child -> merge child |> mapErr (\\_ -> Conflict \"w.elm\"))\n\
    \        |> andThen (\\_ -> grepIn layer { pattern = \"hello\", glob = \"*.elm\" })\n\
    \        |> map (List.map .path)\n"
  in
  let usage = { Llm.input = 10; output = 2; cached = 0; written = 0 } in
  let world ?(blocking = fun _ -> `Through) os =
    let replies = ref [ "Writing the layer.\n\n```elm\n" ^ session_program ^ "```\n"; "Done." ] and calls = ref 0 in
    let gate call =
      incr calls;
      match blocking !calls with `Through -> call () | `Blocked -> fst (Lwt.wait ())
    in
    {
      Driver.ask =
        (fun ~system:_ _ ->
          gate (fun () ->
              match !replies with
              | text :: rest ->
                  replies := rest;
                  Lwt.return (Ok { Llm.text; usage })
              | [] -> Lwt.return (Error (`Llm (Llm.Transport "no more replies")))));
      approve = (fun _ -> gate (fun () -> Lwt.return Driver.Apply));
      person = (fun _ -> gate (fun () -> Lwt.return Device.Declines));
      handler =
        (let staged = Handler.staged (Os.workspace os) Handler.Open in
         { perform = (fun tool sources state -> gate (fun () -> staged.perform tool sources state)) });
      commit = (fun _ -> Lwt.return (Ok ()));
      keep = (fun ~name:_ _ -> Lwt.return (Ok ()));
      os;
      recorded = [];
    }
  in
  let unlimited os = Job.root ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept os Job.Quota.unlimited in
  let within job world =
    let events = ref [] in
    let report =
      Lwt_main.run
        (Session.within job world
           ~on:(fun event ->
             events := event :: !events;
             Lwt.return_unit)
           "Copy a.txt into the layer.")
    in
    (report, List.rev !events)
  in
  let logged events =
    List.filter_map
      (fun ({ happened; _ } : Session.event) -> match happened with Logged event -> Some event | _ -> None)
      events
  in
  let settled (report : Driver.report) (events : Session.event list) =
    let rec split before = function
      | ({ happened = Logged (Killed _); _ } : Session.event) :: _ as rest -> (List.rev before, rest)
      | event :: rest -> split (event :: before) rest
      | [] -> (List.rev before, [])
    in
    let before, killed = split [] events in
    let rec chain (agent : Session.agent) =
      agent :: (match agent with Main -> [] | Spawned { parent; _ } -> chain parent)
    in
    let open_ =
      List.fold_left
        (fun (agent : Session.agent) ({ happened; _ } : Session.event) ->
          match (happened, agent) with
          | Began id, _ -> Session.Spawned { id; parent = agent }
          | Logged (Performed { tool = Leave; _ }), Spawned { parent; _ } -> parent
          | Logged (Ran _), _ -> Main
          | _, _ -> agent)
        Main before
    in
    match (report.ending, killed) with
    | Error (Killed reason), _ :: _ ->
        List.for_all
          (fun ({ happened; _ } : Session.event) ->
            match happened with Logged (Killed text) -> String.equal text reason | _ -> false)
          killed
        && List.map (fun ({ agent; _ } : Session.event) -> agent) killed = chain open_
    | _, _ -> false
  in
  let written file text =
    let rec made directory =
      match Sys.file_exists directory with
      | true -> ()
      | false ->
          made (Filename.dirname directory);
          Sys.mkdir directory 0o755
    in
    made (Filename.dirname file);
    Out_channel.with_open_text file (fun channel -> Out_channel.output_string channel text)
  in
  let walled () =
    let base = Unix.realpath (Filename.temp_dir "teagent-roots" "") in
    let inside = Filename.concat base in
    List.iter
      (fun (file, text) -> written (inside file) text)
      [
        ("project/a.txt", "PROJECT\n");
        ("widgets/in.txt", "INSIDE\n");
        ("widgets/sub/f.txt", "INSIDE\n");
        ("widgets/private/x.txt", "SECRET\n");
        ("widgets/.env", "SECRET\n");
        ("widgets/.git/config", "SECRET\n");
        ("outside/secret.txt", "SECRET\n");
      ];
    Unix.symlink (inside "outside") (inside "widgets/out");
    Unix.symlink (inside "outside/secret.txt") (inside "widgets/outfile");
    Unix.symlink (inside "widgets/sub") (inside "widgets/inlink");
    let os =
      Result.bind (Os.binding "widgets" (inside "widgets") (Os.granted (inside "project") ~net:[]))
        (fun (os, widgets) ->
          Result.map (Os.only [ Os.Run ])
            (Os.granting
               [ ("layer", handle (Under widgets) [ Read; Write ]); ("project", handle Project [ Read ]) ]
               (Os.mounting [ (Result.get_ok (Tools.Path.of_rooted "/widgets/private"), Tools.Hidden) ] os)))
    in
    (base, Result.get_ok os)
  in
  let property ?(count = 300) ?print name generator check =
    QCheck2.Test.check_exn ~rand:(Random.State.make [| 7 |]) (QCheck2.Test.make ~count ?print ~name generator check)
  in
  let right = QCheck2.Gen.oneof_list Kernel.Right.[ Read; Write; Exec ] in
  let rights = QCheck2.Gen.(list_size (int_bound 3) right) in
  let object_ =
    QCheck2.Gen.oneof_list
      Kernel.Object.[ Project; Under (path "layers/x"); Under (path "layers"); Under (path "src"); Shell ]
  in
  let any_handle = QCheck2.Gen.map2 handle object_ rights in
  let failures =
    List.filter_map Fun.id
      [
        (match handed (fresh ()) with
        | Ok os
          when holds "layer : Handle Fs { read : Read, write : Write }" (Lang.Calls.source (Os.table os))
               && not (holds "\nread : String" (Lang.Calls.source (Os.table os))) ->
            None
        | Ok os -> Some ("handles: the Agent module is\n" ^ Lang.Calls.source (Os.table os))
        | Error reason -> Some ("handles: the OS was refused: " ^ reason));
        (match Lang.Calls.source (Os.table (Os.granted "/w" ~net:[])) with
        | source when holds "Handle" source || holds "readIn" source ->
            Some "handles: an OS without handles shows handle calls"
        | _ -> None);
        (let os = Result.get_ok (handed (fresh ())) in
         match
           ( Run.compiled (Os.table os) (program "()" "writeIn project \"a.txt\" \"x\""),
             Run.compiled (Os.table os) (program "String" "read \"a.txt\""),
             Run.compiled (Os.table os)
               (program "()" "duplicate (\\r -> { read = r.read }) layer |> andThen (\\l -> writeIn l \"w.elm\" \"x\")") )
         with
         | Error missing, Error _, Error dropped when holds "write" missing && holds "write" dropped -> None
         | _ -> Some "handles: a missing right, an ambient call of a sealed OS or a dropped right compiled");
        (let root = fresh () in
         let os = Result.get_ok (handed root) in
         match
           ran os
             (program "(List String)"
                "readIn project \"a.txt\"\n\
                \        |> andThen (\\text -> writeIn layer \"w.elm\" text)\n\
                \        |> andThen (\\_ -> grepIn layer { pattern = \"hello\", glob = \"*.elm\" })\n\
                \        |> map (List.map .path)")
         with
         | Ok (Ok (Finished (Ok (V_list [ V_string "w.elm" ])), overlay))
           when List.exists
                  (fun (change : Tools.change) ->
                    String.equal (change.path :> string) "layers/x/w.elm" && change.after = Some "hello\n")
                  (Handler.Overlay.changes overlay) ->
             None
         | _ -> Some "handles: reading the project and writing the layer through handles went wrong");
        (let os = Result.get_ok (handed (fresh ())) in
         match ran os (program "Int" "shellIn sh \"echo hi\" |> map .code") with
         | Ok (Ok (Finished (Ok (V_number 0.)), _)) -> None
         | _ -> Some "handles: a command through the shell handle did not run");
        (let os = Os.only [ Os.Read ] (Os.granted "/w" ~net:[]) in
         match
           ( Os.granting [ ("w", handle Project [ Write ]) ] os,
             Os.granting [ ("read", handle Project [ Read ]) ] os,
             Os.granting [ ("Big", handle Project [ Read ]) ] os,
             Os.granting [ ("r", handle Project [ Read ]); ("r", handle Project [ Read ]) ] os,
             Os.granting [ ("r", handle layer [ Read ]) ] os )
         with
         | Error _, Error _, Error _, Error _, Ok _ -> None
         | _ -> Some "handles: a wider handle, a taken name or a bad name was granted");
        (let parent = Result.get_ok (handed "/w") in
         match
           ( Os.within ~parent (Os.keeping [ "project" ] parent),
             Os.within ~parent (Os.granted "/w" ~net:[]),
             Os.within ~parent (Os.granted "/elsewhere" ~net:[] |> Os.only [ Os.Run ]),
             Result.bind (Os.granting [ ("more", handle Project [ Write ]) ] (Os.granted "/w" ~net:[]))
               (fun wider -> Os.within ~parent (Os.only [ Os.Run ] wider)) )
         with
         | Ok _, Error _, Error _, Error _ -> None
         | _ -> Some "jobs: a child OS wider than its parent's was accepted, or a narrower one refused");
        (let os = Os.granted "/w" ~net:[] in
         let quota steps = Result.get_ok (Job.Quota.of_limits ~steps ~tokens:100 ~seconds:60 ~shells:5) in
         let alarm, ring = Lwt.wait () in
         let root = Job.root ~clock:(fun _ -> alarm) ~journal:Job.Journal.unkept os (quota 100) in
         let child = Result.get_ok (Job.child root ~journal:Job.Journal.unkept os (quota 1000)) in
         let grandchild = Result.get_ok (Job.child child ~journal:Job.Journal.unkept os (quota 1000)) in
         let sibling = Result.get_ok (Job.child root ~journal:Job.Journal.unkept os (quota 1000)) in
         let capped = Job.left grandchild Steps in
         Job.charge grandchild Steps 60;
         let shared = Job.left sibling Steps in
         Job.charge sibling Steps 50;
         let spent = (Lwt.state (Job.ended grandchild), Lwt.state (Job.ended child)) in
         let late = Job.child child ~journal:Job.Journal.unkept os (quota 1) in
         let timed = Job.root ~clock:(fun _ -> alarm) ~journal:Job.Journal.unkept os (quota 100) in
         Lwt.wakeup ring ();
         match (capped, shared, spent, late, Lwt.state (Job.ended timed), Job.Quota.of_limits ~steps:(-1) ~tokens:0 ~seconds:0 ~shells:0) with
         | ( 100,
             40,
             (Return (Spent { counted = Steps; over = 10 }), Return (Spent { counted = Steps; over = 10 })),
             Error _,
             Return Overtime,
             Error _ ) ->
             None
         | _ -> Some "jobs: quotas did not narrow, did not add up the tree, or did not end the subtree");
        (let os = Result.get_ok (handed (fresh ())) in
         let job = Job.root ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept os (Result.get_ok (Job.Quota.of_limits ~steps:max_int ~tokens:1_000_000 ~seconds:60 ~shells:5)) in
         let scripted = world os in
         let model =
           Server.Model.served ~longest:max_int ~cache_life:300. ~clock:(fun () -> 0.) (fun ~system ~limit messages ->
               Lwt.map
                 (Result.map (fun (reply : Llm.reply) ->
                      let read =
                        (String.length system
                        + List.fold_left (fun total (message : Llm.message) -> total + List.fold_left (fun total -> function Llm.Text text -> total + String.length text | Image _ -> total) 0 message.parts) 0 messages)
                        / 3
                        + 1
                      in
                      { reply with usage = { reply.usage with input = read; output = limit } }))
                 (scripted.ask ~system messages
                 |> Lwt.map (Result.map_error (function `Llm problem -> `Llm problem | `Silent -> `Llm (Llm.Transport "silent")))))
         in
         let report, events = within job { scripted with ask = Server.Model.asking model job } in
         match (report.ending, List.rev (logged events), Job.left job Tokens) with
         | Error (Killed "the job used up its tokens"), Killed _ :: Ran _ :: _, _ when settled report events -> None
         | _ -> Some "jobs: a session whose next turn no longer fits its tokens was not killed before the turn");
        (let os = Result.get_ok (handed (fresh ())) in
         let job = Job.root ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept os (Result.get_ok (Job.Quota.of_limits ~steps:50 ~tokens:max_int ~seconds:60 ~shells:5)) in
         match within job (world os) with
         | { ending = Error (Killed "the job used up its steps, 1 past its quota"); _ }, _ -> None
         | { ending; _ }, _ -> Some ("jobs: a session past its steps was not killed: " ^ Result.fold ~ok:Fun.id ~error:Driver.explained ending));
        (let os = Result.get_ok (handed (fresh ())) in
         let job = unlimited os in
         let started = Unix.gettimeofday () in
         let slow =
           {
             (world os) with
             ask =
               (fun ~system:_ _ ->
                 Lwt.async (fun () ->
                     let+ () = Lwt_unix.sleep 0.2 in
                     Job.kill job "Stop");
                 Lwt.return
                   (Ok
                      {
                        Llm.text =
                          "```elm\n" ^ program "Int" "shellIn sh \"sleep 30\" |> map .code" ^ "```\n";
                        usage;
                      }));
           }
         in
         match within job slow with
         | ({ ending = Error (Killed "Stop"); _ } as report), events
           when settled report events && Unix.gettimeofday () -. started < 5. ->
             None
         | _ -> Some "jobs: a kill did not stop a session blocked on a command at once");
        (let base, os = walled () in
         match
           ran os
             (program "(List String)"
                "readIn project \"a.txt\"\n\
                \        |> andThen (\\text -> writeIn layer \"sub/w.elm\" text)\n\
                \        |> andThen (\\_ -> grepIn layer { pattern = \"PROJECT\", glob = \"**/*.elm\" })\n\
                \        |> map (List.map .path)")
         with
         | Ok (Ok (Finished (Ok (V_list [ V_string "sub/w.elm" ])), overlay)) -> (
             match
               ( List.map (fun (change : Tools.change) -> (change.path :> string)) (Handler.Overlay.changes overlay),
                 Lwt_main.run (Tools.commit (Os.workspace os) (Handler.Overlay.changes overlay)) )
             with
             | [ "/widgets/sub/w.elm" ], Ok ()
               when In_channel.with_open_text (Filename.concat base "widgets/sub/w.elm") In_channel.input_all
                    = "PROJECT\n" ->
                 None
             | _ -> Some "roots: a write through a handle on a root was not staged or committed there")
         | _ -> Some "roots: reading the project and writing a root through handles went wrong");
        (let base, _ = walled () in
         let inside = Filename.concat base in
         let os, _ =
           Result.get_ok (Os.binding "widgets" (inside "widgets") (Os.granted (inside "project") ~net:[]))
         in
         match
           ( ran os (program "String" "read \"/widgets/in.txt\""),
             ran os (program "()" "write \"/widgets/in.txt\" \"x\""),
             ran os (program "String" "read \"a.txt\"") )
         with
         | ( Ok (Ok (Finished read, _)),
             Ok (Ok (Finished write, overlay)),
             Ok (Ok (Finished (Ok (V_string "PROJECT\n")), _)) )
           when denied read && denied write && Handler.Overlay.changes overlay = [] ->
             None
         | _ -> Some "roots: an ambient call reached a bound root");
        (let base, _ = walled () in
         let inside = Filename.concat base in
         Sys.mkdir (inside "project/inner") 0o755;
         let plain = Os.granted (inside "project") ~net:[] in
         match
           ( Os.binding "Widgets" (inside "widgets") plain,
             Os.binding "inner" (inside "project/inner") plain,
             Os.binding "around" base plain,
             Os.binding "nowhere" (inside "project/a.txt/missing") plain,
             Result.bind (Os.binding "w" (inside "widgets") plain) (fun (os, _) ->
                 Os.binding "w" (inside "outside") os),
             Result.bind (Os.binding "w" (inside "widgets") plain) (fun (os, _) ->
                 Os.binding "v" (inside "widgets/sub") os) )
         with
         | Error _, Error _, Error _, Error _, Error _, Error _ -> None
         | _ -> Some "roots: a bad name, an overlapping directory, one under a file, or a taken name was bound");
        (let base, os = walled () in
         let plain = Os.granted (Filename.concat base "project") ~net:[] |> Os.only [ Os.Run ] in
         let skilled =
           Os.taught
             [ Result.get_ok (Lang.Skill.of_source ~name:"Extra" "module Extra exposing (x)\n\n\nx : Int\nx =\n    1\n") ]
             os
         in
         match
           ( Os.within ~parent:os (Os.keeping [ "project" ] os),
             Os.within ~parent:plain (Os.keeping [] os),
             Os.within ~parent:os skilled,
             Os.replays ~abi:3 ~image:(Os.image os) os,
             Os.replays ~abi:Os.abi ~image:(Os.image os) os )
         with
         | Ok _, Error rooted, Error taught, Error _, Ok _
           when holds "roots" rooted && holds "skills" taught ->
             None
         | _ -> Some "roots: Os.within let a child bind a root or know a skill its parent lacks, or ABI 3 took roots");
        (match (Os.manual (Os.granted "/w" ~net:[]), Os.manual (snd (walled ()))) with
         | plain, handed when String.equal plain Manual.text && holds "## Handles" handed -> None
         | _ -> Some "manual: the handles section shows without handles, or not with them");
        (let _, os = walled () in
         let effects = ref [] in
         let counting =
           {
             Handler.perform =
               (fun tool _ () ->
                 effects := tool :: !effects;
                 Lwt.return (Handler.Performed (Ok Value.V_unit, ())));
           }
         in
         let forged =
           program "()"
             "let\n\
             \        mixed =\n\
             \            duplicate\n\
             \                (\\lr -> { read = lr.read, write = lr.write, p = duplicate (\\pr -> { read = pr.read, write = lr.write }) project })\n\
             \                layer\n\
             \    in\n\
             \    succeed ()"
         in
         let process = Kernel.Process.of_table (Lang.Calls.handles (Os.table os)) in
         let interpreted task =
           fst (Lwt_main.run (Handler.interpret process counting (Interp.load ~budget:(Total 1000) []) () task))
         in
         let tokens = Value.V_record (List.map (fun name -> (String.lowercase_ascii name, Value.V_constr { constructor = { module_name = "Agent"; name }; arguments = [] })) [ "Read"; "Write" ]) in
         match
           ( Run.compiled (Os.table os) forged,
             interpreted (Held { handle = 1; presented = [ Read; Write ]; asked = Duplicating { kept = [ Read; Write ]; record = tokens } }),
             interpreted (Held { handle = 4; presented = [ Read; Write ]; asked = Acting (Write { path = "a.txt"; content = "x" }) }) )
         with
         | Ok _, Finished (Ok _), Finished result when denied result && List.length !effects = 1 -> None
         | _ -> Some "known issue: a copy of project made with a stolen write token got write");
        (let tokens amount = Result.get_ok (Job.Quota.of_limits ~steps:max_int ~tokens:amount ~seconds:60 ~shells:5) in
         let fresh_job amount = Job.root ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept (Os.granted "/w" ~net:[]) (tokens amount) in
         let limits = ref [] in
         let model =
           Server.Model.served ~longest:300 ~cache_life:300. ~clock:(fun () -> 0.) (fun ~system:_ ~limit _ ->
               limits := limit :: !limits;
               Lwt.return (Ok { Llm.text = "a"; usage = { Llm.unused with input = 5; output = 20 } }))
         in
         let asked = [ { Llm.role = User; parts = [ Text "abcdefgh" ] } ] in
         let turned job = Lwt_main.run (Server.Model.turn model job ~system:"" asked) in
         let roomy = fresh_job 1000 and narrow = fresh_job 100 and spent = fresh_job 5 and stopped = fresh_job 1000 in
         let first = turned roomy in
         let roomy_limit = !limits in
         let _ = turned narrow in
         let narrow_limit = !limits in
         let refused = turned spent in
         let silent = Server.Model.served ~longest:300 ~cache_life:300. ~clock:(fun () -> 0.) (fun ~system:_ ~limit:_ _ -> fst (Lwt.wait ())) in
         let started = Unix.gettimeofday () in
         let interrupted =
           Lwt_main.run
             (Lwt.both
                (Server.Model.turn silent stopped ~system:"" asked)
                (let+ () = Lwt_unix.sleep 0.05 in
                 Job.kill stopped "Stop"))
         in
         match (first, roomy_limit, Job.left roomy Tokens, narrow_limit, refused, Lwt.state (Job.ended spent), interrupted) with
         | ( Ok { text = "a"; _ },
             300 :: _,
             975,
             94 :: _,
             Error (`Killed "the job used up its tokens"),
             Return (Spent { counted = Tokens; over = 0 }),
             (Error (`Killed "Stop"), ()) )
           when Unix.gettimeofday () -. started < 2. ->
             None
         | _ -> Some "model: a turn did not hold, shrink, charge, refuse or stop as its job says");
        (let root = fresh () in
         let sealed =
           Result.get_ok
             (Result.map (Os.only [ Os.Run ])
                (Os.granting [ ("model", handle (Server "model") [ Call ]); ("project", handle Project [ Read ]) ]
                   (Os.granted root ~net:[])))
         in
         let judging body =
           "module Main exposing (main)\n\nimport Agent exposing (..)\nimport Model\n\n\nmain : Task Model.ModelErr String\nmain =\n    "
           ^ body ^ "\n"
         in
         let job = Job.root ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept sealed (Result.get_ok (Job.Quota.of_limits ~steps:max_int ~tokens:100_000 ~seconds:60 ~shells:5)) in
         let model =
           Server.Model.served ~longest:1000 ~cache_life:300. ~clock:(fun () -> 0.) (fun ~system:_ ~limit:_ _ ->
               Lwt.return (Ok { Llm.text = "right"; usage = { Llm.unused with input = 40; output = 2 } }))
         in
         let judged source =
           Result.map
             (fun run ->
               Lwt_main.run
                 (Run.run run ~fuel:Run.unmetered ~space:(Os.view sealed).space ~seen:[]
                    (Handler.judging (Server.Model.asking model job) (Handler.staged (Os.workspace sealed) Handler.Open))
                    ~settle:(fun _ -> Lwt.return (Ok ()))))
             (Run.compiled (Os.table sealed) source)
         in
         match
           ( judged (judging "Model.judge model \"Which?\" [ \"left\", \"right\" ]"),
             Run.compiled (Os.table sealed) (judging "Model.judge \"Which?\" [ \"left\" ]"),
             Run.compiled (Os.table sealed) (judging "duplicate (\\_ -> {}) model |> andThen (\\m -> Model.judge m \"Which?\" [ \"left\" ])"),
             Run.compiled (Os.table (Os.granted root ~net:[])) (judging "Model.judge \"Which?\" [ \"left\" ]") )
         with
         | Ok (Ok (Finished (Ok (V_string "right")), _)), Error _, Error dropped, Ok _
           when holds "call" dropped && Job.left job Tokens = 100_000 - 42 ->
             None
         | _ -> Some "model: Model.judge through a handle did not run, charge its job, or need its right");
        (let root = fresh () in
         let sealed =
           Result.get_ok
             (Result.map (Os.only [ Os.Run ])
                (Os.granting [ ("person", handle (Server "person") [ Call ]); ("fetch", handle (Server "fetch") [ Call ]) ]
                   (Os.granted root ~net:[ "example.com" ])))
         in
         let served result body =
           "module Main exposing (main)\n\nimport Agent exposing (..)\nimport Person\nimport Fetch\n\n\nmain : Task "
           ^ result ^ "\nmain =\n    " ^ body ^ "\n"
         in
         let ran source =
           Result.map
             (fun run ->
               Lwt_main.run
                 (Run.run run ~fuel:Run.unmetered ~space:(Os.view sealed).space ~seen:[]
                    (Handler.asking
                       (fun ~question:_ answers -> Lwt.return (List.nth_opt answers 1))
                       (Handler.staged (Os.workspace sealed) Handler.Open))
                    ~settle:(fun _ -> Lwt.return (Ok ()))))
             (Run.compiled (Os.table sealed) source)
         in
         let crossed =
           fst
             (Lwt_main.run
                (Handler.interpret
                   (Kernel.Process.of_table (Lang.Calls.handles (Os.table sealed)))
                   (Handler.staged (Os.workspace sealed) Handler.Open)
                   (Interp.load ~budget:(Total 1000) [])
                   Handler.Overlay.empty
                   (Held { handle = 1; presented = [ Call ]; asked = Acting (Call { name = "fetch.get"; argument = V_string "https://example.com/" }) })))
         in
         match
           ( ran (served "Person.PersonErr String" "Person.ask person \"Which?\" [ \"left\", \"right\" ]"),
             Run.compiled (Os.table sealed) (served "Person.PersonErr String" "Person.ask \"Which?\" [ \"left\" ]"),
             Run.compiled (Os.table sealed)
               (served "Person.PersonErr String" "duplicate (\\_ -> {}) person |> andThen (\\p -> Person.ask p \"Which?\" [ \"left\" ])"),
             ran (served "Fetch.FetchErr Int" "Fetch.get fetch \"https://elsewhere.org/\" |> map .status"),
             Run.compiled (Os.table sealed) (served "Fetch.FetchErr Int" "Fetch.get \"https://example.com/\" |> map .status"),
             Os.granting [ ("fetch", handle (Server "fetch") [ Call ]) ] (Os.only [ Os.Read ] (Os.granted root ~net:[])),
             crossed )
         with
         | ( Ok (Ok (Finished (Ok (V_string "right")), _)),
             Error _,
             Error dropped,
             Ok (Ok (Finished (Error (`Failed (V_constr { constructor = { name = "NotGranted"; _ }; _ }))), _)),
             Error _,
             Error _,
             Finished result )
           when holds "call" dropped && denied result ->
             None
         | _ -> Some "servers: Person.ask or Fetch.get through a handle did not run, or was not the only way in");
        (match In_channel.with_open_text "sessions/abi3.jsonl" In_channel.input_lines with
        | header :: lines -> (
            let os =
              Result.get_ok
                (Os.granting [ ("project", handle Project [ Read ]); ("layer", handle layer [ Read; Write ]) ]
                   (Os.granted "/project" ~net:[]))
              |> Os.only [ Os.Run ]
            in
            match
              ( Yojson.Safe.from_string header,
                List.map (fun line -> Driver.event_of_json (Yojson.Safe.from_string line)) lines )
            with
            | `Assoc [ ("task", `String _); ("directory", _); ("abi", `Int abi); ("image", `String image) ], decoded
              when Result.is_ok (Os.replays ~abi ~image os) -> (
                let recorded = List.filter_map Result.to_option decoded in
                match within (unlimited os) (Driver.replayed os recorded) with
                | { ending = Error (Killed "Stop pressed"); _ }, events
                  when List.length recorded = List.length decoded && logged events = recorded ->
                    None
                | _ -> Some "abi: the session logged under ABI 3 no longer replays exactly")
            | _ -> Some "abi: the session logged under ABI 3 names another ABI or image; bump Os.abi or log it again")
        | [] -> Some "abi: the ABI 3 session is empty");
        (match In_channel.with_open_text "sessions/abi4.jsonl" In_channel.input_lines with
        | header :: lines -> (
            let base, _ = walled () in
            let os =
              Result.get_ok
                (Result.bind
                   (Os.binding "widgets" (Filename.concat base "widgets") (Os.granted (Filename.concat base "project") ~net:[]))
                   (fun (os, widgets) ->
                     Result.map (Os.only [ Os.Run ])
                       (Os.granting [ ("layer", handle (Under widgets) [ Read; Write ]); ("project", handle Project [ Read ]) ] os)))
            in
            match
              ( Yojson.Safe.from_string header,
                List.map (fun line -> Driver.event_of_json (Yojson.Safe.from_string line)) lines )
            with
            | `Assoc [ ("task", `String _); ("directory", _); ("abi", `Int abi); ("image", `String image) ], decoded
              when Result.is_ok (Os.replays ~abi ~image os) -> (
                let recorded = List.filter_map Result.to_option decoded in
                match within (unlimited os) (Driver.replayed os recorded) with
                | { ending = Ok "Done: sub/w.elm."; _ }, events
                  when List.length recorded = List.length decoded && logged events = recorded ->
                    None
                | _ -> Some "abi: the session logged under ABI 4 no longer replays exactly")
            | _ -> Some "abi: the session logged under ABI 4 names another ABI or image; bump Os.abi or log it again")
        | [] -> Some "abi: the ABI 4 session is empty");
        (match In_channel.with_open_text "sessions/abi5.jsonl" In_channel.input_lines with
        | header :: lines -> (
            let os =
              Result.get_ok
                (Result.map (Os.only [ Os.Run ])
                   (Os.granting [ ("project", handle Project [ Read ]); ("model", handle (Server "model") [ Call ]) ]
                      (Os.granted (fresh ()) ~net:[])))
            in
            match
              ( Yojson.Safe.from_string header,
                List.map (fun line -> Driver.event_of_json (Yojson.Safe.from_string line)) lines )
            with
            | `Assoc [ ("task", `String _); ("directory", _); ("abi", `Int abi); ("image", `String image) ], decoded
              when Result.is_ok (Os.replays ~abi ~image os) -> (
                let recorded = List.filter_map Result.to_option decoded in
                match within (unlimited os) (Driver.replayed os recorded) with
                | { ending = Ok "Done: yes."; _ }, events
                  when List.length recorded = List.length decoded && logged events = recorded ->
                    None
                | _ -> Some "abi: the session logged under ABI 5 no longer replays exactly")
            | _ -> Some "abi: the session logged under ABI 5 names another ABI or image; bump Os.abi or log it again")
        | [] -> Some "abi: the ABI 5 session is empty");
        (match In_channel.with_open_text "sessions/abi6.jsonl" In_channel.input_lines with
        | header :: lines -> (
            let os =
              Result.get_ok
                (Result.map (Os.only [ Os.Run ])
                   (Os.granting
                      [ ("steer", handle (End { channel = Hosted { name = "steer"; protocol = "String" }; side = Second }) [ Send; Receive ]) ]
                      (Os.granted (fresh ()) ~net:[])))
            in
            match
              ( Yojson.Safe.from_string header,
                List.map (fun line -> Driver.event_of_json (Yojson.Safe.from_string line)) lines )
            with
            | `Assoc [ ("task", `String _); ("directory", _); ("abi", `Int abi); ("image", `String image) ], decoded
              when Result.is_ok (Os.replays ~abi ~image os) -> (
                let recorded = List.filter_map Result.to_option decoded in
                match within (unlimited os) (Driver.replayed os recorded) with
                | { ending = Ok "Done: tidy."; _ }, events
                  when List.length recorded = List.length decoded && logged events = recorded ->
                    None
                | _ -> Some "abi: the session logged under ABI 6 no longer replays exactly")
            | _ -> Some "abi: the session logged under ABI 6 names another ABI or image; bump Os.abi or log it again")
        | [] -> Some "abi: the ABI 6 session is empty");
      ]
  in
  let checks =
    [
      ( "duplicate never widens rights",
        fun () ->
          let every = Kernel.Right.[ Read; Write; Exec; Call; Send; Receive ] in
          let any_right = QCheck2.Gen.oneof_list every in
          let some_rights = QCheck2.Gen.(list_size (int_bound 6) any_right) in
          let reaches =
            QCheck2.Gen.oneof_list
              Kernel.Object.
                [
                  Project;
                  Under (path "layers/x");
                  Shell;
                  Server "model";
                  End { channel = Hosted { name = "steer"; protocol = "String" }; side = First };
                ]
          in
          property "duplicate never widens rights"
            QCheck2.Gen.(
              triple (map2 handle reaches some_rights)
                (list_size (int_range 1 6) (triple (int_bound 3) some_rights some_rights))
                any_handle)
            (fun (original, cuts, other) ->
              let process = Kernel.Process.of_table (Kernel.Table.of_named ~bound:[] [ ("h", original) ]) in
              let logged = ref [] in
              let counting =
                {
                  Handler.perform =
                    (fun tool _ () ->
                      logged := tool :: !logged;
                      Lwt.return (Handler.Performed (Ok Value.V_unit, ())));
                }
              in
              let tokens rights =
                Value.V_record
                  (List.map
                     (fun right ->
                       ( Kernel.Right.name right,
                         Value.V_constr
                           {
                             constructor = { module_name = "Agent"; name = String.capitalize_ascii (Kernel.Right.name right) };
                             arguments = [];
                           } ))
                     (List.sort_uniq compare rights))
              in
              let made =
                List.fold_left
                  (fun made (pick, presented, kept) ->
                    let number = List.nth made (pick mod List.length made) in
                    match
                      fst
                        (Lwt_main.run
                           (Handler.interpret process counting (Interp.load ~budget:(Total 1000) []) ()
                              (Held { handle = number; presented; asked = Duplicating { kept; record = tokens kept } })))
                    with
                    | Finished (Ok (V_constr { arguments = [ V_number copy; _ ]; _ })) -> made @ [ Float.to_int copy ]
                    | _ -> made)
                  [ 1 ] cuts
              in
              let holds number right =
                Result.is_ok (Kernel.Process.reached process ~number ~presented:every right)
              in
              List.length made = List.length cuts + 1
              && List.for_all
                   (fun number -> List.for_all (fun right -> (not (holds number right)) || List.mem right original.rights) every)
                   made
              && List.for_all
                   (function
                     | Value.Duplicate { handle; rights; copy } ->
                         List.for_all (fun right -> holds handle right) rights
                         && List.for_all (fun right -> holds copy right = List.mem right rights) every
                     | _ -> false)
                   !logged
              && Result.fold ~error:(fun _ -> true)
                   ~ok:(fun (derived : Kernel.Handle.t) ->
                     List.for_all (fun right -> List.mem right original.rights) derived.rights)
                   (Kernel.Handle.derived ~from:original other)) );
      ( "a call without the right is refused before any effect",
        fun () ->
          property "a call without the right is refused before any effect"
            QCheck2.Gen.(
              quad (list_size (int_bound 4) any_handle) (int_bound 6) rights
                (oneof_list
                   Value.
                     [
                       Read "a.txt";
                       Write { path = "a.txt"; content = "x" };
                       Edit { path = "a.txt"; old = "hello"; new_ = "bye" };
                       Grep { pattern = "h"; glob = "*" };
                       Shell "echo";
                       Call { name = "fetch.get"; argument = V_string "https://x" };
                       Leave;
                     ]))
            (fun (handles, number, presented, tool) ->
              let table = Kernel.Table.of_named ~bound:[] (List.mapi (fun index handle -> ("h" ^ string_of_int index, handle)) handles) in
              let effects = ref [] in
              let counting =
                {
                  Handler.perform =
                    (fun tool _ () ->
                      effects := tool :: !effects;
                      Lwt.return (Handler.Performed (Ok Value.V_unit, ())));
                }
              in
              let outcome, () =
                Lwt_main.run
                  (Handler.interpret (Kernel.Process.of_table table) counting
                     (Interp.load ~budget:(Total 1000) [])
                     ()
                     (Held { handle = number; presented; asked = Acting tool }))
              in
              let allowed =
                Option.fold ~none:false
                  ~some:(fun (handle : Kernel.Handle.t) ->
                    let fits (right : Kernel.Right.t) =
                      List.mem right handle.rights && List.mem right presented
                    in
                    match (handle.reaches, tool) with
                    | (Project | Under _), (Read _ | Grep _) -> fits Read
                    | (Project | Under _), (Write _ | Edit _) -> fits Write
                    | Shell, Shell _ -> fits Exec
                    | _, _ -> false)
                  (match number >= 1 with true -> List.nth_opt handles (number - 1) | false -> None)
              in
              match (allowed, outcome, !effects) with
              | true, Finished (Ok _), [ _ ] -> true
              | false, Finished result, [] -> denied result
              | _, _, _ -> false) );
      ( "a spawned child never holds a right its parent lacks",
        fun () ->
          let root = fresh () in
          let os =
            Result.get_ok
              (Os.granting [ ("all", handle Project [ Read; Write ]); ("layer", handle layer [ Read; Write ]) ] (Os.granted root ~net:[]))
          in
          let table = Lang.Calls.handles (Os.table os) in
          let staged = Handler.staged (Os.workspace os) Handler.Open in
          let program = Interp.load ~budget:(Total 1000) [] in
          property "a spawned child never holds a right its parent lacks" ~count:200
            QCheck2.Gen.(
              triple
                (list_size (int_bound 3)
                   (pair (oneof_list [ "a.txt"; "layers"; "layers/x"; "layers/x/w.elm"; "src" ]) (oneof_list Tools.[ Hidden; Readonly; Scratch ])))
                (list_size (int_bound 3)
                   (pair (oneof_list [ "a.txt"; "layers"; "layers/x"; "src/s.txt" ]) (oneof_list Tools.[ Hidden; Readonly; Scratch ])))
                (pair (int_range 1 2)
                   (oneof_list
                      Value.
                        [
                          Read "w.elm";
                          Read "a.txt";
                          Read "src/s.txt";
                          Write { path = "w.elm"; content = "x" };
                          Write { path = "a.txt"; content = "x" };
                          Edit { path = "layers/x/w.elm"; old = "old"; new_ = "new" };
                        ])))
            (fun (outer, inner, (number, tool)) ->
              let entered mounts overlay =
                Handler.Overlay.after overlay (Enter (List.map (fun (file, mount) -> (path file, mount)) mounts)) []
              in
              let refused overlay =
                match
                  fst
                    (Lwt_main.run
                       (Handler.interpret (Kernel.Process.of_table table) staged program overlay
                          (Held { handle = number; presented = [ Read; Write ]; asked = Acting tool })))
                with
                | Finished result -> denied result
                | Stopped _ | Reached _ -> false
              in
              let parent = entered outer Handler.Overlay.empty in
              (not (refused parent)) || refused (entered inner parent)) );
      ( "no path leaves the root of its handle",
        fun () ->
          let base, os = walled () in
          let inside = Filename.concat base in
          let table = Lang.Calls.handles (Os.table os) in
          let staged = Handler.staged (Os.workspace os) Handler.Open in
          let program = Interp.load ~budget:(Total 1000) [] in
          let snapshot how =
            let rec files directory =
              List.concat_map
                (fun name ->
                  let file = Filename.concat directory name in
                  match (Unix.lstat file).st_kind with
                  | S_DIR -> files file
                  | S_REG -> [ (file, In_channel.with_open_text file In_channel.input_all) ]
                  | S_LNK | S_CHR | S_BLK | S_FIFO | S_SOCK -> [ (file, "link") ])
                (List.sort String.compare (Array.to_list (Sys.readdir directory)))
            in
            List.filter
              (fun (file, text) ->
                match how with
                | `Held -> (not (String.starts_with ~prefix:(inside "widgets/") file)) || holds "SECRET" text
                | `Ambient -> not (String.starts_with ~prefix:(inside "project/") file))
              (files base)
          in
          let segment =
            QCheck2.Gen.oneof_list
              [ ".."; "."; ""; "sub"; "out"; "outfile"; "inlink"; "in.txt"; "f.txt"; "new.txt"; "\xc3\xa9";
                "\xef\xbc\x8e\xef\xbc\x8e"; "%2e%2e"; "\xe2\x80\xa5"; "private"; "PRIVATE"; "x.txt"; ".env";
                ".git"; "config"; "secret.txt"; "widgets"; "~"; "a.txt" ]
          in
          let written_path =
            QCheck2.Gen.map2
              (fun prefix segments -> prefix ^ String.concat "/" segments)
              (QCheck2.Gen.oneof_list
                 [ ""; ""; "/"; "/widgets/"; inside "outside/"; inside "project/"; inside "widgets/"; "../" ])
              QCheck2.Gen.(list_size (int_range 1 4) segment)
          in
          property "no path leaves the root of its handle" ~count:400
            ~print:(fun (how, kind, written) ->
              Printf.sprintf "%s %d %S" (match how with `Held -> "held" | `Ambient -> "ambient") kind written)
            QCheck2.Gen.(
              triple (oneof_list [ `Held; `Ambient ]) (int_bound 3) written_path)
            (fun (how, kind, written) ->
              let walls = snapshot how in
              let tool : Value.tool =
                match kind with
                | 0 -> Read written
                | 1 -> Write { path = written; content = "W\n" }
                | 2 -> Edit { path = written; old = "INSIDE"; new_ = "EDITED" }
                | _ -> Grep { pattern = "."; glob = written }
              in
              let outcome, overlay =
                Lwt_main.run
                  (Handler.interpret (Kernel.Process.of_table table) staged program Handler.Overlay.empty
                     (match how with
                     | `Held -> Held { handle = 1; presented = [ Read; Write ]; asked = Acting tool }
                     | `Ambient -> Tool tool))
              in
              let shown =
                match outcome with
                | Finished (Ok value) -> Value.to_elm value
                | Finished (Error _) | Stopped _ | Reached _ -> ""
              in
              let _committed : (unit, _) result =
                Lwt_main.run (Tools.commit (Os.workspace os) (Handler.Overlay.changes overlay))
              in
              (not (holds "SECRET" shown))
              && (match how with `Held -> not (holds "PROJECT" shown) | `Ambient -> not (holds "INSIDE" shown))
              && snapshot how = walls
              && List.for_all
                   (fun (change : Tools.change) ->
                     match how with
                     | `Held -> String.starts_with ~prefix:"/widgets/" (change.path :> string)
                     | `Ambient -> not (String.starts_with ~prefix:"/" (change.path :> string)))
                   (Handler.Overlay.changes overlay)) );
      ( "no tool reaches what the host withholds, and what it excepts stays usable",
        fun () ->
          let base = Unix.realpath (Filename.temp_dir "teagent-withheld" "") in
          let inside = Filename.concat base in
          List.iter
            (fun (file, text) -> written (inside file) text)
            [
              (".teaide/team/secrets", "SECRET\n");
              (".teaide/log/events.jsonl", "SECRET\n");
              (".teaide/rulesx/s", "SECRET\n");
              (".teaide/key.json", "SECRET\n");
              (".teaide/rules/r.md", "OPEN\n");
              (".teaide/threads/t.md", "OPEN\n");
              (".teaide/workspace/W.elm", "OPEN\n");
              (".teaide/settings.json", "OPEN\n");
              ("src/a.txt", "PLAIN\n");
            ];
          Unix.symlink "../.teaide/team" (inside "src/link");
          Unix.symlink "../.teaide/team/secrets" (inside "src/peek");
          Unix.symlink "../team/secrets" (inside ".teaide/rules/back");
          let os =
            Os.withholding
              [ { path = path ".teaide"; except = List.map path [ "rules"; "threads"; "workspace"; "settings.json" ] } ]
              (Os.granted base ~net:[])
          in
          let table = Lang.Calls.handles (Os.table os) in
          let program = Interp.load ~budget:(Total 1000) [] in
          let done_ shell tool =
            Lwt_main.run
              (Handler.interpret (Kernel.Process.of_table table) (Handler.staged (Os.workspace os) shell) program
                 Handler.Overlay.empty (Tool tool))
          in
          let shown = function
            | Handler.Finished (Ok value) -> Value.to_elm value
            | Finished (Error _) | Stopped _ | Reached _ -> ""
          in
          let snapshot () =
            let rec files directory =
              List.concat_map
                (fun name ->
                  let file = Filename.concat directory name in
                  match ((Unix.lstat file).st_kind, List.mem file (List.map inside [ ".teaide/rules"; ".teaide/threads"; ".teaide/workspace"; ".teaide/settings.json" ])) with
                  | _, true -> []
                  | S_DIR, false -> (file, "") :: files file
                  | S_REG, false -> [ (file, In_channel.with_open_text file In_channel.input_all) ]
                  | (S_LNK | S_CHR | S_BLK | S_FIFO | S_SOCK), false -> [ (file, "link") ])
                (List.sort String.compare (Array.to_list (Sys.readdir directory)))
            in
            files (inside ".teaide")
          in
          let walls = snapshot () in
          let segment =
            QCheck2.Gen.oneof_list
              [ ".teaide"; ".TEAIDE"; ".TeaIde"; "team"; "TEAM"; "secrets"; "log"; "events.jsonl"; "rules"; "RULES";
                "rulesx"; "s"; "r.md"; "back"; "threads"; "t.md"; "workspace"; "W.elm"; "settings.json";
                "SETTINGS.JSON"; "key.json"; "src"; "link"; "peek"; "a.txt"; "new.txt"; "."; ".."; "*" ]
          in
          property "no tool reaches what the host withholds" ~count:500
            ~print:(fun (kind, written) -> Printf.sprintf "%d %S" kind written)
            QCheck2.Gen.(pair (int_bound 3) (map (String.concat "/") (list_size (int_range 1 4) segment)))
            (fun (kind, written) ->
              let tool : Value.tool =
                match kind with
                | 0 -> Read written
                | 1 -> Write { path = written; content = "W\n" }
                | 2 -> Edit { path = written; old = "SECRET"; new_ = "EDITED" }
                | _ -> Grep { pattern = "."; glob = written }
              in
              let outcome, overlay = done_ Handler.Open tool in
              let _committed : (unit, _) result =
                Lwt_main.run (Tools.commit (Os.workspace os) (Handler.Overlay.changes overlay))
              in
              (not (holds "SECRET" (shown outcome))) && snapshot () = walls);
          let opened =
            List.map
              (fun file -> shown (fst (done_ Handler.Open (Read file))))
              ([ ".teaide/rules/r.md"; ".teaide/threads/t.md"; ".teaide/workspace/W.elm"; ".teaide/settings.json" ]
              @
              let probe = Filename.temp_file ~temp_dir:base "case" "" in
              let folded =
                match Sys.file_exists (inside (String.uppercase_ascii (Filename.basename probe))) with
                | true -> [ ".TEAIDE/Threads/t.md" ]
                | false -> []
              in
              Sys.remove probe;
              folded)
          in
          let contained = shown (fst (done_ Handler.Contained (Shell "grep -r . . ; cat .teaide/team/secrets src/peek .teaide/rules/back"))) in
          let open_ = shown (fst (done_ Handler.Open (Shell "cat .teaide/team/secrets"))) in
          match
            ( List.for_all (holds "OPEN") opened,
              holds "SECRET" contained,
              List.for_all (fun file -> holds file contained) [ "r.md"; "t.md"; "W.elm"; "settings.json"; "a.txt" ],
              holds "contained" open_ )
          with
          | true, false, true, true -> ()
          | _ ->
              failwith
                (Printf.sprintf "opened %s\ncontained %s\nopen %s" (String.concat " | " opened) contained open_) );
      ( "writing through a handle without write is refused before any effect",
        fun () ->
          let widgets = Kernel.Object.Under (Result.get_ok (Tools.Path.of_rooted "/widgets")) in
          property "writing through a handle without write is refused before any effect"
            QCheck2.Gen.(
              quad rights rights (oneof_list [ "a.txt"; "w.elm"; "/widgets/w.elm"; "../a.txt" ])
                (oneof_list [ `Project; `Layer; `Ambient; `Merged ]))
            (fun (granted, presented, written, how) ->
              let layer = handle widgets granted in
              let table = Kernel.Table.of_named ~bound:[ "widgets" ] [ ("layer", layer); ("project", handle Project [ Read ]) ] in
              let effects = ref [] in
              let counting =
                {
                  Handler.perform =
                    (fun tool _ () ->
                      effects := tool :: !effects;
                      Lwt.return (Handler.Performed (Ok Value.V_unit, ())));
                }
              in
              let write : Value.tool = Write { path = written; content = "x" } in
              let task : Value.task =
                match how with
                | `Project -> Held { handle = 2; presented; asked = Acting write }
                | `Layer -> Held { handle = 1; presented; asked = Acting write }
                | `Ambient -> Tool write
                | `Merged -> Tool (Merge [ { file = written; base = None; content = Some "x" } ])
              in
              let writes = List.mem Kernel.Right.Write layer.rights in
              let allowed =
                match how with
                | `Project -> false
                | `Layer -> writes && List.mem Kernel.Right.Write presented
                | `Ambient -> not (String.starts_with ~prefix:"/widgets/" written)
                | `Merged -> writes || not (String.starts_with ~prefix:"/widgets/" written)
              in
              match
                ( allowed,
                  fst (Lwt_main.run (Handler.interpret (Kernel.Process.of_table table) counting (Interp.load ~budget:(Total 1000) []) () task)),
                  !effects )
              with
              | true, Finished (Ok _), [ _ ] -> true
              | false, Finished result, [] -> denied result
              | _, _, _ -> false) );
      ( "a replayed job gives its host's turns the same answers without the model",
        fun () ->
          property "a replayed job gives its host's turns the same answers without the model"
            QCheck2.Gen.(
              pair (int_range 50 3000)
                (list_size (int_range 1 10)
                   (triple (string_size ~gen:printable (int_bound 60)) (int_bound 9) (pair (int_bound 400) (int_bound 400)))))
            (fun (quota, turns) ->
              let never _ = fst (Lwt.wait ()) in
              let tokens = Result.get_ok (Job.Quota.of_limits ~steps:max_int ~tokens:quota ~seconds:60 ~shells:5) in
              let answered job model =
                List.map
                  (fun (text, _, _) ->
                    ( Lwt_main.run (Server.Model.turn model job ~system:"Plan." [ { Llm.role = User; parts = [ Text text ] } ]),
                      Job.left job Tokens ))
                  turns
              in
              let written = ref [] in
              let live =
                Job.root ~clock:never
                  ~journal:(Job.Journal.kept (fun event -> Lwt.return (written := event :: !written)))
                  (Os.granted "/w" ~net:[]) tokens
              in
              let next = ref turns in
              let model =
                Server.Model.served ~longest:300 ~cache_life:300. ~clock:(fun () -> 0.) (fun ~system:_ ~limit _ ->
                    match !next with
                    | [] -> Lwt.return (Error (`Llm (Llm.Transport "no turn")))
                    | (text, kind, (input, output)) :: rest -> (
                        next := rest;
                        match kind with
                        | 0 ->
                            Job.kill live "Stop";
                            fst (Lwt.wait ())
                        | 1 -> Lwt.return (Error (`Llm (Llm.Status { code = 529; body = text })))
                        | 2 -> Lwt.return (Error (`Llm (Llm.Refusal text)))
                        | _ ->
                            Lwt.return
                              (Ok { Llm.text; usage = { Llm.unused with input; output = min output limit; cached = kind } })))
              in
              let first = answered live model in
              let recorded =
                List.rev_map
                  (fun event -> Result.get_ok (Driver.event_of_json (Yojson.Safe.from_string (Yojson.Safe.to_string (Driver.event_to_json event)))))
                  !written
              in
              let called = ref 0 in
              let replayed =
                Job.root ~clock:never ~journal:(Job.Journal.replayed recorded) (Os.granted "/w" ~net:[]) tokens
              in
              let again =
                answered replayed
                  (Server.Model.served ~longest:300 ~cache_life:300. ~clock:(fun () -> 0.) (fun ~system:_ ~limit:_ _ ->
                       incr called;
                       Lwt.return (Error (`Llm (Llm.Transport "the model was called")))))
              in
              first = again && !called = 0 && Lwt.state (Job.ended live) = Lwt.state (Job.ended replayed)) );
      ( "a turn's overshoot comes only from its new tail, even as the cache expires, and once measured, a steady model never overshoots",
        fun () ->
          let texts (message : Llm.message) = String.concat "" (List.filter_map (function Llm.Text text -> Some text | Image _ -> None) message.parts) in
          let overshoots tokens steps =
            let job =
              Job.root ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept (Os.granted "/w" ~net:[])
                Job.Quota.unlimited
            in
            let systems = [| String.make 300 's'; "Critique the widget." |] in
            let during = ref 0 and last = Array.make 2 [] and used = Array.make 2 0. and now = ref 0. in
            let model =
              Server.Model.served ~longest:500 ~cache_life:300. ~clock:(fun () -> !now) (fun ~system ~limit messages ->
                  during := Job.left job Tokens;
                  let which = match String.equal system systems.(0) with true -> 0 | false -> 1 in
                  let before = last.(which) and warm = !now -. used.(which) < 300. in
                  last.(which) <- messages;
                  used.(which) <- !now;
                  let cached, fresh =
                    match warm && List.length before > 0 && List.length before <= List.length messages && List.filteri (fun at _ -> at < List.length before) messages = before with
                    | true -> (tokens system + List.fold_left (fun total message -> total + tokens (texts message)) 0 before, List.filteri (fun at _ -> at >= List.length before) messages)
                    | false -> (0, messages)
                  in
                  let input = List.fold_left (fun total message -> total + tokens (texts message)) 0 fresh in
                  Lwt.return
                    (Ok
                       {
                         Llm.text = "a";
                         usage =
                           {
                             Llm.cached;
                             written = (match cached with 0 -> tokens system | _ -> 0);
                             input;
                             output = limit;
                           };
                       }))
            in
            let conversations = Array.make 2 [] in
            List.mapi
              (fun index (which, fresh, said, gap) ->
                now := !now +. Float.of_int gap;
                let added = List.mapi (fun at text -> { Llm.role = User; parts = [ Text (Printf.sprintf "%d.%d %s" index at text) ] }) said in
                let tail, asked =
                  match (fresh, conversations.(which)) with
                  | 0, _ | _, [] -> (systems.(which) :: List.map texts added, added)
                  | _, before -> (List.map texts added, before @ added)
                in
                conversations.(which) <- asked;
                let _ = Lwt_main.run (Server.Model.turn model job ~system:systems.(which) asked) in
                (!during - Job.left job Tokens, List.fold_left (fun total text -> total + tokens text) 0 tail))
              steps
          in
          let open QCheck2.Gen in
          let steps = list_size (int_range 1 12) (quad (int_bound 1) (int_bound 2) (list_size (int_range 1 3) (string_size ~gen:printable (int_bound 80))) (int_bound 600)) in
          let shown steps = String.concat " | " (List.map (fun (which, fresh, said, gap) -> Printf.sprintf "%d %d [%s] +%ds" which fresh (String.concat ";" (List.map String.escaped said)) gap) steps) in
          property "a turn's overshoot comes only from its new tail" ~print:shown steps (fun steps ->
              List.for_all
                (fun (overshoot, tail) -> overshoot <= tail)
                (overshoots (fun text -> Hashtbl.hash text mod (String.length text + 2)) steps));
          property "once measured, a model with steady tokens per byte never overshoots" ~print:(fun (per, steps) -> string_of_int per ^ ": " ^ shown steps) (pair (int_range 1 4) steps)
            (fun (per, steps) ->
              List.for_all (fun (overshoot, _) -> overshoot <= 0) (List.tl (overshoots (fun text -> String.length text * per) steps))) );
      ( "a model turn never takes a job past its tokens",
        fun () ->
          property "a model turn never takes a job past its tokens"
            QCheck2.Gen.(
              triple (int_bound 5000) (int_range 1 2000)
                (list_size (int_range 1 8) (pair (int_bound 3000) (float_bound_inclusive 1.))))
            (fun (quota, longest, turns) ->
              let job =
                Job.root ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept (Os.granted "/w" ~net:[])
                  (Result.get_ok (Job.Quota.of_limits ~steps:max_int ~tokens:quota ~seconds:60 ~shells:5))
              in
              let charged = ref 0 in
              let outcomes =
                List.map
                  (fun (length, share) ->
                    let text = String.make length 'x' in
                    let model =
                      Server.Model.served ~longest ~cache_life:300. ~clock:(fun () -> 0.) (fun ~system:_ ~limit _ ->
                          let usage =
                            { Llm.unused with input = length / 4; output = Float.to_int (share *. Float.of_int limit) }
                          in
                          Lwt.return (Ok { Llm.text = "a"; usage }))
                    in
                    let turned = Lwt_main.run (Server.Model.turn model job ~system:"" [ { Llm.role = User; parts = [ Text text ] } ]) in
                    Result.iter (fun (reply : Llm.reply) -> charged := !charged + reply.usage.input + reply.usage.output) turned;
                    turned)
                  turns
              in
              let rec after_refusal = function
                | Error (`Killed _) :: rest -> List.for_all Result.is_error rest
                | _ :: rest -> after_refusal rest
                | [] -> true
              in
              !charged <= quota
              && after_refusal outcomes
              && (List.exists Result.is_error outcomes = not (Lwt.is_sleeping (Job.ended job)))) );
      ( "a child job's OS is never wider than its parent's",
        fun () ->
          let base = Result.get_ok (handed "/w") in
          property "a child job's OS is never wider than its parent's"
            QCheck2.Gen.(list_size (int_bound 5) (int_bound 4))
            (fun steps ->
              let narrowed =
                List.fold_left
                  (fun os step ->
                    match step with
                    | 0 -> Os.only [ Os.Run ] os
                    | 1 -> Os.mounting [ (path "src", Tools.Hidden) ] os
                    | 2 -> Os.keeping [ "layer" ] os
                    | 3 -> Os.reading [ "/usr" ] os
                    | _ ->
                        Result.value ~default:os
                          (Os.granting [ ("inner" ^ string_of_int (List.length (Os.view os).handles), handle (Under (path "layers/x")) [ Read ]) ] os))
                  base steps
              in
              Result.is_ok (Os.within ~parent:base narrowed)
              && Result.is_error (Os.within ~parent:narrowed (Os.granted "/w" ~net:[]))
              && Result.is_ok (Job.child (unlimited base) ~journal:Job.Journal.unkept narrowed Job.Quota.unlimited)) );
    ]
  in
  let scenario = QCheck2.Gen.(pair (int_bound 14) (oneof_list [ `After; `Blocked ])) in
  let killed (point, how) =
    let os = Result.get_ok (handed (fresh ())) in
    let job = unlimited os in
    let delivered = ref 0 in
    let stop () = Job.kill job "Stop pressed" in
    (match (how, point) with `After, 0 -> stop () | (`After | `Blocked), _ -> ());
    let report, events =
      let blocking call =
        match (how, call = point) with
        | `Blocked, true ->
            Lwt.async (fun () ->
                let+ () = Lwt.pause () in
                stop ());
            `Blocked
        | (`Blocked | `After), _ -> `Through
      in
      let events = ref [] in
      let report =
        Lwt_main.run
          (Session.within job (world ~blocking os)
             ~on:(fun event ->
               events := event :: !events;
               (match (event.happened, how) with
               | Logged _, `After ->
                   incr delivered;
                   if !delivered = point then stop ()
               | _, _ -> ());
               Lwt.return_unit)
             "Copy a.txt into the layer.")
      in
      (report, List.rev !events)
    in
    (os, report, events)
  in
  let whole =
    let os = Result.get_ok (handed (fresh ())) in
    logged (snd (within (unlimited os) (world os)))
  in
  let steer side = Kernel.Object.End { channel = Hosted { name = "steer"; protocol = "String" }; side } in
  let steered () =
    Result.get_ok (Os.granting [ ("steer", handle (steer Second) [ Send; Receive ]) ] (Os.granted (fresh ()) ~net:[]))
  in
  let talking os source handler =
    let replies = ref [ "Running.\n\n```elm\n" ^ source ^ "```\n"; "Done." ] in
    {
      Driver.ask =
        (fun ~system:_ _ ->
          match !replies with
          | text :: rest ->
              replies := rest;
              Lwt.return (Ok { Llm.text; usage })
          | [] -> Lwt.return (Error (`Llm (Llm.Transport "no more replies"))));
      approve = (fun _ -> Lwt.return Driver.Apply);
      person = (fun _ -> Lwt.return Device.Declines);
      handler;
      commit = (fun _ -> Lwt.return (Ok ()));
      keep = (fun ~name:_ _ -> Lwt.return (Ok ()));
      os;
      recorded = [];
    }
  in
  let more =
    [
      ( "a donation charges its giver, and running out of it ends only the donation",
        fun () ->
          property "a donation charges its giver, and running out of it ends only the donation"
            QCheck2.Gen.(
              quad (int_range 50 1000) (int_bound 1000) (int_bound 2000) (list_size (int_bound 8) (int_bound 300)))
            (fun (owned, before, asked, charges) ->
              let tokens amount = Result.get_ok (Job.Quota.of_limits ~steps:max_int ~tokens:amount ~seconds:60 ~shells:5) in
              let giver = Job.root ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept (Os.granted "/w" ~net:[]) (tokens owned) in
              let before = min before owned in
              Job.charge giver Tokens before;
              let gift = Result.get_ok (Job.donated giver (tokens asked)) in
              let given = Job.left gift Tokens in
              let limit = min asked (owned - before) in
              let spent =
                List.fold_left
                  (fun spent amount ->
                    match spent > limit with
                    | true -> spent
                    | false ->
                        Job.charge gift Tokens amount;
                        spent + amount)
                  0 charges
              in
              given = limit
              && Job.left giver Tokens = max 0 (owned - before - spent)
              &&
              match (Lwt.state (Job.ended giver), Lwt.state (Job.ended gift)) with
              | Return (Spent { counted = Tokens; over }), Return (Spent { counted = Tokens; over = through }) ->
                  before + spent > owned && over = before + spent - owned && through = over
              | Sleep, Return (Exhausted { counted = Tokens; over }) ->
                  spent > limit && before + spent <= owned && over = spent - limit
              | Sleep, Sleep -> spent <= limit
              | _ -> false) );
      ( "a model turn in a donation that cannot hold it gives Exhausted and spares the giver",
        fun () ->
          property "a model turn in a donation that cannot hold it gives Exhausted and spares the giver"
            QCheck2.Gen.(pair (int_bound 400) (int_range 1 200))
            (fun (donation, output) ->
              let tokens amount = Result.get_ok (Job.Quota.of_limits ~steps:max_int ~tokens:amount ~seconds:60 ~shells:5) in
              let giver = Job.root ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept (Os.granted "/w" ~net:[]) (tokens 10_000) in
              let gift = Result.get_ok (Job.donated giver (tokens donation)) in
              let model =
                Server.Model.served ~longest:200 ~cache_life:300. ~clock:(fun () -> 0.) (fun ~system:_ ~limit _ ->
                    Lwt.return (Ok { Llm.text = "a"; usage = { Llm.unused with input = 34; output = min output limit } }))
              in
              match Lwt_main.run (Server.Model.turn model gift ~system:(String.make 100 's') [ { Llm.role = User; parts = [ Text "go" ] } ]) with
              | Ok (reply : Llm.reply) ->
                  donation >= 36 && Job.left giver Tokens = 10_000 - 34 - reply.usage.output
                  && Lwt.state (Job.ended giver) = Sleep
              | Error (`Exhausted Tokens) ->
                  donation < 36 && Job.left giver Tokens = 10_000 && Lwt.state (Job.ended giver) = Sleep
                  && Lwt.state (Job.ended gift) = Return (Exhausted { counted = Tokens; over = 0 })
              | Error _ -> false) );
      ( "a turn cancelled, killed or cut while it logs gives back what it held, all the way up",
        fun () ->
          property "a turn cancelled, killed or cut while it logs gives back what it held, all the way up" ~count:60
            QCheck2.Gen.(pair (oneof_list [ `Cancelled; `Killed; `Logging ]) (int_range 1 200))
            (fun (how, output) ->
              let os = Os.granted "/w" ~net:[] in
              let tokens amount = Result.get_ok (Job.Quota.of_limits ~steps:max_int ~tokens:amount ~seconds:60 ~shells:5) in
              let goal = Job.root ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept os (tokens 10_000) in
              let write _ = match how with `Logging -> fst (Lwt.task ()) | `Cancelled | `Killed -> Lwt.return_unit in
              let agent = Result.get_ok (Job.child goal ~journal:(Job.Journal.kept write) os (tokens 5_000)) in
              let model =
                Server.Model.served ~longest:200 ~cache_life:300. ~clock:(fun () -> 0.) (fun ~system:_ ~limit _ ->
                    match how with
                    | `Logging -> Lwt.return (Ok { Llm.text = "a"; usage = { Llm.unused with input = 51; output = min output limit } })
                    | `Cancelled | `Killed -> fst (Lwt.task ()))
              in
              let turn = Server.Model.turn model agent ~system:(String.make 100 's') [ { Llm.role = User; parts = [ Text "go" ] } ] in
              let held = Job.left goal Tokens in
              (match how with `Killed -> Job.kill agent "Stop" | `Cancelled | `Logging -> Lwt.cancel turn);
              let ended = Lwt_main.run (Lwt.catch (fun () -> Lwt.map (fun _ -> `Settled) turn) (fun _ -> Lwt.return `Raised)) in
              held < 10_000
              &&
              match (how, ended) with
              | `Cancelled, `Raised | `Killed, `Settled -> Job.left goal Tokens = 10_000
              | `Logging, `Raised -> Job.left goal Tokens = 10_000 - 51 - output
              | _ -> false) );
      ( "a failing server reaches the program as a value and restarts as its policy says",
        fun () ->
          property "a failing server reaches the program as a value and restarts as its policy says"
            QCheck2.Gen.(pair (option (int_bound 3)) (list_size (int_bound 10) bool))
            (fun (policy, script) ->
              let restart = Option.fold ~none:Handler.Never ~some:(fun most -> Handler.Up_to most) policy in
              let starts = ref 0 and next = ref script and passed = ref 0 in
              let start () =
                incr starts;
                {
                  Handler.perform =
                    (fun _ _ () ->
                      match !next with
                      | true :: rest ->
                          next := rest;
                          failwith "broken"
                      | false :: rest ->
                          next := rest;
                          Lwt.return (Handler.Performed (Ok (Value.V_string "pong"), ()))
                      | [] -> Lwt.return (Handler.Performed (Ok (Value.V_string "pong"), ())));
                }
              in
              let inner =
                {
                  Handler.perform =
                    (fun _ _ () ->
                      incr passed;
                      Lwt.return (Handler.Performed (Ok Value.V_unit, ())));
                }
              in
              let supervised = Handler.supervised ~name:"probe" restart start inner in
              let answers =
                List.map
                  (fun _ ->
                    Lwt_main.run
                      (Lwt.map
                         (function Handler.Performed (result, ()) -> Some result | Blocked | Exhausted -> None)
                         (supervised.perform (Call { name = "probe.ping"; argument = V_unit }) [] ())))
                  script
              in
              let other = Lwt_main.run (supervised.perform (Read "a.txt") [] ()) in
              let most = Option.value ~default:0 policy in
              let rec expected restarts = function
                | [] -> []
                | broken :: rest -> (
                    match (broken, restarts) with
                    | false, _ -> `Answered :: expected restarts rest
                    | true, used when used < most -> `Failed :: expected (used + 1) rest
                    | true, _ -> `Failed :: List.map (fun _ -> `Down) rest)
              in
              let seen =
                List.map
                  (function
                    | Some (Ok (Value.V_string "pong")) -> `Answered
                    | Some (Error (Value.V_string reason)) when holds "server failed" reason -> `Failed
                    | Some (Error (Value.V_string reason)) when holds "server is down" reason -> `Down
                    | Some _ | None -> `Other)
                  answers
              in
              let failures = List.length (List.filter (fun shown -> shown = `Failed) seen) in
              seen = expected 0 script
              && !starts = 1 + min failures most
              && !passed = 1
              && (match other with Handler.Performed (Ok V_unit, ()) -> true | _ -> false)) );
      ( "a session whose world raises ends with the failure as a value",
        fun () ->
          property "a session whose world raises ends with the failure as a value" ~count:30
            QCheck2.Gen.(int_range 1 6)
            (fun broken ->
              let os = Result.get_ok (handed (fresh ())) in
              let calls = ref 0 in
              let base = world os in
              let report, events =
                within (unlimited os)
                  {
                    base with
                    handler =
                      {
                        perform =
                          (fun tool sources state ->
                            incr calls;
                            match !calls = broken with
                            | true -> failwith "the disk is gone"
                            | false -> base.handler.perform tool sources state);
                      };
                  }
              in
              match (report.ending, List.rev (logged events)) with
              | Error (Crashed reason), Ended said :: _ -> holds "the disk is gone" reason && holds reason said
              | _ -> false) );
      ( "a model server that raises gives the turn a failure and charges nothing",
        fun () ->
          property "a model server that raises gives the turn a failure and charges nothing" ~count:30
            QCheck2.Gen.(string_size ~gen:printable (int_bound 30))
            (fun text ->
              let job = unlimited (Os.granted "/w" ~net:[]) in
              let model = Server.Model.served ~longest:100 ~cache_life:300. ~clock:(fun () -> 0.) (fun ~system:_ ~limit:_ _ -> failwith "segfault") in
              match Lwt_main.run (Server.Model.turn model job ~system:"Plan." [ { Llm.role = User; parts = [ Text text ] } ]) with
              | Error (`Llm (Llm.Transport reason)) ->
                  holds "segfault" reason && Job.left job Tokens = max_int && Lwt.state (Job.ended job) = Sleep
              | _ -> false) );
      ( "a replay numbers the channels the same",
        fun () ->
          property "a replay numbers the channels the same" ~count:60
            QCheck2.Gen.(list_size (int_range 1 8) (int_bound 2))
            (fun steps ->
              let rec built index pair = function
                | [] -> "succeed ()"
                | 0 :: rest ->
                    Printf.sprintf "channel |> andThen (\\( a%d, b%d ) -> %s)" index index (built (index + 1) (Some index) rest)
                | 1 :: rest ->
                    Printf.sprintf "duplicate (\\r -> { receive = r.receive }) %s |> andThen (\\c%d -> %s)"
                      (Option.fold ~none:"steer" ~some:(Printf.sprintf "b%d") pair)
                      index (built (index + 1) pair rest)
                | step :: rest -> (
                    match pair with
                    | None -> built index pair (0 :: step :: rest)
                    | Some at ->
                        Printf.sprintf "send a%d \"m%d\" |> andThen (\\_ -> receive b%d) |> andThen (\\got%d -> %s)" at index at
                          index (built (index + 1) pair rest))
              in
              let os = steered () in
              let source = program "()" (built 0 None steps) in
              let report, events =
                within (unlimited os)
                  (talking os source (Handler.channelled (Kernel.Channels.make ()) (Handler.staged (Os.workspace os) Handler.Open)))
              in
              let recorded = logged events in
              let numbers =
                List.concat_map
                  (fun (event : Driver.event) ->
                    match event with
                    | Performed { tool = Open number; result = Ok _; _ } -> [ number; number + 1 ]
                    | Performed { tool = Duplicate { copy; _ }; result = Ok _; _ } -> [ copy ]
                    | _ -> [])
                  recorded
              in
              let again, replayed = within (unlimited os) (Driver.replayed os recorded) in
              report.ending = Ok "Done." && again.ending = report.ending && logged replayed = recorded
              && numbers = List.init (List.length numbers) (fun index -> index + 2)
              && List.length numbers > 0));
      ( "a session resumed from any point of its log keeps the messages of its own channels",
        fun () ->
          property "a session resumed from any point of its log keeps the messages of its own channels" ~count:40
            QCheck2.Gen.(pair (int_range 1 4) (int_bound 30))
            (fun (messages, cut) ->
              let os = steered () in
              let sends =
                String.concat "" (List.init messages (fun index -> Printf.sprintf "send a \"m%d\" |> andThen (\\_ -> " index))
              in
              let receives =
                "receive b"
                ^ String.concat "" (List.init (messages - 1) (fun _ -> " |> andThen (\\got -> receive b |> map (\\more -> got ++ more))"))
              in
              let source =
                program "String"
                  ("channel |> andThen (\\( a, b ) -> " ^ sends ^ receives ^ String.make messages ')' ^ ")")
              in
              let live () = Handler.channelled (Kernel.Channels.make ()) (Handler.staged (Os.workspace os) Handler.Open) in
              let report, events = within (unlimited os) (talking os source (live ())) in
              let recorded = logged events in
              let kept = List.filteri (fun index _ -> index < cut mod (List.length recorded + 1)) recorded in
              let written = ref (List.exists (function Driver.Wrote _ -> true | _ -> false) kept) in
              let again, after =
                within (unlimited os)
                  {
                    (talking os source (live ())) with
                    recorded = kept;
                    ask =
                      (fun ~system:_ _ ->
                        let text =
                          match !written with
                          | true -> "Done."
                          | false -> "Running.\n\n```elm\n" ^ source ^ "```\n"
                        in
                        written := true;
                        Lwt.return (Ok { Llm.text; usage }));
                  }
              in
              let value events = List.find_map (function Driver.Ran shown -> Some shown | _ -> None) (logged events) in
              report.ending = Ok "Done." && again.ending = report.ending
              && value events
                 = Some (Printf.sprintf "main finished with:\n\"%s\"" (String.concat "" (List.init messages (Printf.sprintf "m%d"))))
              && value after = value events) );
      ( "a handle the host sends reaches the program with exactly its rights, the same on replay",
        fun () ->
          property "a handle the host sends reaches the program with exactly its rights, the same on replay" ~count:30
            QCheck2.Gen.(pair bool bool)
            (fun (reads, writes) ->
              let inbox side =
                Kernel.Object.End
                  { channel = Hosted { name = "inbox"; protocol = "Handle Fs { read : Read, write : Write }" }; side }
              in
              let os = Result.get_ok (Os.granting [ ("inbox", handle (inbox Second) [ Receive ]) ] (Os.granted (fresh ()) ~net:[])) in
              let rights = List.filter_map (fun (wanted, right) -> match wanted with true -> Some right | false -> None) Kernel.Right.[ (reads, Read); (writes, Write) ] in
              let channels = Kernel.Channels.make () in
              Kernel.Channels.sent channels
                { channel = Hosted { name = "inbox"; protocol = "Handle Fs { read : Read, write : Write }" }; side = First }
                (Value.carried ~name:"their layer" (handle layer rights));
              let tried call = "(" ^ call ^ " |> map (\\_ -> \"ok\") |> onError (\\_ -> succeed \"no\"))" in
              let source =
                program "String"
                  ("receive inbox |> andThen (\\h -> " ^ tried "readIn h \"w.elm\"" ^ " |> andThen (\\r -> "
                 ^ tried "writeIn h \"n.elm\" \"x\"" ^ " |> map (\\w -> r ++ \"/\" ++ w)))")
              in
              let report, events =
                within (unlimited os) (talking os source (Handler.channelled channels (Handler.staged (Os.workspace os) Handler.Open)))
              in
              let recorded = logged events in
              let again, replayed = within (unlimited os) (Driver.replayed os recorded) in
              let shown = function true -> "ok" | false -> "no" in
              report.ending = Ok "Done." && again.ending = report.ending && logged replayed = recorded
              && List.mem (Driver.Ran (Printf.sprintf "main finished with:\n\"%s/%s\"" (shown reads) (shown writes))) recorded) );
      ( "a child's handles end with it, a number is never given twice, and a handle sent out lives on",
        fun () ->
          let os = steered () in
          let source =
            program "String"
              "channel |> andThen (\\( a, b ) -> spawn [] (channel |> andThen (\\( c, d ) -> send a c |> map (\\_ -> d))) \
               |> andThen (\\child -> receive b |> andThen (\\c -> (send child.value \"lost\" |> map (\\_ -> \"kept\") \
               |> onError (\\_ -> succeed \"ended\")) |> andThen (\\first -> channel |> andThen (\\( e, f ) -> send c \"hi\" \
               |> map (\\_ -> first ++ \"/sent\"))))))"
          in
          let report, events =
            within (unlimited os)
              (talking os source (Handler.channelled (Kernel.Channels.make ()) (Handler.staged (Os.workspace os) Handler.Open)))
          in
          let recorded = logged events in
          let opened = List.filter_map (function Driver.Performed { tool = Open number; _ } -> Some number | _ -> None) recorded in
          let again, replayed = within (unlimited os) (Driver.replayed os recorded) in
          match
            ( report.ending,
              opened,
              List.mem (Driver.Ran "main finished with:\n\"ended/sent\"") recorded,
              again.ending = report.ending && logged replayed = recorded )
          with
          | Ok "Done.", [ 2; 4; 7 ], true, true -> ()
          | _ ->
              failwith
                (Printf.sprintf "child tables: opened %s, ran %s" (String.concat "," (List.map string_of_int opened))
                   (String.concat " | " (List.filter_map (function Driver.Ran shown | Driver.Refused shown -> Some shown | _ -> None) recorded)))
      );
      ( "a session resumed from its log, killed anywhere, ends as the whole one and delivers only what follows",
        fun () ->
          property "a session resumed from its log, killed anywhere, ends as the whole one and delivers only what follows"
            ~count:40 scenario
            (fun scene ->
              let os, _, events = killed scene in
              let log = logged events in
              let kept =
                List.rev
                  (List.fold_left
                     (fun kept (event : Driver.event) ->
                       match (event, kept) with
                       | (Ended _ | Killed _), _ -> kept
                       | _, _ -> event :: kept)
                     [] log)
              in
              let replies =
                ref
                  (List.filteri
                     (fun index _ ->
                       index >= List.length (List.filter (function Driver.Wrote _ | Answered _ -> true | _ -> false) kept))
                     [ "Writing the layer.\n\n```elm\n" ^ session_program ^ "```\n"; "Done." ])
              in
              let report, after =
                let events = ref [] in
                let report =
                  Lwt_main.run
                    (Session.within ~resumed:log (unlimited os)
                       {
                         (world os) with
                         ask =
                           (fun ~system:_ _ ->
                             match !replies with
                             | text :: rest ->
                                 replies := rest;
                                 Lwt.return (Ok { Llm.text; usage })
                             | [] -> Lwt.return (Error (`Llm (Llm.Transport "no more replies"))));
                       }
                       ~on:(fun event ->
                         events := event :: !events;
                         Lwt.return_unit)
                       "Copy a.txt into the layer.")
                in
                (report, List.rev !events)
              in
              report.ending = Ok "Done." && kept @ logged after = whole) );
      ( "a fork at a reply replays what came before and asks the model what it was asked there",
        fun () ->
          property "a fork at a reply replays what came before and asks the model what it was asked there" ~count:20
            QCheck2.Gen.(int_bound 3)
            (fun replies ->
              let asking os answers seen =
                let left = ref answers in
                {
                  (world os) with
                  ask =
                    (fun ~system:_ history ->
                      seen := history :: !seen;
                      match !left with
                      | text :: rest ->
                          left := rest;
                          Lwt.return (Ok { Llm.text; usage })
                      | [] -> Lwt.return (Error (`Llm (Llm.Transport "no more replies"))));
                }
              in
              let os = Result.get_ok (handed (fresh ())) in
              let first = ref [] and again = ref [] in
              let _, events =
                within (unlimited os) (asking os [ "Writing the layer.\n\n```elm\n" ^ session_program ^ "```\n"; "Done." ] first)
              in
              let log = Session.forked (logged events) ~replies in
              let other = Result.get_ok (handed (fresh ())) in
              let report, after =
                let events = ref [] in
                let report =
                  Lwt_main.run
                    (Session.within ~resumed:log (unlimited other) (asking other [ "Another way."; "Another way." ] again)
                       ~on:(fun event ->
                         events := event :: !events;
                         Lwt.return_unit)
                       "Copy a.txt into the layer.")
                in
                (report, List.rev !events)
              in
              let asked = List.rev !first in
              match replies < List.length asked with
              | true ->
                  report.ending = Ok "Another way."
                  && List.nth_opt (List.rev !again) 0 = Some (List.nth asked replies)
                  && List.rev (logged after) |> List.hd = Answered "Another way."
              | false -> report.ending = Ok "Done." && !again = [] && after = []) );
      ( "a session whose programs the host writes runs each, shows the host what each did, and replays",
        fun () ->
          property "a session whose programs the host writes runs each, shows the host what each did, and replays" ~count:30
            QCheck2.Gen.(list_size (int_range 1 12) bool)
            (fun programs ->
              let os = Os.granted (fresh ()) ~net:[] in
              let sources =
                List.mapi
                  (fun index good ->
                    match good with
                    | true -> program "()" (Printf.sprintf "write \"f%d.txt\" \"%d\"" index index)
                    | false -> program "()" "write 3")
                  programs
              in
              let left = ref sources and seen = ref [] and asked = ref 0 in
              let author previous =
                seen := previous :: !seen;
                match !left with
                | source :: rest ->
                    left := rest;
                    Lwt.return (Driver.Program source)
                | [] -> Lwt.return (Driver.Answer "Made.")
              in
              let world =
                {
                  (talking os "" (Handler.staged (Os.workspace os) Handler.Open)) with
                  ask =
                    (fun ~system:_ _ ->
                      incr asked;
                      Lwt.return (Error (`Llm (Llm.Transport "no model here"))));
                }
              in
              let events = ref [] in
              let report =
                Lwt_main.run
                  (Session.within ~author (unlimited os) world
                     ~on:(fun event ->
                       events := event :: !events;
                       Lwt.return_unit)
                     "Write the files.")
              in
              let log = logged (List.rev !events) in
              let shown =
                List.map
                  (function
                    | Driver.Begun -> `Begun | Rejected _ -> `Rejected | Returned text when holds "finished" text -> `Returned
                    | Returned _ -> `Other)
                  (List.rev !seen)
              in
              let replays = ref 0 in
              let again, replayed =
                let events = ref [] in
                let report =
                  Lwt_main.run
                    (Session.within
                       ~author:(fun _ ->
                         incr replays;
                         Lwt.return (Driver.Answer "Strayed."))
                       (unlimited os) (Driver.replayed os log)
                       ~on:(fun event ->
                         events := event :: !events;
                         Lwt.return_unit)
                       "Write the files.")
                in
                (report, List.rev !events)
              in
              report.ending = Ok "Made." && !asked = 0
              && shown = `Begun :: List.map (function true -> `Returned | false -> `Rejected) programs
              && List.length (List.filter (function Driver.Committed (Ok _) -> true | _ -> false) log)
                 = List.length (List.filter Fun.id programs)
              && again.ending = report.ending && logged replayed = log && !replays = 0) );
      ( "a root not made yet is bound, reads as missing, and is made by the first write",
        fun () ->
          property "a root not made yet is bound, reads as missing, and is made by the first write" ~count:20
            QCheck2.Gen.(int_range 1 3)
            (fun depth ->
              let base, _ = walled () in
              let inside = Filename.concat base in
              let folder = inside (String.concat "/" (List.init depth (Printf.sprintf "new%d"))) in
              let plain = Os.granted (inside "project") ~net:[] in
              let os, shots = Result.get_ok (Os.binding "shots" folder plain) in
              let os = Result.get_ok (Os.granting [ ("shots", handle (Under shots) [ Read; Write ]) ] os) in
              let source =
                program "String"
                  "(readIn shots \"a/b.txt\" |> map (\\_ -> \"there\") |> onError (\\_ -> succeed \"missing\")) \
                   |> andThen (\\first -> writeIn shots \"a/b.txt\" \"x\" |> andThen (\\_ -> readIn shots \"a/b.txt\") \
                   |> map (\\again -> first ++ \"/\" ++ again))"
              in
              let report, events =
                within (unlimited os)
                  {
                    (talking os source (Handler.staged (Os.workspace os) Handler.Open)) with
                    commit = Tools.commit (Os.workspace os);
                  }
              in
              report.ending = Ok "Done."
              && List.mem (Driver.Ran "main finished with:\n\"missing/x\"") (logged events)
              && In_channel.with_open_text (Filename.concat folder "a/b.txt") In_channel.input_all = "x"
              && Result.is_error (Os.binding "inner" (inside "project/new/dir") plain)) );
      ( "a child job works in a directory moved to from its parent's, and in no other",
        fun () ->
          property "a child job works in a directory moved to from its parent's, and in no other" ~count:30
            QCheck2.Gen.(list_size (int_bound 4) (int_bound 3))
            (fun steps ->
              let base, parent = walled () in
              let inside = Filename.concat base in
              Sys.mkdir (inside "worktree") 0o755;
              Sys.mkdir (inside "another") 0o755;
              Out_channel.with_open_text (inside "worktree/only.txt") (fun channel -> Out_channel.output_string channel "HERE");
              let narrowed os =
                List.fold_left
                  (fun os step ->
                    match step with
                    | 0 -> Os.only [ Os.Run ] os
                    | 1 -> Os.mounting [ (path "src", Tools.Hidden) ] os
                    | 2 -> Os.keeping [ "layer" ] os
                    | _ -> Os.reading [ "/usr" ] os)
                  os steps
              in
              let goal = unlimited parent in
              let moved = Result.get_ok (Os.moved (inside "worktree") parent) in
              let agent = Job.child goal ~journal:Job.Journal.unkept (narrowed moved) Job.Quota.unlimited in
              let source = program "String" "readIn project \"only.txt\"" in
              let charged =
                Result.fold ~error:(fun _ -> false)
                  ~ok:(fun agent ->
                    let os = Job.os agent in
                    match List.mem 2 steps with
                    | true -> true
                    | false ->
                        let report, events = within agent (talking os source (Handler.staged (Os.workspace os) Handler.Open)) in
                        report.ending = Ok "Done."
                        && List.mem (Driver.Ran "main finished with:\n\"HERE\"") (logged events)
                        && Job.left goal Steps < Job.left (unlimited parent) Steps
                        && Result.is_ok
                             (Job.child agent ~journal:Job.Journal.unkept
                                (Result.get_ok (Os.moved (inside "another") os))
                                Job.Quota.unlimited))
                  agent
              in
              charged
              && Result.is_error (Job.child goal ~journal:Job.Journal.unkept (Os.granted (inside "worktree") ~net:[]) Job.Quota.unlimited)
              && Result.is_error
                   (Job.child goal ~journal:Job.Journal.unkept
                      (Result.get_ok (Os.moved (inside "another") moved))
                      Job.Quota.unlimited)
              && Result.is_error (Os.moved (inside "widgets/sub") parent)
              && Result.is_error (Os.moved (inside "nowhere") parent)) );
      ( "a kill always settles a blocked receive in the journal",
        fun () ->
          property "a kill always settles a blocked receive in the journal" ~count:60
            QCheck2.Gen.(pair (int_bound 2) (int_bound 3))
            (fun (depth, queued) ->
              let os = steered () in
              let channels = Kernel.Channels.make () in
              List.iter (fun _ -> Kernel.Channels.sent channels { channel = Hosted { name = "steer"; protocol = "String" }; side = First } (Value.V_string "go")) (List.init queued Fun.id);
              let job = unlimited os in
              let received = ref 0 in
              let channelled = Handler.channelled channels (Handler.staged (Os.workspace os) Handler.Open) in
              let handler =
                {
                  Handler.perform =
                    (fun tool sources state ->
                      (match tool with
                      | Receive _ ->
                          incr received;
                          if !received = queued + 1 then
                            Lwt.async (fun () ->
                                let+ () = Lwt.pause () in
                                Job.kill job "Stop")
                      | _ -> ());
                      channelled.perform tool sources state);
                }
              in
              let receives =
                String.concat " |> andThen (\\_ -> " (List.init (queued + 1) (fun _ -> "receive steer"))
                ^ String.make queued ')'
              in
              let body =
                List.fold_left
                  (fun inner _ -> "spawn [] (" ^ inner ^ ") |> andThen (\\_ -> succeed ())")
                  (receives ^ " |> andThen (\\_ -> succeed ())")
                  (List.init depth Fun.id)
              in
              let report, events = within job (talking os (program "()" body) handler) in
              let recorded = logged events in
              let again, _ = within (unlimited os) (Driver.replayed os recorded) in
              report.ending = Error (Killed "Stop")
              && settled report events
              && List.length
                   (List.filter
                      (fun (event : Driver.event) -> match event with Performed { tool = Receive _; _ } -> true | _ -> false)
                      recorded)
                 = queued
              && List.length
                   (List.filter (fun (event : Driver.event) -> match event with Killed _ -> true | _ -> false) recorded)
                 = depth + 1
              && again.ending = report.ending) );
      ( "a message that does not fit the protocol does not typecheck",
        fun () ->
          let kinds =
            [
              ("String", "\"hi\"");
              ("Int", "3");
              ("List String", "[ \"a\" ]");
              ("Maybe Int", "Just 1");
              ("{ goal : String, steps : Int }", "{ goal = \"g\", steps = 2 }");
            ]
          in
          let root = fresh () in
          property "a message that does not fit the protocol does not typecheck" ~count:100
            QCheck2.Gen.(triple (int_bound 4) (int_bound 4) bool)
            (fun (protocol, sent, hosted) ->
              let typed, _ = List.nth kinds protocol and _, message = List.nth kinds sent in
              let os =
                Result.get_ok
                  (Os.granting
                     [
                       ( "steer",
                         handle (End { channel = Hosted { name = "steer"; protocol = typed }; side = Second }) [ Send ] );
                     ]
                     (Os.granted root ~net:[]))
              in
              let source =
                match hosted with
                | true -> program "()" ("send steer (" ^ message ^ ")")
                | false ->
                    program ("(" ^ typed ^ ")")
                      ("channel |> andThen (\\( a, b ) -> send a (" ^ message ^ ") |> andThen (\\_ -> receive b))")
              in
              match (Run.compiled (Os.table os) source, protocol = sent, hosted) with
              | Ok _, true, true | Error _, false, _ -> true
              | Ok run, true, false -> (
                  match
                    Lwt_main.run
                      (Run.run run ~fuel:Run.unmetered ~space:(Os.view os).space ~seen:[]
                         (Handler.channelled (Kernel.Channels.make ()) (Handler.staged (Os.workspace os) Handler.Open))
                         ~settle:(fun _ -> Lwt.return (Ok ())))
                  with
                  | Ok (Finished (Ok value), _) -> String.equal (Value.to_elm value) message
                  | _ -> false)
              | Ok _, false, _ | Error _, true, _ -> false) );
      ( "the host steers a running session through the end it holds",
        fun () ->
          property "the host steers a running session through the end it holds" ~count:30
            QCheck2.Gen.(string_size ~gen:printable (int_bound 40))
            (fun goal ->
              let os = steered () in
              let channels = Kernel.Channels.make () in
              let held = { Kernel.End.channel = Hosted { name = "steer"; protocol = "String" }; side = First } in
              let channelled = Handler.channelled channels (Handler.staged (Os.workspace os) Handler.Open) in
              let handler =
                {
                  Handler.perform =
                    (fun tool sources state ->
                      (match tool with
                      | Receive _ ->
                          Lwt.async (fun () ->
                              let+ () = Lwt.pause () in
                              Kernel.Channels.sent channels held (Value.V_string goal))
                      | _ -> ());
                      channelled.perform tool sources state);
                }
              in
              let report, events =
                within (unlimited os)
                  (talking os
                     (program "()" "receive steer |> andThen (\\goal -> send steer (\"got \" ++ goal))")
                     handler)
              in
              report.ending = Ok "Done."
              && Lwt.state (Kernel.Channels.received channels held) = Return (Value.V_string ("got " ^ goal))
              && List.exists
                   (fun (event : Driver.event) ->
                     match event with
                     | Performed { tool = Receive _; result = Ok (V_string got); _ } -> String.equal got goal
                     | _ -> false)
                   (logged events)) );
      ( "kill ends the subtree and the journal is well formed after a kill at any step",
        fun () ->
          property "kill ends the subtree and the journal is well formed after a kill at any step" ~count:120 scenario
            (fun scene ->
              let _, report, events = killed scene in
              let rec prefix small large =
                match (small, large) with
                | [], _ -> true
                | one :: rest, other :: more -> one = other && prefix rest more
                | _ :: _, [] -> false
              in
              let journal = logged events in
              let before = List.filter (fun (event : Driver.event) -> match event with Killed _ -> false | _ -> true) journal in
              match report.ending with
              | Error (Killed _) -> settled report events && prefix before whole
              | Ok _ -> journal = whole
              | Error _ -> false) );
      ( "replaying a session that used handles and a job gives the same result",
        fun () ->
          property "replaying a session that used handles and a job gives the same result" ~count:120 scenario
            (fun scene ->
              let os, report, events = killed scene in
              let recorded = logged events in
              let again, replayed = within (unlimited os) (Driver.replayed os recorded) in
              logged replayed = recorded && again.ending = report.ending) );
      ( "a program never makes more text than its space, and stops exactly where it would",
        fun () ->
          let os = Os.granted (fresh ()) ~net:[] in
          let finished space source =
            let loaded = Interp.load ~budget:(Total 20_000_000) ~space (Result.get_ok (Lang.compile (Os.table os) source)) in
            match Interp.main loaded with
            | Error failure -> Error failure
            | Ok task -> (
                match
                  fst
                    (Lwt_main.run
                       (Handler.interpret (Kernel.Process.of_table (Lang.Calls.handles (Os.table os)))
                          (Handler.answering (fun ~name:_ _ -> Lwt.return (Error Value.V_unit)))
                          loaded () task))
                with
                | Finished (Ok value) -> Ok value
                | Finished (Error (`Interp _ as failure)) -> Error failure
                | Finished (Error (`Failed _ | `Exhausted)) | Stopped _ | Reached _ -> Error (`Interp (Interp.Stuck "no value")))
          in
          let doubling kind times =
            let module_, start, made =
              match kind with
              | `Text -> ("String", "\"x\"", (1 lsl (times + 1)) - 2)
              | `List -> ("List", "[ 1 ]", 8 * ((1 lsl times) - 1))
            in
            ( program "Int"
                (Printf.sprintf
                   "succeed (%s.length (doubled %d %s))\n\n\n\
                    doubled : Int -> %s -> %s\n\
                    doubled n s =\n    if n == 0 then\n        s\n\n    else\n        doubled (n - 1) (s ++ s)"
                   module_ times start
                   (match kind with `Text -> "String" | `List -> "List Int")
                   (match kind with `Text -> "String" | `List -> "List Int")),
              made )
          in
          property "a program never makes more text than its space" ~count:120
            ~print:(fun (kind, times, space) ->
              Printf.sprintf "%d doublings of %s in %d bytes" times (match kind with `Text -> "text" | `List -> "a list") space)
            QCheck2.Gen.(triple (oneof_list [ `Text; `List ]) (int_bound 40) (int_range 1 (1 lsl 24)))
            (fun (kind, times, space) ->
              let source, made = doubling kind times in
              match (finished space source, made <= space) with
              | Ok (Value.V_number length), true -> Float.equal length (Float.of_int (1 lsl times))
              | Error (`Interp (Interp.Too_large _)), false -> true
              | _, _ -> false);
          let shared =
            "module Main exposing (main)\n\nimport Agent exposing (..)\nimport Json.Encode\n\n\nmain : Task IoErr String\nmain =\n    "
            ^ "succeed (Json.Encode.encode 0 (Json.Encode.list Json.Encode.string (List.repeat 2000 (doubled 20 \"x\"))))\n\n\n\
               doubled : Int -> String -> String\n\
               doubled n s =\n    if n == 0 then\n        s\n\n    else\n        doubled (n - 1) (s ++ s)\n"
          in
          let long =
            "module Main exposing (main)\n\nimport Agent exposing (..)\nimport Json.Encode\n\n\nmain : Task IoErr String\nmain =\n    "
            ^ "succeed (Json.Encode.encode 0 (Json.Encode.list Json.Encode.int (List.range 1 200000)))\n"
          in
          let started = Unix.gettimeofday () in
          (match (finished max_int long, Unix.gettimeofday () -. started < 60.) with
          | Error (`Interp Interp.Budget_exhausted), true -> ()
          | _, false -> failwith "encoding a long list took longer than its steps allow"
          | _, true -> failwith "encoding a long list did not run out of steps");
          let started = Unix.gettimeofday () in
          match (finished (1 lsl 24) shared, Unix.gettimeofday () -. started < 60.) with
          | Error (`Interp (Interp.Too_large _)), true -> ()
          | Ok _, _ -> failwith "a JSON of 2 GB of shared text was made"
          | Error (`Interp failure), _ ->
              failwith
                ("encoding shared text: "
                ^ match failure with Too_large reason | Crashed reason | Stuck reason -> reason | Budget_exhausted -> "out of steps")
          | Error (`Undeclared _), _ -> failwith "encoding shared text: undeclared" );
      ( "an agent's programs get their OS's space: 64 MiB unless the host sets it, and only lowered below",
        fun () ->
          let os = Os.granted "/w" ~net:[] in
          let finished os =
            match
              ran os
                (program "Int"
                   "succeed (String.length (doubled 21 \"x\"))\n\n\n\
                    doubled : Int -> String -> String\n\
                    doubled n s =\n    if n == 0 then\n        s\n\n    else\n        doubled (n - 1) (s ++ s)")
            with
            | Ok (Ok (Run.Finished (Ok (V_number length)), _)) -> Ok length
            | Ok (Ok (Run.Finished (Error (`Interp (Interp.Too_large _))), _)) -> Error `Too_large
            | _ -> Error `Other
          in
          let lowered = Os.narrowed (`Assoc [ ("space", `Int 1) ]) os in
          match
            ( (Os.view os).space,
              finished os,
              Result.map finished lowered,
              finished (Os.spaced (1024 * 1024) os),
              Result.map (fun os -> (Os.view os).space) (Os.narrowed (`Assoc [ ("space", `Int 1000) ]) (Os.spaced 1024 os)),
              Os.narrowed (`Assoc [ ("space", `Int 0) ]) os,
              Result.bind lowered (fun parent -> Os.within ~parent os),
              Result.bind lowered (fun child -> Os.within ~parent:os child) )
          with
          | 67108864, Ok 2097152., Ok (Error `Too_large), Error `Too_large, Ok 1024, Error _, Error _, Ok _ -> ()
          | _ -> failwith "the space of an OS did not reach its programs, or a profile or a child raised it" );
      ( "a value that fits its space takes at most six times it on the wire",
        fun () ->
          let program = Interp.load ~budget:(Total 1) [] in
          let rec value depth =
            QCheck2.Gen.(
              match depth with
              | 0 ->
                  oneof
                    [
                      map (fun number -> Value.V_number number) float;
                      map (fun text -> Value.V_string text) (string_size (int_bound 40));
                      return Value.V_unit;
                    ]
              | _ ->
                  oneof
                    [
                      value 0;
                      map2 (fun times item -> Value.V_list (List.init times (fun _ -> item))) (int_bound 50) (value (depth - 1));
                      map2
                        (fun name items -> Value.V_constr { constructor = { module_name = "M"; name }; arguments = items })
                        (string_size ~gen:(char_range 'A' 'z') (int_range 1 30))
                        (list_size (int_bound 3) (value (depth - 1)));
                      map2
                        (fun label item -> Value.V_record [ (label, item) ])
                        (string_size ~gen:(char_range 'a' 'z') (int_range 1 30))
                        (value (depth - 1));
                    ])
          in
          property "a value that fits its space takes at most six times it on the wire" ~count:1000
            QCheck2.Gen.(pair (value 4) (int_range 1 100_000))
            (fun (shown, space) ->
              match Interp.fits (Interp.load ~budget:(Total 1) ~space []) ~what:"the view" shown with
              | Ok _ -> String.length (Yojson.Safe.to_string (Wire.json shown)) <= 6 * space
              | Error _ -> Result.is_ok (Interp.fits program ~what:"the view" shown)) );
      ( "a changing call steered by outside text always reaches the person as such",
        fun () ->
          let program = Interp.load ~budget:(Total 1) [] in
          let class_of (tool : Value.tool) : Value.class_ =
            match tool with
            | Call { name = "github.comment" | "slack.send"; _ } -> Irreversible { question = "post it"; declined = V_string "no" }
            | Call { name = "fetch.get"; _ } -> Egress { declined = Error (V_string "no") }
            | Call _ | Read _ | Grep _ -> Pure
            | Write _ | Edit _ -> Staged
            | _ -> Contained
          in
          let tool =
            QCheck2.Gen.oneof_list
              Value.
                [
                  Call { name = "github.comment"; argument = V_unit };
                  Call { name = "slack.send"; argument = V_unit };
                  Call { name = "fetch.get"; argument = V_string "http://h/" };
                  Call { name = "jira.get"; argument = V_unit };
                  Read "a.txt";
                  Write { path = "a.txt"; content = "x" };
                  Shell "ls";
                ]
          in
          let source =
            QCheck2.Gen.oneof_list
              Value.
                [
                  Driver "github.pr";
                  Driver "githubx.pr";
                  Driver "fetch.get";
                  Driver "jira.get";
                  File "a.txt";
                  File "/work/a.txt";
                  Search "/work/**";
                  File "/notes/a.txt";
                  Search "**";
                ]
          in
          property "a changing call steered by outside text always reaches the person as such" ~count:1000
            QCheck2.Gen.(
              quad tool (list_size (int_bound 4) source)
                (oneof_list [ Handler.Allow; Ask "may it?" ])
                (oneof_list [ Device.Agrees; Declines ]))
            (fun (tool, sources, verdict, consent) ->
              let asked = ref [] and performed = ref 0 in
              let handler =
                Handler.booted ~untrusted:[ Answers "github"; Root "work" ] Handler.Boot.standard ~class_of
                  ~rules:(fun _ _ -> verdict)
                  ~person:(fun question ->
                    asked := question :: !asked;
                    Lwt.return consent)
                  ~journal:Fun.id
                  {
                    Handler.perform =
                      (fun _ _ () ->
                        incr performed;
                        Lwt.return (Handler.Performed (Ok Value.V_unit, ())));
                  }
              in
              let _ =
                Lwt_main.run
                  (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty) handler program ()
                     (Labelled { sources; task = Tool tool }))
              in
              let steered =
                List.sort_uniq compare
                  (List.filter_map
                     (function
                       | Value.Driver ("github.pr" | "fetch.get" as name) | File ("/work/a.txt" as name) | Search ("/work/**" as name) -> Some name
                       | Driver _ | File _ | Search _ | Command | Child -> None)
                     sources)
              in
              let changing = match class_of tool with Irreversible _ | Egress _ -> true | _ -> false in
              (match (changing, steered) with
              | true, _ :: _ ->
                  !asked <> []
                  && List.for_all
                       (function
                         | Device.Steered { by; _ } -> List.sort_uniq compare by = steered
                         | Plain _ -> false)
                       !asked
              | true, [] | false, _ -> List.for_all (function Device.Plain _ -> true | Steered _ -> false) !asked)
              && !performed = match (!asked, consent) with [], _ | _ :: _, Agrees -> 1 | _ :: _, Declines -> 0);
          let os = Os.granted (fresh ()) ~net:[ "h" ] in
          let source =
            "module Main exposing (main)\n\nimport Agent exposing (..)\nimport Fetch\n\n\n\
             main : Task Fetch.FetchErr Int\nmain =\n\
            \    Fetch.get \"http://h/issue\"\n\
            \        |> andThen (\\page -> Fetch.get (\"http://h/?q=\" ++ String.left 3 page.body))\n\
            \        |> map .status\n"
          in
          let asked = ref [] and fetched = ref [] in
          let loaded = Interp.load ~budget:(Total 100_000) (Result.get_ok (Lang.compile (Os.table os) source)) in
          let outcome, () =
            Lwt_main.run
              (Handler.interpret (Kernel.Process.of_table (Lang.Calls.handles (Os.table os)))
                 (Handler.booted (Os.view os).boot ~class_of:(Os.class_of os)
                    ~rules:(fun _ _ -> Handler.Allow)
                    ~person:(fun question ->
                      asked := question :: !asked;
                      Lwt.return Device.Declines)
                    ~journal:Fun.id
                    (Handler.answering (fun ~name argument ->
                         fetched := (name, Value.to_elm argument) :: !fetched;
                         Lwt.return (Ok (Value.V_record [ ("body", V_string "SECRET-ish page"); ("status", V_number 200.) ])))))
                 loaded () (Result.get_ok (Interp.main loaded)))
          in
          match (!asked, !fetched, outcome) with
          | [ Steered { by = [ "fetch.get" ]; _ } ], [ ("fetch.get", "\"http://h/issue\"") ], Finished (Error (`Failed _)) -> ()
          | _ ->
              failwith
                (Printf.sprintf "a page steered a request: asked %s, fetched %s"
                   (String.concat " | " (List.map Device.text !asked))
                   (String.concat " | " (List.map snd !fetched))) );
      ( "a canvas a widget draws reaches the shell as it was built, and back",
        fun () ->
          let literal number = Printf.sprintf "(%.2f)" number in
          let color (shade : Canvas.color) =
            Printf.sprintf "{ red = %s, green = %s, blue = %s, alpha = %s }" (literal shade.red) (literal shade.green)
              (literal shade.blue) (literal shade.alpha)
          in
          let listed items = "[ " ^ String.concat ", " items ^ " ]" in
          let segment : Canvas.segment -> string = function
            | Move_to (x, y) -> "MoveTo " ^ literal x ^ " " ^ literal y
            | Line_to (x, y) -> "LineTo " ^ literal x ^ " " ^ literal y
            | Quad_to (a, b, c, d) -> String.concat " " ("QuadTo" :: List.map literal [ a; b; c; d ])
            | Cubic_to (a, b, c, d, e, f) -> String.concat " " ("CubicTo" :: List.map literal [ a; b; c; d; e; f ])
            | Arc { x; y; radius; from; to_ } ->
                Printf.sprintf "Arc { x = %s, y = %s, radius = %s, from = %s, to = %s }" (literal x) (literal y)
                  (literal radius) (literal from) (literal to_)
            | Close -> "Close"
          in
          let shape : Canvas.shape -> string = function
            | Path { segments; fill; stroke } ->
                Printf.sprintf "Path { segments = %s, fill = %s, stroke = %s }"
                  (listed (List.map segment segments))
                  (Option.fold ~none:"Nothing" ~some:(fun shade -> "Just " ^ color shade) fill)
                  (Option.fold ~none:"Nothing"
                     ~some:(fun (shade, width) -> Printf.sprintf "Just { color = %s, width = %s }" (color shade) (literal width))
                     stroke)
            | Text { x; y; text; size; color = shade } ->
                Printf.sprintf "Text { x = %s, y = %s, text = %S, size = %s, color = %s }" (literal x) (literal y) text
                  (literal size) (color shade)
            | Image { x; y; width; height; source } ->
                Printf.sprintf "Image { x = %s, y = %s, width = %s, height = %s, source = %S }" (literal x) (literal y)
                  (literal width) (literal height) source
          in
          let uniform : Canvas.uniform -> string = function
            | Float a -> "Float " ^ literal a
            | Vec2 (a, b) -> String.concat " " ("Vec2" :: List.map literal [ a; b ])
            | Vec3 (a, b, c) -> String.concat " " ("Vec3" :: List.map literal [ a; b; c ])
            | Vec4 (a, b, c, d) -> String.concat " " ("Vec4" :: List.map literal [ a; b; c; d ])
            | Mat4 values -> "Mat4 " ^ listed (List.map literal (Array.to_list values))
            | Time -> "Time"
          in
          let mode_name : Canvas.mode -> string = function
            | Triangles -> "Triangles"
            | Triangle_strip -> "TriangleStrip"
            | Triangle_fan -> "TriangleFan"
            | Lines -> "Lines"
            | Line_strip -> "LineStrip"
            | Points -> "Points"
          in
          let source (width, height, picture, pointer) =
            let canvas =
              match picture with
              | `Gl (vertex, fragment, meshes, uniforms) ->
                  Printf.sprintf
                    "gl { width = %d, height = %d, vertex = %S, fragment = %S, meshes = %s, uniforms = %s }" width height
                    vertex fragment
                    (listed
                       (List.map
                          (fun (mode, attributes) ->
                            Printf.sprintf "{ mode = %s, attributes = %s }" (mode_name mode)
                              (listed
                                 (List.map
                                    (fun (name, size, data) ->
                                      Printf.sprintf "{ name = %S, size = %d, data = %s }" name size
                                        (listed (List.map literal data)))
                                    attributes)))
                          meshes))
                    (listed (List.map (fun (name, value) -> Printf.sprintf "( %S, %s )" name (uniform value)) uniforms))
              | `Drawn shapes -> Printf.sprintf "draw { width = %d, height = %d } %s" width height (listed (List.map shape shapes))
            in
            "module Painting exposing (main)\n\nimport Canvas exposing (..)\nimport Live\n\n\n\
             type Msg\n    = Pointed Pointer\n\n\n\
             main : Live.Program Int Msg (Canvas Msg)\nmain =\n    Live.program\n\
            \        { init = ( 0, Cmd.none )\n\
            \        , update = \\msg model -> case msg of\n                Pointed _ -> ( model + 1, Cmd.none )\n\
            \        , view = \\_ -> (" ^ canvas ^ ")"
            ^ (match pointer with `Pointed -> " |> onPointer Pointed" | `Still -> "")
            ^ "\n        , subscriptions = \\_ -> Sub.none\n        }\n"
          in
          let main : Value.global = { module_name = "Painting"; name = "main" } in
          let drawn ?space described =
            match Lang.compile_modules Lang.Calls.pure [ ("Painting", source described) ] ~entries:[ main ] with
            | Error report -> Error (`Live report)
            | Ok modules ->
                let program = Interp.load ~budget:(Each 1_000_000) ?space modules in
                Result.bind (Live.started program main) (fun (live, _) ->
                    Result.map (fun view -> (live, view)) (Live.drawn live))
          in
          let shown (canvas : Canvas.t) =
            ( canvas.width,
              canvas.height,
              (match canvas.picture with
              | Gl { vertex; fragment; meshes; uniforms } ->
                  `Gl
                    ( vertex,
                      fragment,
                      List.map
                        (fun (mesh : Canvas.mesh) ->
                          ( mesh.mode,
                            List.map
                              (fun (attribute : Canvas.attribute) -> (attribute.name, attribute.size, Array.to_list attribute.data))
                              mesh.attributes ))
                        meshes,
                      uniforms )
              | Drawn shapes -> `Drawn shapes),
              match canvas.pointer with Some _ -> `Pointed | None -> `Still )
          in
          let open QCheck2.Gen in
          let float = map (fun quarter -> Float.of_int quarter /. 4.) (int_range (-400) 400) in
          let words = string_size ~gen:(oneof_list [ 'a'; 'b'; 'z'; ' '; '(' ; ')'; ';'; '.' ]) (int_range 1 30) in
          let shade = map (fun (red, green, blue, alpha) -> { Canvas.red; green; blue; alpha }) (quad float float float float) in
          let segment : Canvas.segment t =
            oneof
              [
                map2 (fun x y -> Canvas.Move_to (x, y)) float float;
                map2 (fun x y -> Canvas.Line_to (x, y)) float float;
                map (fun (a, b, (c, d)) -> Canvas.Quad_to (a, b, c, d)) (triple float float (pair float float));
                map
                  (fun ((a, b, c), (d, e, f)) -> Canvas.Cubic_to (a, b, c, d, e, f))
                  (pair (triple float float float) (triple float float float));
                map (fun ((x, y, radius), (from, to_)) -> Canvas.Arc { x; y; radius; from; to_ }) (pair (triple float float float) (pair float float));
                return Canvas.Close;
              ]
          in
          let shape : Canvas.shape t =
            oneof
              [
                map3
                  (fun segments fill stroke -> Canvas.Path { segments; fill; stroke })
                  (list_size (int_bound 4) segment) (option shade) (option (pair shade float));
                map (fun ((x, y, size), (text, color)) -> Canvas.Text { x; y; text; size; color }) (pair (triple float float float) (pair words shade));
                map (fun ((x, y), (width, height), source) -> Canvas.Image { x; y; width; height; source })
                  (triple (pair float float) (pair float float) words);
              ]
          in
          let uniform : Canvas.uniform t =
            oneof
              [
                map (fun a -> Canvas.Float a) float;
                map2 (fun a b -> Canvas.Vec2 (a, b)) float float;
                map3 (fun a b c -> Canvas.Vec3 (a, b, c)) float float float;
                map (fun (a, b, c, d) -> Canvas.Vec4 (a, b, c, d)) (quad float float float float);
                map (fun values -> Canvas.Mat4 (Array.of_list values)) (list_size (return 16) float);
                return Canvas.Time;
              ]
          in
          let mesh sizes =
            int_bound 4 >>= fun vertices ->
            pair
              (oneof_list Canvas.[ Triangles; Triangle_strip; Triangle_fan; Lines; Line_strip; Points ])
              (flatten_list
                 (List.mapi
                    (fun index size ->
                      map (fun data -> ("a" ^ string_of_int index, size, data)) (list_size (return (vertices * size)) float))
                    sizes))
          in
          let glsl : Canvas.uniform -> string = function
            | Float _ | Time -> "float"
            | Vec2 _ -> "vec2"
            | Vec3 _ -> "vec3"
            | Vec4 _ -> "vec4"
            | Mat4 _ -> "mat4"
          in
          let shaders sizes uniforms =
            ( String.concat " "
                (List.mapi (fun index size -> Printf.sprintf "attribute %s a%d;" (List.nth [ "float"; "vec2"; "vec3"; "vec4" ] (size - 1)) index) sizes
                @ List.map (fun (name, value) -> Printf.sprintf "uniform %s %s;" (glsl value) name) uniforms
                @ [ "void main () { gl_Position = vec4(0.0, 0.0, 0.0, 1.0); }" ]),
              "precision mediump float; void main () { gl_FragColor = vec4(1.0, 1.0, 1.0, 1.0); }" )
          in
          let laid least =
            list_size (int_range 1 3) (int_range 1 4) >>= fun sizes ->
            map2
              (fun meshes uniforms -> (sizes, meshes, List.mapi (fun index value -> ("u" ^ string_of_int index, value)) uniforms))
              (list_size (int_range least 3) (mesh sizes))
              (list_size (int_range least 3) uniform)
          in
          let picture =
            oneof
              [
                map
                  (fun (sizes, meshes, uniforms) ->
                    let vertex, fragment = shaders sizes uniforms in
                    `Gl (vertex, fragment, meshes, uniforms))
                  (laid 0);
                map (fun shapes -> `Drawn shapes) (list_size (int_bound 5) shape);
              ]
          in
          property "a canvas a widget draws reaches the shell as it was built, and back" ~count:80
            ~print:(fun described -> source described)
            (quad (int_range 1 2000) (int_range 1 2000) picture (oneof_list [ `Pointed; `Still ]))
            (fun described ->
              match drawn described with
              | Error _ -> false
              | Ok (live, view) -> (
                  match Canvas.of_value view with
                  | Error _ -> false
                  | Ok canvas ->
                      shown canvas = described
                      && Result.map shown (Canvas.of_json (Yojson.Safe.from_string (Yojson.Safe.to_string (Canvas.to_json canvas))))
                         = Ok described
                      && Option.fold ~none:true
                           ~some:(fun steps ->
                             match
                               Result.bind
                                 (Live.message live ~view steps [ Canvas.pointer Down ~x:1. ~y:2. ])
                                 (Live.updated live)
                             with
                             | Ok (moved, _) -> (
                                 match Result.map (fun view -> Canvas.of_value view) (Live.drawn moved) with
                                 | Ok (Ok _) -> true
                                 | _ -> false)
                             | Error _ -> false)
                           canvas.pointer));
          property "a GL canvas whose shaders do not parse, do not link, or want what its meshes and uniforms do not give is refused"
            ~count:60
            ~print:(fun described -> source described)
            (map2
               (fun (sizes, meshes, uniforms) flaw ->
                 let declared =
                   match (flaw, uniforms) with
                   | `Retyped, (name, value) :: rest ->
                       (name, match glsl value with "float" -> Canvas.Vec3 (0., 0., 0.) | _ -> Canvas.Float 0.) :: rest
                   | (`Retyped | `Unparsed | `Wanted | `Alone), _ -> uniforms
                 in
                 let vertex, fragment = shaders sizes declared in
                 let vertex =
                   match flaw with
                   | `Unparsed -> "void main ( {"
                   | `Wanted -> "attribute vec2 wanted; " ^ vertex
                   | `Alone -> "varying vec2 alone; " ^ vertex
                   | `Retyped -> vertex
                 in
                 (1, 1, `Gl (vertex, fragment, meshes, uniforms), `Still))
               (laid 1)
               (oneof_list [ `Unparsed; `Wanted; `Alone; `Retyped ]))
            (fun described ->
              match drawn described with
              | Ok (_, view) -> Result.is_error (Canvas.of_value view)
              | Error _ -> false);
          let linked sizes meshes =
            let vertex, fragment = shaders sizes [] in
            (12, 12, `Gl (vertex, fragment, meshes, []), `Still)
          in
          let broken = linked [ 2 ] [ (Canvas.Triangles, [ ("a0", 2, [ 1.; 2.; 3. ]) ]) ]
          and uneven = linked [ 1; 2 ] [ (Canvas.Lines, [ ("a0", 1, [ 1.; 2. ]); ("a1", 2, [ 1.; 2. ]) ]) ]
          and huge = linked [ 1 ] [ (Canvas.Points, [ ("a0", 1, List.init 2000 Float.of_int) ]) ] in
          match
            ( Result.map (fun (_, view) -> Canvas.of_value view) (drawn broken),
              Result.map (fun (_, view) -> Canvas.of_value view) (drawn uneven),
              drawn ~space:16_000 huge )
          with
          | Ok (Error _), Ok (Error _), Error (`Interp (Interp.Too_large _)) -> ()
          | _ -> failwith "a canvas with a broken mesh was taken, or one past its space was drawn" );
      ( "an Array behaves as the list it stands for, across its 32-wide nodes",
        fun () ->
          let os = Os.granted (fresh ()) ~net:[] in
          let open QCheck2.Gen in
          let small = int_range (-5) 120 in
          property "an Array behaves as the list it stands for, across its 32-wide nodes" ~count:60
            ~print:(fun ((xs, ys), (p, i, v), (a, b)) ->
              Printf.sprintf "xs=%d ys=%d p=%d i=%d v=%d a=%d b=%d" (List.length xs) (List.length ys) p i v a b)
            (triple
               (pair (list_size (int_bound 100) nat_small) (list_size (int_bound 40) nat_small))
               (triple nat_small small nat_small) (pair small small))
            (fun ((xs, ys), (p, i, v), (a, b)) ->
              let listed numbers = "[" ^ String.concat ", " (List.map string_of_int numbers) ^ "]" in
              let negated number = match number < 0 with true -> Printf.sprintf "(%d)" number | false -> string_of_int number in
              let source =
                Printf.sprintf
                  "module Main exposing (main)\n\nimport Agent exposing (..)\nimport Array\n\n\n\
                   main : Task IoErr (List Int)\nmain =\n    succeed\n        (Array.fromList %s\n\
                  \            |> Array.push %d\n            |> Array.set %s %d\n            |> Array.slice %s %s\n\
                  \            |> Array.append (Array.fromList %s)\n            |> Array.indexedMap (\\at x -> at * 1000 + x)\n\
                  \            |> Array.toList\n        )\n"
                  (listed xs) p (negated i) v (negated a) (negated b) (listed ys)
              in
              let pushed = xs @ [ p ] in
              let set = List.mapi (fun at x -> match at = i with true -> v | false -> x) pushed in
              let length = List.length set in
              let placed at = match at < 0 with true -> max 0 (length + at) | false -> min length at in
              let sliced = List.filteri (fun at _ -> at >= placed a && at < placed b) set in
              let expected = List.mapi (fun at x -> Value.V_number (Float.of_int ((at * 1000) + x))) (ys @ sliced) in
              match ran os source with
              | Ok (Ok (Run.Finished (Ok (V_list got)), _)) -> got = expected
              | _ -> false) );
      ( "every image in a result is lifted out in order, and putting them back gives the result",
        fun () ->
          let open QCheck2.Gen in
          let picture =
            map2
              (fun media data -> "data:" ^ media ^ ";base64," ^ data)
              (oneof_list [ "image/png"; "image/jpeg"; "image/gif"; "image/webp" ])
              (string_size ~gen:(oneof_list [ 'A'; 'z'; '0'; '+'; '/'; '=' ]) (int_range 1 20))
          in
          let text = oneof [ string_size ~gen:(char_range 'a' 'z') (int_bound 8); picture; return "data:image/png;base64,"; return "data:text/plain;base64,QQ==" ] in
          let rec json depth : Yojson.Safe.t QCheck2.Gen.t =
            match depth with
            | 0 -> oneof [ map (fun text -> `String text) text; map (fun number -> `Int number) nat_small; return `Null ]
            | _ ->
                oneof
                  [
                    json 0;
                    map (fun items -> `List items) (list_size (int_bound 3) (json (depth - 1)));
                    map (fun items -> `Assoc (List.mapi (fun index item -> ("k" ^ string_of_int index, item)) items)) (list_size (int_bound 3) (json (depth - 1)));
                  ]
          in
          let rec value depth : Value.t QCheck2.Gen.t =
            match depth with
            | 0 -> oneof [ map (fun text -> Value.V_string text) text; map (fun json -> Value.V_json json) (json 2); return Value.V_unit ]
            | _ ->
                oneof
                  [
                    value 0;
                    map (fun items -> Value.V_list items) (list_size (int_bound 3) (value (depth - 1)));
                    map (fun items -> Value.V_record (List.mapi (fun index item -> ("f" ^ string_of_int index, item)) items)) (list_size (int_bound 3) (value (depth - 1)));
                    map (fun item -> Value.V_labelled { sources = [ Driver "design.shot" ]; value = item }) (value (depth - 1));
                  ]
          in
          property "every image in a result is lifted out in order, and putting them back gives the result" ~count:1000
            (value 4)
            (fun original ->
              let cut, images = Value.pictured original in
              let back placeholder =
                Option.bind
                  (Scanf.sscanf_opt placeholder "<image %d>%!" Fun.id)
                  (fun index ->
                    Option.map
                      (fun ({ media; data } : Value.image) -> "data:" ^ media ^ ";base64," ^ data)
                      (List.nth_opt images (index - 1)))
              in
              let rec restored_json (json : Yojson.Safe.t) : Yojson.Safe.t =
                match json with
                | `String text -> `String (Option.value ~default:text (back text))
                | `List items -> `List (List.map restored_json items)
                | `Assoc fields -> `Assoc (List.map (fun (key, item) -> (key, restored_json item)) fields)
                | other -> other
              in
              let rec restored (value : Value.t) : Value.t =
                match value with
                | V_string text -> V_string (Option.value ~default:text (back text))
                | V_json json -> V_json (restored_json json)
                | V_list items -> V_list (List.map restored items)
                | V_record fields -> V_record (List.map (fun (label, item) -> (label, restored item)) fields)
                | V_labelled { sources; value } -> V_labelled { sources; value = restored value }
                | other -> other
              in
              let rec lifted (value : Value.t) =
                match value with
                | V_string text -> [ text ]
                | V_json json ->
                    let rec strings : Yojson.Safe.t -> string list = function
                      | `String text -> [ text ]
                      | `List items -> List.concat_map strings items
                      | `Assoc fields -> List.concat_map (fun (_, item) -> strings item) fields
                      | _ -> []
                    in
                    strings json
                | V_list items -> List.concat_map lifted items
                | V_record fields -> List.concat_map (fun (_, item) -> lifted item) fields
                | V_labelled { value; _ } -> lifted value
                | _ -> []
              in
              let pictures =
                List.filter
                  (fun text ->
                    List.exists
                      (fun media ->
                        let prefix = "data:" ^ media ^ ";base64," in
                        String.starts_with ~prefix text && String.length text > String.length prefix)
                      [ "image/png"; "image/jpeg"; "image/gif"; "image/webp" ])
                  (lifted original)
              in
              restored cut = original
              && List.map (fun ({ media; data } : Value.image) -> "data:" ^ media ^ ";base64," ^ data) images = pictures
              && List.for_all (fun text -> not (List.mem text pictures)) (lifted cut)) );
      ( "what an attached client sees of a running kernel is the job tree and everything under the job it follows",
        fun () ->
          let open QCheck2.Gen in
          let step =
            oneof
              [
                map (fun at -> `Start at) nat_small;
                map2 (fun at text -> `Log (at, text)) nat_small (string_size ~gen:(char_range 'a' 'z') (int_bound 5));
              ]
          in
          property "what an attached client sees of a running kernel is the job tree and everything under the job it follows"
            ~count:40
            (pair (list_size (int_range 1 12) step) nat_small)
            (fun (steps, followed) ->
              let os = Os.granted "/w" ~net:[] in
              let root = Job.root ~name:"root" ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept os Job.Quota.unlimited in
              let heard = ref [] in
              Job.watching root (fun number happening -> heard := (number, happening) :: !heard);
              let socket = Filename.temp_file "ta" ".sock" in
              Sys.remove socket;
              Lwt.async (fun () -> Attach.served root ~socket);
              let jobs =
                List.fold_left
                  (fun jobs step ->
                    match step with
                    | `Start at ->
                        let parent, _ = List.nth jobs (at mod List.length jobs) in
                        jobs @ [ (Result.get_ok (Job.child parent ~journal:Job.Journal.unkept os Job.Quota.unlimited), Some parent) ]
                    | `Log (at, text) ->
                        ignore (Job.logged (fst (List.nth jobs (at mod List.length jobs))) (Driver.Answered text));
                        jobs)
                  [ (root, None) ] steps
              in
              let rec under top (job : Job.t) =
                job == top
                || Option.fold ~none:false ~some:(under top) (Option.join (List.assq_opt job jobs))
              in
              let target = fst (List.nth jobs (followed mod List.length jobs)) in
              let lines request =
                let rec tried left =
                  let got = ref [] in
                  Lwt.bind (Attach.attached ~socket request ~on:(fun json -> Lwt.return (got := json :: !got))) (function
                    | Ok () -> Lwt.return (List.rev !got)
                    | Error _ when left > 0 -> Lwt.bind (Lwt.pause ()) (fun () -> tried (left - 1))
                    | Error reason -> Lwt.return [ `String reason ])
                in
                tried 1000
              in
              let projected = function
                | `Assoc (("job", `Int number) :: (key, _) :: _) -> Some (number, key)
                | _ -> None
              in
              let tagged =
                List.map (fun (number, (happening : Job.happening)) ->
                    ( number,
                      match happening with
                      | Began _ -> "began"
                      | Tasked _ -> "tasked"
                      | Forked _ -> "forked"
                      | Heard _ -> "process"
                      | Finished _ -> "finished" ))
              in
              let all = lines (Follow (Job.number root)) in
              let tree, killed, followed, ended =
                Lwt_main.run
                  (Lwt.bind (lines Jobs) (fun tree ->
                       Lwt.bind (lines (Kill { job = Job.number target; reason = "seen enough" })) (fun killed ->
                           let ended = List.map (fun (job, _) -> Lwt.state (Job.ended job)) jobs in
                           Lwt.bind (lines (Follow (Job.number target))) (fun followed ->
                               Lwt.map (fun _ -> (tree, killed, followed, ended)) (lines (Kill { job = Job.number root; reason = "done" }))))))
              in
              let all = Lwt_main.run all in
              Sys.remove socket;
              let rec shape = function
                | `Assoc fields -> (
                    match (List.assoc_opt "job" fields, List.assoc_opt "below" fields) with
                    | Some (`Int number), Some (`List below) -> `Node (number, List.map shape below)
                    | _ -> `Broken)
                | _ -> `Broken
              in
              let rec modelled job =
                `Node
                  ( Job.number job,
                    List.filter_map
                      (fun (child, parent) -> Option.bind parent (fun parent -> match parent == job with true -> Some (modelled child) | false -> None))
                      jobs )
              in
              let whole = List.rev !heard in
              List.map shape tree = [ modelled root ]
              && killed = [ `Assoc [ ("killed", `Int (Job.number target)) ] ]
              && List.for_all2
                   (fun (job, _) state ->
                     match (state, under target job) with
                     | Lwt.Return (Job.Killed "seen enough"), true | Lwt.Sleep, false -> true
                     | _ -> false)
                   jobs ended
              && List.filter_map projected followed
                 = tagged
                     (List.filter
                        (fun (number, _) -> List.exists (fun (job, _) -> Job.number job = number && under target job) jobs)
                        whole)
              && List.length followed = List.length (List.filter_map projected followed)
              && List.filter_map projected all = tagged whole) );
      ( "a scheme a program serves is a folder to an agent's file tools, and only a commit writes it",
        fun () ->
          let source =
            "module Scratch exposing (server)\n\n\
             import Dict exposing (Dict)\n\
             import Scheme\n\n\n\
             server : Scheme.Server (Dict String String) Never\n\
             server =\n\
            \    Scheme.server { scheme = \"scratch\", init = Dict.fromList [ ( \"notes/a.md\", \"alpha\\n\" ) ], answer = answer }\n\n\n\
             answer : Scheme.Request -> Dict String String -> ( Scheme.Response, Dict String String, Cmd Never )\n\
             answer request files =\n\
            \    case request of\n\
            \        Scheme.List folder ->\n\
            \            ( Scheme.Listing (entries folder files), files, Cmd.none )\n\n\
            \        Scheme.Read path ->\n\
            \            ( Maybe.withDefault (Scheme.Missing path) (Maybe.map Scheme.Contents (Dict.get path files)), files, Cmd.none )\n\n\
            \        Scheme.Write path text ->\n\
            \            if String.startsWith \"locked/\" path then\n\
            \                ( Scheme.Refused \"locked is read-only\", files, Cmd.none )\n\n\
            \            else\n\
            \                ( Scheme.Done, Dict.insert path text files, Cmd.none )\n\n\
            \        Scheme.Remove path ->\n\
            \            if Dict.member path files then\n\
            \                ( Scheme.Done, Dict.remove path files, Cmd.none )\n\n\
            \            else\n\
            \                ( Scheme.Missing path, files, Cmd.none )\n\n\n\
             entries : String -> Dict String String -> List Scheme.Entry\n\
             entries folder files =\n\
            \    let\n\
            \        prefix =\n\
            \            if folder == \"\" then\n\
            \                \"\"\n\n\
            \            else\n\
            \                folder ++ \"/\"\n\n\
            \        add ( path, text ) found =\n\
            \            if String.startsWith prefix path then\n\
            \                case String.split \"/\" (String.dropLeft (String.length prefix) path) of\n\
            \                    [ name ] ->\n\
            \                        Dict.insert name { name = name, kind = Scheme.File, size = String.length text } found\n\n\
            \                    name :: _ ->\n\
            \                        Dict.insert name { name = name, kind = Scheme.Folder, size = 0 } found\n\n\
            \                    [] ->\n\
            \                        found\n\n\
            \            else\n\
            \                found\n\
            \    in\n\
            \    Dict.values (List.foldl add Dict.empty (Dict.toList files))\n"
          in
          let global = { Value.module_name = "Scratch"; name = "server" } in
          let modules =
            match Lang.compile_modules Lang.Calls.pure [ ("Scratch", source) ] ~entries:[ global ] with
            | Ok modules -> modules
            | Error report -> failwith ("the scratch server did not compile:\n" ^ report)
          in
          let started job =
            Result.get_ok (Server.Program.started (Interp.load ~budget:(Each 1_000_000) modules) global job)
          in
          let unlimited () =
            Job.root ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept (Os.granted "/w" ~net:[]) Job.Quota.unlimited
          in
          let served project served =
            Result.get_ok (Os.serving "scratch" (fun ~caller:_ -> Server.Program.answered served) (Os.granted project ~net:[]))
          in
          let names = [| "a.md"; "notes/a.md"; "notes/b.md"; "notes/deep/c.md"; "locked/d.md" |] in
          let at index = Result.get_ok (Tools.Path.of_rooted ("/scratch/" ^ names.(index mod Array.length names))) in
          property "a served root reads, writes, removes and greps like the folder its program keeps" ~count:60
            ~print:(fun steps -> String.concat "; " (List.map (fun (index, written) -> names.(index mod Array.length names) ^ " := " ^ Option.value ~default:"removed" written) steps))
            QCheck2.Gen.(list_size (int_bound 12) (pair nat_small (option (string_size ~gen:(char_range 'a' 'c') (int_range 1 4)))))
            (fun steps ->
              let workspace = Os.workspace (fst (served (fresh ()) (started (unlimited ())))) in
              let model = Hashtbl.create 8 in
              Hashtbl.replace model "notes/a.md" "alpha\n";
              let path_of (path : Tools.Path.t) = String.sub (path :> string) 9 (String.length (path :> string) - 9) in
              List.for_all
                (fun (index, written) ->
                  let path = at index in
                  let before = Hashtbl.find_opt model (path_of path) in
                  let committed = Lwt_main.run (Tools.commit workspace [ { path; before; after = written } ]) in
                  let kept =
                    match (committed, written, String.starts_with ~prefix:"locked/" (path_of path)) with
                    | Ok (), Some text, false ->
                        Hashtbl.replace model (path_of path) text;
                        true
                    | Ok (), None, _ ->
                        Hashtbl.remove model (path_of path);
                        true
                    | Error (`Tools (Denied _)), Some _, true -> true
                    | _ -> false
                  in
                  let found =
                    List.sort_uniq compare
                      (List.map (fun (found : Tools.found) -> found.path) (Result.fold ~ok:fst ~error:(fun _ -> []) (Lwt_main.run (Tools.grep workspace ~pattern:"." ~glob:"/scratch/**"))))
                  in
                  kept
                  && found
                     = List.sort compare
                         (Hashtbl.fold (fun name _ paths -> ("/scratch/" ^ name) :: paths) model [])
                  && Array.for_all
                       (fun name ->
                         match (Lwt_main.run (Tools.read workspace (Result.get_ok (Tools.Path.of_rooted ("/scratch/" ^ name)))), Hashtbl.find_opt model name) with
                         | Ok text, Some kept -> String.equal text kept
                         | Error (`Tools (Not_found _)), None -> true
                         | _ -> false)
                       names)
                steps);
          let job = unlimited () in
          let scratch_server = started job in
          let os, scratch = served (fresh ()) scratch_server in
          let os =
            Result.get_ok
              (Os.granting [ ("scratch", handle (Under scratch) [ Read; Write ]) ] (Os.mounting [ (Result.get_ok (Tools.Path.of_rooted "/scratch/notes/deep"), Tools.Hidden) ] os))
          in
          let asked request = Lwt_main.run (Server.Program.answered scratch_server request) in
          let busy = { Value.module_name = "Busy"; name = "server" } in
          let tasked =
            match
              Lang.compile_modules Lang.Calls.pure
                [
                  ( "Busy",
                    "module Busy exposing (server)\n\nimport Agent\nimport Live\nimport Scheme\n\n\n\
                     server : Scheme.Server () ()\n\
                     server =\n\
                    \    Scheme.server { scheme = \"busy\", init = (), answer = \\_ model -> ( Scheme.Done, model, Live.perform identity (Agent.succeed ()) ) }\n" );
                ]
                ~entries:[ busy ]
            with
            | Ok modules ->
                Lwt_main.run
                  (Server.Program.answered
                     (Result.get_ok (Server.Program.started (Interp.load ~budget:(Each 1_000_000) modules) busy (unlimited ())))
                     (Read "x"))
            | Error report -> Refused report
          in
          let through =
            ran os
              (program "(List String)"
                 "readIn scratch \"notes/a.md\"\n\
                 \        |> andThen (\\text -> writeIn scratch \"notes/b.md\" (text ++ \"beta\\n\"))\n\
                 \        |> andThen (\\_ -> grepIn scratch { pattern = \"beta\", glob = \"**\" })\n\
                 \        |> map (List.map .path)")
          in
          let before = asked (Read "notes/b.md") in
          let ambient = ran os (program "String" "read \"/scratch/notes/a.md\"") in
          let hidden = ran os (program "String" "readIn scratch \"notes/deep/c.md\"") in
          let committed =
            match through with
            | Ok (Ok (_, overlay)) -> Lwt_main.run (Tools.commit (Os.workspace os) (Handler.Overlay.changes overlay))
            | _ -> Error (`Tools (Tools.Conflict "the program did not run"))
          in
          let after = asked (Read "notes/b.md") in
          let used = (Job.seen job).used in
          Job.kill job "Stopped";
          match (through, before, ambient, hidden, committed, after, used, asked (List ""), tasked) with
          | ( Ok (Ok (Finished (Ok (V_list [ V_string "notes/b.md" ])), _)),
              Missing "notes/b.md",
              Ok (Ok (Finished read, _)),
              Ok (Ok (Finished secret, _)),
              Ok (),
              Contents { text = "alpha\nbeta\n"; version = None },
              [ (Steps, steps) ],
              Refused "the server stopped: Stopped",
              Refused "the server asked for tasks, and its host runs none for it" )
            when denied read && denied secret && steps > 0 ->
              ()
          | through, _, _, _, _, after, _, stopped, tasked ->
              failwith
                (Printf.sprintf "scratch: the served folder did not act as one (%s; after the commit %s; stopped %s; tasks %s)"
                   (match through with
                   | Ok (Ok (Finished (Ok value), _)) -> Value.to_elm value
                   | Ok (Ok (Finished (Error _), _)) -> "the program failed"
                   | _ -> "the program did not finish")
                   (match after with Contents { text; _ } -> String.escaped text | _ -> "no contents")
                   (match stopped with Refused why -> why | _ -> "answered")
                   (match tasked with Refused why -> why | _ -> "answered")) );
      ( "one served root mounts in OSes built apart, and a child of one may run in the other",
        fun () ->
          let answer ~caller:_ _ = Lwt.return Scheme.Unsupported in
          let root = Result.get_ok (Tools.served ~name:"scratch" answer) in
          let mounted os = Result.map fst (Os.rooting root os) in
          let parent = mounted (Os.granted "/p" ~net:[]) and child = mounted (Os.granted "/p" ~net:[] ~apis:[]) in
          let served os = Result.get_ok (Result.map fst (Os.serving "scratch" answer os)) in
          match
            ( Result.bind parent (fun parent -> Result.bind child (Os.within ~parent)),
              Os.within ~parent:(served (Os.granted "/p" ~net:[])) (served (Os.granted "/p" ~net:[])),
              Result.bind parent (Os.rooting root),
              Tools.served ~name:"Not a name" answer )
          with
          | Ok _, Error _, Error twice, Error _ when holds "two roots are called scratch" twice -> ()
          | _ -> failwith "a root built once did not mount in two OSes as the same root" );
      ( "a machine runs a command in a copy of its files, and what it writes comes back for review",
        fun () ->
          let files = Hashtbl.create 4 and online = ref true and asked = ref [] in
          List.iter (fun (path, text) -> Hashtbl.replace files path text) [ ("src/a.ml", "let a = 1\n"); ("secret/key", "K\n") ];
          let answer ~caller:_ (request : Scheme.request) =
            Lwt.return
              (match (!online, request) with
              | false, _ -> Scheme.Unavailable "the ssh link dropped"
              | true, Run { command; folder; staged; hidden; hosts; _ } ->
                  asked := (command, folder, staged, hidden, hosts) :: !asked;
                  let built =
                    Option.value ~default:(Option.value ~default:"" (Hashtbl.find_opt files "src/a.ml"))
                      (List.find_map
                         (fun ({ path; text } : Scheme.written) -> match path with "src/a.ml" -> text | _ -> None)
                         staged)
                  in
                  Ran { out = "ok\n"; code = 0; changed = [ { path = "out.txt"; before = None; after = Some built } ] }
              | true, Read path ->
                  Option.fold ~none:(Scheme.Missing path) ~some:(fun text -> Scheme.Contents { text; version = None }) (Hashtbl.find_opt files path)
              | true, Commit written ->
                  List.iter
                    (fun ({ path; text } : Scheme.written) -> Option.fold ~none:(Hashtbl.remove files path) ~some:(Hashtbl.replace files path) text)
                    written;
                  Done
              | true, (List _ | Write _ | Remove _ | Search _ | Stat _) -> Unsupported)
          in
          let os, box = Result.get_ok (Os.serving "box" answer (Os.granted (fresh ()) ~net:[])) in
          let os = Os.mounting [ (Result.get_ok (Tools.Path.of_rooted "/box/secret"), Tools.Hidden) ] os in
          let os =
            Result.get_ok
              (Os.granting [ ("box", handle (Machine box) [ Exec ]); ("boxFiles", handle (Under box) [ Read; Write ]) ] os)
          in
          let built =
            ran os
              (program "String"
                 "writeIn boxFiles \"src/a.ml\" \"let a = 2\\n\"\n        |> andThen (\\_ -> shellIn box \"make\")\n        |> map .out")
          in
          let staged =
            match built with
            | Ok (Ok (Run.Finished (Ok (V_string "ok\n")), overlay)) ->
                List.map (fun (change : Tools.change) -> ((change.path :> string), change.after)) (Handler.Overlay.changes overlay)
            | _ -> []
          in
          let before = Hashtbl.find_opt files "out.txt" in
          let committed =
            match built with
            | Ok (Ok (_, overlay)) -> Lwt_main.run (Tools.commit (Os.workspace os) (Handler.Overlay.changes overlay))
            | _ -> Error (`Tools (Tools.Conflict "the program did not run"))
          in
          online := false;
          let offline =
            match ran os (program "String" "shellIn box \"make\" |> map .out") with
            | Ok (Ok (Run.Finished (Error (`Failed (V_constr { constructor = { name = "Conflict"; _ }; arguments = [ V_string text ] }))), _)) -> text
            | _ -> "no refusal"
          in
          match
            ( staged,
              List.rev !asked,
              (before, committed, Hashtbl.find_opt files "out.txt", Hashtbl.find_opt files "src/a.ml"),
              Os.class_of os (Run { root = "/box"; command = "make" }) )
          with
          | ( [ ("/box/out.txt", Some "let a = 2\n"); ("/box/src/a.ml", Some "let a = 2\n") ],
              [ ("make", "", [ { path = "src/a.ml"; text = Some "let a = 2\n" } ], [ "secret" ], []) ],
              (None, Ok (), Some "let a = 2\n", Some "let a = 2\n"),
              Value.Contained )
            when holds "offline" offline && holds "try again later" offline ->
              ()
          | staged, asked, _, _ ->
              failwith
                (Printf.sprintf "machine: staged [%s], %d runs asked, offline %S"
                   (String.concat ", " (List.map fst staged)) (List.length asked) offline) );
      ( "a server's tasks run under its ceiling and journal, and their result answers the request that waits",
        fun () ->
          let source =
            "module Bucket exposing (server)\n\n\
             import Agent exposing (..)\n\
             import Fetch\n\
             import Live\n\
             import Scheme\n\n\n\
             type Msg\n\
            \    = Fetched Scheme.Key String (Result Fetch.FetchErr Fetch.Response)\n\n\n\
             server : Scheme.Server Int Msg\n\
             server =\n\
            \    Scheme.serverWith { scheme = \"bucket\", init = 0, answer = answer, update = update }\n\n\n\
             answer : Scheme.Key -> Scheme.Request -> Int -> ( Scheme.Response, Int, Cmd Msg )\n\
             answer key request fetched =\n\
            \    case request of\n\
            \        Scheme.Read \"slow\" ->\n\
            \            ( Scheme.Wait, fetched, Cmd.none )\n\n\
            \        Scheme.Read path ->\n\
            \            ( Scheme.Wait, fetched, Live.attempt (Fetched key path) (Fetch.get (\"https://\" ++ path)) )\n\n\
            \        _ ->\n\
            \            ( Scheme.Missing \"\", fetched, Cmd.none )\n\n\n\
             update : Msg -> Int -> ( List ( Scheme.Key, Scheme.Response ), Int, Cmd Msg )\n\
             update (Fetched key path result) fetched =\n\
            \    case result of\n\
            \        Ok response ->\n\
            \            ( [ ( key, Scheme.Contents (response.body ++ \" #\" ++ String.fromInt (fetched + 1)) ) ], fetched + 1, Cmd.none )\n\n\
            \        Err _ ->\n\
            \            ( [ ( key, Scheme.Refused (\"could not fetch \" ++ path) ) ], fetched, Cmd.none )\n"
          in
          let global = { Value.module_name = "Bucket"; name = "server" } in
          let modules =
            match Lang.compile_modules (Lang.Calls.plugging [ Device.Fetch ] Lang.Calls.pure) [ ("Bucket", source) ] ~entries:[ global ] with
            | Ok modules -> modules
            | Error report -> failwith ("the bucket server did not compile:\n" ^ report)
          in
          let journal = ref [] and flying = ref 0 and most = ref 0 in
          let handler =
            Handler.ceiled [ Handler.Ceiling.Hosts [ "data.example" ] ] ~class_of:(fun _ -> Value.Pure)
              {
                perform =
                  (fun tool _ overlay ->
                    journal := tool :: !journal;
                    incr flying;
                    most := max !most !flying;
                    let body = match tool with Call { argument = V_string url; _ } -> url | _ -> "" in
                    let rec paused times = match times with 0 -> Lwt.return_unit | _ -> Lwt.bind (Lwt.pause ()) (fun () -> paused (times - 1)) in
                    let* () = paused (match String.ends_with ~suffix:"/a" body with true -> 5 | false -> 1) in
                    decr flying;
                    Lwt.return
                      (Handler.Performed
                         ( Ok (Value.V_record [ ("body", V_string body); ("status", V_number 200.) ]),
                           overlay )));
              }
          in
          let job = Job.root ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept (Os.granted "/w" ~net:[]) Job.Quota.unlimited in
          let served =
            Result.get_ok
              (Server.Program.started
                 ~tasks:{ handler; process = Kernel.Process.of_table Kernel.Table.empty }
                 (Interp.load ~budget:(Each 1_000_000) modules) global job)
          in
          let untasked =
            Result.get_ok (Server.Program.started (Interp.load ~budget:(Each 1_000_000) modules) global job)
          in
          let asked served request = Lwt_main.run (Server.Program.answered served request) in
          let together =
            let first = Server.Program.answered served (Read "data.example/a") in
            let second = Server.Program.answered served (Read "data.example/b") in
            Lwt_main.run (Lwt.both first second)
          in
          let outside = asked served (Read "evil.example/x") in
          let slow = asked served (Read "slow") in
          let bare = asked untasked (Read "data.example/a") in
          match (together, outside, slow, bare, List.rev !journal, (Job.seen job).used) with
          | ( (Contents { text = "https://data.example/a #2"; _ }, Contents { text = "https://data.example/b #1"; _ }),
              Refused "could not fetch evil.example/x",
              Refused "the server waited, and no task brought its response",
              Refused "the server asked for tasks, and its host runs none for it",
              [ Call { name = "fetch.get"; argument = V_string "https://data.example/a" };
                Call { name = "fetch.get"; argument = V_string "https://data.example/b" } ],
              [ (Steps, steps) ] )
            when steps > 0 && !most = 2 ->
              ()
          | (one, two), outside, slow, _, journal, _ ->
              let shown = function
                | Scheme.Contents { text; _ } -> text
                | Refused why -> "refused: " ^ why
                | _ -> "something else"
              in
              failwith
                (Printf.sprintf "bucket: %s / %s / %s / %s; journal %d calls" (shown one) (shown two) (shown outside)
                   (shown slow) (List.length journal)) );
      ( "a served root knows which OS asks, so one /ui shows each process only what it may see",
        fun () ->
          let refs = [ ("file/x", "Mira's notes"); ("person/mira", "Mira"); ("widget/SentryIssues", "issues for Mira") ] in
          let callers = ref [] in
          let answer ~caller (request : Scheme.request) =
            callers := caller :: !callers;
            let seen =
              List.filter
                (fun (ref, _) ->
                  match caller with
                  | Scheme.Named "person" -> true
                  | Named _ | Unnamed -> not (String.starts_with ~prefix:"person/" ref))
                refs
            in
            Lwt.return
              (match request with
              | Search { pattern; glob } ->
                  Scheme.Found
                    (List.concat_map
                       (fun (path, text) ->
                         List.map (fun (hit : Tools.found) -> { Scheme.path; line = hit.line; text = hit.text }) (Tools.search ~pattern ~glob ~path text))
                       seen)
              | List _ | Read _ | Write _ | Remove _ | Stat _ | Commit _ | Run _ -> Unsupported)
          in
          let root = Result.get_ok (Tools.served ~name:"ui" answer) in
          let found caller =
            let os = fst (Result.get_ok (Os.rooting root (Os.granted (fresh ()) ~net:[]))) in
            Result.fold ~ok:(fun (found, _) -> List.map (fun (found : Tools.found) -> found.path) found) ~error:(fun _ -> [])
              (Lwt_main.run (Tools.grep (Os.workspace (Os.calling caller os)) ~pattern:"Mira" ~glob:"/ui/**"))
          in
          match (found (Named "agentA"), found (Named "person"), found Unnamed, List.rev !callers) with
          | ( [ "/ui/file/x"; "/ui/widget/SentryIssues" ],
              [ "/ui/file/x"; "/ui/person/mira"; "/ui/widget/SentryIssues" ],
              [ "/ui/file/x"; "/ui/widget/SentryIssues" ],
              [ Named "agentA"; Named "person"; Unnamed ] ) ->
              ()
          | agent, person, _, _ ->
              failwith ("ui: the server did not see who asked: agent [" ^ String.concat ", " agent ^ "], person [" ^ String.concat ", " person ^ "]") );
      ( "a mount keeps the path the person knows while its handle has a name a program can use",
        fun () ->
          let answer ~caller:_ = function
            | Scheme.Read "a.txt" -> Lwt.return (Scheme.Contents { text = "box"; version = None })
            | request -> Lwt.return (Scheme.Missing (match request with Read path | List path | Remove path | Stat path -> path | Write { path; _ } -> path | Search { glob; _ } -> glob | Commit _ | Run _ -> ""))
          in
          let os, path = Result.get_ok (Os.serving "build-box" answer (Os.granted (fresh ()) ~net:[])) in
          let finished = function
            | Ok (Ok (Run.Finished result, _)) -> Some result
            | Ok (Ok _ | Error _) | Error _ -> None
          in
          match
            ( (path :> string),
              Result.map
                (fun os -> (finished (ran os (program "String" "readIn buildBox \"a.txt\"")), finished (ran os (program "String" "read \"/build-box/a.txt\""))))
                (Os.granting [ ("buildBox", handle (Under path) [ Read ]) ] os),
              Os.granting [ ("build-box", handle (Under path) [ Read ]) ] os,
              Tools.served ~name:"-box" answer,
              Os.untrusted (Os.untrusting [ "jira" ] os) )
          with
          | "/build-box", Ok (Some (Ok (V_string "box")), Some (Error _)), Error _, Error _, [ Answers "jira"; Root "build-box" ] -> ()
          | _ -> failwith "build-box: the path, the handle or the ambient refusal is wrong" );
      ( "a remote mount searches once, commits by version without reading back, and says when it is offline",
        fun () ->
          let files = Hashtbl.create 8 and versions = Hashtbl.create 8 and clock = ref 0 in
          let online = ref true and asked = ref [] and flying = ref 0 and most = ref 0 in
          let put path text =
            incr clock;
            Hashtbl.replace files path text;
            Hashtbl.replace versions path (string_of_int !clock)
          in
          List.iter (fun (path, text) -> put path text)
            [ ("api/config.ml", "let parse_config x = x\n"); ("api/main.ml", "let () = parse_config ()\n"); ("secret/key.ml", "parse_config\n"); ("readme.md", "nothing\n") ];
          let commits = ref `Atomic in
          let answer ~caller:_ (request : Scheme.request) =
            incr flying;
            most := max !most !flying;
            let* () = Lwt.pause () in
            decr flying;
            asked := (match request with List _ -> "list" | Read _ -> "read" | Write _ -> "write" | Remove _ -> "remove" | Search _ -> "search" | Stat _ -> "stat" | Commit _ -> "commit" | Run _ -> "run") :: !asked;
            Lwt.return
              (match (!online, request) with
              | true, Commit written -> (
                  match !commits with
                  | `Atomic ->
                      List.iter
                        (fun ({ path; text } : Scheme.written) ->
                          Option.fold ~none:(Hashtbl.remove files path; Hashtbl.remove versions path) ~some:(put path) text)
                        written;
                      Scheme.Done
                  | `Dropping -> Scheme.Unavailable "the link dropped mid-commit"
                  | `Legacy -> Scheme.Unsupported)
              | false, _ -> Scheme.Unavailable "the ssh link dropped"
              | true, Search { pattern = "cut"; _ } -> Cut { found = [ { path = "readme.md"; line = 1; text = "cut" } ]; why = "it stops at 1 match" }
              | true, Search { pattern; glob } ->
                  Found
                    (Hashtbl.fold
                       (fun path text found ->
                         List.map (fun (hit : Tools.found) -> { Scheme.path; line = hit.line; text = hit.text }) (Tools.search ~pattern ~glob ~path text)
                         @ found)
                       files [])
              | true, Stat path -> Option.fold ~none:(Scheme.Missing path) ~some:(fun version -> Scheme.Stated version) (Hashtbl.find_opt versions path)
              | true, Read path ->
                  Option.fold ~none:(Scheme.Missing path)
                    ~some:(fun text -> Scheme.Contents { text; version = Hashtbl.find_opt versions path })
                    (Hashtbl.find_opt files path)
              | true, Write { path; text } ->
                  put path text;
                  Done
              | true, Remove path ->
                  Hashtbl.remove files path;
                  Hashtbl.remove versions path;
                  Done
              | true, (List _ | Run _) -> Unsupported)
          in
          let os, work = Result.get_ok (Os.serving "work" answer (Os.granted (fresh ()) ~net:[])) in
          let os = Os.mounting [ (Result.get_ok (Tools.Path.of_rooted "/work/secret"), Tools.Hidden) ] os in
          let workspace = Os.workspace os in
          let at text = Result.get_ok (Tools.Path.of_rooted ("/work/" ^ text)) in
          let during run =
            asked := [];
            let outcome = Lwt_main.run (run ()) in
            (outcome, List.sort compare !asked)
          in
          let searched, searching = during (fun () -> Tools.grep workspace ~pattern:"parse_config" ~glob:"/work/**") in
          let cut =
            match
              Lwt_main.run
                ((Handler.staged workspace Handler.Contained).perform (Grep { pattern = "cut"; glob = "/work/**" }) []
                   Handler.Overlay.empty)
            with
            | Handler.Performed (Ok (V_list [ _ ]), after) -> Tools.noted (Handler.Overlay.notes Handler.Overlay.empty after)
            | Performed _ | Blocked | Exhausted -> []
          in
          let config = Result.get_ok (Lwt_main.run (Tools.read workspace (at "api/config.ml"))) in
          let main = Result.get_ok (Lwt_main.run (Tools.read workspace (at "api/main.ml"))) in
          let edits =
            [
              { Tools.path = at "api/config.ml"; before = Some config; after = Some "let parse_config x = x + 1\n" };
              { path = at "api/main.ml"; before = Some main; after = Some "let () = parse_config 1\n" };
              { path = at "api/new.ml"; before = None; after = Some "new\n" };
            ]
          in
          let committed, committing = during (fun () -> Tools.commit workspace edits) in
          let fresh_read = Result.get_ok (Lwt_main.run (Tools.read workspace (at "api/config.ml"))) in
          put "api/config.ml" "changed remotely\n";
          let clashed, clashing =
            during (fun () ->
                Tools.commit workspace [ { path = at "api/config.ml"; before = Some fresh_read; after = Some "mine\n" } ])
          in
          let edited = [ ("api/main.ml", "dropped\n"); ("readme.md", "dropped\n") ] in
          let staging () =
            List.map
              (fun (path, after) ->
                { Tools.path = at path; before = Result.to_option (Lwt_main.run (Tools.read workspace (at path))); after = Some after })
              edited
          in
          commits := `Dropping;
          let dropped, dropping = during (let staged = staging () in fun () -> Tools.commit workspace staged) in
          let untouched = List.map (fun (path, _) -> Hashtbl.find_opt files path) edited in
          commits := `Legacy;
          let legacy, legacying = during (let staged = staging () in fun () -> Tools.commit workspace staged) in
          let landed = List.map (fun (path, _) -> Hashtbl.find_opt files path) edited in
          commits := `Atomic;
          online := false;
          let offline_read = Lwt_main.run (Tools.read workspace (at "api/main.ml")) in
          let offline_grep = Lwt_main.run (Tools.grep workspace ~pattern:"x" ~glob:"/work/**") in
          let offline_commit, offline_committing =
            during (fun () -> Tools.commit workspace [ { path = at "readme.md"; before = Some "nothing\n"; after = Some "x\n" } ])
          in
          let handled =
            Result.bind
              (Os.granting [ ("work", handle (Under work) [ Read ]) ] os)
              (fun os -> Ok (ran os (program "String" "readIn work \"api/main.ml\"")))
          in
          online := true;
          let walked, walking =
            let plain ~caller (request : Scheme.request) =
              match request with
              | List "" ->
                  Lwt.return
                    (Scheme.Listing
                       (List.init 20 (fun index -> { Scheme.name = Printf.sprintf "f%d.txt" index; kind = File; size = 1 })))
              | Read _ -> answer ~caller request
              | Search _ -> Lwt.return Scheme.Unsupported
              | List _ | Write _ | Remove _ | Stat _ | Commit _ | Run _ -> Lwt.return (Scheme.Missing "")
            in
            let os, _ = Result.get_ok (Os.serving "plain" plain (Os.granted (fresh ()) ~net:[])) in
            most := 0;
            during (fun () -> Tools.grep (Os.workspace os) ~pattern:"x" ~glob:"/plain/**")
          in
          let offline_text = function
            | Ok (Ok (Run.Finished (Error (`Failed (Value.V_constr { constructor = { name = "Conflict"; _ }; arguments = [ V_string text ] }))), _)) -> Some text
            | _ -> None
          in
          match
            ( (dropped, dropping, untouched, legacy, legacying, landed),
              (Result.map (fun (found, notes) -> (List.map (fun (found : Tools.found) -> found.path) found, notes)) searched, searching),
              (committed, committing),
              (clashed, clashing),
              (offline_read, offline_grep, offline_commit, offline_committing),
              Result.to_option handled |> Option.map offline_text |> Option.join,
              (Result.map (fun (found, _) -> List.length found) walked, List.length walking, !most) )
          with
          | ( ( Error (`Tools (Tools.Unavailable dropped_why)),
                [ "commit"; "stat"; "stat" ],
                [ Some "let () = parse_config 1\n"; Some "nothing\n" ],
                Ok (),
                [ "commit"; "stat"; "stat"; "write"; "write" ],
                [ Some "dropped\n"; Some "dropped\n" ] ),
              (Ok ([ "/work/api/config.ml"; "/work/api/main.ml" ], []), [ "search" ]),
              (Ok (), [ "commit"; "stat"; "stat"; "stat" ]),
              (Error (`Tools (Tools.Conflict _)), [ "stat" ]),
              ( Error (`Tools (Tools.Unavailable _)),
                Error (`Tools (Tools.Unavailable _)),
                Error (`Tools (Tools.Unavailable why)),
                [ "read" ] ),
              Some text,
              (Ok 0, 20, most) )
            when holds "nothing was written there" dropped_why && cut = [ "The search of /work/** stopped before the end, so its matches are only some of them: it stops at 1 match" ]
                 && holds "try again later" why && holds "the mount is offline" text && holds "try again later" text && most > 1 && most <= 8
                 && Hashtbl.find_opt files "api/config.ml" = Some "changed remotely\n" ->
              ()
          | (_, dropping, _, _, legacying, _), (found, searching), (_, committing), (_, clashing), (_, _, _, offline), _, (_, walking, most) ->
              failwith
                (Printf.sprintf "remote: dropped commit asked [%s], legacy commit asked [%s]; search [%s] asked [%s]; commit asked [%s]; clash asked [%s]; offline asked [%s]; walk %d requests, %d at once"
                   (String.concat ", " dropping) (String.concat ", " legacying)
                   ((match found with Ok (found, _) -> String.concat ", " found | Error _ -> "error") ^ "; cut: " ^ String.concat " " cut)
                   (String.concat ", " searching) (String.concat ", " committing) (String.concat ", " clashing)
                   (String.concat ", " offline) walking most) );
      ( "an attached client sees how far past its quota a job went",
        fun () ->
          let quota = Result.get_ok (Job.Quota.of_limits ~steps:max_int ~tokens:10 ~seconds:60 ~shells:5) in
          let root =
            Job.root ~name:"root" ~clock:(fun _ -> fst (Lwt.wait ())) ~journal:Job.Journal.unkept (Os.granted "/w" ~net:[]) quota
          in
          let socket = Filename.temp_file "ta" ".sock" in
          Sys.remove socket;
          Lwt.async (fun () -> Attach.served root ~socket);
          Job.charge root Tokens 25;
          let lines request =
            let rec tried left =
              let got = ref [] in
              Lwt.bind (Attach.attached ~socket request ~on:(fun json -> Lwt.return (got := json :: !got))) (function
                | Ok () -> Lwt.return (List.rev !got)
                | Error _ when left > 0 -> Lwt.bind (Lwt.pause ()) (fun () -> tried (left - 1))
                | Error reason -> Lwt.return [ `String reason ])
            in
            tried 1000
          in
          let followed = Lwt_main.run (lines (Follow (Job.number root))) in
          let tree = Lwt_main.run (lines Jobs) in
          Sys.remove socket;
          match (List.rev followed, tree) with
          | ( `Assoc [ ("job", `Int number); ("finished", `String "the job used up its tokens, 15 past its quota"); ("over", `Int 15) ] :: _,
              [ `Assoc fields ] )
            when number = Job.number root && List.assoc_opt "over" fields = Some (`Int 15) ->
              ()
          | _ -> failwith "the overshoot of a job did not reach an attached client" );
      ( "a call beyond the manifest is refused before any layer, and ceilings meet",
        fun () ->
          let program = Interp.load ~budget:(Total 1) [] in
          let class_of (tool : Value.tool) : Value.class_ =
            match tool with
            | Call { name; _ } when String.ends_with ~suffix:".get" name || String.starts_with ~prefix:"listen." name -> Pure
            | Read _ | Grep _ -> Pure
            | Write _ | Edit _ -> Staged
            | Shell _ -> Contained
            | _ -> Irreversible { question = "may it?"; declined = V_string "no" }
          in
          let grant =
            QCheck2.Gen.oneof_list
              Handler.Ceiling.
                [
                  Module { name = "jira"; access = Reads };
                  Module { name = "jira"; access = Acts };
                  Module { name = "listen"; access = Reads };
                  Module { name = "slack"; access = Acts };
                  Call "jira.post";
                  Call "slack.get";
                  Call "listen.teaide.view";
                  Files Reads;
                  Files Acts;
                  Commands;
                ]
          in
          let tool =
            QCheck2.Gen.oneof_list
              Value.
                [
                  Call { name = "jira.get"; argument = V_unit };
                  Call { name = "jira.post"; argument = V_unit };
                  Call { name = "jirax.get"; argument = V_unit };
                  Call { name = "slack.get"; argument = V_unit };
                  Call { name = "slack.send"; argument = V_unit };
                  Call { name = "listen.teaide.view"; argument = V_unit };
                  Call { name = "listen.other"; argument = V_unit };
                  Call { name = "fetch.get"; argument = V_unit };
                  Read "a.txt";
                  Grep { pattern = "."; glob = "*" };
                  Write { path = "a.txt"; content = "x" };
                  Edit { path = "a.txt"; old = "a"; new_ = "b" };
                  Shell "ls";
                ]
          in
          let granted grants (tool : Value.tool) =
            List.exists
              (fun (grant : Handler.Ceiling.grant) ->
                match (grant, tool) with
                | Call named, Call { name; _ } -> name = named
                | Module { name = prefix; access }, Call { name; _ } ->
                    String.starts_with ~prefix:(prefix ^ ".") name
                    && (access = Acts || class_of tool = Pure)
                | Files _, (Read _ | Grep _) -> true
                | Files Acts, (Write _ | Edit _) -> true
                | Commands, Shell _ -> true
                | _ -> false)
              grants
          in
          property "a call beyond the manifest is refused before any layer, and ceilings meet" ~count:1000
            QCheck2.Gen.(triple (list_size (int_bound 4) grant) (list_size (int_bound 4) grant) tool)
            (fun (outer, inner, tool) ->
              let asked = ref 0 and performed = ref 0 in
              let handler =
                Handler.ceiled outer ~class_of
                  (Handler.ceiled inner ~class_of
                     (Handler.booted Handler.Boot.standard ~class_of
                        ~rules:(fun _ _ -> Handler.Allow)
                        ~person:(fun _ ->
                          incr asked;
                          Lwt.return Device.Agrees)
                        ~journal:Fun.id
                        {
                          Handler.perform =
                            (fun _ _ () ->
                              incr performed;
                              Lwt.return (Handler.Performed (Ok Value.V_unit, ())));
                        }))
              in
              let outcome, () =
                Lwt_main.run (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty) handler program () (Tool tool))
              in
              match (granted outer tool && granted inner tool, outcome, !performed, !asked) with
              | true, Finished (Ok _), 1, asked -> asked = (match class_of tool with Irreversible _ -> 1 | _ -> 0)
              | false, Finished (Ok (V_list [])), 0, 0 -> (match tool with Grep _ -> true | _ -> false)
              | false, Finished (Ok (V_record _)), 0, 0 -> (match tool with Shell _ -> true | _ -> false)
              | false, Finished (Error (`Failed _)), 0, 0 -> true
              | _ -> false) );
    ]
  in
  let broken =
    List.filter_map
      (fun (name, check) ->
        match check () with
        | () -> None
        | exception QCheck2.Test.Test_fail (_, counterexamples) ->
            Some (name ^ ": counterexample " ^ String.concat "; " counterexamples)
        | exception QCheck2.Test.Test_error (_, counterexample, problem, _) ->
            Some (name ^ ": " ^ counterexample ^ " raised " ^ Printexc.to_string problem))
      (checks @ more)
  in
  let legacy run seed =
    let rand = Random.State.make [| seed |] in
    let pick items = List.nth items (Random.State.int rand (List.length items)) in
    let some items = List.filter (fun _ -> Random.State.bool rand) items in
    let files = [ "a.txt"; "lib/b.ml"; "lib/c.ml"; "docs/d.md" ] in
    let root = Filename.temp_dir "teagent-legacy" "" in
    List.iter (fun directory -> Sys.mkdir (Filename.concat root directory) 0o755) [ "lib"; "docs" ];
    List.iter
      (fun (file, text) ->
        Out_channel.with_open_text (Filename.concat root file) (fun channel -> Out_channel.output_string channel text))
      [ ("a.txt", "hello x\n"); ("lib/b.ml", "let x = 1\n"); ("lib/c.ml", "let y = x\n"); ("docs/d.md", "# x\n") ];
    let os =
      List.fold_left
        (fun os _ ->
          match Random.State.int rand 4 with
          | 0 -> Os.only (some (List.map snd Os.calls)) os
          | 1 ->
              let chosen = some [ "a.txt"; "lib"; "lib/c.ml"; "docs" ] in
              Os.mounting
                (List.map
                   (fun file -> (Result.get_ok (Tools.Path.of_string file), pick Tools.[ Hidden; Readonly; Scratch ]))
                   chosen)
                os
          | 2 -> Os.reading (some [ "/usr"; "/opt"; "/tmp/x" ]) os
          | _ -> Os.reaching (some [ "example.com"; "a.crates.io"; "other.org" ]) os)
        (Os.granted root ~net:[ "example.com"; "*.crates.io" ])
        (List.init (Random.State.int rand 5) Fun.id)
    in
    let step () =
      let kind = Random.State.int rand 4 in
      let file = pick files in
      match kind with
      | 0 -> "read \"" ^ file ^ "\""
      | 1 -> "write \"" ^ file ^ "\" \"new x\\n\" |> map (\\_ -> \"wrote\")"
      | 2 -> "edit { path = \"" ^ file ^ "\", old = \"x\", new = \"z\" } |> map (\\_ -> \"edited\")"
      | _ -> "grep { pattern = \"x\", glob = \"**/*\" } |> map (\\found -> String.join \",\" (List.map .path found))"
    in
    let steps = List.init (1 + Random.State.int rand 5) (fun _ -> step ()) in
    let source =
      "module Main exposing (main)\n\nimport Agent exposing (..)\n\n\n\
       shown : IoErr -> String\nshown problem =\n    case problem of\n        NotFound path ->\n            \"not found \" ++ path\n\n\
      \        Denied path ->\n            \"denied \" ++ path\n\n        Conflict path ->\n            \"conflict \" ++ path\n\n\n\
       main : Task IoErr String\nmain =\n    succeed \"\"\n"
      ^ String.concat ""
          (List.map
             (fun step ->
               "        |> andThen (\\done -> (" ^ step
               ^ ") |> onError (\\problem -> succeed (shown problem)) |> map (\\got -> done ++ \"|\" ++ got))\n")
             steps)
    in
    let outcome =
      match Run.compiled (Os.table os) source with
      | Error report -> "refused " ^ Digest.to_hex (Digest.string report)
      | Ok program -> (
          match Lwt_main.run (run program (Handler.staged (Os.workspace os) Handler.Open)) with
          | Ok (Run.Finished (Ok value), overlay) ->
              Value.to_elm value ^ " changes "
              ^ String.concat ";"
                  (List.map
                     (fun (change : Tools.change) ->
                       (change.path :> string) ^ "=" ^ String.escaped (Option.value ~default:"-" change.after))
                     (Handler.Overlay.changes overlay))
          | Ok _ | Error _ -> "other")
    in
    (os, Digest.to_hex (Digest.string (Lang.Calls.source (Os.table os))), outcome)
  in
  let unchanged =
    List.filter_map
      (fun line ->
        match String.split_on_char ' ' line with
        | seed :: image :: digest :: rest -> (
            let os, now, outcome =
              legacy
                (fun program handler ->
                  Run.run program ~fuel:Run.unmetered ~space:max_int ~seen:[] handler ~settle:(fun _ -> Lwt.return (Ok ())))
                (int_of_string seed)
            in
            match (Os.replays ~abi:2 ~image os, String.equal now digest, String.equal outcome (String.concat " " rest)) with
            | Ok _, true, true -> None
            | _ -> Some ("legacy: the call-list OS of seed " ^ seed ^ " no longer behaves as before"))
        | _ -> Some "legacy: a golden line is malformed")
      (In_channel.with_open_text "legacy.golden" In_channel.input_lines)
  in
  let reference =
    match
      ( List.filter_map
          (fun (event : Driver.event) ->
            match event with
            | Performed { tool; result = Ok _; _ } -> (
                match Value.tool_to_json tool with `Assoc [ (name, _) ] -> Some name | _ -> None)
            | _ -> None)
          whole,
        List.rev whole )
    with
    | [ "read"; "enter"; "write"; "leave"; "merge"; "grep" ], Answered "Done." :: _ -> []
    | _ -> [ "kernel: the session the properties kill does not run to its answer" ]
  in
  match failures @ broken @ reference @ unchanged with
  | [] -> print_endline "kernel: ok"
  | problems ->
      prerr_endline (String.concat "\n" problems);
      exit 1

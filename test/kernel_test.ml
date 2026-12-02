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
          (Run.run run ~fuel:Run.unmetered ~seen:[]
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
  let unlimited os = Job.root ~clock:(fun _ -> fst (Lwt.wait ())) os Job.Quota.unlimited in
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
  let property ?(count = 300) name generator check =
    QCheck2.Test.check_exn ~rand:(Random.State.make [| 7 |]) (QCheck2.Test.make ~count ~name generator check)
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
               (program "()" "writeIn (duplicate (\\r -> { read = r.read }) layer) \"w.elm\" \"x\"") )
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
         let root = Job.root ~clock:(fun _ -> alarm) os (quota 100) in
         let child = Result.get_ok (Job.child root os (quota 1000)) in
         let grandchild = Result.get_ok (Job.child child os (quota 1000)) in
         let sibling = Result.get_ok (Job.child root os (quota 1000)) in
         let capped = Job.left grandchild Steps in
         Job.charge grandchild Steps 60;
         let shared = Job.left sibling Steps in
         Job.charge sibling Steps 50;
         let spent = (Lwt.state (Job.ended grandchild), Lwt.state (Job.ended child)) in
         let late = Job.child child os (quota 1) in
         let timed = Job.root ~clock:(fun _ -> alarm) os (quota 100) in
         Lwt.wakeup ring ();
         match (capped, shared, spent, late, Lwt.state (Job.ended timed), Job.Quota.of_limits ~steps:(-1) ~tokens:0 ~seconds:0 ~shells:0) with
         | 100, 40, (Return (Spent Steps), Return (Spent Steps)), Error _, Return Overtime, Error _ -> None
         | _ -> Some "jobs: quotas did not narrow, did not add up the tree, or did not end the subtree");
        (let os = Result.get_ok (handed (fresh ())) in
         let job = Job.root ~clock:(fun _ -> fst (Lwt.wait ())) os (Result.get_ok (Job.Quota.of_limits ~steps:max_int ~tokens:15 ~seconds:60 ~shells:5)) in
         let report, events = within job (world os) in
         match (report.ending, List.rev (logged events)) with
         | Error (Killed "the job used up its tokens"), Killed _ :: Ran _ :: _ when settled report events -> None
         | _ -> Some "jobs: a session past its tokens was not killed after its second reply");
        (let os = Result.get_ok (handed (fresh ())) in
         let job = Job.root ~clock:(fun _ -> fst (Lwt.wait ())) os (Result.get_ok (Job.Quota.of_limits ~steps:50 ~tokens:max_int ~seconds:60 ~shells:5)) in
         match within job (world os) with
         | { ending = Error (Killed "the job used up its steps"); _ }, _ -> None
         | _ -> Some "jobs: a session past its steps was not killed");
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
      ]
  in
  let checks =
    [
      ( "duplicate and derived only narrow",
        fun () ->
          property "duplicate and derived only narrow"
            QCheck2.Gen.(triple any_handle (list_size (int_bound 4) rights) any_handle)
            (fun (original, cuts, other) ->
              let subset (small : Kernel.Handle.t) (large : Kernel.Handle.t) =
                List.for_all (fun right -> List.mem right large.rights) small.rights
              in
              let narrowed =
                List.fold_left
                  (fun (ok, current) kept ->
                    let next = Kernel.Handle.duplicate kept current in
                    (ok && subset next current && List.for_all (fun right -> List.mem right kept) next.rights, next))
                  (true, original) cuts
              in
              fst narrowed && subset (snd narrowed) original
              && Result.fold ~error:(fun _ -> true)
                   ~ok:(fun (derived : Kernel.Handle.t) -> subset derived original)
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
              let table = Kernel.Table.of_named (List.mapi (fun index handle -> ("h" ^ string_of_int index, handle)) handles) in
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
                  (Handler.interpret table counting
                     (Interp.load ~budget:(Total 1000) [])
                     ()
                     (Held { handle = number; presented; tool }))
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
                       (Handler.interpret table staged program overlay
                          (Held { handle = number; presented = [ Read; Write ]; tool })))
                with
                | Finished result -> denied result
                | Stopped _ | Reached _ -> false
              in
              let parent = entered outer Handler.Overlay.empty in
              (not (refused parent)) || refused (entered inner parent)) );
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
              && Result.is_ok (Job.child (unlimited base) narrowed Job.Quota.unlimited)) );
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
  let more =
    [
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
                  Run.run program ~fuel:Run.unmetered ~seen:[] handler ~settle:(fun _ -> Lwt.return (Ok ())))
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

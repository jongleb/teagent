let () =
  let root = Filename.temp_dir "teagent-kernel-bench" "" in
  Sys.mkdir (Filename.concat root "layers") 0o755;
  List.iter
    (fun file -> Out_channel.with_open_text (Filename.concat root file) (fun channel -> output_string channel "hello\n"))
    [ "a.txt"; "layers/a.txt" ];
  let outside = Filename.temp_dir "teagent-kernel-bench-root" "" in
  Out_channel.with_open_text (Filename.concat outside "a.txt") (fun channel -> output_string channel "hello\n");
  let widgets = Result.get_ok (Tools.rooted (Tools.at root) ~name:"widgets" outside) in
  let table =
    Kernel.Table.of_named ~bound:[ "widgets" ]
      [
        ("project", Kernel.Handle.granted Project [ Read; Write ]);
        ("layers", Kernel.Handle.granted (Under (Result.get_ok (Tools.Path.of_string "layers"))) [ Read; Write ]);
        ("widgets", Kernel.Handle.granted (Under (Tools.Root.path widgets)) [ Read; Write ]);
        ( "outbox",
          Kernel.Handle.granted (End { channel = Hosted { name = "bench"; protocol = "String" }; side = First }) [ Send ] );
        ( "inbox",
          Kernel.Handle.granted (End { channel = Hosted { name = "bench"; protocol = "String" }; side = Second }) [ Receive ] );
      ]
  in
  let program = Interp.load ~budget:(Total 1000) [] in
  let answering =
    { Handler.perform = (fun _ _ () -> Lwt.return (Handler.Performed (Ok (Value.V_string "hello\n"), ()))) }
  in
  let channelled = Handler.channelled (Kernel.Channels.make ()) answering in
  let rights = Value.V_record [ ("read", Value.V_constr { constructor = { module_name = "Agent"; name = "Read" }; arguments = [] }) ] in
  let staged = Handler.staged (Tools.binding [ widgets ] (Tools.at root)) Handler.Open in
  let timed handler state task =
    let batch = 1000 in
    let samples =
      List.init 200 (fun _ ->
          let started = Unix.gettimeofday () in
          for _ = 1 to batch do
            ignore (Lwt_main.run (Handler.interpret (Kernel.Process.of_table table) handler program state task))
          done;
          (Unix.gettimeofday () -. started) *. 1e6 /. Float.of_int batch)
    in
    let sorted = Array.of_list (List.sort Float.compare samples) in
    (sorted.(Array.length sorted / 2), sorted.(Array.length sorted * 99 / 100))
  in
  let rows =
    List.map
      (fun (name, timing) -> (name, timing ()))
    [
      ("dispatch, ambient", fun () -> timed answering () (Value.Tool (Read "a.txt")));
      ("dispatch, project handle", fun () -> timed answering () (Value.Held { handle = 1; presented = [ Read ]; asked = Acting (Read "a.txt") }));
      ("dispatch, directory handle", fun () -> timed answering () (Value.Held { handle = 2; presented = [ Read ]; asked = Acting (Read "a.txt") }));
      ("dispatch, root handle", fun () -> timed answering () (Value.Held { handle = 3; presented = [ Read ]; asked = Acting (Read "a.txt") }));
      ("dispatch, refused", fun () -> timed answering () (Value.Held { handle = 2; presented = [ Read ]; asked = Acting (Write { path = "a.txt"; content = "x" }) }));
      ("kernel, duplicate", fun () -> timed answering () (Value.Held { handle = 2; presented = [ Read ]; asked = Duplicating { kept = [ Read ]; record = rights } }));
      ("kernel, channel", fun () -> timed channelled () Value.Opened);
      ("kernel, send", fun () -> timed channelled () (Value.Held { handle = 4; presented = [ Send ]; asked = Sending (V_string "hi") }));
      ("kernel, receive", fun () -> timed channelled () (Value.Held { handle = 5; presented = [ Receive ]; asked = Receiving }));
      ("staged read, ambient", fun () -> timed staged Handler.Overlay.empty (Value.Tool (Read "layers/a.txt")));
      ("staged read, directory handle", fun () -> timed staged Handler.Overlay.empty (Value.Held { handle = 2; presented = [ Read ]; asked = Acting (Read "a.txt") }));
      ("staged read, root handle", fun () -> timed staged Handler.Overlay.empty (Value.Held { handle = 3; presented = [ Read ]; asked = Acting (Read "a.txt") }));
    ]
  in
  List.iter (fun (name, (median, tail)) -> Printf.printf "%-32s median %7.3f us   p99 %7.3f us\n" name median tail) rows;
  let median name = fst (List.assoc name rows) in
  Printf.printf "\noverhead of a handle-checked call at the median: %.3f us (dispatch), %.3f us (staged read); target under 50 us\n"
    (median "dispatch, directory handle" -. median "dispatch, ambient")
    (median "staged read, directory handle" -. median "staged read, ambient");
  Printf.printf "slowest kernel call at the median: %.3f us; target under 50 us\n"
    (List.fold_left max 0. (List.map median [ "kernel, duplicate"; "kernel, channel"; "kernel, send"; "kernel, receive" ]))

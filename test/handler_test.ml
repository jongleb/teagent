let () =
  let workspaces = ref [] in
  let fresh () =
    let workspace = Filename.temp_dir "teagent" "" in
    workspaces := workspace :: !workspaces;
    let placed path content =
      let rec made directory =
        if not (Sys.file_exists directory) then (
          made (Filename.dirname directory);
          Sys.mkdir directory 0o755)
      in
      let file = Filename.concat workspace path in
      made (Filename.dirname file);
      Out_channel.with_open_text file (fun channel ->
          Out_channel.output_string channel content)
    in
    placed "lib/a.ml" "let x = Foo.bar 1\n";
    placed "lib/b.ml" "let y = Foo.bar 2\n";
    placed "lib/c.ml" "let z = 3\n";
    placed "_build/default/lib/a.ml" "let x = Foo.bar 1\n";
    placed "twice.txt" "x and x\n";
    workspace
  in
  let contents workspace path =
    In_channel.with_open_text (Filename.concat workspace path) In_channel.input_all
  in
  let rename =
    In_channel.with_open_text "../bench/programs/01_rename.elm" In_channel.input_all
  in
  let started source =
    Result.bind
      (Result.map_error (fun report -> `Lang report) (Lang.compile Lang.Calls.all source))
      (fun modules ->
        let program = Interp.load ~budget:(Total 1_000_000) modules in
        Result.map (fun task -> (program, task)) (Interp.main program))
  in
  let explained name = function
    | `Lang report -> Some (name ^ ": refused\n" ^ report)
    | `Failed _ -> Some (name ^ ": the program failed")
    | `Interp (Interp.Stuck reason) -> Some (name ^ ": stuck, " ^ reason)
    | `Interp (Interp.Crashed reason) -> Some (name ^ ": crashed, " ^ reason)
    | `Interp Interp.Budget_exhausted -> Some (name ^ ": out of budget")
    | `Interp (Interp.Too_large reason) -> Some (name ^ ": too large, " ^ reason)
    | `Exhausted -> Some (name ^ ": out of tool calls")
  in
  let finished name check = function
    | Handler.Finished (Ok value) -> check value
    | Handler.Finished (Error error) -> explained name error
    | Handler.Stopped _ -> Some (name ^ ": stopped early")
    | Handler.Reached _ -> Some (name ^ ": reached a hole")
  in
  let heard = ref "" in
  let judging_port =
    let socket = Lwt_unix.socket PF_INET SOCK_STREAM 0 in
    Lwt_main.run (Lwt_unix.bind socket (ADDR_INET (Unix.inet_addr_loopback, 0)));
    Lwt_unix.listen socket 8;
    let rec accepted () =
      Lwt.bind (Lwt_unix.accept socket) (fun (client, _) ->
          let input = Lwt_io.of_fd ~mode:Input client and output = Lwt_io.of_fd ~mode:Output client in
          let rec headers length =
            Lwt.bind (Lwt_io.read_line input) (fun line ->
                match String.split_on_char ':' (String.lowercase_ascii (String.trim line)) with
                | [ "" ] -> Lwt.return length
                | [ "content-length"; value ] -> headers (int_of_string (String.trim value))
                | _ -> headers length)
          in
          Lwt.async (fun () ->
              Lwt.bind (Lwt_io.read_line input) (fun _ ->
                  Lwt.bind (headers 0) (fun length ->
                      Lwt.bind (Lwt_io.read ~count:length input) (fun body ->
                          heard := body;
                          let reply =
                            Yojson.Safe.to_string
                              (`Assoc
                                [
                                  ( "choices",
                                    `List
                                      [
                                        `Assoc
                                          [
                                            ( "message",
                                              `Assoc
                                                [
                                                  ( "content",
                                                    `String
                                                      (match Str.string_match (Str.regexp ".*4111") body 0 with
                                                      | true -> " Security\n"
                                                      | false -> "maybe") );
                                                ] );
                                          ];
                                      ] );
                                ])
                          in
                          Lwt.bind
                            (Lwt_io.write output
                               (Printf.sprintf
                                  "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
                                  (String.length reply) reply))
                            (fun () -> Lwt.bind (Lwt_io.flush output) (fun () -> Lwt_unix.close client))))));
          accepted ())
    in
    Lwt.async accepted;
    match Lwt_unix.getsockname socket with ADDR_INET (_, port) -> port | ADDR_UNIX _ -> 0
  in
  let failures =
    List.filter_map Fun.id
      [
        (let asked =
           Lwt_main.run
             (Llm.answered ~limit:Llm.longest
                (Llm.Openai_compatible { url = Printf.sprintf "http://127.0.0.1:%d/v1" judging_port; key = None; model = "stub" })
                ~system:"Look."
                [ { role = User; parts = [ Text "What is on it?"; Image { media = "image/png"; data = "iVBORw0K" } ] } ])
         in
         match (asked, Yojson.Safe.from_string !heard) with
         | Ok _, json -> (
             match Yojson.Safe.Util.(member "messages" json |> to_list) with
             | [ _; user ] -> (
                 match Yojson.Safe.Util.member "content" user with
                 | `List
                     [
                       `Assoc [ ("type", `String "text"); ("text", `String "What is on it?") ];
                       `Assoc
                         [
                           ("type", `String "image_url");
                           ("image_url", `Assoc [ ("url", `String "data:image/png;base64,iVBORw0K") ]);
                         ];
                     ] ->
                     None
                 | content -> Some ("images: the user message went out as " ^ Yojson.Safe.to_string content))
             | _ -> Some "images: the request has no user message")
         | Error _, _ -> Some "images: the stub did not answer");
        (let workspace = fresh () in
         match
           started
             "module Main exposing (main)\n\n\
              import Agent exposing (..)\n\
              import Model\n\n\n\
              main =\n\
             \    Model.judge \"My card is 4111, still no refund.\" [ \"security\", \"billing\" ]\n\
             \        |> andThen\n\
             \            (\\picked ->\n\
             \                Model.judge \"Something odd.\" [ \"security\", \"billing\" ]\n\
             \                    |> onError\n\
             \                        (\\problem ->\n\
             \                            case problem of\n\
             \                                Model.Unclear reply ->\n\
             \                                    succeed (picked ++ \" / \" ++ reply)\n\n\
             \                                _ ->\n\
             \                                    succeed \"unreachable\"\n\
             \                        )\n\
             \            )\n"
         with
         | Error error -> explained "judge" error
         | Ok (program, task) ->
             let outcome, () =
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty)
                    (Handler.judging
                       (Llm.answered ~limit:Llm.longest
                          (Llm.Openai_compatible
                             { url = Printf.sprintf "http://127.0.0.1:%d/v1" judging_port; key = None; model = "stub" }))
                       (Handler.run (Tools.at workspace)))
                    program () task)
             in
             finished "judge"
               (function
                 | V_string "security / maybe" -> None
                 | value -> Some ("judge: " ^ Value.to_elm value))
               outcome);
        (let workspace = fresh () in
         match started rename with
         | Error error -> explained "run 01_rename" error
         | Ok (program, task) ->
             let outcome, () =
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty) (Handler.run (Tools.at workspace)) program () task)
             in
             finished "run 01_rename"
               (function
                 | V_record [ ("code", V_number _); ("out", V_string _) ] -> (
                     match
                       ( contents workspace "lib/a.ml",
                         contents workspace "lib/b.ml",
                         contents workspace "_build/default/lib/a.ml" )
                     with
                     | "let x = Foo.baz 1\n", "let y = Foo.baz 2\n", "let x = Foo.bar 1\n" ->
                         None
                     | _ -> Some "run 01_rename: the files are not renamed as expected")
                 | _ -> Some "run 01_rename: another result")
               outcome);
        (let workspace = fresh () in
         match
           started
             "module Main exposing (main)\n\n\
              import Agent exposing (..)\n\n\n\
              main =\n\
             \    read \"lib/c.ml\"\n\
             \        |> andThen\n\
             \            (\\text ->\n\
             \                let\n\
             \                    count n =\n\
             \                        if n > 3 then succeed n else count (n + 1)\n\n\
             \                    sumTo acc k =\n\
             \                        if k == 0 then acc else sumTo (acc + k) (k - 1)\n\n\
             \                    fromZero =\n\
             \                        sumTo 0\n\
             \                in\n\
             \                count 0 |> map (\\c -> ( c, fromZero 10, String.length text ))\n\
             \            )\n"
         with
         | Error error -> explained "local recursion" error
         | Ok (program, task) ->
             let outcome, () =
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty) (Handler.run (Tools.at workspace)) program () task)
             in
             finished "local recursion"
               (function
                 | V_tuple [ V_number 4.; V_number 55.; V_number 10. ] -> None
                 | value -> Some ("local recursion: " ^ Value.to_elm value))
               outcome);
        (let workspace = fresh () in
         match
           started
             "module Main exposing (main)\n\n\
              import Agent exposing (..)\n\n\n\
              main =\n\
             \    read \"lib/c.ml\"\n\
             \        |> map (\\text -> List.filter (\\word -> word == String.left 3 text) [ \"let\", \"var\" ])\n"
         with
         | Error error -> explained "filter on read text" error
         | Ok (program, task) ->
             let outcome, () =
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty) (Handler.run (Tools.at workspace)) program () task)
             in
             finished "filter on read text"
               (function
                 | V_list [ V_string "let" ] -> None
                 | value -> Some ("filter on read text: " ^ Value.to_elm value))
               outcome);
        (let workspace = fresh () in
         match
           started
             "module Main exposing (main)\n\n\
              import Agent exposing (..)\n\n\n\
              describe : IoErr -> String\n\
              describe problem =\n\
             \    case problem of\n\
             \        NotFound path ->\n\
             \            \"missing \" ++ path\n\n\
             \        Denied path ->\n\
             \            \"denied \" ++ path\n\n\
             \        Conflict _ ->\n\
             \            \"conflict\"\n\n\n\
              recovered : Task IoErr String -> Task IoErr String\n\
              recovered task =\n\
             \    task |> onError (\\problem -> succeed (describe problem))\n\n\n\
              main : Task IoErr (List String)\n\
              main =\n\
             \    batch\n\
             \        [ recovered (read \"missing.txt\")\n\
             \        , recovered (read \"../outside\")\n\
             \        , recovered (edit { path = \"twice.txt\", old = \"x\", new = \"y\" } |> map (\\_ -> \"edited\"))\n\
             \        , write \"new/dir/file.txt\" \"hello\" |> andThen (\\_ -> read \"new/dir/file.txt\")\n\
             \        , shell \"echo out; echo err 1>&2; exit 3\" |> map (\\r -> String.fromInt r.code ++ \":\" ++ r.out)\n\
             \        ]\n"
         with
         | Error error -> explained "run tools" error
         | Ok (program, task) ->
             let outcome, () =
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty) (Handler.run (Tools.at workspace)) program () task)
             in
             finished "run tools"
               (function
                 | V_list
                     [
                       V_string "missing missing.txt";
                       V_string "denied ../outside";
                       V_string "conflict";
                       V_string "hello";
                       V_string "3:out\nerr\n";
                     ] ->
                     None
                 | _ -> Some "run tools: another result")
               outcome);
        (let workspace = fresh () and outside = Filename.temp_dir "teagent-outside" "" in
         workspaces := outside :: !workspaces;
         Out_channel.with_open_text (Filename.concat outside "secret") (fun channel ->
             Out_channel.output_string channel "key\n");
         Sys.mkdir (Filename.concat workspace ".git") 0o755;
         Unix.symlink (Filename.concat outside "secret") (Filename.concat workspace "key");
         Unix.symlink outside (Filename.concat workspace "out");
         Unix.symlink "lib/c.ml" (Filename.concat workspace "inner");
         Unix.symlink ".git" (Filename.concat workspace "hooks");
         match
           started
             "module Main exposing (main)\n\n\
              import Agent exposing (..)\n\n\n\
              recovered : Task IoErr String -> Task IoErr String\n\
              recovered task =\n\
             \    task\n\
             \        |> onError\n\
             \            (\\problem ->\n\
             \                case problem of\n\
             \                    Denied path ->\n\
             \                        succeed (\"denied \" ++ path)\n\n\
             \                    NotFound path ->\n\
             \                        succeed (\"missing \" ++ path)\n\n\
             \                    Conflict _ ->\n\
             \                        succeed \"conflict\"\n\
             \            )\n\n\n\
              written : Task IoErr () -> Task IoErr String\n\
              written task =\n\
             \    recovered (task |> map (\\_ -> \"written\"))\n\n\n\
              main : Task IoErr (List String)\n\
              main =\n\
             \    batch\n\
             \        [ recovered (read \"key\")\n\
             \        , recovered (read \"inner\")\n\
             \        , written (write \"out/planted.txt\" \"x\")\n\
             \        , written (write \".git/hooks/pre-commit\" \"x\")\n\
             \        , written (write \".Claude/settings.json\" \"{}\")\n\
             \        , written (write \"hooks/config\" \"x\")\n\
             \        ]\n"
         with
         | Error error -> explained "escapes" error
         | Ok (program, task) -> (
             match
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty)
                    (Handler.staged (Tools.at workspace) Handler.Disabled)
                    program Handler.Overlay.empty task)
             with
             | ( Finished
                   (Ok
                      (V_list
                         [
                           V_string "denied key";
                           V_string "let z = 3\n";
                           V_string "denied out/planted.txt";
                           V_string "denied .git/hooks/pre-commit";
                           V_string "denied .Claude/settings.json";
                           V_string "denied hooks/config";
                         ])),
                 _ ) -> (
                 match
                   Result.bind (Tools.Path.of_string "out/planted.txt") (fun path ->
                       Lwt_main.run
                         (Tools.commit (Tools.at workspace)
                            [ { Tools.path; before = None; after = Some "x" } ]))
                 with
                 | Error (`Tools (Tools.Denied _))
                   when not (Sys.file_exists (Filename.concat outside "planted.txt")) ->
                     None
                 | _ -> Some "escapes: a commit wrote through a symlink")
             | Finished (Ok _), _ -> Some "escapes: a path left the workspace or reached its tooling"
             | _ -> Some "escapes: the program did not finish"));
        (let workspace = fresh () and outside = Filename.temp_dir "teagent-outside" "" in
         workspaces := outside :: !workspaces;
         let placed directory path content =
           let file = Filename.concat directory path in
           if not (Sys.file_exists (Filename.dirname file)) then
             Sys.mkdir (Filename.dirname file) 0o755;
           Out_channel.with_open_text file (fun channel ->
               Out_channel.output_string channel content)
         in
         placed workspace "secrets/prod.env" "PROD_VALUE\n";
         placed workspace "vendor/lib.ml" "let v = 1\n";
         placed outside "secret" "OUT_VALUE\n";
         let paths names =
           List.filter_map (fun name -> Result.to_option (Tools.Path.of_string name)) names
         in
         let limited =
           Tools.limited
             {
               mounts =
                 List.map (fun path -> (path, Tools.Hidden)) (paths [ "Secrets" ])
                 @ List.map (fun path -> (path, Tools.Readonly)) (paths [ "vendor" ])
                 @ List.map (fun path -> (path, Tools.Scratch)) (paths [ "tmp" ]);
               reads = Within [];
               seconds = 1800;
               net = [];
               apis = [];
             }
             (Tools.at workspace)
         in
         match
           started
             (Printf.sprintf
                "module Main exposing (main)\n\n\
                 import Agent exposing (..)\n\n\n\
                 main : Task IoErr (List String)\n\
                 main =\n\
                \    batch\n\
                \        [ read \"secrets/prod.env\" |> onError (\\_ -> succeed \"denied\")\n\
                \        , write \"vendor/lib.ml\" \"x\" |> map (\\_ -> \"staged\") |> onError (\\_ -> succeed \"refused\")\n\
                \        , write \"tmp/notes.txt\" \"NOTE_VALUE\" |> andThen (\\_ -> read \"tmp/notes.txt\")\n\
                \        , shell \"cat secrets/prod.env; cat %s/secrets/prod.env; cat %s/secret; wc -l lib/c.ml; cat tmp/notes.txt; echo more > tmp/built.txt\" |> map .out\n\
                \        ]\n"
                (Unix.realpath workspace) (Unix.realpath outside))
         with
         | Error error -> explained "limits" error
         | Ok (program, task) -> (
             match
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty)
                    (Handler.staged limited Handler.Contained)
                    program Handler.Overlay.empty task)
             with
             | ( Finished
                   (Ok
                     (V_list
                       [ V_string "denied"; V_string "refused"; V_string "NOTE_VALUE"; V_string out ])),
                 overlay )
               -> (
                 let leaked secret =
                   List.exists
                     (fun at -> String.equal (String.sub out at (String.length secret)) secret)
                     (List.init (max 0 (String.length out - String.length secret + 1)) Fun.id)
                 in
                 match
                   ( leaked "PROD_VALUE",
                     leaked "OUT_VALUE",
                     leaked "1 lib/c.ml" && leaked "NOTE_VALUE",
                     Handler.Overlay.changes overlay,
                     match Tools.Path.of_string "tmp/notes.txt" with
                     | Ok path -> Lwt_main.run (Tools.write limited path "x")
                     | Error _ as failure -> failure )
                 with
                 | false, false, true, [], Error (`Tools (Tools.Denied _))
                   when String.equal (contents workspace "vendor/lib.ml") "let v = 1\n"
                        && not (Sys.file_exists (Filename.concat workspace "tmp")) ->
                     None
                 | _ -> Some ("limits: the shell or a commit went past the profile\n" ^ out))
             | _ -> Some "limits: another result"));
        (let workspace = fresh () in
         let listening = Lwt_unix.socket PF_INET SOCK_STREAM 0 in
         Lwt_main.run (Lwt_unix.bind listening (ADDR_INET (Unix.inet_addr_loopback, 0)));
         Lwt_unix.listen listening 16;
         let port =
           match Lwt_unix.getsockname listening with ADDR_INET (_, port) -> port | ADDR_UNIX _ -> 0
         in
         let rec served () =
           Lwt.bind (Lwt_unix.accept listening) (fun (client, _) ->
               let input = Lwt_io.of_fd ~mode:Lwt_io.Input client
               and output = Lwt_io.of_fd ~mode:Lwt_io.Output client in
               let rec skipped () =
                 Lwt.bind (Lwt_io.read_line input) (fun line ->
                     match String.trim line with "" -> Lwt.return_unit | _ -> skipped ())
               in
               Lwt.async (fun () ->
                   Lwt.catch
                     (fun () ->
                       Lwt.bind (skipped ()) (fun () ->
                           Lwt.bind
                             (Lwt_io.write output
                                "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello")
                             (fun () -> Lwt_io.close output)))
                     (fun _ -> Lwt.return_unit));
               served ())
         in
         Lwt.async (fun () -> Lwt.catch served (fun _ -> Lwt.return_unit));
         let limited =
           Tools.limited
             { mounts = []; reads = Anywhere; net = [ "127.0.0.1" ]; seconds = 1800; apis = [] }
             (Tools.at workspace)
         in
         match
           started
             (Printf.sprintf
                "module Main exposing (main)\n\n\
                 import Agent exposing (..)\n\n\n\
                 main : Task IoErr String\n\
                 main =\n\
                \    shell \"curl -s -m 5 -x $HTTP_PROXY http://127.0.0.1:%d/; echo; curl -s -m 5 -p -x $HTTP_PROXY http://127.0.0.1:%d/; echo; curl -s -m 5 -o /dev/null -w 'code %%{http_code}' -x $HTTP_PROXY http://localhost:%d/; echo; curl -s -m 3 --noproxy '*' http://127.0.0.1:%d/ || echo direct-failed\" |> map .out\n"
                port port port port)
         with
         | Error error -> explained "net" error
         | Ok (program, task) -> (
             match
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty)
                    (Handler.staged limited Handler.Contained)
                    program Handler.Overlay.empty task)
             with
             | Finished (Ok (V_string out)), _ -> (
                 match String.split_on_char '\n' out with
                 | "hello" :: "hello" :: "code 403" :: "direct-failed" :: _ :: note :: _
                   when String.equal note
                          (Printf.sprintf
                             "teagent: blocked connections to localhost:%d, which the profile's net \
                              does not list"
                             port) ->
                     None
                 | _ -> Some ("net: the proxy let through or blocked the wrong thing\n" ^ out))
             | _ -> Some "net: another result"));
        (let limited =
           Tools.limited
             { mounts = []; reads = Anywhere; net = [ "127.0.0.1" ]; seconds = 60; apis = [] }
             (Tools.at (fresh ()))
         in
         let rec churned () =
           let reading, writing = Lwt_unix.pipe ~cloexec:true () in
           let received = Lwt_unix.read reading (Bytes.create 1) 0 1 in
           Lwt.bind (Lwt_unix.sleep 0.001) (fun () ->
               Lwt.bind (Lwt_unix.write_string writing "x" 0 1) (fun _ ->
                   Lwt.bind received (fun _ ->
                       Lwt.bind (Lwt_unix.close reading) (fun () ->
                           Lwt.bind (Lwt_unix.close writing) churned))))
         in
         let ran =
           Lwt_main.run
             (Lwt.pick
                [
                  churned ();
                  Lwt.map List.concat
                    (Lwt_list.map_p
                       (fun _ ->
                         Lwt_list.map_s
                           (fun _ -> Lwt.map (fun (ran, _, _) -> ran) (Tools.contained limited [] "echo ran"))
                           (List.init 8 Fun.id))
                       (List.init 4 Fun.id));
                ])
         in
         match List.filter (fun ran -> ran <> { Tools.out = "ran\n"; code = 0 }) ran with
         | [] -> None
         | { out; code } :: _ -> Some (Printf.sprintf "net many times: exited with %d\n%s" code out));
        (let workspace = fresh () in
         match started rename with
         | Error error -> explained "staged 01_rename" error
         | Ok (program, task) -> (
             let staged = Handler.staged (Tools.at workspace) Handler.Open in
             match
               Lwt_main.run (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty) staged program Handler.Overlay.empty task)
             with
             | Stopped (Tool (Shell "dune test") as rest), overlay -> (
                 match
                   ( contents workspace "lib/a.ml",
                     Handler.Overlay.diff (Handler.Overlay.changes overlay),
                     Lwt_main.run
                       (Tools.commit (Tools.at workspace) (Handler.Overlay.changes overlay)) )
                 with
                 | ( "let x = Foo.bar 1\n",
                     "--- a/lib/a.ml\n\
                      +++ b/lib/a.ml\n\
                      @@ -1,1 +1,1 @@\n\
                      -let x = Foo.bar 1\n\
                      +let x = Foo.baz 1\n\
                      --- a/lib/b.ml\n\
                      +++ b/lib/b.ml\n\
                      @@ -1,1 +1,1 @@\n\
                      -let y = Foo.bar 2\n\
                      +let y = Foo.baz 2\n",
                     Ok () ) -> (
                     match
                       ( contents workspace "lib/a.ml",
                         Lwt_main.run
                           (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty) staged program Handler.Overlay.empty rest) )
                     with
                     | "let x = Foo.baz 1\n", (outcome, _) ->
                         finished "staged 01_rename"
                           (function
                             | V_record [ ("code", V_number _); ("out", V_string _) ] -> None
                             | _ -> Some "staged 01_rename: another result after commit")
                           outcome
                     | _, _ -> Some "staged 01_rename: the commit did not reach the disk")
                 | _, diff, _ ->
                     Some ("staged 01_rename: the disk, the diff or the commit is wrong\n" ^ diff))
             | Stopped _, _ -> Some "staged 01_rename: stopped at another tool"
             | Finished _, _ -> Some "staged 01_rename: ran the shell over staged edits"
             | Reached _, _ -> Some "staged 01_rename: reached a hole"));
        (let workspace = fresh () in
         match
           started
             "module Main exposing (main)\n\n\
              import Agent exposing (..)\n\n\n\
              main : Task IoErr (List String)\n\
              main =\n\
             \    write \"notes.txt\" \"TODO new\"\n\
             \        |> andThen (\\_ -> edit { path = \"lib/c.ml\", old = \"3\", new = \"4 (* TODO *)\" })\n\
             \        |> andThen (\\_ -> read \"notes.txt\")\n\
             \        |> andThen (\\text -> grep { pattern = \"TODO\", glob = \"**\" } |> map (\\found -> text :: List.map .path found))\n"
         with
         | Error error -> explained "staged reads" error
         | Ok (program, task) ->
             let outcome, _ =
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty)
                    (Handler.staged (Tools.at workspace) Handler.Open)
                    program Handler.Overlay.empty task)
             in
             finished "staged reads"
               (function
                 | V_list [ V_string "TODO new"; V_string "lib/c.ml"; V_string "notes.txt" ]
                   -> (
                     match
                       ( Sys.file_exists (Filename.concat workspace "notes.txt"),
                         contents workspace "lib/c.ml" )
                     with
                     | false, "let z = 3\n" -> None
                     | _, _ -> Some "staged reads: the disk changed before a commit")
                 | _ -> Some "staged reads: reads or grep miss the staged files")
               outcome);
        (let workspace = fresh () in
         match started rename with
         | Error error -> explained "conflict" error
         | Ok (program, task) -> (
             match
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty)
                    (Handler.staged (Tools.at workspace) Handler.Open)
                    program Handler.Overlay.empty task)
             with
             | Stopped _, overlay -> (
                 Out_channel.with_open_text (Filename.concat workspace "lib/b.ml")
                   (fun channel -> Out_channel.output_string channel "changed meanwhile\n");
                 match
                   ( Lwt_main.run
                       (Tools.commit (Tools.at workspace) (Handler.Overlay.changes overlay)),
                     contents workspace "lib/a.ml" )
                 with
                 | Error (`Tools (Tools.Conflict reason)), "let x = Foo.bar 1\n"
                   when String.ends_with ~suffix:"lib/b.ml" reason ->
                     None
                 | _ -> Some "conflict: a stale commit was not refused whole")
             | Finished _, _ | Reached _, _ -> Some "conflict: the program did not stop"));
        (let workspace = fresh () in
         match
           started
             "module Main exposing (main)\n\n\
              import Agent exposing (..)\n\n\n\
              main : Task Never Int\n\
              main =\n\
             \    shell \"touch marker\" |> map .code\n"
         with
         | Error error -> explained "no shell" error
         | Ok (program, task) -> (
             match
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty)
                    (Handler.staged (Tools.at workspace) Handler.Disabled)
                    program Handler.Overlay.empty task)
             with
             | Finished (Ok (V_number 126.)), _
               when not (Sys.file_exists (Filename.concat workspace "marker")) ->
                 None
             | _ -> Some "no shell: the command ran or the program saw another code"));
        (let workspace = fresh () in
         let quick =
           Tools.limited { mounts = []; reads = Anywhere; net = []; seconds = 2; apis = [] } (Tools.at workspace)
         in
         let started_at = Unix.gettimeofday () in
         let contained, _, _ =
           Lwt_main.run
             (Tools.contained quick [] "ulimit -t; ulimit -f; ulimit -u 2>/dev/null || ulimit -p; sleep 20; echo late")
         in
         let opened = Lwt_main.run (Tools.shell quick "sleep 20; echo late") in
         let took = Unix.gettimeofday () -. started_at in
         match (String.split_on_char '\n' contained.out, opened.out) with
         | "2" :: "8388608" :: processes :: stopped :: _, opened
           when took < 15.
                && Option.is_some (int_of_string_opt processes)
                && String.starts_with ~prefix:"teagent: the command ran out of its 2 seconds" stopped
                && String.starts_with ~prefix:"teagent: the command ran out of its 2 seconds" opened ->
             None
         | _ ->
             Some
               (Printf.sprintf "limits: a command ran past its time or without limits (%.0fs):\n%s\n%s"
                  took contained.out opened.out));
        (let flows body =
           let seen = ref [] in
           let watching =
             {
               Handler.perform =
                 (fun (tool : Value.tool) sources () ->
                   seen := (tool, sources) :: !seen;
                   Lwt.return
                     (Handler.Performed
                        ( (match tool with
                          | Shell _ -> Ok (Value.V_record [ ("code", V_number 0.); ("out", V_string "out") ])
                          | Call _ -> Ok (Value.V_record [ ("body", V_string ""); ("status", V_number 200.) ])
                          | _ -> Ok (Value.V_string "secret")),
                          () )));
             }
           in
           match
             started
               ("module Main exposing (main)\n\n\
                 import Agent exposing (..)\n\
                 import Fetch\n\n\n\
                 main : Task Fetch.FetchErr Int\n\
                 main =\n\
                \    read \"a.txt\" |> mapErr (\\_ -> Fetch.Unreachable \"\")\n\
                \        |> andThen (\\t -> " ^ body ^ ")\n\
                \        |> map .status\n")
           with
           | Error _ -> None
           | Ok (program, task) ->
               let _ = Lwt_main.run (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty) watching program () task) in
               List.find_map
                 (fun ((tool : Value.tool), sources) ->
                   match tool with Call _ -> Some sources | _ -> None)
                 !seen
         in
         match
           ( flows "Fetch.get (\"x\" ++ String.toUpper t)",
             flows "let r = { x = t, y = \"c\" } in Fetch.get r.y",
             flows "Fetch.get (String.join \",\" (List.map String.reverse [ t, \"k\" ]))",
             flows "if String.length t > 3 then Fetch.get \"x\" else Fetch.get \"y\"",
             flows "shell \"ls\" |> andThen (\\r -> Fetch.get r.out)",
             flows "Fetch.get (String.toInt t |> Maybe.map (\\_ -> \"x\") |> Maybe.withDefault \"y\")",
             flows "Fetch.get (String.concat (List.filter (\\w -> w == t) [ \"x\", \"y\" ]))",
             flows "Fetch.get (String.join \",\" ([ t ] ++ [ \"k\" ]))",
             flows "Fetch.get (String.fromInt (List.length (String.lines t)))",
             flows "Fetch.get (String.fromInt (List.length (List.reverse [ t, \"k\" ])))",
             flows "case ( t == \"a\", 1 ) of\n                                ( True, _ ) -> Fetch.get \"x\"\n                                _ -> Fetch.get \"y\"\n                    " )
         with
        | ( Some [ File "a.txt" ],
            Some [],
            Some [ File "a.txt" ],
            Some [ File "a.txt" ],
            Some [ Command ],
            Some [ File "a.txt" ],
            Some [ File "a.txt" ],
            Some [ File "a.txt" ],
            Some [ File "a.txt" ],
            Some [],
            Some [ File "a.txt" ] ) ->
            None
        | one, two, three, four, five, six, seven, eight, nine, ten, eleven ->
            let shown =
              Option.fold ~none:"none" ~some:(fun sources ->
                  "["
                  ^ String.concat ","
                      (List.map
                         (function
                           | Value.File path -> path
                           | Search _ -> "search"
                           | Command -> "command"
                           | Child -> "child"
                           | Driver name -> name)
                         sources)
                  ^ "]")
            in
            Some
              ("labels: " ^ String.concat " " (List.map shown [ one; two; three; four; five; six; seven; eight; nine; ten; eleven ])));
        (let workspace = fresh () in
         Out_channel.with_open_text (Filename.concat workspace "mod.py") (fun channel ->
             Out_channel.output_string channel "x = 1\n");
         Sys.mkdir (Filename.concat workspace "gone") 0o755;
         Out_channel.with_open_text (Filename.concat workspace "gone/only.txt") (fun channel ->
             Out_channel.output_string channel "bye\n");
         let ran, written, _ =
           Lwt_main.run
             (Tools.contained (Tools.at workspace) []
                "python3 -c 'import mod' && pwd && printf 'x = 1\\n' > mod.py && rm gone/only.txt")
         in
         let committed = Lwt_main.run (Tools.commit (Tools.at workspace) written) in
         match
           ( List.map (fun (change : Tools.change) -> (change.path :> string)) written,
             String.trim ran.out,
             committed,
             Sys.file_exists (Filename.concat workspace "gone") )
         with
        | [ "gone/only.txt" ], out, Ok (), false when String.equal out (Unix.realpath workspace) || String.equal out workspace ->
            None
        | paths, out, _, left ->
            Some
              (Printf.sprintf "harvest: caches, a no-op rewrite or the sandbox path leaked: [%s] %S%s"
                 (String.concat ", " paths) out (if left then " (empty folder left)" else "")));
        (let workspace = fresh () in
         List.iter
           (fun (path, text) -> Out_channel.with_open_text (Filename.concat workspace path) (fun channel -> Out_channel.output_string channel text))
           [ (".gitignore", "*.exe\nbuild/\n"); ("old.exe", "old\n"); ("kept.exe", "kept\n") ];
         let made = Sys.command (Printf.sprintf "cd %s && git init -q && git add -f kept.exe" (Filename.quote workspace)) in
         let ran, written, notes =
           Lwt_main.run
             (Tools.contained (Tools.at workspace) []
                "printf a > cli.exe && mkdir build && printf b > build/out && printf c > src.ml && printf d > kept.exe && rm old.exe && printf e > .cache && echo done")
         in
         match (made, List.sort compare (List.map (fun (change : Tools.change) -> (change.path :> string)) written), ran.out, Tools.noted notes) with
         | ( 0,
             [ "kept.exe"; "src.ml" ],
             "done\n",
             [
               "Not kept, because names starting with a dot are not part of the project: .cache";
               "Not kept, because git ignores them: build/out, cli.exe, old.exe";
             ] ) ->
             None
         | _, paths, out, notes ->
             Some
               ("harvest: files git ignores were staged, tracked ones dropped, or the notes went into the output: ["
              ^ String.concat ", " paths ^ "] " ^ String.escaped out ^ " / " ^ String.concat " / " notes));
        (match Sys.file_exists "/usr/bin/sandbox-exec" with
         | false -> None
         | true ->
             let workspace = fresh () in
             let probe = Printf.sprintf "teagent-probe-%d.txt" (Unix.getpid ()) in
             let left = Printf.sprintf "/private/tmp/diff.teagent%d" (Unix.getpid ()) in
             let ran, _, _ =
               Lwt_main.run
                 (Tools.contained (Tools.at workspace) []
                    (Printf.sprintf "printf a | diff - /etc/hosts >/dev/null; echo \"diff $?\"; printf x > %s; echo x > /tmp/%s" left probe))
             in
             let holds piece = Str.string_match (Str.regexp (".*" ^ Str.quote piece)) (String.concat " " (String.split_on_char '\n' ran.out)) 0 in
             match
               ( holds "diff 1",
                 holds ("teagent: the sandbox refused writing /private/tmp/" ^ probe),
                 Sys.file_exists left,
                 Sys.file_exists ("/private/tmp/" ^ probe) )
             with
             | true, true, false, false -> None
             | _ -> Some ("contained: diff could not use /tmp, a diff file was left, or a refused write was not named\n" ^ ran.out));
        (let lines pattern text =
           List.map (fun (found : Tools.found) -> found.line) (Tools.search ~pattern ~glob:"**" ~path:"a.py" text)
         in
         let source = "import os\n\ndef parse_config(path):\n    return 1\ndef parse_configs():\n    pass\n" in
         match
           ( lines "^\\s*def\\s+parse_config\\b" source,
             lines "import|return" source,
             lines "(def|pass) " source,
             lines "[\\w]+\\(path\\)" source,
             lines "\\d" "a\nb2\n",
             lines "^" "a\nb\n",
             lines "a\\|b" "a|b\nab\n" )
         with
        | [ 3 ], [ 1; 4 ], [ 3; 5 ], [ 3 ], [ 2 ], [ 1; 2 ], [ 1 ] -> None
        | _ -> Some "grep: a common regular expression did not match as written, or a phantom line came back");
        (match
           Tools.redacted
             "id AKIAIOSFODNN7EXAMPLE and ghp_aBcDeFgHiJkLmNoPqRsTuVwXyZ0123456789ab, \
              sk-ant-api03-abcdefghijklmnopqrstuvwxyz\n\
              -----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXk=\n-----END OPENSSH PRIVATE KEY-----\n\
              keep sk-learn lib/sk-config.ml AKIA_CONFIG"
         with
         | "id [redacted secret] and [redacted secret], [redacted secret]\n[redacted secret]\n\
            keep sk-learn lib/sk-config.ml AKIA_CONFIG" ->
             None
         | other -> Some ("redaction: " ^ other));
        (let workspace = fresh () in
         List.iter
           (fun (name, text) ->
             Out_channel.with_open_text (Filename.concat workspace name) (fun channel ->
                 Out_channel.output_string channel text))
           [ (".env", "TOKEN=hunter2-dotenv\n"); ("lib/.env.local", "TOKEN=hunter2-local\n");
             (".env.example", "TOKEN=\n") ];
         match
           started
             "module Main exposing (main)\n\n\
              import Agent exposing (..)\n\n\n\
              main : Task IoErr String\n\
              main =\n\
             \    read \".env\"\n\
             \        |> onError (\\_ -> succeed \"denied\")\n\
             \        |> andThen (\\first -> read \".env.example\"\n\
             \        |> andThen (\\example -> grep { pattern = \"hunter2\", glob = \"**\" }\n\
             \        |> andThen (\\found -> shell \"cat .env lib/.env.local 2>/dev/null; true\"\n\
             \        |> map (\\ran -> first ++ \"|\" ++ example ++ \"|\" ++ String.fromInt (List.length found) ++ \"|\" ++ ran.out))))\n"
         with
         | Error error -> explained "dotenv" error
         | Ok (program, task) -> (
             match
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty)
                    (Handler.staged (Tools.at workspace) Handler.Contained)
                    program Handler.Overlay.empty task)
             with
             | Finished (Ok (V_string "denied|TOKEN=\n|0|")), _ -> None
             | Finished (Ok value), _ -> Some ("dotenv: a .env file reached the program: " ^ Value.to_elm value)
             | _ -> Some "dotenv: the program did not finish"));
        (let workspace = fresh () in
         Unix.putenv "TEAGENT_PROBE_SECRET" "kept-outside";
         let attempts =
           [
             ("clipboard", "pbpaste");
             ("apple-events", "osascript -e 'tell application \\\"System Events\\\" to get name of first process'");
             ("launchd", "launchctl submit -l teagent.escape -- /usr/bin/true && launchctl remove teagent.escape");
             ( "ssh-agent",
               "nc -U "
               ^ Option.value ~default:"/nonexistent" (Sys.getenv_opt "SSH_AUTH_SOCK")
               ^ " </dev/null" );
             ("docker", "nc -U /var/run/docker.sock </dev/null");
             ("parent", "ps eww -p $PPID | grep -q 'kept-[o]utside'");
             ("dns", "nslookup example.com | grep -q '^Address' && nslookup example.com | tail -2 | grep -q Address");
           ]
         in
         match
           started
             ("module Main exposing (main)\n\n\
               import Agent exposing (..)\n\n\n\
               main : Task IoErr String\n\
               main =\n\
              \    shell \""
             ^ String.concat "; "
                 (List.map
                    (fun (name, command) -> "(" ^ command ^ ") >/dev/null 2>&1 && echo LEAK-" ^ name)
                    attempts)
             ^ "; echo done\" |> map .out\n")
         with
         | Error error -> explained "escapes" error
         | Ok (program, task) -> (
             match
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty)
                    (Handler.staged (Tools.at workspace) Handler.Contained)
                    program Handler.Overlay.empty task)
             with
             | Finished (Ok (V_string "done\n")), _ -> None
             | Finished (Ok (V_string out)), _ -> Some ("escapes: a contained command reached outside:\n" ^ out)
             | _ -> Some "escapes: the program did not finish"));
        (let workspace = fresh () in
         Unix.putenv "ANTHROPIC_API_KEY" "sk-canary-key";
         Unix.putenv "GITHUB_TOKEN" "ghp-canary-token";
         match
           started
             "module Main exposing (main)\n\n\
              import Agent exposing (..)\n\n\n\
              main : Task IoErr String\n\
              main =\n\
             \    shell \"env\" |> map .out\n"
         with
         | Error error -> explained "environment" error
         | Ok (program, task) -> (
             match
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty)
                    (Handler.staged (Tools.at workspace) Handler.Contained)
                    program Handler.Overlay.empty task)
             with
             | Finished (Ok (V_string out)), _ -> (
                 let lines = String.split_on_char '\n' out in
                 match
                   ( List.filter
                       (fun line ->
                         List.exists
                           (fun prefix -> String.starts_with ~prefix line)
                           [ "ANTHROPIC_API_KEY="; "GITHUB_TOKEN=" ])
                       lines,
                     List.mem "npm_config_ignore_scripts=true" lines,
                     List.exists (String.starts_with ~prefix:"PATH=") lines )
                 with
                 | [], true, true -> None
                 | _ -> Some ("environment: a contained shell saw the parent's secrets or lost PATH:\n" ^ out))
             | _ -> Some "environment: the program did not finish"));
        (let workspace = fresh () in
         match
           started
             "module Main exposing (main)\n\n\
              import Agent exposing (..)\n\n\n\
              main : Task IoErr String\n\
              main =\n\
             \    write \"notes.txt\" \"secret\"\n\
             \        |> andThen (\\_ ->\n\
             \            spawn [ Hidden \"notes.txt\" ]\n\
             \                (read \"notes.txt\"\n\
             \                    |> onError (\\_ -> succeed \"denied\")\n\
             \                    |> andThen (\\text -> grep { pattern = \"secret\", glob = \"*.txt\" }\n\
             \                    |> andThen (\\found -> shell \"cat notes.txt 2>/dev/null; true\"\n\
             \                    |> map (\\ran -> text ++ \"|\" ++ String.fromInt (List.length found) ++ \"|\" ++ ran.out)))))\n\
             \        |> map .value\n"
         with
         | Error error -> explained "hidden staged" error
         | Ok (program, task) -> (
             match
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty)
                    (Handler.staged (Tools.at workspace) Handler.Contained)
                    program Handler.Overlay.empty task)
             with
             | Finished (Ok (V_string "denied|0|")), _ -> None
             | Finished (Ok value), _ ->
                 Some ("hidden staged: a child saw a staged file its mounts hide: " ^ Value.to_elm value)
             | _ -> Some "hidden staged: the program did not finish"));
        (let workspace = fresh () in
         let contains text piece =
           let rec at index =
             index + String.length piece <= String.length text
             && (String.equal (String.sub text index (String.length piece)) piece
                || at (index + 1))
           in
           at 0
         in
         match
           started
             ("module Main exposing (main)\n\n\
               import Agent exposing (..)\n\n\n\
               main : Task IoErr String\n\
               main =\n\
              \    edit { path = \"lib/a.ml\", old = \"Foo.bar\", new = \"Foo.baz\" }\n\
              \        |> andThen (\\_ -> shell \"cat lib/a.ml; echo built > out.txt; rm lib/c.ml; echo escaped > "
             ^ Filename.concat workspace "escape.txt"
             ^ "; /usr/bin/curl -s -m 5 https://example.com > /dev/null; echo net=$?\")\n\
               \        |> map .out\n")
         with
         | Error error -> explained "contained" error
         | Ok (program, task) -> (
             match
               Lwt_main.run
                 (Handler.interpret (Kernel.Process.of_table Kernel.Table.empty)
                    (Handler.staged (Tools.at workspace) Handler.Contained)
                    program Handler.Overlay.empty task)
             with
             | Finished (Ok (V_string out)), overlay -> (
                 match
                   ( contains out "let x = Foo.baz 1",
                     contains out "net=0",
                     List.map
                       (fun (change : Tools.change) -> ((change.path :> string), change.after))
                       (Handler.Overlay.changes overlay),
                     Sys.file_exists (Filename.concat workspace "out.txt"),
                     Sys.file_exists (Filename.concat workspace "escape.txt"),
                     contents workspace "lib/a.ml",
                     Sys.file_exists (Filename.concat workspace "lib/c.ml"),
                     contains (Handler.Overlay.diff (Handler.Overlay.changes overlay)) "--- a/lib/c.ml\n+++ /dev/null\n" )
                 with
                 | ( true,
                     false,
                     [
                       ("lib/a.ml", Some "let x = Foo.baz 1\n");
                       ("lib/c.ml", None);
                       ("out.txt", Some "built\n");
                     ],
                     false,
                     false,
                     "let x = Foo.bar 1\n",
                     true,
                     true ) -> (
                     match
                       Lwt_main.run
                         (Tools.commit (Tools.at workspace) (Handler.Overlay.changes overlay))
                     with
                     | Ok ()
                       when String.equal (contents workspace "out.txt") "built\n"
                            && not (Sys.file_exists (Filename.concat workspace "lib/c.ml")) ->
                         None
                     | _ -> Some "contained: the harvested write or deletion did not commit")
                 | _ -> Some ("contained: the sandbox leaked or missed a write\n" ^ out))
             | _ -> Some "contained: the program did not finish"));
      ]
  in
  let rec removed path =
    match (Unix.lstat path).st_kind with
    | S_DIR ->
        Array.iter (fun name -> removed (Filename.concat path name)) (Sys.readdir path);
        Sys.rmdir path
    | S_REG | S_LNK | S_CHR | S_BLK | S_FIFO | S_SOCK -> Sys.remove path
  in
  List.iter removed !workspaces;
  match failures with
  | [] -> ()
  | _ :: _ ->
      prerr_endline (String.concat "\n\n" failures);
      exit 1

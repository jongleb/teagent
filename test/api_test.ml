let () =
  let shop =
    Result.get_ok
      (Api.parsed ~name:"Shop" ~base:None ~token:(Some "SHOP_TOKEN") ~only:[]
         (Yojson.Safe.from_file "shop.json"))
  in
  let os = Os.granted ~apis:[ shop ] "/w" ~net:[] in
  let program body =
    "module Main exposing (main)\n\nimport Agent exposing (..)\nimport Shop\n\n\nmain : Task Shop.ApiErr String\nmain =\n    "
    ^ body ^ "\n"
  in
  let compiled body = Lang.compile (Os.table os) (program body) in
  let call key = Value.Call { name = "api.Shop." ^ key; argument = Value.V_unit } in
  let heard = ref "" and answer = ref Fun.id in
  let port =
    let socket = Lwt_unix.socket PF_INET SOCK_STREAM 0 in
    Lwt_main.run (Lwt_unix.bind socket (ADDR_INET (Unix.inet_addr_loopback, 0)));
    Lwt_unix.listen socket 8;
    let served client =
      let open Lwt.Syntax in
      let input = Lwt_io.of_fd ~mode:Input client and output = Lwt_io.of_fd ~mode:Output client in
      let rec headers length =
        let* line = Lwt_io.read_line input in
        match String.split_on_char ':' (String.lowercase_ascii (String.trim line)) with
        | [ "" ] -> Lwt.return length
        | [ "content-length"; value ] -> headers (int_of_string (String.trim value))
        | _ -> headers length
      in
      let* length = headers 0 in
      let* body = match length with 0 -> Lwt.return "" | _ -> Lwt_io.read ~count:length input in
      heard := body;
      let reply = !answer body in
      let* () =
        Lwt_io.write output
          (Printf.sprintf "HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" (String.length reply) reply)
      in
      let* () = Lwt_io.flush output in
      Lwt_unix.close client
    in
    let rec accepted () =
      Lwt.bind (Lwt_unix.accept socket) (fun (client, _) ->
          Lwt.async (fun () -> served client);
          accepted ())
    in
    Lwt.async accepted;
    match Lwt_unix.getsockname socket with ADDR_INET (_, port) -> port | ADDR_UNIX _ -> 0
  in
  let bars ?(components = []) schema =
    let content schema = `Assoc [ ("content", `Assoc [ ("application/json", `Assoc [ ("schema", schema) ]) ]) ] in
    let responses = ("responses", `Assoc [ ("200", content schema) ]) in
    Result.get_ok
      (Api.parsed ~name:"Bars"
         ~base:(Some (Printf.sprintf "http://127.0.0.1:%d" port))
         ~token:None ~only:[]
         (`Assoc
           [
             ("components", `Assoc [ ("schemas", `Assoc components) ]);
             ( "paths",
               `Assoc
                 [
                   ("/seen", `Assoc [ ("get", `Assoc [ ("operationId", `String "seen"); responses ]) ]);
                   ( "/show",
                     `Assoc
                       [
                         ( "post",
                           `Assoc
                             [
                               ("operationId", `String "show");
                               ( "requestBody",
                                 match content schema with
                                 | `Assoc fields -> `Assoc (("required", `Bool true) :: fields) );
                               responses;
                             ] );
                       ] );
                   ( "/hide",
                     `Assoc
                       [
                         ( "get",
                           `Assoc
                             [
                               ("operationId", `String "hide");
                               ( "parameters",
                                 `List
                                   [
                                     `Assoc
                                       [
                                         ("name", `String "place");
                                         ("in", `String "query");
                                         ("required", `Bool true);
                                         ("schema", schema);
                                       ];
                                   ] );
                             ] );
                       ] );
                 ] );
           ]))
  in
  let result api =
    Option.fold ~none:Api.Empty
      ~some:(fun (operation : Api.operation) -> operation.result)
      (Api.operation api "show")
  in
  let workspace apis =
    Tools.limited { mounts = []; reads = Within []; net = []; seconds = 60; apis } (Tools.at (Sys.getcwd ()))
  in
  let importing api body =
    Lang.compile
      (Os.table (Os.granted ~apis:[ api ] "/w" ~net:[]))
      ("module Main exposing (main)\n\nimport Agent exposing (..)\nimport Bars\n\n\nmain =\n    " ^ body ^ "\n")
  in
  let ran api body =
    Result.map
      (fun modules ->
        let program = Interp.load ~budget:(Total 1_000_000) modules in
        match Interp.main program with
        | Error _ -> Error (Value.V_string "the program has no main")
        | Ok task -> (
            match
              fst
                (Lwt_main.run
                   (Handler.interpret
                      (Kernel.Process.of_table Kernel.Table.empty)
                      (Handler.run (workspace [ api ])) program () task))
            with
            | Finished (Ok value) -> Ok value
            | Finished (Error (`Failed value)) -> Error value
            | Finished (Error _) | Stopped _ | Reached _ -> Error (Value.V_string "the program did not finish")))
      (importing api body)
  in
  let property ?(count = 200) ~print name generator check =
    QCheck2.Test.check_exn ~rand:(Random.State.make [| 7 |]) (QCheck2.Test.make ~count ~print ~name generator check)
  in
  let word tag = `Assoc [ ("const", `String tag) ] in
  let tuple tag payload =
    let length = `Int (1 + List.length payload) in
    `Assoc
      [
        ("type", `String "array");
        ("prefixItems", `List (word tag :: payload));
        ("unevaluatedItems", `Bool false);
        ("minItems", length);
        ("maxItems", length);
      ]
  in
  let typed kind = `Assoc [ ("type", `String kind) ] in
  let any choices = `Assoc [ ("anyOf", `List choices) ] in
  let record fields =
    `Assoc
      [
        ("type", `String "object");
        ("properties", `Assoc fields);
        ("required", `List (List.map (fun (key, _) -> `String key) fields));
      ]
  in
  let refers pointer = `Assoc [ ("$ref", `String pointer) ] in
  let shown schema = Yojson.Safe.pretty_to_string schema in
  let place = any [ word "Quiet"; tuple "Cover" [ record [ ("seconds", typed "integer") ] ] ] in
  let tags = QCheck2.Gen.(string_size ~gen:(oneof_list [ 'a'; 'B'; 'c'; '_'; '-'; '1' ]) (int_range 1 4)) in
  let unique generator = QCheck2.Gen.map (List.sort_uniq compare) generator in
  property "a union goes to JSON and back unchanged"
    ~print:(fun (schema, sample) -> shown schema ^ "\n" ^ shown sample)
    (let open QCheck2.Gen in
     let rec schema depth =
       match depth with
       | 0 ->
           oneof
             [
               map (fun number -> (typed "integer", `Int number)) (int_range (-1000) 1000);
               map (fun text -> (typed "string", `String text)) (string_size ~gen:printable (int_bound 6));
               map (fun truth -> (typed "boolean", `Bool truth)) bool;
             ]
       | _ ->
           oneof
             [
               schema 0;
               bind (schema (depth - 1)) (fun (item, sample) ->
                   map
                     (fun length ->
                       ( `Assoc [ ("type", `String "array"); ("items", item) ],
                         `List (List.init length (fun _ -> sample)) ))
                     (int_bound 3));
               bind (unique (list_size (int_range 1 3) tags)) (fun keys ->
                   map
                     (fun fields ->
                       let both = List.combine keys fields in
                       ( record (List.map (fun (key, (field, _)) -> (key, field)) both),
                         `Assoc (List.map (fun (key, (_, sample)) -> (key, sample)) both) ))
                     (list_size (return (List.length keys)) (schema (depth - 1))));
               union depth;
             ]
     and union depth =
       bind (unique (list_size (int_range 1 5) tags)) (fun names ->
           bind
             (list_size (return (List.length names))
                (option (list_size (int_bound 3) (schema (depth - 1)))))
             (fun payloads ->
               let choices =
                 List.map2
                   (fun tag payload ->
                     Option.fold
                       ~none:(word tag, `String tag)
                       ~some:(fun payload ->
                         (tuple tag (List.map fst payload), `List (`String tag :: List.map snd payload)))
                       payload)
                   names payloads
               in
               map (fun (_, sample) -> (any (List.map fst choices), sample)) (oneof_list choices)))
     in
     union 2)
    (fun (schema, sample) ->
      let api = bars schema in
      let called key argument = Lwt_main.run (Device.perform (workspace [ api ]) ~name:("api.Bars." ^ key) argument) in
      let given required = Value.V_record [ ("options", V_record []); ("required", V_record required) ] in
      answer := (function "" -> Yojson.Safe.to_string sample | body -> body);
      match called "seen" (given []) with
      | Error _ -> false
      | Ok value ->
          called "show" (given [ ("body", value) ]) = Ok value
          && Yojson.Safe.equal (Yojson.Safe.from_string !heard) sample);
  property "the constructors of a module are distinct Elm names" ~count:60
    ~print:(fun unions -> String.concat "\n" (List.map (String.concat ", ") unions))
    (let open QCheck2.Gen in
     let clashing =
       oneof_list
         [ "in_bar"; "inBar"; "InBar"; "in-bar"; "InBar2"; "1"; "n1"; ""; "é"; "Just"; "True"; "LT"; "Declined";
           "Seconds"; "type" ]
     in
     list_size (int_range 1 4) (unique (list_size (int_range 1 8) (oneof [ clashing; tags ]))))
    (fun unions ->
      let api =
        bars
          ~components:[ ("Seconds", record [ ("value", typed "integer") ]) ]
          (record
             (("seconds", refers "#/components/schemas/Seconds")
             :: List.mapi (fun index tags -> ("place" ^ string_of_int index, any (List.map word tags))) unions))
      in
      let variants =
        match result api with
        | Record fields ->
            List.filter_map
              (fun (field : Api.field) ->
                match field.shape with
                | Union { variants = first, rest; name } -> Some (name, first :: rest)
                | _ -> None)
              fields
        | _ -> []
      in
      let names =
        "Seconds"
        :: List.concat_map (fun (_, variants) -> List.map (fun (variant : Api.variant) -> variant.constructor) variants)
             (List.sort_uniq compare variants)
      in
      List.map (fun (_, variants) -> List.map (fun (variant : Api.variant) -> variant.tag) variants) variants = unions
      && List.compare_lengths names (List.sort_uniq String.compare names) = 0
      && Result.is_ok (importing api "succeed \"\""));
  property "a union with an untagged alternative stays JSON text"
    ~print:(fun (tags, spoiling) -> String.concat ", " tags ^ "\n" ^ shown spoiling)
    QCheck2.Gen.(
      pair
        (unique (list_size (int_range 1 4) tags))
        (oneof_list
           [
             typed "integer";
             typed "string";
             record [ ("seconds", typed "integer") ];
             `Assoc [ ("const", `Int 1) ];
             `Assoc [ ("type", `String "string"); ("enum", `List [ `String "z"; `Int 1 ]) ];
             `Assoc [ ("type", `String "array"); ("prefixItems", `List [ typed "string" ]) ];
             `Assoc [ ("type", `String "array"); ("prefixItems", `List [ word "z" ]); ("minItems", `Int 2) ];
             `Assoc [ ("type", `String "array"); ("prefixItems", `List [ word "z" ]); ("items", typed "string") ];
             any [ word "z" ];
             refers "#/nowhere";
           ]))
    (fun (tags, spoiling) ->
      let stays choices = match result (bars (any choices)) with Raw -> true | _ -> false in
      let choices = List.map word tags in
      stays (choices @ [ spoiling ]) && stays (spoiling :: choices) && stays (choices @ choices));
  let every api =
    let rec sample (shape : Api.shape) =
      match shape with
      | Text | Raw -> "\"\""
      | Whole | Fraction -> "1"
      | Truth -> "True"
      | Empty -> "()"
      | Listed inner -> "[ " ^ sample inner ^ " ]"
      | Alias name -> sample (Api.alias api name)
      | Union { variants = { constructor; carries; _ }, _; _ } ->
          let carried = match carries with Bare -> [] | Tuple shapes -> List.map sample shapes in
          "(" ^ String.concat " " (("Bars." ^ constructor) :: carried) ^ ")"
      | Record fields -> given fields
    and given fields =
      "{ "
      ^ String.concat ", "
          (List.map
             (fun (field : Api.field) ->
               field.elm ^ " = "
               ^ match field.presence with Required -> sample field.shape | Optional -> "Just " ^ sample field.shape)
             fields)
      ^ " }"
    in
    String.concat ""
      (List.map
         (fun (operation : Api.operation) ->
           let required, optional =
             List.partition
               (fun (field : Api.field) -> match field.presence with Required -> true | Optional -> false)
               (List.map (fun (parameter : Api.parameter) -> parameter.field) operation.parameters
               @ Option.to_list operation.body)
           in
           let call options =
             "Bars." ^ operation.key ^ (match required with [] -> "" | _ :: _ -> " " ^ given required) ^ options
             ^ " |> map (\\_ -> \"\")"
           in
           String.concat ""
             (List.map
                (fun call -> "\n        |> andThen (\\_ -> " ^ call ^ ")")
                (match operation.defaults with
                | None -> [ call "" ]
                | Some defaults -> [ call (" Bars." ^ defaults); call (" " ^ given optional) ])))
         (Api.operations api))
  in
  let offering ?(components = []) operations =
    Result.get_ok
      (Api.parsed ~name:"Bars" ~base:(Some "http://bars") ~token:None ~only:[]
         (`Assoc
           [
             ("components", `Assoc [ ("schemas", `Assoc components) ]);
             ( "paths",
               `Assoc
                 (List.mapi
                    (fun index (identifier, parameters, body, schema) ->
                      let content schema = ("content", `Assoc [ ("application/json", `Assoc [ ("schema", schema) ]) ]) in
                      ( "/" ^ string_of_int index,
                        `Assoc
                          [
                            ( "post",
                              `Assoc
                                (Option.fold ~none:[]
                                   ~some:(fun schema -> [ ("requestBody", `Assoc [ content schema ]) ])
                                   body
                                @ [
                                    ("operationId", `String identifier);
                                    ( "parameters",
                                      `List
                                        (List.map
                                           (fun (name, required) ->
                                             `Assoc
                                               [
                                                 ("name", `String name);
                                                 ("in", `String "query");
                                                 ("required", `Bool required);
                                                 ("schema", typed "string");
                                               ])
                                           parameters) );
                                    ("responses", `Assoc [ ("200", `Assoc [ content schema ]) ]);
                                  ]) );
                          ] ))
                    operations) );
           ]))
  in
  property "every operation of an API can be called, whatever its names"
    ~print:(fun (components, operations) ->
      let api = offering ~components operations in
      shown (`Assoc components) ^ "\n" ^ Api.source api
      ^ Result.fold ~ok:(fun _ -> "") ~error:Fun.id (importing api ("succeed \"\"" ^ every api)))
    (let open QCheck2.Gen in
     let name =
       oneof
         [
           oneof_list [ "x"; "X"; "xOptions"; "x-options"; "xOptions2"; "x_2" ];
           oneof_list
             [ "type"; "port"; "where"; "in"; "infix"; "arguments"; "options"; "required"; "typeOptions"; "call"; "main";
               "max"; "not"; "map"; "1"; "2x"; "n1"; ""; "--"; "é"; "ApiErr"; "apiErr"; "api_err"; "Declined"; "Task";
               "Maybe"; "Just"; "Cmd"; "Program"; "LT"; "body"; "Value"; "Bars"; "Elm"; "Agent" ];
         ]
     in
     let schema names =
       let referring = List.map (fun name -> return (refers ("#/components/schemas/" ^ name))) names in
       let fields inner =
         map2
           (fun keys kinds -> record (List.combine keys (List.filteri (fun index _ -> index < List.length keys) kinds)))
           (unique (list_size (int_range 1 3) name))
           (list_size (return 3) inner)
       in
       let leaf = oneof (return (typed "string") :: referring) in
       let union =
         map2
           (fun tags payload ->
             any (List.mapi (fun index tag -> match index with 0 -> tuple tag [ payload ] | _ -> word tag) tags))
           (unique (list_size (int_range 1 3) name))
           leaf
       in
       oneof [ fields (oneof [ leaf; union ]); union; leaf ]
     in
     bind (unique (list_size (int_bound 4) name)) (fun names ->
         pair
           (map (List.combine names) (list_size (return (List.length names)) (schema names)))
           (list_size (int_range 1 5)
              (quad name
                 (map
                    (List.sort_uniq (fun (one, _) (other, _) -> String.compare one other))
                    (list_size (int_bound 3) (pair name bool)))
                 (option (schema names)) (schema names)))))
    (fun (components, operations) ->
      let api = offering ~components operations in
      List.compare_lengths (Api.operations api) operations = 0
      && Result.is_ok (importing api ("succeed \"\"" ^ every api)));
  let failures =
    List.filter_map Fun.id
      [
        (let api = offering [ ("list", [ ("q", false) ], None, typed "string"); ("listOptions", [], None, typed "string") ] in
         match
           ( List.map (fun (operation : Api.operation) -> (operation.key, operation.defaults)) (Api.operations api),
             List.filteri (fun index _ -> index < 3) (String.split_on_char '\n' (Device.searched [ api ] "list")),
             importing api
               "let\n        options =\n            Bars.listOptions2\n    in\n    Bars.list { options | q = Just \"a\" }\n        |> andThen (\\_ -> Bars.listOptions)"
           )
         with
         | ( [ ("list", Some "listOptions2"); ("listOptions", None) ],
             [
               "-- POST /0";
               "Bars.list : { q : Maybe String } -> Task ApiErr String";
               "Bars.listOptions2 : { q : Maybe String }";
             ],
             Ok _ ) ->
             None
         | _, _, Error report -> Some ("api: an operation named like the options of another does not compile:\n" ^ report)
         | _ -> Some "api: the options of an operation do not take a free name, or the search hides it");
        (match List.map (fun (operation : Api.operation) -> operation.key) (Api.operations shop) with
        | [ "listItems"; "createItem"; "getItem"; "deleteItem"; "broken" ] -> None
        | keys -> Some ("api: the operations are " ^ String.concat ", " keys));
        (match Api.credential shop with
        | Bearer "SHOP_TOKEN" -> None
        | _ -> Some "api: the token is not sent as a bearer");
        (match
           compiled
             "let\n        options =\n            Shop.listItemsOptions\n    in\n    Shop.listItems { options | limit = Just 2 }\n        |> andThen (\\items -> Shop.getItem { id = 1 })\n        |> map .name"
         with
        | Ok _ -> None
        | Error report -> Some ("api: a typed call does not compile:\n" ^ report));
        (match compiled "Shop.getItem { id = \"1\" } |> map .name" with
        | Error _ -> None
        | Ok _ -> Some "api: a call with the wrong type compiled");
        (match (Os.class_of os (call "getItem"), Os.class_of os (call "createItem"), Os.class_of os (call "deleteItem")) with
        | Value.Egress _, Value.Irreversible _, Value.Irreversible _ -> None
        | _ -> Some "api: reads are not egress, or writes are not irreversible");
        (match
           Api.parsed ~name:"Ops" ~base:None ~token:None ~only:[]
             (Yojson.Safe.from_string
                {|{"openapi": "3.0.0", "servers": [{"url": "https://ops"}],
                   "paths": {"/p": {"get": {"operationId": "getP", "responses": {"200": {"content":
                     {"application/json": {"schema": {"$ref": "#/components/schemas/Participant"}}}}}}}},
                   "components": {"schemas": {"Participant": {"type": "object", "required": ["type"],
                     "properties": {"type": {"type": "string"},
                       "owner": {"$ref": "#/components/schemas/Participant"},
                       "participants": {"type": "array", "items": {"$ref": "#/components/schemas/Participant"}}}}}}}|})
         with
        | Ok ops -> (
            match Api.alias ops "Participant" with
            | Record
                [
                  { json = "type"; shape = Text; _ };
                  { json = "owner"; shape = Raw; _ };
                  { json = "participants"; shape = Listed Raw; _ };
                ] ->
                None
            | _ -> Some "api: a schema that refers to itself is not cut to Raw below its first level")
        | Error reason -> Some ("api: a schema that refers to itself was refused: " ^ reason));
        (let api = bars (record [ ("place", place) ]) in
         let show place = "Bars.show { body = { place = " ^ place ^ " } }" in
         let seconds =
           "\n        |> map\n            (\\shown ->\n                case shown.place of\n                    Bars.Quiet ->\n\
           \                        0\n\n                    Bars.Cover cover ->\n                        cover.seconds\n            )"
         in
         answer := Fun.id;
         match ran api (show "Bars.Cover { seconds = 20 }" ^ seconds) with
         | Ok (Ok (V_number 20.)) when String.equal !heard {|{"place":["Cover",{"seconds":20}]}|} -> (
             match
               ( importing api (show "Bars.Covr { seconds = 20 }"),
                 importing api (show "Bars.Cover { seconds = \"20\" }") )
             with
             | Error _, Error _ -> (
                 answer := Fun.const {|{"place":["Loud",1]}|};
                 match ran api (show "Bars.Quiet") with
                 | Ok (Error (V_constr { constructor = { name = "Unexpected"; _ }; arguments = [ V_string reason ] }))
                   when String.equal !heard {|{"place":"Quiet"}|}
                        && String.equal reason "place: the API sent the constructor Loud, which Place does not have" ->
                     None
                 | _ -> Some ("api: an unknown constructor is not an error that names it; sent " ^ !heard))
             | _ -> Some "api: a misspelt constructor or a wrong argument compiled")
         | Ok _ -> Some ("api: a union went out as " ^ !heard)
         | Error report -> Some ("api: a union does not compile:\n" ^ report));
        (let api = bars place in
         match
           ( importing api "Bars.hide { place = Bars.Cover { seconds = 20 } }",
             importing api "Bars.hide { place = Bars.Covr { seconds = 20 } }" )
         with
         | Ok _, Error _ -> None
         | _ -> Some "api: a parameter that is a union is not typed");
        (let tree =
           any [ word "Leaf"; tuple "Node" [ record [ ("left", refers "#/$defs/tree"); ("size", refers "#/$defs/size") ] ] ]
         in
         let defined size =
           `Assoc [ ("$defs", `Assoc [ ("tree", tree); ("size", typed size) ]); ("$ref", `String "#/$defs/tree") ]
         in
         let node size =
           Api.Record
             [
               { elm = "left"; json = "left"; shape = Raw; presence = Required };
               { elm = "size"; json = "size"; shape = size; presence = Required };
             ]
         in
         match result (bars (record [ ("a", defined "integer"); ("b", defined "integer"); ("c", defined "string") ])) with
         | Record
             [
               { shape = Union ({ name = "Tree"; variants = _, [ { constructor = "Node"; carries = Tuple [ whole ]; _ } ] } as tree); _ };
               { shape = Union again; _ };
               { shape = Union { name = "SeenTree"; variants = _, [ { constructor = "Node2"; carries = Tuple [ text ]; _ } ] }; _ };
             ]
           when whole = node Whole && again = tree && text = node Text ->
             None
         | _ -> Some "api: a recursive union of $defs is not typed once, cut to Raw, in its own scope");
        (let maybe schema = any [ schema; typed "null" ] in
         let components =
           [ ("Place", place); ("Chain", maybe (record [ ("next", refers "#/components/schemas/Chain") ])) ]
         in
         let api =
           bars ~components
             (record
                [
                  ("place", maybe (refers "#/components/schemas/Place"));
                  ("limit", maybe (typed "integer"));
                  ("chain", refers "#/components/schemas/Chain");
                  ("places", `Assoc [ ("type", `String "array"); ("items", maybe place) ]);
                ])
         in
         let show rest = "Bars.show { body = { chain = Nothing, places = [], " ^ rest ^ " } } |> map .limit" in
         answer := (function {|{"limit":3,"places":[]}|} -> {|{"places":[],"place":null,"limit":7}|} | _ -> "{}");
         match
           ( result api,
             ran api (show "limit = Just 3, place = Nothing"),
             importing api (show "limit = Nothing, place = Bars.Quiet") )
         with
         | ( Record
               [
                 { shape = Union { name = "Place"; _ }; presence = Optional; _ };
                 { shape = Whole; presence = Optional; _ };
                 { shape = Alias "Chain"; presence = Optional; _ };
                 { shape = Listed Raw; presence = Required; _ };
               ],
             Ok (Ok (V_constr { constructor = { name = "Just"; _ }; arguments = [ V_number 7. ] })),
             Error _ ) ->
             None
         | _ -> Some ("api: a union of one schema and null is not a Maybe; sent " ^ !heard));
        (let state = `Assoc [ ("type", `String "string"); ("enum", `List [ `String "open" ]) ] in
         match result (bars (record [ ("state", state) ])) with
         | Record [ { shape = Text; _ } ] -> None
         | _ -> Some "api: an enum of strings is no longer text");
        (match
           Api.parsed ~name:"Agent" ~base:None ~token:None ~only:[] (Yojson.Safe.from_file "shop.json")
         with
        | Error _ -> None
        | Ok _ -> Some "api: an API took the name of a teagent module");
        (match Lang.compile (Os.table (Os.granted "/w" ~net:[])) (program "succeed \"\"") with
        | Error _ -> None
        | Ok _ -> Some "api: a program imported an API the OS does not offer");
      ]
  in
  match failures with
  | [] -> ()
  | _ :: _ ->
      prerr_endline (String.concat "\n" failures);
      exit 1

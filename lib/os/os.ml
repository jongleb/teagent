type call = Bash | Read | Write | Edit | Grep | Run | Fetch | Model | Person

let calls =
  [
    ("bash", Bash);
    ("read", Read);
    ("write", Write);
    ("edit", Edit);
    ("grep", Grep);
    ("run", Run);
    ("fetch", Fetch);
    ("model", Model);
    ("person", Person);
  ]

type view = {
  offers : call list;
  mounts : (Tools.Path.t * Tools.mount) list;
  reads : Tools.reads;
  net : string list;
  boot : Handler.Boot.t;
  seconds : int;
  space : int;
  apis : Api.t list;
  handles : (string * Kernel.Handle.t) list;
}

type home = Granted | Moved of string

type t = {
  root : string;
  home : home;
  roots : Tools.Root.t list;
  allows : view;
  skills : Lang.Skill.t list;
  saved : Lang.Skill.t list;
  rules : (Lang.Skill.t * Lang.t list) list;
  withheld : Tools.withheld list;
  untrusted : string list;
  caller : Scheme.caller;
}

let granted ?(apis = []) root ~net =
  {
    root;
    roots = [];
    allows =
      {
        offers = List.map snd calls;
        mounts = [];
        reads = Anywhere;
        net;
        boot = Handler.Boot.standard;
        seconds = 1800;
        space = 64 * 1024 * 1024;
        apis;
        handles = [];
      };
    skills = [];
    saved = [];
    rules = [];
    home = Granted;
    withheld = [];
    untrusted = [];
    caller = Unnamed;
  }

let taught skills os = { os with skills = os.skills @ skills }

let ruled rules os =
  Result.map
    (fun modules -> { os with rules = os.rules @ [ (rules, modules) ] })
    (Lang.compile
       (Lang.Calls.taught [ rules ] Lang.Calls.all)
       "module Main exposing (main)\n\n\
        import Agent exposing (..)\n\
        import Policy exposing (..)\n\
        import Rules\n\n\n\
        main : Task e (Call -> List Source -> List Call -> Decision)\n\
        main =\n\
       \    succeed Rules.decide\n")

let decided os history (tool : Value.tool) sources =
  let made name arguments =
    Value.V_constr { constructor = { module_name = "Policy"; name }; arguments }
  in
  let described (tool : Value.tool) =
    let texts name arguments = Some (made name (List.map (fun text -> Value.V_string text) arguments)) in
    match tool with
    | Read path -> texts "Read" [ path ]
    | Write { path; _ } -> texts "Write" [ path ]
    | Edit { path; _ } -> texts "Edit" [ path ]
    | Grep { pattern; _ } -> texts "Grep" [ pattern ]
    | Shell command | Run { command; _ } -> texts "Shell" [ command ]
    | Call { name; argument } ->
        texts "Call" [ name; (match argument with V_string text -> text | other -> Value.to_elm other) ]
    | Enter _ | Leave | Merge _ | Open _ | Duplicate _ | Send _ | Receive _ -> None
  in
  let source (source : Value.source) =
    match source with
    | File path -> made "File" [ V_string path ]
    | Search _ -> made "Search" []
    | Command -> made "Command" []
    | Child -> made "Child" []
    | Driver name -> made "Driver" [ V_string name ]
  in
  let verdicts =
    List.map
      (fun (_, modules) ->
        let failed reason : Handler.verdict =
          Deny ("the rules failed: " ^ reason)
        in
        let program = Interp.load ~budget:(Total 1_000_000) modules in
        let rec applied (decide : Value.t) arguments =
          match (decide, arguments) with
          | _, [] -> Ok decide
          | V_closure closure, argument :: rest ->
              Result.bind (Interp.apply program closure argument) (fun next -> applied next rest)
          | _, _ :: _ -> Error (`Interp (Interp.Stuck "decide is not a function"))
        in
        match
          ( Interp.main program,
            described tool )
        with
        | _, None -> Handler.Allow
        | Ok (Succeed decide), Some call -> (
            match
              applied decide
                [ call; V_list (List.map source sources); V_list (List.filter_map described history) ]
            with
            | Ok (V_constr { constructor = { name = "Allow"; _ }; arguments = [] }) -> Allow
            | Ok (V_constr { constructor = { name = "Ask"; _ }; arguments = [ V_string question ] }) ->
                Ask question
            | Ok (V_constr { constructor = { name = "Deny"; _ }; arguments = [ V_string reason ] }) ->
                Deny reason
            | Ok other -> failed ("decide returned " ^ Value.to_elm other)
            | Error (`Interp error) ->
                failed
                  (match error with
                  | Crashed reason | Stuck reason | Too_large reason -> reason
                  | Budget_exhausted -> "decide ran out of steps"))
        | Ok _, Some _ -> failed "main is not a decision function"
        | Error (`Interp _), Some _ -> failed "it does not start")
      os.rules
  in
  match
    ( List.find_map (function Handler.Deny reason -> Some reason | Allow | Ask _ -> None) verdicts,
      List.filter_map (function Handler.Ask question -> Some question | Allow | Deny _ -> None) verdicts )
  with
  | Some reason, _ -> Handler.Deny reason
  | None, (_ :: _ as questions) -> Ask (String.concat "\n" questions)
  | None, [] -> Allow

let narrowing change os = { os with allows = change os.allows }

let only kept os =
  narrowing (fun allows ->
      { allows with offers = List.filter (fun call -> List.mem call kept) allows.offers })
    os

let mounting mounts os = narrowing (fun allows -> { allows with mounts = allows.mounts @ mounts }) os

let reading paths os =
  narrowing (fun allows ->
      {
        allows with
        reads =
          (match allows.reads with
          | Anywhere -> Within paths
          | Within allowed ->
              Within
                (List.filter
                   (fun path ->
                     List.exists
                       (fun parent ->
                         String.equal parent path || String.starts_with ~prefix:(parent ^ "/") path)
                       allowed)
                   paths));
      })
    os

let reaching hosts os =
  narrowing (fun allows ->
      {
        allows with
        net =
          List.filter
            (fun host ->
              List.exists
                (fun allowed ->
                  String.equal allowed host
                  || String.starts_with ~prefix:"*." allowed
                     && String.ends_with
                          ~suffix:(String.sub allowed 1 (String.length allowed - 1))
                          host)
                allows.net)
            hosts;
      })
    os

let narrowed json os =
  let listed key fields ~expected parse =
    match List.assoc_opt key fields with
    | None -> Ok None
    | Some (`List items) ->
        Result.map Option.some
          (List.fold_right
             (fun item collected ->
               Result.bind collected (fun rest ->
                   match item with
                   | `String text ->
                       Result.map
                         (fun parsed -> parsed :: rest)
                         (Option.to_result ~none:(key ^ ": " ^ text ^ " is not " ^ expected)
                            (parse text))
                   | _ -> Error (key ^ " holds something that is not text")))
             items (Ok []))
    | Some _ -> Error (key ^ " is not a list")
  in
  let home = Option.value ~default:"/var/empty" (Sys.getenv_opt "HOME") in
  let absolute text =
    match String.split_on_char '/' text with
    | "~" :: rest -> Some (String.concat "/" (home :: rest))
    | "" :: _ -> Some text
    | _ -> None
  in
  let host text =
    let name = String.lowercase_ascii text in
    let labels = match String.split_on_char '.' name with "*" :: rest -> rest | labels -> labels in
    match
      ( List.for_all
          (fun label ->
            String.length label > 0
            && String.for_all (function 'a' .. 'z' | '0' .. '9' | '-' -> true | _ -> false) label)
          labels,
        labels )
    with
    | true, _ :: _ -> Some name
    | _, _ -> None
  in
  let applied narrow = Option.fold ~none:Fun.id ~some:narrow in
  match json with
  | `Assoc fields -> (
      match
        List.find_opt
          (fun (key, _) ->
            not
              (List.mem key [ "tools"; "mounts"; "hidden"; "readonly"; "reads"; "net"; "boot"; "seconds"; "space" ]))
          fields
      with
      | Some (key, _) -> Error ("there is no setting called " ^ key)
      | None ->
          let inside text = Result.to_option (Tools.Path.of_string text) in
          Result.bind
            (listed "tools" fields ~expected:"bash, read, write, edit, grep, run or fetch" (fun name ->
                 List.assoc_opt name calls))
            (fun tools ->
              Result.bind (listed "hidden" fields ~expected:"a path in the project" inside)
                (fun hidden ->
                  Result.bind (listed "readonly" fields ~expected:"a path in the project" inside)
                    (fun readonly ->
                      Result.bind
                        (match List.assoc_opt "mounts" fields with
                        | None -> Ok []
                        | Some (`Assoc entries) ->
                            List.fold_right
                              (fun (path, kind) collected ->
                                Result.bind collected (fun rest ->
                                    match
                                      ( inside path,
                                        match kind with
                                        | `String "hidden" -> Some Tools.Hidden
                                        | `String "readonly" -> Some Tools.Readonly
                                        | `String "scratch" -> Some Tools.Scratch
                                        | _ -> None )
                                    with
                                    | Some path, Some mount -> Ok ((path, mount) :: rest)
                                    | None, _ -> Error ("mounts: " ^ path ^ " is not a path in the project")
                                    | Some _, None ->
                                        Error ("mounts: " ^ path ^ " is not hidden, readonly or scratch")))
                              entries (Ok [])
                        | Some _ -> Error "mounts is not an object of paths")
                        (fun mounts ->
                      Result.bind
                        (listed "reads" fields ~expected:"an absolute path or one under ~/"
                           absolute) (fun reads ->
                      Result.bind
                        (match List.assoc_opt "boot" fields with
                        | None -> Ok None
                        | Some (`List layers) ->
                            Result.bind
                              (List.fold_right
                                 (fun layer collected ->
                                   Result.bind collected (fun rest ->
                                       match layer with
                                       | `String "journal" -> Ok (Handler.Boot.Journal :: rest)
                                       | `String "policy" -> Ok (Handler.Boot.Policy :: rest)
                                       | `Assoc [ ("budget", `Int calls) ] -> Ok (Handler.Boot.Budget calls :: rest)
                                       | other ->
                                           Error
                                             ("boot: " ^ Yojson.Safe.to_string other
                                            ^ " is not \"journal\", \"policy\" or {\"budget\": calls}")))
                                 layers (Ok []))
                              (fun layers ->
                                Result.map Option.some
                                  (Result.map_error (fun reason -> "boot: " ^ reason)
                                     (Handler.Boot.of_layers layers)))
                        | Some _ -> Error "boot is not a list of layers")
                        (fun boot ->
                      Result.bind
                        (match List.assoc_opt "seconds" fields with
                        | None -> Ok None
                        | Some (`Int seconds) when seconds > 0 -> Ok (Some seconds)
                        | Some _ -> Error "seconds is not a whole number above zero")
                        (fun seconds ->
                      Result.bind
                        (match List.assoc_opt "space" fields with
                        | None -> Ok None
                        | Some (`Int mebibytes) when mebibytes > 0 && mebibytes <= max_int / 1024 / 1024 ->
                            Ok (Some (mebibytes * 1024 * 1024))
                        | Some _ -> Error "space is not a whole number of MiB above zero")
                        (fun space ->
                          Result.map
                            (fun net ->
                              let booting later os =
                                narrowing
                                  (fun allows -> { allows with boot = Handler.Boot.narrowed allows.boot later })
                                  os
                              in
                              os |> applied only tools
                              |> mounting
                                   (List.map (fun path -> (path, Tools.Hidden)) (Option.value ~default:[] hidden)
                                   @ List.map (fun path -> (path, Tools.Readonly)) (Option.value ~default:[] readonly)
                                   @ mounts)
                              |> applied reading reads
                              |> applied reaching net
                              |> applied booting boot
                              |> applied
                                   (fun seconds ->
                                     narrowing (fun allows ->
                                         { allows with seconds = min allows.seconds seconds }))
                                   seconds
                              |> applied
                                   (fun space ->
                                     narrowing (fun allows -> { allows with space = min allows.space space }))
                                   space)
                            (listed "net" fields
                               ~expected:"a host such as registry.npmjs.org or *.crates.io" host))))))))))
  | _ -> Error "it is not a JSON object"

let view os = os.allows
let device = function
  | Fetch -> Some Device.Fetch
  | Model -> Some Device.Model
  | Person -> Some Device.Person
  | Bash | Read | Write | Edit | Grep | Run -> None

let workspace os =
  Tools.limited
    {
      mounts = os.allows.mounts;
      reads = os.allows.reads;
      net = os.allows.net;
      seconds = os.allows.seconds;
      apis = os.allows.apis;
    }
    (Tools.calling os.caller (Tools.withholding os.withheld (Tools.binding os.roots (Tools.at os.root))))

let moved directory os =
  let apart one other =
    not (String.equal one other || String.starts_with ~prefix:(one ^ "/") other || String.starts_with ~prefix:(other ^ "/") one)
  in
  match Unix.realpath directory with
  | exception Unix.Unix_error _ -> Error ("there is no directory " ^ directory)
  | real when not (Sys.is_directory real) -> Error (directory ^ " is not a directory")
  | real
    when List.for_all
           (fun (root : Tools.Root.t) ->
             match root.backing with Directory directory -> apart real directory | Served _ -> true)
           os.roots ->
      Ok { os with root = real; home = Moved os.root }
  | _ -> Error (directory ^ " overlaps a root the OS binds")

let bound os root = ({ os with roots = os.roots @ [ root ] }, Tools.Root.path root)
let binding name directory os = Result.map (bound os) (Tools.rooted (workspace os) ~name directory)
let calling caller os = { os with caller }
let rooting (root : Tools.Root.t) os = Result.map (fun _ -> bound os root) (Tools.unbound (workspace os) root.name)
let serving name answer os = Result.bind (Tools.served ~name answer) (fun root -> rooting root os)

let table os =
  let missing =
    List.filter (fun (_, call) -> not (List.mem call os.allows.offers)) calls |> List.map snd
  in
  Lang.Calls.all
  |> Lang.Calls.without
       (List.filter_map
          (function
            | Bash -> Some Data.Kernel.Agent_shell
            | Read -> Some Data.Kernel.Agent_read
            | Write -> Some Data.Kernel.Agent_write
            | Edit -> Some Data.Kernel.Agent_edit
            | Grep -> Some Data.Kernel.Agent_grep
            | Run | Fetch | Model | Person -> None)
          missing)
  |> Lang.Calls.unplugged (List.filter_map device missing)
  |> List.fold_right
       (fun (_, (handle : Kernel.Handle.t)) calls ->
         Option.fold ~none:calls
           ~some:(fun (plain, held) -> Lang.Calls.plugging [ held ] (Lang.Calls.unplugged [ plain ] calls))
           (match handle.reaches with
           | Server "model" -> Some (Device.Model, Device.Held_model)
           | Server "person" -> Some (Device.Person, Device.Held_person)
           | Server "fetch" -> Some (Device.Fetch, Device.Held_fetch)
           | Project | Under _ | Shell | Machine _ | Server _ | End _ -> None))
       os.allows.handles
  |> Lang.Calls.plugging
       (match os.allows.apis with
       | [] -> []
       | apis -> Device.Catalog :: List.map (fun api -> Device.Api api) apis)
  |> Lang.Calls.taught (os.skills @ os.saved)
  |> Lang.Calls.handing
       (Kernel.Table.of_named ~bound:(List.map (fun (root : Tools.Root.t) -> root.name) os.roots) os.allows.handles)

let manual os =
  match os.allows.handles with [] -> Manual.text | _ :: _ -> Manual.text ^ "\n" ^ Manual.handles

let ambient os =
  let rights =
    List.concat_map
      (function
        | Read | Grep -> [ Kernel.Right.Read ]
        | Write | Edit -> [ Write ]
        | Bash -> [ Exec ]
        | Run | Fetch | Model | Person -> [])
      os.allows.offers
  in
  [ Kernel.Handle.granted Project rights; Kernel.Handle.granted Shell rights ]
  @ List.filter_map
      (function
        | Model -> Some (Kernel.Handle.granted (Server "model") [ Call ])
        | Person -> Some (Kernel.Handle.granted (Server "person") [ Call ])
        | Fetch -> Some (Kernel.Handle.granted (Server "fetch") [ Call ])
        | Read | Grep | Write | Edit | Bash | Run -> None)
      os.allows.offers
  @ List.map (fun root -> Kernel.Handle.granted (Under (Tools.Root.path root)) [ Read; Write ]) os.roots
  @ List.filter_map
      (fun (root : Tools.Root.t) ->
        match root.backing with
        | Served _ -> Some (Kernel.Handle.granted (Machine (Tools.Root.path root)) rights)
        | Directory _ -> None)
      os.roots

let granting handles os =
  let checked =
    List.fold_left
      (fun collected (name, (handle : Kernel.Handle.t)) ->
        Result.bind collected (fun named ->
            let taken = List.exists (fun (other, _) -> String.equal other name) named in
            let shaped =
              String.length name > 0
              && (match name.[0] with 'a' .. 'z' -> true | _ -> false)
              && String.for_all (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false) name
            in
            match (shaped, taken) with
            | false, _ -> Error (name ^ " is not a name a program can use: write it as lowerCamelCase")
            | true, true -> Error ("two handles are called " ^ name)
            | true, false ->
                Result.map_error
                  (fun reason -> "the handle " ^ name ^ " is not granted: " ^ reason)
                  (Result.map
                     (fun handle -> named @ [ (name, handle) ])
                     (match handle.reaches with
                     | End { channel = Made _; _ } -> Error "only a program opens a channel of its own"
                     | End { channel = Hosted _; _ } -> Ok handle
                     | Project | Under _ | Shell | Machine _ | Server _ ->
                         List.fold_left
                           (fun found from ->
                             match found with Ok _ -> found | Error _ -> Kernel.Handle.derived ~from handle)
                           (Error "the OS holds nothing to derive it from")
                           (ambient os @ List.map snd named)))))
      (Ok os.allows.handles) handles
  in
  Result.bind checked (fun handles ->
      let handed = narrowing (fun allows -> { allows with handles }) os in
      Result.map
        (fun _ -> handed)
        (Result.map_error
           (fun report -> "the handles do not fit in the Agent module:\n" ^ report)
           (Lang.compile (table handed)
              "module Main exposing (main)\n\nimport Agent exposing (Task, succeed)\n\n\nmain : Task Never ()\nmain =\n    succeed ()\n")))

let withholding withheld os = { os with withheld = os.withheld @ withheld }
let spaced bytes os = { os with allows = { os.allows with space = bytes } }
let untrusting calls os = { os with untrusted = os.untrusted @ calls }
let untrusted os =
  List.map (fun call -> Handler.Answers call) os.untrusted
  @ List.filter_map
      (fun (root : Tools.Root.t) ->
        match root.backing with Served _ -> Some (Handler.Root root.name) | Directory _ -> None)
      os.roots

let keeping names os =
  narrowing
    (fun allows -> { allows with handles = List.filter (fun (name, _) -> List.mem name names) allows.handles })
    os

let within ~parent os =
  let held = parent.allows and asked = os.allows in
  let prefixed earlier later =
    List.length earlier <= List.length later
    && List.filteri (fun index _ -> index < List.length earlier) later = earlier
  in
  let budget (boot : Handler.Boot.t) =
    List.find_map
      (function Handler.Boot.Budget calls -> Some calls | Policy | Journal -> None)
      (boot :> Handler.Boot.layer list)
  in
  let wider =
    List.filter_map Fun.id
      [
        (match (String.equal parent.root os.root, os.home) with
        | true, _ -> None
        | false, Moved from when String.equal from parent.root -> None
        | false, (Moved _ | Granted) -> Some "it works in another directory, not one moved to from the parent's");
        (match List.filter (fun (_, call) -> List.mem call asked.offers && not (List.mem call held.offers)) calls with
        | [] -> None
        | extra -> Some ("it offers calls the parent does not: " ^ String.concat ", " (List.map fst extra)));
        (match prefixed held.mounts asked.mounts with true -> None | false -> Some "it drops a mount of the parent");
        (match (held.reads, asked.reads) with
        | Anywhere, _ -> None
        | Within _, Anywhere -> Some "it reads anywhere, and the parent does not"
        | Within _, Within paths -> (
            match (reading paths parent).allows.reads with
            | Within kept when List.length kept = List.length paths -> None
            | Within _ | Anywhere -> Some "it reads outside the paths the parent reads"));
        (match (reaching asked.net parent).allows.net = asked.net with
        | true -> None
        | false -> Some "it reaches hosts the parent does not");
        (match (budget held.boot, budget asked.boot) with
        | None, _ -> None
        | Some most, Some calls when calls <= most -> None
        | Some _, (Some _ | None) -> Some "its budget of calls is larger than the parent's");
        (match asked.seconds <= held.seconds with
        | true -> None
        | false -> Some "its commands may run longer than the parent's");
        (match asked.space <= held.space with
        | true -> None
        | false -> Some "its programs may make more than the parent's");
        (match
           List.for_all
             (fun api -> List.exists (fun other -> String.equal (Api.name other) (Api.name api)) held.apis)
             asked.apis
         with
        | true -> None
        | false -> Some "it calls APIs the parent does not");
        (match prefixed parent.rules os.rules with true -> None | false -> Some "it drops rules of the parent");
        (match List.for_all (fun kept -> List.mem kept os.withheld) parent.withheld with
        | true -> None
        | false -> Some "it reaches files the parent's host keeps private");
        (match List.for_all (fun call -> List.mem call os.untrusted) parent.untrusted with
        | true -> None
        | false -> Some "it trusts answers the parent's host does not");
        (match
           List.filter_map
             (fun (name, handle) ->
               Option.fold ~none:(Some name) ~some:(fun _ -> None)
                 (List.find_opt
                    (fun from -> Result.is_ok (Kernel.Handle.derived ~from handle))
                    (ambient parent @ List.map snd held.handles)))
             asked.handles
         with
        | [] -> None
        | names -> Some ("it holds handles wider than the parent's: " ^ String.concat ", " names));
        (match List.filter (fun root -> not (List.exists (Tools.Root.same root) parent.roots)) os.roots with
        | [] -> None
        | extra ->
            Some
              ("it binds roots the parent does not: "
              ^ String.concat ", " (List.map (fun (root : Tools.Root.t) -> root.name) extra)));
        (match
           List.filter
             (fun skill ->
               not
                 (List.exists
                    (fun other -> String.equal (Lang.Skill.source other) (Lang.Skill.source skill))
                    (parent.skills @ parent.saved)))
             (os.skills @ os.saved)
         with
        | [] -> None
        | extra -> Some ("it knows skills the parent does not: " ^ String.concat ", " (List.map Lang.Skill.name extra)));
      ]
  in
  match wider with
  | [] -> Ok os
  | reasons -> Error ("the OS is wider than its parent's: " ^ String.concat "; " reasons)

let learned skill os =
  let name = Lang.Skill.name skill in
  let named other = String.equal (Lang.Skill.name other) name in
  match List.find_opt named os.skills with
  | Some _ -> Error (name ^ " is a skill the person wrote; save the module under another name")
  | None ->
      let kept = { os with saved = List.filter (fun other -> not (named other)) os.saved @ [ skill ] } in
      Result.map
        (fun _ -> kept)
        (Lang.compile (table kept)
           ("module Main exposing (main)\n\nimport Agent exposing (Task, succeed)\nimport " ^ name
          ^ "\n\n\nmain : Task Never ()\nmain =\n    succeed ()\n"))

let class_of os (tool : Value.tool) =
  match
    match tool with
    | Call { name; argument } -> (
        match String.split_on_char '.' name with
        | [ "api"; module_name; key ] ->
            Option.bind
              (List.find_opt (fun api -> String.equal (Api.name api) module_name) os.allows.apis)
              (fun api ->
                Option.map
                  (fun (operation : Api.operation) ->
                    match operation.meth with
                    | Get | Head ->
                        Value.Egress
                          {
                            declined =
                              Error
                                (Device.refused ~name
                                   "the person did not let this request carry content of the \
                                    project; ask them first");
                          }
                    | Post | Put | Patch | Delete ->
                        Value.Irreversible
                          {
                            question =
                              Printf.sprintf "%s %s%s (%s), which cannot be taken back, with:\n%s"
                                (Api.method_name operation.meth) (Api.base api) operation.path
                                operation.key (Value.to_elm argument);
                            declined =
                              Device.refused ~name
                                "the person did not let this call go out; ask them first";
                          })
                  (Api.operation api key))
        | _ -> None)
    | Read _ | Write _ | Edit _ | Grep _ | Shell _ | Run _ | Enter _ | Leave | Merge _ | Open _ | Duplicate _
    | Send _ | Receive _ ->
        None
  with
  | Some class_ -> class_
  | None -> (
  match (tool, os.allows.net) with
  | (Shell _ | Run _), _ :: _ ->
      Value.Egress
        {
          declined =
            Ok
              (V_record
              [
                ("code", V_number 126.);
                ( "out",
                  V_string
                    "the person did not let this command run: it carries content of the project \
                     and can reach the network" );
               ]);
        }
  | _, _ -> Handler.class_of [] tool)

type exposure = { reads : string list; inward : string list; outward : string list }

let exposure os calls =
  let networked = match os.allows.net with [] -> `Offline | _ :: _ -> `Networked in
  let legs (call : Lang.call) =
    match (call, networked) with
    | Kernel Agent_read, _ -> Some ("read", [ `Reads ])
    | Kernel Agent_grep, _ -> Some ("grep", [ `Reads ])
    | Kernel Agent_shell, `Offline -> Some ("shell", [ `Reads ])
    | Kernel Agent_shell, `Networked -> Some ("shell with --net", [ `Reads; `Inward; `Outward ])
    | Kernel Agent_hole, _ -> Some ("hole", [ `Inward ])
    | Kernel Agent_receive, _ -> Some ("receive", [ `Inward ])
    | Driver "person.ask", _ -> None
    | Driver name, _ -> Some (name, [ `Inward ])
    | Computed, _ -> Some ("a driver call", [ `Inward; `Outward ])
    | ( Kernel
          ( Agent_write | Agent_edit | Agent_enter | Agent_leave | Agent_merge | Agent_call | Agent_through
          | Agent_channel | Agent_duplicate | Agent_send | Task_succeed | Task_fail | Task_and_then | Task_map | Task_map_err | Task_on_error
          | Task_batch ),
        _ ) ->
        None
  in
  let giving leg =
    List.filter_map
      (fun call ->
        Option.bind (legs call) (fun (name, given) ->
            Option.map (fun _ -> name) (List.find_opt (( = ) leg) given)))
      calls
  in
  match (giving `Reads, giving `Inward, giving `Outward) with
  | (_ :: _ as reads), (_ :: _ as inward), (_ :: _ as outward) -> Some { reads; inward; outward }
  | _ -> None

let abi = 6

let imaged version os =
  let texts strings = `List (List.map (fun text -> `String text) strings) in
  Digest.BLAKE256.to_hex
    (Digest.BLAKE256.string
       (Yojson.Safe.to_string
          (`Assoc
             ([
               ("abi", `Int version);
               ( "offers",
                 texts
                   (List.filter_map
                      (fun (name, call) ->
                        Option.map (fun _ -> name) (List.find_opt (( = ) call) os.allows.offers))
                      calls) );
               ( "mounts",
                 `List
                   (List.map
                      (fun ((path : Tools.Path.t), (mount : Tools.mount)) ->
                        texts
                          [
                            (path :> string);
                            (match mount with
                            | Hidden -> "hidden"
                            | Readonly -> "readonly"
                            | Scratch -> "scratch");
                          ])
                      (List.sort compare os.allows.mounts)) );
               ( "reads",
                 match os.allows.reads with
                 | Anywhere -> `String "anywhere"
                 | Within paths -> texts (List.sort String.compare paths) );
               ("net", texts (List.sort String.compare os.allows.net));
               ( "boot",
                 `List
                   (List.map
                      (function
                        | Handler.Boot.Budget calls -> `Assoc [ ("budget", `Int calls) ]
                        | Policy -> `String "policy"
                        | Journal -> `String "journal")
                      (os.allows.boot :> Handler.Boot.layer list)) );
               ( "drivers",
                 texts
                   (List.map Device.source
                      (List.filter_map device os.allows.offers
                      @ List.map (fun api -> Device.Api api) os.allows.apis
                      @ List.sort_uniq compare
                          (List.filter_map
                             (fun (_, (handle : Kernel.Handle.t)) ->
                               match handle.reaches with
                               | Server "model" -> Some Device.Held_model
                               | Server "person" -> Some Device.Held_person
                               | Server "fetch" -> Some Device.Held_fetch
                               | Project | Under _ | Shell | Machine _ | Server _ | End _ -> None)
                             os.allows.handles))) );
               ("skills", texts (List.sort String.compare (List.map Lang.Skill.source (os.skills @ os.saved))));
               ("seconds", `Int os.allows.seconds);
               ("rules", texts (List.map (fun (rules, _) -> Lang.Skill.source rules) os.rules));
             ]
             @
             let handles =
               ( "handles",
                 `List
                   (List.map
                      (fun (name, handle) -> Value.held_to_json name handle)
                      os.allows.handles) )
             and roots = ("roots", texts (List.map (fun (root : Tools.Root.t) -> root.name) os.roots)) in
             match version with
             | 2 -> []
             | 3 -> [ handles ]
             | _ -> [ handles; roots ]))))

let image os = imaged abi os

let replays ~abi:logged ~image:recorded os =
  match (logged, os.allows.handles, os.roots) with
  | 2, _ :: _, _ -> Error "the log speaks ABI 2, which has no handles, and this OS grants handles"
  | 3, _, _ :: _ -> Error "the log speaks ABI 3, which has no roots, and this OS binds roots"
  | 4, handles, _
    when List.exists
           (fun (_, (handle : Kernel.Handle.t)) ->
             match handle.reaches with Server _ -> true | Project | Under _ | Shell | Machine _ | End _ -> false)
           handles ->
      Error "the log speaks ABI 4, which has no server handles, and this OS grants one"
  | 5, handles, _
    when List.exists
           (fun (_, (handle : Kernel.Handle.t)) ->
             match handle.reaches with
             | Server "model" | Project | Under _ | Shell | Machine _ | End _ -> false
             | Server _ -> true)
           handles ->
      Error "the log speaks ABI 5, whose only server handle is the model's, and this OS grants another"
  | (4 | 5), handles, _
    when List.exists
           (fun (_, (handle : Kernel.Handle.t)) ->
             match handle.reaches with End _ | Machine _ -> true | Project | Under _ | Shell | Server _ -> false)
           handles ->
      Error "the log speaks an ABI before 6, which has no channels or machines, and this OS grants one"
  | (2 | 3 | 4 | 5 | 6), _, _ -> (
      match String.equal (imaged logged os) recorded with
      | true -> Ok os
      | false ->
          Error
            ("the log was made on image " ^ recorded ^ ", and this OS is image " ^ imaged logged os
           ^ " under ABI " ^ string_of_int logged))
  | _, _, _ -> Error (Printf.sprintf "the log speaks ABI %d, and this teagent replays ABI 2 to 6" logged)

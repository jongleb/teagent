type t = {
  module_name : string;
  declarations : Ir.Ast.declaration list;
  constructors : (Data.Name.t * int) list;
}

module Json = struct
  type t =
    | Is_string
    | Is_bool
    | Is_number
    | Is_int
    | Is_null
    | Is_array
    | Is_object
    | Has_field
    | Unsafe_field
    | Length
    | Unsafe_index
    | Identity
    | Stringify
    | Is_valid
    | Unsafe_parse
    | Empty_array
    | Pushed
    | Empty_object
    | With_field
    | Keys
    | Problem

  let found (name : Data.Name.t) =
    match name with
    | Global { module_name = "Json"; exported_name } ->
        List.assoc_opt exported_name
          [
            ("isString", (Is_string, 1));
            ("isBool", (Is_bool, 1));
            ("isNumber", (Is_number, 1));
            ("isInt", (Is_int, 1));
            ("isNull", (Is_null, 1));
            ("isArray", (Is_array, 1));
            ("isObject", (Is_object, 1));
            ("hasField", (Has_field, 2));
            ("unsafeField", (Unsafe_field, 2));
            ("length", (Length, 1));
            ("unsafeIndex", (Unsafe_index, 2));
            ("identity", (Identity, 1));
            ("stringify", (Stringify, 2));
            ("isValid", (Is_valid, 1));
            ("unsafeParse", (Unsafe_parse, 1));
            ("emptyArray", (Empty_array, 0));
            ("pushed", (Pushed, 2));
            ("emptyObject", (Empty_object, 0));
            ("withField", (With_field, 3));
            ("keys", (Keys, 1));
            ("problem", (Problem, 1));
          ]
    | Global _ | Local _ -> None

  let of_name name = Option.map fst (found name)
end

module Js_array = struct
  type t =
    | Empty
    | Singleton
    | Length
    | Initialize
    | Initialize_from_list
    | Unsafe_get
    | Unsafe_set
    | Push
    | Foldl
    | Foldr
    | Map
    | Indexed_map
    | Slice
    | Append_n

  let found (name : Data.Name.t) =
    match name with
    | Global { module_name = "JsArray"; exported_name } ->
        List.assoc_opt exported_name
          [
            ("empty", (Empty, 0));
            ("singleton", (Singleton, 1));
            ("length", (Length, 1));
            ("initialize", (Initialize, 3));
            ("initializeFromList", (Initialize_from_list, 2));
            ("unsafeGet", (Unsafe_get, 2));
            ("unsafeSet", (Unsafe_set, 3));
            ("push", (Push, 2));
            ("foldl", (Foldl, 3));
            ("foldr", (Foldr, 3));
            ("map", (Map, 2));
            ("indexedMap", (Indexed_map, 3));
            ("slice", (Slice, 3));
            ("appendN", (Append_n, 3));
          ]
    | Global _ | Local _ -> None

  let of_name name = Option.map fst (found name)
end

module Live = struct
  type t = Perform | Listen

  let of_name (name : Data.Name.t) =
    match name with
    | Global { module_name = "Live"; exported_name = "perform" } -> Some Perform
    | Global { module_name = "Live"; exported_name = "listen" } -> Some Listen
    | Global _ | Local _ -> None
end

module Compiler = Dartea.Compiler.Make (struct
  let extension = "ir"
  let runtime_modules _ = []

  let platform_kernel name =
    match (Data.Kernel.agent_of_name name, Json.found name, Js_array.found name, Live.of_name name) with
    | Some kernel, _, _, _ -> Some (Data.Kernel.agent_arity kernel)
    | None, Some (_, arity), _, _ | None, None, Some (_, arity), _ -> Some arity
    | None, None, None, Some (Perform | Listen) -> Some 2
    | None, None, None, None -> None

  let through _ = None

  let emit_module ~blocks:_ ~arities ~constructors ~built:_ ~siblings
      ~typedecls:_ ~imports:_ ~exports:_ declarations =
    ( Ir.To_string.program
        (Ir.Of_optimized.convert ~arities ~constructors ~siblings declarations),
      [] )
end)

let found piece text =
  let rec at index =
    match index + String.length piece <= String.length text with
    | false -> None
    | true when String.equal (String.sub text index (String.length piece)) piece -> Some index
    | true -> at (index + 1)
  in
  at 0

let parsed source =
  Result.map_error
    (fun error ->
      Reporting.Report.to_string ~colours:false
        (Reporting.Sources.report (Reporting.Sources.of_list [ ("Skill.elm", source) ]) error))
    (Parse.Main.parse ~file:"Skill.elm" source)

let imported impls =
  List.filter_map
    (function Frontend.Impl.Import (thing : Frontend.Import_thing.t) -> Some thing | _ -> None)
    impls

let named device =
  match String.split_on_char ' ' (Device.source device) with
  | "module" :: name :: _ -> name
  | _ -> "Prelude"

module Skill = struct
  type agent = Whole | Naming of string list
  type t = { name : string; source : string; agent : agent; modules : string list }

  let of_source ~name:expected source =
    match
      ( found "Elm.Kernel" source,
        List.find_opt
          (fun (_, line) -> not (String.equal (Tools.revealed line) line))
          (List.mapi (fun index line -> (index + 1, line)) (String.split_on_char '\n' source)) )
    with
    | _, Some (number, line) ->
        Error
          (Printf.sprintf
             "line %d holds a character that does not show, which can hide text from a reader: %s"
             number (Tools.revealed line))
    | Some _, None ->
        Error
          "a skill cannot name `Elm.Kernel`: it reaches the world only through Agent and the \
           driver modules it imports"
    | None, None ->
        Result.bind (parsed source) (fun impls ->
            let imports = imported impls in
            Result.bind
              (Option.to_result
                 ~none:("a skill starts with `module " ^ expected ^ " exposing (...)`")
                 (List.find_map
                    (function
                      | Frontend.Impl.ModuleName name -> Some (Data.Located.unwrap name) | _ -> None)
                    impls))
              (fun name ->
                match
                  ( String.equal name expected,
                    List.mem name ("Main" :: "Agent" :: "Live" :: "Canvas" :: "Scheme" :: "Policy" :: List.map named Device.all) )
                with
                | true, false -> Ok name
                | false, _ -> Error ("the module is called " ^ name ^ ", not " ^ expected)
                | true, true -> Error (name ^ " is a module of teagent; give the skill another name"))
            |> Result.map (fun name ->
                   {
                     name;
                     source;
                     agent =
                       Option.fold ~none:(Naming [])
                         ~some:(fun (import : Frontend.Import_thing.t) ->
                           match import.exposing with
                           | Explicit (_ :: _ as exposed) ->
                               Naming
                                 (List.filter_map
                                    (function
                                      | Frontend.Exposing.Lower name -> Some (Data.Located.unwrap name)
                                      | Upper _ -> None)
                                    exposed)
                           | Explicit [] | Open -> Whole)
                         (List.find_opt
                            (fun (import : Frontend.Import_thing.t) ->
                              String.equal (Data.Located.unwrap import.name) "Agent")
                            imports);
                     modules =
                       List.map
                         (fun (import : Frontend.Import_thing.t) -> Data.Located.unwrap import.name)
                         imports;
                   }))

  let name skill = skill.name
  let source skill = skill.source
end

module Calls = struct
  type t = {
    dropped : Data.Kernel.agent list;
    plugged : Device.t list;
    skills : Skill.t list;
    handles : Kernel.Table.t;
  }

  let all = { dropped = []; plugged = Device.all; skills = []; handles = Kernel.Table.empty }

  let pure =
    {
      dropped =
        [ Agent_read; Agent_write; Agent_edit; Agent_grep; Agent_shell; Agent_hole; Agent_enter; Agent_leave; Agent_merge ];
      plugged = [];
      skills = [];
      handles = Kernel.Table.empty;
    }

  let taught skills calls =
    {
      calls with
      skills =
        List.fold_left
          (fun kept (skill : Skill.t) ->
            match List.find_opt (fun (other : Skill.t) -> String.equal other.name skill.name) kept with
            | Some _ -> kept
            | None -> kept @ [ skill ])
          calls.skills skills;
    }

  let handing handles calls = { calls with handles }
  let handles calls = calls.handles

  let without kernels calls = { calls with dropped = List.sort_uniq compare (kernels @ calls.dropped) }

  let plugging devices calls = { calls with plugged = calls.plugged @ devices }

  let unplugged devices calls =
    { calls with plugged = List.filter (fun device -> not (List.mem device devices)) calls.plugged }

  let cut { dropped; handles; _ } =
    let rec blocks text =
      Option.fold ~none:[ text ]
        ~some:(fun at ->
          String.sub text 0 at :: blocks (String.sub text (at + 3) (String.length text - at - 3)))
        (found "\n\n\n" text)
    in
    let gone block =
      Option.bind (found "Elm.Kernel.Agent." block) (fun at ->
          let start = at + String.length "Elm.Kernel.Agent." in
          match
            String.split_on_char '\n' (String.sub block start (String.length block - start))
          with
          | [] -> None
          | kernel :: _ ->
              Option.bind
                (Data.Kernel.agent_of_name (Data.Kernel.written_as "Agent" kernel))
                (fun kernel ->
                  Option.map
                    (fun _ ->
                      match String.split_on_char ' ' block with [] -> block | name :: _ -> name)
                    (List.find_opt (( = ) kernel) dropped)))
    in
    let granted =
      List.mapi
        (fun index (name, (handle : Kernel.Handle.t)) ->
          let rights separator =
            "{"
            ^ String.concat ","
                (List.map
                   (fun right ->
                     let field = Kernel.Right.name right in
                     " " ^ field ^ separator ^ String.capitalize_ascii field)
                   handle.rights)
            ^ " }"
          in
          ( name,
            Printf.sprintf "%s : Handle %s %s\n%s =\n    Handle %d %s\n" name
              (match handle.reaches with
              | Project | Under _ -> "Fs"
              | Shell | Machine _ -> "Shell"
              | Server _ -> "Server"
              | End { channel = Hosted { protocol; _ }; _ } -> "(End (" ^ protocol ^ "))"
              | End { channel = Made _; _ } -> "(End Never)")
              (rights " : ") name
              (index + 1)
              (rights " = ") ))
        (Kernel.Table.named handles)
    in
    let source =
      match granted with
      | [] -> Agent.source
      | _ :: _ ->
          let header, body =
            Option.fold ~none:(Agent.source, "")
              ~some:(fun at ->
                (String.sub Agent.source 0 at, String.sub Agent.source at (String.length Agent.source - at)))
              (found "\n    )\n" Agent.source)
          in
          String.concat ""
            [
              header;
              "\n    , Handle, Fs, Shell, Server, End, Read, Write, Exec, Call, Send, Receive\n    , readIn\n    , writeIn\n    , editIn\n    , grepIn\n    , shellIn\n    , duplicate\n    , channel\n    , send\n    , receive";
              String.concat "" (List.map (fun (name, _) -> "\n    , " ^ name) granted);
              body;
              "\n\n";
              Agent.handles;
              String.concat "" (List.map (fun (_, declaration) -> "\n\n" ^ declaration) granted);
            ]
    in
    match blocks source with
    | [] -> ("", [])
    | header :: declarations ->
        let kept, names =
          List.partition_map
            (fun block -> Option.fold ~none:(Either.Left block) ~some:Either.right (gone block))
            declarations
        in
        ( String.concat "\n\n\n"
            (String.concat "\n"
               (List.filter
                  (fun line ->
                    Option.is_none
                      (List.find_opt (fun name -> String.equal line ("    , " ^ name)) names))
                  (String.split_on_char '\n' header))
            :: kept),
          names )

  let settled calls =
    let removed = snd (cut calls) in
    let absent =
      List.map named (List.filter (fun device -> not (List.mem device calls.plugged)) Device.all)
    in
    let lacking installed (skill : Skill.t) =
      (match skill.agent with
      | Whole -> removed
      | Naming names -> List.filter (fun name -> List.mem name removed) names)
      @ List.filter
          (fun name ->
            List.mem name absent
            || List.exists (fun (other : Skill.t) -> String.equal other.name name) calls.skills
               && not (List.exists (fun (other : Skill.t) -> String.equal other.name name) installed))
          skill.modules
    in
    let rec settle installed =
      match List.partition (fun skill -> List.is_empty (lacking installed skill)) installed with
      | kept, [] -> kept
      | kept, _ :: _ -> settle kept
    in
    let installed = settle calls.skills in
    ( installed,
      List.filter_map
        (fun skill ->
          match lacking installed skill with [] -> None | missing -> Some (skill.Skill.name, missing))
        calls.skills )

  let modules calls skills =
    (("Agent", fst (cut calls))
    :: List.map (fun device -> (named device, Device.source device)) calls.plugged)
    @ List.map (fun (skill : Skill.t) -> (skill.name, skill.source)) skills

  let source calls =
    let signed text =
      String.concat "\n\n"
        (List.filter_map
           (fun block ->
             match String.split_on_char '\n' (String.trim block) with
             | first :: _
               when List.exists
                      (fun prefix -> String.starts_with ~prefix first)
                      [ "module "; "import "; "type " ] ->
                 Some (String.trim block)
             | lines ->
                 let rec signature kept = function
                   | [] -> None
                   | line :: rest -> (
                       match
                         ( String.length line > 0 && not (List.mem line.[0] [ ' '; '-'; '{' ]),
                           Option.is_some (found " : " line) )
                       with
                       | true, true -> Some (String.concat "\n" (List.rev (line :: kept)))
                       | _ -> signature (line :: kept) rest)
                 in
                 signature [] lines)
           (let rec blocks text =
              Option.fold ~none:[ text ]
                ~some:(fun at ->
                  String.sub text 0 at :: blocks (String.sub text (at + 3) (String.length text - at - 3)))
                (found "\n\n\n" text)
            in
            blocks text))
    in
    let listed, searched =
      List.partition_map
        (function
          | Device.Api api when List.length (Api.operations api) > 20 ->
              Either.Right
                (Printf.sprintf
                   "module %s: %d calls of %s, with their types; `Catalog.search \"words\"` returns \
                    the signatures of the calls that match, and so does the `search` tool"
                   (Api.name api) (List.length (Api.operations api)) (Api.base api))
          | device -> Either.Left device)
        calls.plugged
    in
    String.concat "\n\n"
      (List.map (fun (_, text) -> signed text) (modules { calls with plugged = listed } (fst (settled calls)))
      @ searched)
end

let linked ~roots (outcome : Dartea.Compiler.outcome) =
  let alive = Compiler.reach ~roots outcome.modules in
  List.filter_map
    (fun (linked : Dartea.Compiler.linkable) ->
      match
        ( List.filter
            (fun declaration ->
              Dartea.Compiler.Reached.mem
                (linked.module_name, Dartea.Compiler.name_of_declaration declaration)
                alive)
            linked.declarations,
          linked.constructors )
      with
      | [], [] -> None
      | reached, constructors ->
          Some
            {
              module_name = linked.module_name;
              declarations =
                Ir.Of_optimized.convert ~arities:linked.arities ~constructors
                  ~siblings:linked.siblings reached;
              constructors;
            })
    outcome.modules

let module_name source =
  Option.bind (Result.to_option (parsed source))
    (List.find_map (function
      | Frontend.Impl.ModuleName name -> Some (Data.Located.unwrap name)
      | _ -> None))

module Debug_uses = Canonicalization.Scope.Traversal (struct
  open Canonicalization
  module Resolve = Resolve_names

  type 'a t = (Data.Region.t * Data.Name.t) list
  type scope = Resolve.env

  let return _ = []
  let map uses ~f:_ = uses
  let both left right = left @ right
  let arrange = Fun.id

  let bind_scope (env : scope) (binders : Scope.binders) inner =
    let term_scope = env.term_scope in
    let visible =
      Scope.Binders.fold (fun name _ -> Resolve.Names.add name) binders.names term_scope.visible
    in
    inner { env with term_scope = { term_scope with visible } }

  let reference env (written : Data.Name.t Data.Located.t) =
    match Data.Name.base written.thing with
    | "toString" | "log" | "todo" -> (
        match Resolve.refers_to env Terms written.thing with
        | Ok (Global { module_name = "Debug"; _ } as name) -> [ (written.region, name) ]
        | Ok _ | Error _ -> [])
    | _ -> []

  let constructor _ _ = []
  let type_reference _ _ = []
end)

(* Look at resolved source names so even references that optimization would discard are reported. *)
let debug_reports files sources =
  let mentions (file : Project.Elm_file.t) = Option.is_some (found "Debug" file.content) in
  if not (List.exists mentions files) then []
  else
    let modules = List.map (fun file -> (file, Compiler.module_of file)) files in
    let dependencies = Lazy.force Compiler.prelude_modules @ List.map snd modules in
    List.concat_map
      (fun (file, (module_ : Canonical.Module.t)) ->
        if not (mentions file) then []
        else
          let env, _ = Canonicalization.Resolve_names.environment_of ~dependencies module_ in
          List.concat_map
            (fun declaration ->
              Debug_uses.declaration env (Canonicalization.Scope.Arranged.declaration () declaration))
            module_.top_declarations)
      modules
    |> List.sort (fun ((a : Data.Region.t), _) ((b : Data.Region.t), _) ->
           match String.compare a.file b.file with
           | 0 -> Int.compare a.start.offset b.start.offset
           | order -> order)
    |> List.map (fun (region, name) ->
           {
             Reporting.Report.title = "UNSUPPORTED DEBUG";
             region;
             suggestions = [];
             message =
               Reporting.Doc.stack
                 [
                   Reporting.Doc.words
                     ("`" ^ Data.Name.to_string name ^ "` is unavailable in interpreted programs.");
                   Reporting.Snippet.of_region (Reporting.Sources.source_of sources region) region;
                 ];
           })

let compilation_reports files sources = function
  | [] -> debug_reports files sources
  | errors -> List.map (Reporting.Sources.report sources) errors

let compile calls source =
  match found "Elm.Kernel" source with
  | Some _ ->
      Error
        "-- KERNEL ACCESS ---------------------------------------------------- Main.elm\n\n\
         A program cannot name `Elm.Kernel` directly: everything it does goes through Agent \
         and the other modules of this run, so write the call with them."
  | None ->
      let installed, withheld = Calls.settled calls in
      let rec reached names =
        match
          List.filter
            (fun (skill : Skill.t) ->
              (not (List.mem skill.name names))
              && List.exists
                   (fun (other : Skill.t) ->
                     List.mem other.name names && List.mem skill.name other.modules)
                   installed)
            installed
        with
        | [] -> List.filter (fun (skill : Skill.t) -> List.mem skill.name names) installed
        | more -> reached (names @ List.map (fun (skill : Skill.t) -> skill.name) more)
      in
      let files =
        List.map
          (fun (name, module_source) ->
            Project.Elm_file.of_path ~path:(name ^ ".elm") module_source)
          (let names =
             Result.fold ~error:(fun _ -> [])
               ~ok:(fun impls ->
                 List.map
                   (fun (import : Frontend.Import_thing.t) -> Data.Located.unwrap import.name)
                   (imported impls))
               (parsed source)
           in
           let skills = reached names in
           let wanted = names @ List.concat_map (fun (skill : Skill.t) -> skill.modules) skills in
           Calls.modules
             {
               calls with
               plugged = List.filter (fun device -> List.mem (named device) wanted) calls.plugged;
             }
             skills)
        @ [
            Project.Elm_file.of_path ~path:"Policy.elm" Policy.source;
            Project.Elm_file.of_path ~path:"Main.elm" source;
          ]
      in
      let outcome = Compiler.compile_modules ~entry:(Some "Main") (Project.Sources.of_list files) in
      let sources = Reporting.Sources.of_list outcome.sources in
      let refused reports =
        let hinted text =
          let maybe =
            "`String.toInt`, `List.head` and `Dict.get` return a `Maybe`: match `Just value` and \
             `Nothing`, not `Ok` and `Err`."
          in
          let rules =
            [
              ([ "`Ok` values"; "Maybe" ], maybe);
              ([ "`Err` values"; "Maybe" ], maybe);
              ( [ "`Just` values"; "Result" ],
                "This value is a `Result`: match `Ok value` and `Err problem`, not `Just` and \
                 `Nothing`." );
              ( [ "I cannot find a `Task." ],
                "There is no `Task` module: the task functions come from Agent and are written \
                 without a prefix, as `succeed`, `fail`, `andThen`, `map`, `mapErr`, `onError`, \
                 `batch` and `fromResult`." );
              ( [ "does not expose `Ok`" ],
                "`Result`, `Ok` and `Err` are already imported. To import a type with its \
                 constructors elsewhere, write `Type(..)`." );
              ( [ "does not expose `Just`" ],
                "`Maybe`, `Just` and `Nothing` are already imported. To import a type with its \
                 constructors elsewhere, write `Type(..)`." );
              ( [ "I cannot find a `List." ],
                "Only the core List functions exist (map, filter, filterMap, foldl, foldr, head, \
                 tail, take, drop, length, member, any, all, sort, sortBy, concat, concatMap, \
                 indexedMap, partition, unique and the like). To get the element at index n, \
                 write `List.head (List.drop n list)`." );
              ( [ "I cannot find a `IoErr` variant" ],
                "`IoErr` is a type, not a constructor. Its values are `NotFound path`, `Denied \
                 path` and `Conflict reason`. For failures of your own, declare your own error \
                 type." );
            ]
            @ List.map
                (fun name ->
                  ( [ "I cannot find a `" ^ name ^ "`" ],
                    "`" ^ name
                    ^ "` is not in Agent in this run: the OS the task runs under does not offer it, \
                       so solve the task without it." ))
                (snd (Calls.cut calls))
            @ List.map
                (fun (name, missing) ->
                  ( [ "`" ^ name ^ "`" ],
                    "`" ^ name
                    ^ "` is a skill this run does not install: it imports "
                    ^ String.concat " and " (List.map (fun piece -> "`" ^ piece ^ "`") missing)
                    ^ ", which the OS the task runs under does not offer, so solve the task \
                       without it." ))
                withheld
            @ List.map
                (fun word ->
                  ( [ "I was not expecting `" ^ word ^ "`" ],
                    "`" ^ word
                    ^ "` is a reserved word in Elm, so it cannot name a variable or a field; pick \
                       another name." ))
                [ "port"; "type"; "module"; "import"; "exposing"; "as"; "where"; "alias"; "effect" ]
          in
          let errors =
            List.sort_uniq String.compare
              (List.filter_map
                 (fun line ->
                   match String.split_on_char ' ' (String.trim line) with
                   | "Task" :: error :: _ -> Some error
                   | _ -> None)
                 (String.split_on_char '\n' text))
          in
          let hints =
            List.sort_uniq String.compare
              (List.filter_map
                 (fun (pieces, hint) ->
                   match List.filter (fun piece -> Option.is_none (found piece text)) pieces with
                   | [] -> Some hint
                   | _ :: _ -> None)
                 rules
              @ (match List.partition (String.equal "IoErr") errors with
                | _ :: _, _ :: _ ->
                    [
                      "These tasks fail with different error types. Convert an `IoErr` with \
                       `mapErr`, as in `read path |> mapErr ReadFailed`, or make `IoErr` the \
                       error type of `main`.";
                    ]
                | [], _ | _ :: _, [] -> []))
          in
          String.concat "\n\n" (text :: List.map (fun hint -> "Hint: " ^ hint) hints)
        in
        Error
          (String.concat "\n\n"
             (List.map
                (fun report -> hinted (Reporting.Report.to_string ~colours:false report))
                reports))
      in
      match
        ( compilation_reports files sources outcome.errors,
          List.concat_map
            (fun (linked : Dartea.Compiler.linkable) -> linked.warnings)
            outcome.modules,
          outcome.entry )
      with
      | (_ :: _ as reports), _, _ -> refused reports
      | [], (_ :: _ as warnings), _ ->
          refused (List.map (Reporting.Sources.warning sources) warnings)
      | [], [], None ->
          refused
            [
              Reporting.Sources.report sources
                (Reporting.Error.of_failure
                   (Diagnostic.Failure.about
                      (No_entry
                         {
                           module_name = "Main";
                           declaration = Dartea.Entry.declaration;
                         })));
            ]
      | ( [],
          [],
          Some
            ({
               Dartea.Entry.typ =
                 Typed.Type.TCustom
                   ( Data.Name.Global
                       { module_name = "Agent"; exported_name = "Task" },
                     [ _; _ ] );
               _;
             } as entry) ) ->
          Ok (linked ~roots:[ Dartea.Compiler.entry_root entry ] outcome)
      | [], [], Some entry ->
          refused
            [
              {
                Reporting.Report.title = "BAD MAIN TYPE";
                region = entry.region;
                suggestions = [];
                message =
                  Reporting.Doc.stack
                    [
                      Reporting.Doc.words "I cannot run `main`:";
                      Reporting.Snippet.of_region
                        (Reporting.Sources.source_of sources entry.region)
                        entry.region;
                      Reporting.Doc.words "Its type is:";
                      Reporting.Doc.indent 4
                        (Reporting.Doc.text (Reporting.Message.of_type entry.typ));
                      Reporting.Doc.words "But `main` must be a task from Agent:";
                      Reporting.Doc.indent 4 (Reporting.Doc.text "Task e a");
                      Reporting.Doc.words
                        "Hint: build it with `succeed`, `read`, `grep`, `andThen` and the other functions of Agent.";
                    ];
              };
            ]

let compile_modules calls sources ~entries =
  let reserved = "Main" :: "Agent" :: "Live" :: "Canvas" :: "Scheme" :: "Policy" :: List.map named (Device.all @ calls.Calls.plugged) in
  match
    ( List.find_opt (fun (_, source) -> Option.is_some (found "Elm.Kernel" source)) sources,
      List.find_opt (fun (name, _) -> List.mem name reserved) sources )
  with
  | Some (name, _), _ ->
      Error
        ("-- KERNEL ACCESS ---------------------------------------------------- " ^ name
       ^ ".elm\n\nA module cannot name `Elm.Kernel` directly.")
  | None, Some (name, _) ->
      Error
        ("-- RESERVED NAME ---------------------------------------------------- " ^ name
       ^ ".elm\n\n" ^ name ^ " is a module of teagent; give this module another name.")
  | None, None -> (
      let installed, _ = Calls.settled calls in
      let imports source =
        Result.fold ~error:(fun _ -> [])
          ~ok:(fun impls ->
            List.map (fun (import : Frontend.Import_thing.t) -> Data.Located.unwrap import.name) (imported impls))
          (parsed source)
      in
      let wanted =
        let rec grown names =
          match
            List.filter
              (fun (skill : Skill.t) ->
                List.mem skill.name names
                && List.exists (fun name -> not (List.mem name names)) skill.modules)
              installed
          with
          | [] -> names
          | more -> grown (List.sort_uniq String.compare (names @ List.concat_map (fun (skill : Skill.t) -> skill.modules) more))
        in
        grown (List.sort_uniq String.compare (List.concat_map (fun (_, source) -> imports source) sources))
      in
      let files =
        List.map
          (fun (name, source) -> Project.Elm_file.of_path ~path:(name ^ ".elm") source)
          (Calls.modules
             { calls with plugged = List.filter (fun device -> List.mem (named device) wanted) calls.plugged }
             (List.filter (fun (skill : Skill.t) -> List.mem skill.name wanted) installed)
          @ (("Live", Agent.live) :: ("Canvas", Agent.canvas) :: ("Scheme", Agent.scheme) :: sources))
      in
      let outcome = Compiler.compile_modules ~entry:None (Project.Sources.of_list files) in
      let sources = Reporting.Sources.of_list outcome.sources in
      match compilation_reports files sources outcome.errors with
      | _ :: _ as reports ->
          Error (String.concat "\n\n" (List.map (Reporting.Report.to_string ~colours:false) reports))
      | [] -> (
          let modules =
            linked
              ~roots:
                (List.map
                   (fun ({ module_name; name } : Value.global) ->
                     Data.Name.global ~module_name ~exported_name:name)
                   entries)
              outcome
          in
          match
            List.filter
              (fun ({ module_name; name } : Value.global) ->
                not
                  (List.exists
                     (fun compiled ->
                       String.equal compiled.module_name module_name
                       && List.exists
                            (fun (declaration : Ir.Ast.declaration) ->
                              String.equal declaration.name name)
                            compiled.declarations)
                     modules))
              entries
          with
          | [] -> Ok modules
          | missing ->
              Error
                (String.concat "\n"
                   (List.map
                      (fun ({ module_name; name } : Value.global) ->
                        Printf.sprintf "%s does not expose a declaration `%s`." module_name name)
                      missing))))

type call = Kernel of Data.Kernel.agent | Driver of string | Computed

let calls modules =
  let rec term (written : Ir.Ast.term) =
    match written with
    | T_return _ | T_jump _ | T_fail _ -> []
    | T_let { bind; body; _ } -> bound bind @ term body
    | T_if { consequent; alternative; _ } -> term consequent @ term alternative
    | T_switch { branches; default; _ } ->
        List.concat_map (fun (_, branch) -> term branch) branches
        @ Option.fold ~none:[] ~some:term default
    | T_join { definition; body; _ } -> term definition @ term body
  and bound (bind : Ir.Ast.bind) =
    match bind with
    | B_kernel { kernel = Platform { name; _ }; _ } ->
        Option.fold ~none:[] ~some:(fun kernel -> [ `Kernel kernel ]) (Data.Kernel.agent_of_name name)
    | B_call_closure { arguments = A_string name :: _; _ } -> [ `Named name ]
    | B_closure { body; _ } -> term body
    | B_atom _ | B_construct _ | B_cons _ | B_tuple _ | B_record _ | B_record_update _ | B_access _
    | B_call _ | B_call_closure _ | B_partial _ | B_primitive _
    | B_kernel { kernel = Language _; _ } ->
        []
  in
  List.sort_uniq compare
    (List.concat_map
       (fun (compiled : t) ->
         List.concat_map
           (fun (declaration : Ir.Ast.declaration) ->
             let found = term declaration.body in
             let kernels =
               List.filter_map
                 (function
                   | `Kernel
                       ((Data.Kernel.Agent_read | Agent_write | Agent_edit | Agent_grep
                        | Agent_shell | Agent_hole | Agent_enter | Agent_leave | Agent_merge | Agent_receive) as
                        kernel) ->
                       Some (Kernel kernel)
                   | `Kernel
                       ( Data.Kernel.Agent_call | Agent_through | Agent_channel | Agent_duplicate | Agent_send
                       | Task_succeed | Task_fail | Task_and_then
                       | Task_map | Task_map_err | Task_on_error | Task_batch )
                   | `Named _ ->
                       None)
                 found
             in
             match List.mem (`Kernel Data.Kernel.Agent_call) found with
             | false -> kernels
             | true -> (
                 match List.filter_map (function `Named name -> Some (Driver name) | `Kernel _ -> None) found with
                 | [] -> Computed :: kernels
                 | named -> named @ kernels))
           compiled.declarations)
       modules)

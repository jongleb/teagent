type shape =
  | Text
  | Whole
  | Fraction
  | Truth
  | Empty
  | Raw
  | Listed of shape
  | Record of field list
  | Alias of string
  | Union of union

and union = { name : string; variants : variant * variant list }
and variant = { constructor : string; tag : string; carries : payload }
and payload = Bare | Tuple of shape list
and field = { elm : string; json : string; shape : shape; presence : presence }
and presence = Required | Optional

type meth = Get | Head | Post | Put | Patch | Delete
type place = Path | Query
type parameter = { field : field; place : place }

type operation = {
  key : string;
  meth : meth;
  path : string;
  parameters : parameter list;
  body : field option;
  result : shape;
  summary : string;
}

type credential = Anonymous | Bearer of string | Keyed of { header : string; variable : string }

type t = {
  name : string;
  base : string;
  credential : credential;
  aliases : (string * shape) list;
  operations : operation list;
}

(** Where the name of a union found in the document comes from. *)
type called =
  | Component of string  (** The component it is, by its Elm name. *)
  | Hinted of string * string list  (** What stands around it; the first name still free is taken. *)

(** Where a schema stands in the document. *)
type spot = {
  scopes : Yojson.Safe.t list;  (** The nodes its references start from, the nearest first. *)
  progress : (Yojson.Safe.t * string) list;  (** The references being read around it. *)
  owner : string;  (** The operation or the named schema it is a part of. *)
  called : called;
}

let member key = function `Assoc fields -> List.assoc_opt key fields | _ -> None
let text = function Some (`String value) -> Some value | _ -> None

let named case raw =
  let pieces =
    List.filter
      (fun piece -> String.length piece > 0)
      (String.split_on_char ' '
         (String.map (function ('a' .. 'z' | 'A' .. 'Z' | '0' .. '9') as kept -> kept | _ -> ' ') raw))
  in
  let joined =
    String.concat ""
      (List.mapi
         (fun index piece ->
           match (index, case) with
           | 0, `Lower -> String.uncapitalize_ascii piece
           | _ -> String.capitalize_ascii piece)
         pieces)
  in
  let started =
    match String.to_seq joined () with
    | Seq.Nil -> ( match case with `Lower -> "value" | `Upper -> "Value")
    | Seq.Cons ('0' .. '9', _) -> ( match case with `Lower -> "n" | `Upper -> "N") ^ joined
    | Seq.Cons _ -> joined
  in
  let reserved =
    match case with
    | `Lower ->
        [ "type"; "port"; "module"; "import"; "exposing"; "as"; "where"; "alias"; "effect"; "case";
          "of"; "let"; "in"; "if"; "then"; "else"; "infix"; "arguments" ]
    | `Upper ->
        [ "List"; "Maybe"; "String"; "Int"; "Float"; "Bool"; "Char"; "Result"; "Task"; "Never";
          "Order"; "ApiErr"; "Dict"; "Set"; "Array"; "Ok"; "Err"; "Just"; "Nothing"; "True"; "False";
          "Declined"; "Unreachable"; "Failed"; "Unexpected" ]
  in
  match List.mem started reserved with true -> started ^ "_" | false -> started

let distinct names =
  List.rev
    (fst
       (List.fold_left
          (fun (kept, seen) name ->
            let rec free count =
              let candidate = match count with 1 -> name | _ -> name ^ string_of_int count in
              match List.mem candidate seen with true -> free (count + 1) | false -> candidate
            in
            let chosen = free 1 in
            (chosen :: kept, chosen :: seen))
          ([], []) names))

let method_name = function
  | Get -> "GET"
  | Head -> "HEAD"
  | Post -> "POST"
  | Put -> "PUT"
  | Patch -> "PATCH"
  | Delete -> "DELETE"

let parsed ~name ~base ~token ~only document =
  let opened scopes schema = Option.fold ~none:scopes ~some:(fun _ -> schema :: scopes) (member "$defs" schema) in
  let pointed scopes schema =
    let rec sought pointer = function
      | [] -> None
      | holder :: outer as scopes ->
          Option.fold ~none:(sought pointer outer)
            ~some:(fun target -> Some ((holder, pointer), scopes, target))
            (List.fold_left
               (fun found key -> Option.bind found (member key))
               (Some holder)
               (List.filteri (fun index _ -> index > 0) (String.split_on_char '/' pointer)))
    in
    Option.bind (text (member "$ref" schema)) (fun pointer ->
        match String.starts_with ~prefix:"#/" pointer with true -> sought pointer scopes | false -> None)
  in
  let refers (holder, pointer) (other, known) = other == holder && String.equal known pointer in
  let resolved scopes schema =
    let rec followed seen scopes schema =
      let scopes = opened scopes schema in
      match pointed scopes schema with
      | Some (reference, scopes, target) when not (List.exists (refers reference) seen) ->
          followed (reference :: seen) scopes target
      | Some _ | None -> (scopes, schema)
    in
    followed [] scopes schema
  in
  let choices schema =
    match (member "oneOf" schema, member "anyOf" schema) with
    | Some (`List choices), None | None, Some (`List choices) -> choices
    | _ -> []
  in
  let alternatives scopes schema =
    let tag schema =
      match (member "const" schema, member "type" schema) with
      | Some (`String tag), (None | Some (`String "string")) -> Some tag
      | _ -> None
    in
    let read choice =
      let scopes, choice = resolved scopes choice in
      match (tag choice, member "type" choice, member "enum" choice, member "prefixItems" choice) with
      | Some tag, _, _, _ -> [ Some (tag, None) ]
      | None, Some (`String "string"), Some (`List (_ :: _ as words)), _ ->
          List.map (function `String word -> Some (word, None) | _ -> None) words
      | None, Some (`String "array"), _, Some (`List (head :: payload)) -> (
          let length = 1 + List.length payload in
          match (member "items" choice, member "minItems" choice, member "maxItems" choice) with
          | Some (`Assoc _ | `List _), _, _ -> [ None ]
          | _, Some (`Int least), _ when least > length -> [ None ]
          | _, _, Some (`Int most) when most < length -> [ None ]
          | _, _, _ -> [ Option.map (fun tag -> (tag, Some (scopes, payload))) (tag head) ])
      | _, _, _, _ -> [ None ]
    in
    let found = List.concat_map read (choices schema) in
    let tagged = List.filter_map Fun.id found in
    match List.compare_lengths found (List.sort_uniq String.compare (List.map fst tagged)) with
    | 0 -> tagged
    | _ -> []
  in
  let aliased =
    match Option.bind (member "components" document) (member "schemas") with
    | Some (`Assoc entries) ->
        List.combine entries (distinct (List.map (fun (key, _) -> named `Upper key) entries))
    | _ -> []
  in
  let unused taken names =
    let taken = List.sort_uniq String.compare taken in
    List.filteri (fun index _ -> index >= List.length taken) (distinct (taken @ names))
  in
  let aliases = ref [] and known = ref [] in
  let constructors =
    ref
      ([ "LT"; "EQ"; "GT" ]
      @ List.filter_map
          (fun ((_, schema), alias) ->
            let scopes, schema = resolved [ document ] schema in
            match
              ( alternatives scopes schema,
                List.filter_map
                  (fun key -> member key schema)
                  [ "properties"; "allOf"; "oneOf"; "anyOf" ] )
            with
            | [], _ :: _ -> Some alias
            | _, _ -> None)
          aliased)
  in
  let free taken called =
    let name, others, components =
      match called with
      | Component alias ->
          (alias, [], List.filter (fun other -> not (String.equal other alias)) (List.map snd aliased))
      | Hinted (name, others) ->
          (named `Upper name, List.map (named `Upper) others, List.map snd aliased)
    in
    let taken = taken @ components @ List.map fst !aliases in
    Option.value ~default:name
      (List.find_opt
         (fun name -> not (List.mem name taken))
         ((name :: others) @ unused taken [ name ]))
  in
  let rec shaped spot schema =
    let spot = { spot with scopes = opened spot.scopes schema } in
    match text (member "$ref" schema) with
    | Some pointer ->
        Option.value ~default:(Raw, Required)
          (Option.bind (pointed spot.scopes schema) (fun (reference, _, _) ->
               match
                 ( List.find_opt (refers reference) spot.progress,
                   List.find_opt (fun (other, _) -> refers reference other) !known )
               with
               | Some _, _ -> None
               | None, Some (_, shape) -> Some shape
               | None, None ->
                   let within prefix =
                     let length = String.length prefix in
                     match String.starts_with ~prefix pointer with
                     | true -> Some (String.sub pointer length (String.length pointer - length))
                     | false -> None
                   in
                   let scopes, target = resolved spot.scopes schema in
                   let progress = reference :: spot.progress in
                   let kept shape presence =
                     known := (reference, (shape, presence)) :: !known;
                     (shape, presence)
                   in
                   match (within "#/components/schemas/", within "#/$defs/") with
                   | Some component, _ ->
                       Option.map
                         (fun (_, alias) ->
                           match shaped { scopes; progress; owner = alias; called = Component alias } target with
                           | (Record _ as record), presence ->
                               aliases := !aliases @ [ (alias, record) ];
                               kept (Alias alias) presence
                           | (Union _ as union), presence -> kept union presence
                           | other -> other)
                         (List.find_opt (fun ((key, _), _) -> String.equal key component) aliased)
                   | None, Some definition ->
                       let called = Hinted (definition, [ spot.owner ^ " " ^ definition ]) in
                       Some
                         (match shaped { scopes; progress; owner = definition; called } target with
                         | (Record _ as record), presence -> (
                             match List.find_opt (fun (_, shape) -> shape = record) !aliases with
                             | Some (alias, _) -> kept (Alias alias) presence
                             | None ->
                                 let alias = free !constructors called in
                                 aliases := !aliases @ [ (alias, record) ];
                                 constructors := alias :: !constructors;
                                 kept (Alias alias) presence)
                         | (Union _ as union), presence -> kept union presence
                         | other -> other)
                   | None, None -> Some (shaped { spot with scopes; progress } target)))
    | None -> (
        let absent, present =
          List.partition (fun choice -> text (member "type" choice) = Some "null") (choices schema)
        in
        match (member "allOf" schema, absent, present) with
        | None, _ :: _, [ inner ] -> (fst (shaped spot inner), Optional)
        | _, _, _ -> (plain spot schema, Required))
  and valued spot schema = match shaped spot schema with shape, Required -> shape | _, Optional -> Raw
  and plain spot schema =
    let kinds =
      match member "type" schema with
      | Some (`String kind) -> [ kind ]
      | Some (`List kinds) -> List.filter_map (function `String kind -> Some kind | _ -> None) kinds
      | _ -> []
    in
    match (member "allOf" schema, member "oneOf" schema, member "anyOf" schema) with
    | Some (`List parts), _, _ ->
        let spot = { spot with called = Hinted (spot.owner ^ " part", []) } in
        let fields =
          List.concat_map
            (fun part ->
              match valued spot part with
              | Record fields -> fields
              | Alias alias -> (
                  match List.assoc_opt alias !aliases with Some (Record fields) -> fields | _ -> [])
              | _ -> [])
            parts
        in
        Record
          (List.fold_left
             (fun kept (field : field) ->
               match List.find_opt (fun (other : field) -> String.equal other.json field.json) kept with
               | Some _ -> kept
               | None -> kept @ [ field ])
             [] fields)
    | _, Some _, _ | _, _, Some _ -> (
        let carried =
          List.map
            (fun (tag, payload) ->
              ( tag,
                Option.fold ~none:Bare
                  ~some:(fun (scopes, schemas) ->
                    let called =
                      match spot.called with
                      | Component alias -> Hinted (alias ^ " " ^ tag, [])
                      | Hinted (name, others) ->
                          Hinted (name ^ " " ^ tag, List.map (fun other -> other ^ " " ^ tag) others)
                    in
                    Tuple (List.map (valued { spot with scopes; called }) schemas))
                  payload ))
            (alternatives spot.scopes schema)
        in
        let same = function
          | _, Union { variants = first, rest; _ } ->
              List.map (fun { tag; carries; _ } -> (tag, carries)) (first :: rest) = carried
          | _, _ -> false
        in
        match List.find_opt same !aliases with
        | Some (_, union) -> union
        | None -> (
            match
              List.map2
                (fun (tag, carries) constructor -> { constructor; tag; carries })
                carried
                (unused !constructors (List.map (fun (tag, _) -> named `Upper tag) carried))
            with
            | [] -> Raw
            | first :: rest ->
                let name = free [] spot.called in
                let union = Union { name; variants = (first, rest) } in
                constructors := List.map (fun { constructor; _ } -> constructor) (first :: rest) @ !constructors;
                aliases := !aliases @ [ (name, union) ];
                union))
    | _ -> (
        match List.filter (fun kind -> not (String.equal kind "null")) kinds with
        | [ "string" ] -> Text
        | [ "integer" ] -> Whole
        | [ "number" ] -> Fraction
        | [ "boolean" ] -> Truth
        | [ "array" ] ->
            Listed (Option.fold ~none:Raw ~some:(valued spot) (member "items" schema))
        | [ "object" ] | [] -> (
            match member "properties" schema with
            | Some (`Assoc (_ :: _ as properties)) ->
                let required =
                  match member "required" schema with
                  | Some (`List keys) -> List.filter_map (function `String key -> Some key | _ -> None) keys
                  | _ -> []
                in
                Record
                  (List.map2
                     (fun (key, property) elm ->
                       let _, target = resolved spot.scopes property in
                       let called = Hinted (key, [ spot.owner ^ " " ^ key ]) in
                       let shape, presence = shaped { spot with called } property in
                       {
                         elm;
                         json = key;
                         shape;
                         presence =
                           (match
                              ( List.mem key required,
                                member "nullable" target,
                                member "type" target )
                            with
                           | true, Some (`Bool true), _ -> Optional
                           | true, _, Some (`List kinds) when List.mem (`String "null") kinds -> Optional
                           | true, _, _ -> presence
                           | false, _, _ -> Optional);
                       })
                     properties
                     (distinct (List.map (fun (key, _) -> named `Lower key) properties)))
            | _ -> Raw)
        | _ -> Raw)
  in
  let content spot message =
    Option.bind (member "content" message) (function
      | `Assoc types ->
          Option.bind
            (List.find_opt
               (fun (kind, _) ->
                 String.equal kind "application/json" || String.ends_with ~suffix:"+json" kind)
               types)
            (fun (_, media) -> Option.map (valued spot) (member "schema" media))
      | _ -> None)
  in
  let operations =
    match member "paths" document with
    | Some (`Assoc paths) ->
        List.concat_map
          (fun (path, item) ->
            let shared = match member "parameters" item with Some (`List shared) -> shared | _ -> [] in
            List.filter_map
              (fun (word, meth) ->
                Option.bind (member word item) (fun operation ->
                    let identifier =
                      Option.value ~default:(word ^ " " ^ path) (text (member "operationId" operation))
                    in
                    match (only, List.find_opt (String.equal identifier) only) with
                    | _ :: _, None -> None
                    | [], _ | _ :: _, Some _ ->
                        let spot scopes name others =
                          { scopes; progress = []; owner = identifier; called = Hinted (name, others) }
                        in
                        let parameters =
                          List.filter_map
                            (fun parameter ->
                              let scopes, parameter = resolved [ document ] parameter in
                              Option.bind (text (member "name" parameter)) (fun key ->
                                  Option.map
                                    (fun place ->
                                      let shape, presence =
                                        Option.fold ~none:(Raw, Required)
                                          ~some:(shaped (spot scopes key [ identifier ^ " " ^ key ]))
                                          (member "schema" parameter)
                                      in
                                      ( key,
                                        place,
                                        (match shape with
                                        | (Text | Whole | Fraction | Truth | Union _) as plain -> plain
                                        | Listed ((Text | Whole | Fraction | Truth | Union _) as plain) -> Listed plain
                                        | _ -> Raw),
                                        match (place, member "required" parameter) with
                                        | Path, _ -> Required
                                        | Query, Some (`Bool true) -> presence
                                        | Query, _ -> Optional ))
                                    (match text (member "in" parameter) with
                                    | Some "path" -> Some Path
                                    | Some "query" -> Some Query
                                    | Some _ | None -> None)))
                            (shared
                            @ match member "parameters" operation with Some (`List own) -> own | _ -> [])
                        in
                        let parameters =
                          List.fold_left
                            (fun kept ((key, place, _, _) as parameter) ->
                              match
                                List.find_opt
                                  (fun (other, other_place, _, _) -> String.equal other key && other_place = place)
                                  kept
                              with
                              | Some found -> List.filter (fun old -> not (old == found)) kept @ [ parameter ]
                              | None -> kept @ [ parameter ])
                            [] parameters
                        in
                        let body =
                          Option.bind (member "requestBody" operation) (fun body ->
                              let scopes, body = resolved [ document ] body in
                              Option.map
                                (fun shape ->
                                  {
                                    elm = "body";
                                    json = "";
                                    shape;
                                    presence =
                                      (match member "required" body with
                                      | Some (`Bool true) -> Required
                                      | _ -> Optional);
                                  })
                                (content (spot scopes (identifier ^ " body") []) body))
                        in
                        let names =
                          distinct
                            (List.map (fun (key, _, _, _) -> named `Lower key) parameters
                            @ Option.fold ~none:[] ~some:(fun (field : field) -> [ field.elm ]) body)
                        in
                        Some
                          {
                            key = named `Lower identifier;
                            meth;
                            path;
                            parameters =
                              List.map2
                                (fun (key, place, shape, presence) elm ->
                                  { field = { elm; json = key; shape; presence }; place })
                                parameters
                                (List.filteri (fun index _ -> index < List.length parameters) names);
                            body =
                              Option.map
                                (fun (field : field) -> { field with elm = List.nth names (List.length parameters) })
                                body;
                            result =
                              (match member "responses" operation with
                              | Some (`Assoc responses) ->
                                  Option.fold ~none:Raw
                                    ~some:(fun (_, response) ->
                                      let scopes, response = resolved [ document ] response in
                                      Option.value ~default:Empty
                                        (content (spot scopes (identifier ^ " result") []) response))
                                    (List.find_opt
                                       (fun (code, _) -> String.length code = 3 && Char.equal code.[0] '2')
                                       (List.sort compare responses))
                              | _ -> Raw);
                            summary =
                              Option.value ~default:""
                                (Option.fold ~none:(text (member "description" operation)) ~some:Option.some
                                   (text (member "summary" operation)));
                          }))
              [ ("get", Get); ("head", Head); ("post", Post); ("put", Put); ("patch", Patch); ("delete", Delete) ])
          paths
    | _ -> []
  in
  let operations =
    List.map2 (fun operation key -> { operation with key }) operations
      (distinct (List.map (fun operation -> operation.key) operations))
  in
  let server =
    Option.bind (member "servers" document) (function
      | `List (first :: _) -> text (member "url" first)
      | _ -> None)
  in
  match (operations, Option.fold ~none:server ~some:Option.some base) with
  | _, _
    when Option.is_some (List.find_opt (String.equal name) [ "Main"; "Agent"; "Policy"; "Fetch"; "Model"; "Catalog" ])
         || not (String.equal (named `Upper name) name) ->
      Error ("an API is named like an Elm module of its own, such as Github; " ^ name ^ " cannot be one")
  | [], _ -> Error "it has no operation teagent can call (or none of those listed in operations)"
  | _, None -> Error "it names no server: give base, such as https://api.example.com"
  | _ :: _, Some base when not (String.starts_with ~prefix:"https://" base || String.starts_with ~prefix:"http://" base) ->
      Error ("its base is not an http or https URL: " ^ base)
  | _ :: _, Some base ->
      let keyed =
        Option.bind
          (Option.bind (member "components" document) (member "securitySchemes"))
          (function
            | `Assoc schemes ->
                List.find_map
                  (fun (_, scheme) ->
                    match (text (member "type" scheme), text (member "in" scheme)) with
                    | Some "apiKey", Some "header" -> text (member "name" scheme)
                    | _ -> None)
                  schemes
            | _ -> None)
      in
      Ok
        {
          name;
          base =
            (match String.ends_with ~suffix:"/" base with
            | true -> String.sub base 0 (String.length base - 1)
            | false -> base);
          credential =
            (match (token, keyed) with
            | None, _ -> Anonymous
            | Some variable, None -> Bearer variable
            | Some variable, Some header -> Keyed { header; variable });
          aliases = !aliases;
          operations;
        }

let name api = api.name
let base api = api.base
let credential api = api.credential
let operations api = api.operations
let operation api key = List.find_opt (fun operation -> String.equal operation.key key) api.operations
let alias api name = Option.value ~default:Raw (List.assoc_opt name api.aliases)

let rec typed shape =
  match shape with
  | Text | Raw -> "String"
  | Whole -> "Int"
  | Fraction -> "Float"
  | Truth -> "Bool"
  | Empty -> "()"
  | Alias name | Union { name; _ } -> name
  | Listed inner -> "List " ^ atom inner
  | Record [] -> "{}"
  | Record fields ->
      "{ "
      ^ String.concat ", " (List.map (fun (field : field) -> field.elm ^ " : " ^ slot field) fields)
      ^ " }"

and atom shape = match shape with Listed _ -> "(" ^ typed shape ^ ")" | _ -> typed shape
and slot (field : field) = match field.presence with Required -> typed field.shape | Optional -> "Maybe " ^ atom field.shape

let arguments operation =
  List.partition
    (fun (field : field) -> match field.presence with Required -> true | Optional -> false)
    (List.map (fun (parameter : parameter) -> parameter.field) operation.parameters
    @ Option.to_list operation.body)

let signature operation =
  let required, optional = arguments operation in
  operation.key ^ " : "
  ^ String.concat ""
      (List.map
         (fun fields -> typed (Record fields) ^ " -> ")
         (List.filter (fun fields -> not (List.is_empty fields)) [ required; optional ]))
  ^ "Task ApiErr " ^ atom operation.result

let declaration api name =
  Option.map
    (function
      | Union { variants = first, rest; _ } ->
          "type " ^ name ^ "\n    = "
          ^ String.concat "\n    | "
              (List.map
                 (fun { constructor; carries; _ } ->
                   String.concat " "
                     (constructor :: (match carries with Bare -> [] | Tuple shapes -> List.map atom shapes)))
                 (first :: rest))
      | Record (_ :: _ as fields) ->
          "type alias " ^ name ^ " =\n    { "
          ^ String.concat "\n    , " (List.map (fun (field : field) -> field.elm ^ " : " ^ slot field) fields)
          ^ "\n    }"
      | other -> "type alias " ^ name ^ " =\n    " ^ typed other)
    (List.assoc_opt name api.aliases)

let source api =
  let options operation = operation.key ^ "Options" in
  String.concat "\n\n\n"
    ([
       "module " ^ api.name ^ " exposing\n    ( ApiErr(..)\n"
       ^ String.concat ""
           (List.map
              (fun name -> "    , " ^ name ^ "\n")
              (List.map
                 (function name, Union _ -> name ^ "(..)" | name, _ -> name)
                 api.aliases
              @ List.concat_map
                  (fun operation ->
                    match arguments operation with
                    | _, [] -> [ operation.key ]
                    | _, _ :: _ -> [ operation.key; options operation ])
                  api.operations))
       ^ "    )\n\nimport Agent exposing (Task)";
       "type ApiErr\n    = Declined String\n    | Unreachable String\n    | Failed Int String\n    | Unexpected String";
     ]
    @ List.filter_map (fun (name, _) -> declaration api name) api.aliases
    @ List.concat_map
        (fun operation ->
          let required, optional = arguments operation in
          let call = "Elm.Kernel.Agent.call \"api." ^ api.name ^ "." ^ operation.key ^ "\"" in
          (signature operation ^ "\n" ^ operation.key
          ^
          match (required, optional) with
          | [], [] -> " =\n    " ^ call ^ " { options = {}, required = {} }"
          | _ :: _, [] -> " required =\n    " ^ call ^ " { options = {}, required = required }"
          | [], _ :: _ -> " options =\n    " ^ call ^ " { options = options, required = {} }"
          | _ :: _, _ :: _ -> " required options =\n    " ^ call ^ " { options = options, required = required }")
          ::
          (match optional with
          | [] -> []
          | _ :: _ ->
              [
                options operation ^ " : " ^ typed (Record optional) ^ "\n" ^ options operation ^ " =\n    { "
                ^ String.concat "\n    , " (List.map (fun (field : field) -> field.elm ^ " = Nothing") optional)
                ^ "\n    }";
              ]))
        api.operations)
  ^ "\n"

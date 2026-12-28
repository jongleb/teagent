type typ =
  | Unit
  | Applied of string * typ list
  | Fields of (string * typ) list
  | Arrow of typ * typ

type expression =
  | Name of string
  | Record of (string * expression) list
  | Call of { name : string; argument : expression }

type variant = string * typ list

type declaration =
  | Custom of { name : string; variants : variant * variant list }
  | Alias of { name : string; typ : typ }
  | Value of { name : string; typ : typ; parameters : string list; body : expression }

type import = { from : string; exposed : string * string list }
type t = { name : string; imports : import list; declarations : declaration * declaration list }

(** The names a generated module cannot declare. *)
module Reserved = struct
  (** Words that cannot name a value or a field; written in lower case. *)
  type word =
    | Type
    | Port
    | Module
    | Import
    | Exposing
    | As
    | Where
    | Alias
    | Effect
    | Case
    | Of
    | Let
    | In
    | If
    | Then
    | Else
    | Infix
    | Arguments
  [@@deriving enumerate, variants]

  (** Types and constructors every generated module already sees. *)
  type known =
    | List
    | Maybe
    | String
    | Int
    | Float
    | Bool
    | Char
    | Result
    | Task
    | Never
    | Order
    | ApiErr
    | Dict
    | Set
    | Array
    | Ok
    | Err
    | Just
    | Nothing
    | True
    | False
    | Declined
    | Unreachable
    | Failed
    | Unexpected
  [@@deriving enumerate, variants]

  type t = Word of word | Known of known [@@deriving enumerate]

  let names =
    List.map
      (function
        | Word word -> String.uncapitalize_ascii (Variants_of_word.to_name word)
        | Known known -> Variants_of_known.to_name known)
      all
end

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
  match List.mem started Reserved.names with true -> started ^ "_" | false -> started

let free ~taken name =
  let rec counted count =
    let candidate = match count with 1 -> name | _ -> name ^ string_of_int count in
    match List.mem candidate taken with true -> counted (count + 1) | false -> candidate
  in
  counted 1

let distinct ~taken names =
  List.rev
    (fst
       (List.fold_left
          (fun (kept, taken) name ->
            let chosen = free ~taken name in
            (chosen :: kept, chosen :: taken))
          ([], taken) names))

let braced layout = function
  | [] -> "{}"
  | fields ->
      let separator, closing = match layout with `Wide -> (", ", " }") | `Tall -> ("\n    , ", "\n    }") in
      "{ " ^ String.concat separator fields ^ closing

let rec typed layout = function
  | Unit -> "()"
  | Applied (name, arguments) -> String.concat " " (name :: List.map atom arguments)
  | Fields fields -> braced layout (List.map (fun (name, typ) -> annotated name typ) fields)
  | Arrow (Arrow _ as argument, result) -> atom argument ^ " -> " ^ typed `Wide result
  | Arrow (argument, result) -> typed `Wide argument ^ " -> " ^ typed `Wide result

and atom typ =
  match typ with
  | Applied (_, _ :: _) | Arrow _ -> "(" ^ typed `Wide typ ^ ")"
  | Applied (_, []) | Unit | Fields _ -> typed `Wide typ

and annotated name typ = name ^ " : " ^ typed `Wide typ

let declared = function
  | Custom { name; variants = first, rest } ->
      "type " ^ name ^ "\n    = "
      ^ String.concat "\n    | "
          (List.map
             (fun (constructor, carried) -> String.concat " " (constructor :: List.map atom carried))
             (first :: rest))
  | Alias { name; typ } -> "type alias " ^ name ^ " =\n    " ^ typed `Tall typ
  | Value { name; typ; parameters; body } ->
      let rec expressed layout = function
        | Name name -> name
        | Record fields ->
            braced layout (List.map (fun (name, value) -> name ^ " = " ^ expressed `Wide value) fields)
        | Call { name; argument } -> "Elm.Kernel.Agent.call \"" ^ name ^ "\" " ^ expressed `Wide argument
      in
      annotated name typ ^ "\n" ^ String.concat " " (name :: parameters) ^ " =\n    " ^ expressed `Tall body

let printed { name; imports; declarations = first, rest } =
  let exposed = function
    | Custom { name; _ } -> name ^ "(..)"
    | Alias { name; _ } | Value { name; _ } -> name
  in
  String.concat "\n\n\n"
    (String.concat "\n"
       (("module " ^ name ^ " exposing\n    ( " ^ String.concat "\n    , " (List.map exposed (first :: rest)) ^ "\n    )\n")
       :: List.map
            (fun { from; exposed = first, rest } ->
              "import " ^ from ^ " exposing (" ^ String.concat ", " (first :: rest) ^ ")")
            imports)
    :: List.map declared (first :: rest))
  ^ "\n"

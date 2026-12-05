(** Local variables of a running program, by name. *)
module Scope = Map.Make (String)

(** A top-level name: a declaration or a constructor of [module_name]. *)
type global = { module_name : string; name : string }

(** Where some of a value's content came from, other than the program's own text. *)
type source =
  | File of string  (** A file of the project, read with [read]. *)
  | Search of string  (** Lines that [grep] found under this glob. *)
  | Command  (** What a shell command printed. *)
  | Child  (** The changes a spawned process made. *)
  | Driver of string  (** What a driver call answered, such as [fetch.get]. *)

(** A runtime value of a Dartea program. *)
type t =
  | V_number of float  (** Int and Float alike, as in Dartea's JavaScript runtime. *)
  | V_string of string
  | V_char of string
  | V_bool of bool
  | V_unit
  | V_list of t list
  | V_tuple of t list
  | V_record of (string * t) list  (** Fields sorted by label. *)
  | V_constr of { constructor : global; arguments : t list }
  | V_closure of closure
  | V_task of task
  | V_json of Yojson.Safe.t  (** What [Json.Encode] builds and [Json.Decode] reads. *)
  | V_labelled of { sources : source list; value : t }
      (** [value] holds content from [sources]; never a task and never labelled itself. *)

(** A function: [body] runs in [scope]; top-level names resolve against [home]. *)
and closure = {
  home : string;
  parameters : string list;
  scope : t Scope.t;
  body : Ir.Ast.term;
  recursion : recursion;
}

(** How a function's body reaches the function itself. *)
and recursion =
  | Anonymous
  | Named of string  (** A local [let] function: calling it binds this name to it. *)

(** A description of effects; nothing runs until a handler interprets it. *)
and task =
  | Succeed of t
  | Fail of t
  | Tool of tool
  | And_then of { callback : closure; task : task }
  | Map of { callback : closure; task : task }
  | Map_err of { callback : closure; task : task }
  | On_error of { callback : closure; task : task }
  | Batch of task list
  | Hole of hole
  | Held of { handle : int; presented : Kernel.Right.t list; asked : asked }
      (** [asked] made through the handle numbered [handle], with the rights its copy kept. *)
  | Opened  (** A new channel, both of whose ends the process holds. *)
  | Labelled of { sources : source list; task : task }
      (** A task whose choice or arguments depend on content from [sources]. *)

(** What a program asks of a handle. *)
and asked =
  | Acting of tool  (** A call of the table, made where the handle reaches. *)
  | Sending of t  (** A message through a channel end. *)
  | Receiving  (** The next message that reaches a channel end. *)
  | Duplicating of { kept : Kernel.Right.t list; record : t }
      (** A copy with only the rights in [kept]; [record] is the rights as the program wrote them. *)

(** A place the program left for the agent to fill once it is reached. *)
and hole = { description : string; locals : t Scope.t  (** Values in scope where it was reached. *) }

(** One effect the agent asks the harness to perform. *)
and tool =
  | Read of string
  | Write of { path : string; content : string }
  | Edit of { path : string; old : string; new_ : string }
  | Grep of { pattern : string; glob : string }
  | Shell of string
  | Run of { root : string; command : string }
      (** A command on the machine that serves this root, in a copy of its files; through a handle only. *)
  | Call of { name : string; argument : t }  (** A call a driver answers, such as [fetch.get]. *)
  | Enter of (Tools.Path.t * Tools.mount) list  (** A child process begins, narrower by these. *)
  | Leave  (** The child process ends; its changes come back as a value. *)
  | Merge of patch list  (** A child's changes, taken only if nothing moved under them. *)
  | Open of int  (** A channel whose ends the process numbers [n] and [n + 1]. *)
  | Duplicate of { handle : int; copy : int; rights : Kernel.Right.t list }
      (** The handle numbered [copy]: the one numbered [handle] with only [rights]. *)
  | Send of { through : Kernel.End.t; message : t }
  | Receive of Kernel.End.t  (** The next message that reaches this end, waiting for one. *)

(** A file a child changed: what it held when the child began, and what the child left. *)
and patch = { file : string; base : string option; content : string option }

(** What it takes to undo a tool. *)
type class_ =
  | Pure  (** It only reads; there is nothing to undo. *)
  | Staged  (** It changes the overlay, which is settled or dropped later. *)
  | Contained  (** It runs a command in a sandboxed copy; what it writes is staged. *)
  | Egress of { declined : (t, t) result }
      (** It sends data to a granted host; what left is gone. When it would carry content of the
          project and the person says no, the program gets [declined]. *)
  | Irreversible of { question : string; declined : t }
      (** It reaches the world outside: the person is asked [question] first, and a program
          they say no to gets [declined] as its error. *)

let sources (tool : tool) =
  match tool with
  | Read path -> [ File path ]
  | Grep { glob; _ } -> [ Search glob ]
  | Shell _ -> [ Command ]
  | Run { root; _ } -> [ Command; File root ]
  | Leave | Merge _ -> [ Child ]
  | Call { name; _ } -> [ Driver name ]
  | Receive _ -> [ Driver "channel.receive" ]
  | Write _ | Edit _ | Enter _ | Open _ | Duplicate _ | Send _ -> []

let labelled sources (value : t) =
  let merged more = List.sort_uniq compare (sources @ more) in
  match (sources, value) with
  | [], _ -> value
  | _, V_task (Labelled { sources = more; task }) -> V_task (Labelled { sources = merged more; task })
  | _, V_task task -> V_task (Labelled { sources = List.sort_uniq compare sources; task })
  | _, V_labelled { sources = more; value } -> V_labelled { sources = merged more; value }
  | _, (V_number _ | V_string _ | V_char _ | V_bool _ | V_unit | V_list _ | V_tuple _ | V_record _
       | V_constr _ | V_closure _ | V_json _) ->
      V_labelled { sources = List.sort_uniq compare sources; value }

let rec plain (value : t) =
  let all values =
    List.fold_right
      (fun value (sources, values) ->
        let found, value = plain value in
        (found @ sources, value :: values))
      values ([], [])
  in
  let sources, value =
    match value with
    | V_labelled { sources; value } ->
        let more, value = plain value in
        (sources @ more, value)
    | V_list items ->
        let sources, items = all items in
        (sources, V_list items)
    | V_tuple items ->
        let sources, items = all items in
        (sources, V_tuple items)
    | V_record fields ->
        let sources, values = all (List.map snd fields) in
        (sources, V_record (List.combine (List.map fst fields) values))
    | V_constr { constructor; arguments } ->
        let sources, arguments = all arguments in
        (sources, V_constr { constructor; arguments })
    | V_number _ | V_string _ | V_char _ | V_bool _ | V_unit | V_closure _ | V_task _ | V_json _ ->
        ([], value)
  in
  (List.sort_uniq compare sources, value)

(** A picture in a program's result, from a data URL such as [data:image/png;base64,...]. *)
type image = { media : string; data : string  (** Base64. *) }

let pictured value =
  let decoded text =
    List.find_map
      (fun media ->
        let prefix = "data:" ^ media ^ ";base64," in
        match String.starts_with ~prefix text with
        | true ->
            let data = String.sub text (String.length prefix) (String.length text - String.length prefix) in
            Option.map
              (fun data -> { media; data })
              (match
                 String.length data > 0
                 && String.for_all (function 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '+' | '/' | '=' -> true | _ -> false) data
               with
              | true -> Some data
              | false -> None)
        | false -> None)
      [ "image/png"; "image/jpeg"; "image/gif"; "image/webp" ]
  in
  let rec cut images (value : t) =
    let each images items =
      let images, kept =
        List.fold_left
          (fun (images, kept) item ->
            let images, item = cut images item in
            (images, item :: kept))
          (images, []) items
      in
      (images, List.rev kept)
    in
    let rec inside images (json : Yojson.Safe.t) =
      match json with
      | `String text ->
          Option.fold ~none:(images, json)
            ~some:(fun image -> (image :: images, `String (Printf.sprintf "<image %d>" (List.length images + 1))))
            (decoded text)
      | `List items ->
          let images, items =
            List.fold_left (fun (images, kept) item -> let images, item = inside images item in (images, item :: kept)) (images, []) items
          in
          (images, `List (List.rev items))
      | `Assoc fields ->
          let images, fields =
            List.fold_left
              (fun (images, kept) (key, item) -> let images, item = inside images item in (images, (key, item) :: kept))
              (images, []) fields
          in
          (images, `Assoc (List.rev fields))
      | `Null | `Bool _ | `Int _ | `Intlit _ | `Float _ -> (images, json)
    in
    match value with
    | V_string text ->
        Option.fold ~none:(images, value)
          ~some:(fun image -> (image :: images, V_string (Printf.sprintf "<image %d>" (List.length images + 1))))
          (decoded text)
    | V_json held ->
        let images, held = inside images held in
        (images, V_json held)
    | V_constr { constructor; arguments } ->
        let images, arguments = each images arguments in
        (images, V_constr { constructor; arguments })
    | V_list items ->
        let images, items = each images items in
        (images, V_list items)
    | V_tuple items ->
        let images, items = each images items in
        (images, V_tuple items)
    | V_record fields ->
        let images, values = each images (List.map snd fields) in
        (images, V_record (List.combine (List.map fst fields) values))
    | V_labelled { sources; value } ->
        let images, value = cut images value in
        (images, V_labelled { sources; value })
    | V_number _ | V_char _ | V_bool _ | V_unit | V_closure _ | V_task _ -> (images, value)
  in
  let images, value = cut [] value in
  (value, List.rev images)

let rec to_elm (value : t) =
  let nested (value : t) =
    match value with
    | V_constr { arguments = _ :: _; _ } -> "(" ^ to_elm value ^ ")"
    | V_number _ | V_string _ | V_char _ | V_bool _ | V_unit | V_list _ | V_tuple _
    | V_record _ | V_constr { arguments = []; _ } | V_closure _ | V_task _ | V_json _ ->
        to_elm value
    | V_labelled { value; _ } -> to_elm value
  in
  match value with
  | V_labelled { value; _ } -> to_elm value
  | V_number number when Float.is_integer number && Float.abs number < 1e15 ->
      Printf.sprintf "%.0f" number
  | V_number number -> Printf.sprintf "%.17g" number
  | V_string text ->
      let buffer = Buffer.create (String.length text + 2) in
      Buffer.add_char buffer '"';
      String.iter
        (function
          | '"' -> Buffer.add_string buffer "\\\""
          | '\\' -> Buffer.add_string buffer "\\\\"
          | '\n' -> Buffer.add_string buffer "\\n"
          | '\t' -> Buffer.add_string buffer "\\t"
          | '\r' -> Buffer.add_string buffer "\\r"
          | char -> Buffer.add_char buffer char)
        text;
      Buffer.add_char buffer '"';
      Buffer.contents buffer
  | V_char char -> "'" ^ char ^ "'"
  | V_bool true -> "True"
  | V_bool false -> "False"
  | V_unit -> "()"
  | V_list [] -> "[]"
  | V_list items -> "[ " ^ String.concat ", " (List.map to_elm items) ^ " ]"
  | V_tuple items -> "( " ^ String.concat ", " (List.map to_elm items) ^ " )"
  | V_record [] -> "{}"
  | V_record fields ->
      "{ "
      ^ String.concat ", "
          (List.map (fun (label, value) -> label ^ " = " ^ to_elm value) fields)
      ^ " }"
  | V_constr { constructor = { name; _ }; arguments } ->
      String.concat " " (name :: List.map nested arguments)
  | V_closure _ -> "<function>"
  | V_task _ -> "<task>"
  | V_json json -> Yojson.Safe.to_string json

let rec to_json (value : t) : Yojson.Safe.t =
  match value with
  | V_labelled { value; _ } -> to_json value
  | V_number number -> `Assoc [ ("number", `Float number) ]
  | V_string text -> `Assoc [ ("string", `String text) ]
  | V_char char -> `Assoc [ ("char", `String char) ]
  | V_bool truth -> `Assoc [ ("bool", `Bool truth) ]
  | V_unit -> `Assoc [ ("unit", `Null) ]
  | V_list items -> `Assoc [ ("list", `List (List.map to_json items)) ]
  | V_tuple items -> `Assoc [ ("tuple", `List (List.map to_json items)) ]
  | V_record fields ->
      `Assoc [ ("record", `Assoc (List.map (fun (label, value) -> (label, to_json value)) fields)) ]
  | V_constr { constructor = { module_name; name }; arguments } ->
      `Assoc
        [
          ( "constr",
            `Assoc
              [
                ("module", `String module_name);
                ("name", `String name);
                ("arguments", `List (List.map to_json arguments));
              ] );
        ]
  | V_json json -> `Assoc [ ("json", json) ]
  | V_closure _ | V_task _ -> `Assoc [ ("opaque", `Null) ]

let rec of_json (json : Yojson.Safe.t) : (t, string) result =
  let all items =
    List.fold_right
      (fun item collected ->
        Result.bind collected (fun rest -> Result.map (fun value -> value :: rest) (of_json item)))
      items (Ok [])
  in
  match json with
  | `Assoc [ ("number", `Float number) ] -> Ok (V_number number)
  | `Assoc [ ("number", `Int number) ] -> Ok (V_number (Float.of_int number))
  | `Assoc [ ("string", `String text) ] -> Ok (V_string text)
  | `Assoc [ ("char", `String char) ] -> Ok (V_char char)
  | `Assoc [ ("bool", `Bool truth) ] -> Ok (V_bool truth)
  | `Assoc [ ("unit", `Null) ] -> Ok V_unit
  | `Assoc [ ("json", json) ] -> Ok (V_json json)
  | `Assoc [ ("list", `List items) ] -> Result.map (fun items -> V_list items) (all items)
  | `Assoc [ ("tuple", `List items) ] -> Result.map (fun items -> V_tuple items) (all items)
  | `Assoc [ ("record", `Assoc fields) ] ->
      Result.map
        (fun values -> V_record (List.combine (List.map fst fields) values))
        (all (List.map snd fields))
  | `Assoc
      [
        ( "constr",
          `Assoc
            [ ("module", `String module_name); ("name", `String name); ("arguments", `List items) ]
        );
      ] ->
      Result.map
        (fun arguments -> V_constr { constructor = { module_name; name }; arguments })
        (all items)
  | other -> Error ("not a recorded value: " ^ Yojson.Safe.to_string other)

let end_to_json ({ channel; side } : Kernel.End.t) =
  `Assoc
    ((match channel with
     | Made number -> [ ("made", `Int number) ]
     | Hosted { name; protocol } -> [ ("hosted", `String name); ("protocol", `String protocol) ])
    @ [ ("side", `String (match side with First -> "first" | Second -> "second")) ])

let end_of_json (json : Yojson.Safe.t) : (Kernel.End.t, string) result =
  let side = function
    | `String "first" -> Ok Kernel.End.First
    | `String "second" -> Ok Kernel.End.Second
    | other -> Error ("not a recorded side: " ^ Yojson.Safe.to_string other)
  in
  match json with
  | `Assoc [ ("made", `Int number); ("side", at) ] ->
      Result.map (fun side -> { Kernel.End.channel = Made number; side }) (side at)
  | `Assoc [ ("hosted", `String name); ("protocol", `String protocol); ("side", at) ] ->
      Result.map (fun side -> { Kernel.End.channel = Hosted { name; protocol }; side }) (side at)
  | other -> Error ("not a recorded channel end: " ^ Yojson.Safe.to_string other)

let held_to_json name (handle : Kernel.Handle.t) : Yojson.Safe.t =
  `Assoc
    [
      ("name", `String name);
      (match handle.reaches with
      | Project -> ("fs", `String ".")
      | Under directory -> ("fs", `String (directory :> string))
      | Shell -> ("shell", `Null)
      | Machine root -> ("machine", `String (root :> string))
      | Server server -> ("server", `String server)
      | End at -> ("end", end_to_json at));
      ("rights", `List (List.map (fun right -> `String (Kernel.Right.name right)) handle.rights));
    ]

let held_of_json (json : Yojson.Safe.t) =
  match json with
  | `Assoc [ ("name", `String name); reaches; ("rights", `List rights) ] ->
      let rights =
        List.fold_right
          (fun right found ->
            Result.bind found (fun found ->
                match right with
                | `String text ->
                    Option.fold ~none:(Error ("not a right: " ^ text)) ~some:(fun right -> Ok (right :: found))
                      (Kernel.Right.of_name text)
                | other -> Error ("not a right: " ^ Yojson.Safe.to_string other)))
          rights (Ok [])
      in
      let reached : (Kernel.Object.t, string) result =
        match reaches with
        | "fs", `String "." -> Ok Project
        | "fs", `String directory ->
            Result.map_error (fun _ -> "not a directory: " ^ directory)
              (Result.map (fun directory -> Kernel.Object.Under directory) (Tools.Path.of_rooted directory))
        | "shell", `Null -> Ok Shell
        | "machine", `String root ->
            Result.map_error (fun _ -> "not a root: " ^ root)
              (Result.map (fun root -> Kernel.Object.Machine root) (Tools.Path.of_rooted root))
        | "server", `String server -> Ok (Server server)
        | "end", at -> Result.map (fun at -> Kernel.Object.End at) (end_of_json at)
        | kind, other -> Error ("not a handle's object: " ^ kind ^ " " ^ Yojson.Safe.to_string other)
      in
      Result.bind reached (fun reached ->
          Result.map (fun rights -> (name, Kernel.Handle.granted reached rights)) rights)
  | other -> Error ("not a handle: " ^ Yojson.Safe.to_string other)

let carried ~name (handle : Kernel.Handle.t) =
  V_constr
    {
      constructor = { module_name = "Agent"; name = "Carried" };
      arguments =
        [
          V_json (held_to_json name handle);
          V_record
            (List.sort compare
               (List.map
                  (fun right ->
                    let token = Kernel.Right.name right in
                    ( token,
                      V_constr
                        { constructor = { module_name = "Agent"; name = String.capitalize_ascii token }; arguments = [] } ))
                  handle.rights));
        ];
    }

let tool_to_json (tool : tool) : Yojson.Safe.t =
  match tool with
  | Read path -> `Assoc [ ("read", `String path) ]
  | Write { path; content } ->
      `Assoc [ ("write", `Assoc [ ("path", `String path); ("content", `String content) ]) ]
  | Edit { path; old; new_ } ->
      `Assoc
        [
          ( "edit",
            `Assoc [ ("path", `String path); ("old", `String old); ("new", `String new_) ] );
        ]
  | Grep { pattern; glob } ->
      `Assoc [ ("grep", `Assoc [ ("pattern", `String pattern); ("glob", `String glob) ]) ]
  | Shell command -> `Assoc [ ("shell", `String command) ]
  | Run { root; command } -> `Assoc [ ("run", `Assoc [ ("root", `String root); ("command", `String command) ]) ]
  | Call { name; argument } ->
      `Assoc [ ("call", `Assoc [ ("name", `String name); ("argument", to_json argument) ]) ]
  | Enter mounts ->
      `Assoc
        [
          ( "enter",
            `List
              (List.map
                 (fun ((path : Tools.Path.t), (mount : Tools.mount)) ->
                   `Assoc
                     [
                       ("path", `String (path :> string));
                       ( "mount",
                         `String
                           (match mount with
                           | Hidden -> "hidden"
                           | Readonly -> "readonly"
                           | Scratch -> "scratch") );
                     ])
                 mounts) );
        ]
  | Leave -> `Assoc [ ("leave", `Null) ]
  | Merge patches ->
      let text = Option.fold ~none:`Null ~some:(fun text -> `String text) in
      `Assoc
        [
          ( "merge",
            `List
              (List.map
                 (fun { file; base; content } ->
                   `Assoc [ ("file", `String file); ("base", text base); ("content", text content) ])
                 patches) );
        ]
  | Open number -> `Assoc [ ("open", `Int number) ]
  | Duplicate { handle; copy; rights } ->
      `Assoc
        [
          ( "duplicate",
            `Assoc
              [
                ("handle", `Int handle);
                ("copy", `Int copy);
                ("rights", `List (List.map (fun right -> `String (Kernel.Right.name right)) rights));
              ] );
        ]
  | Send { through; message } ->
      `Assoc [ ("send", `Assoc [ ("end", end_to_json through); ("message", to_json message) ]) ]
  | Receive at -> `Assoc [ ("receive", end_to_json at) ]

let tool_of_json (json : Yojson.Safe.t) : (tool, string) result =
  match json with
  | `Assoc [ ("read", `String path) ] -> Ok (Read path)
  | `Assoc [ ("write", `Assoc [ ("path", `String path); ("content", `String content) ]) ] ->
      Ok (Write { path; content })
  | `Assoc
      [ ("edit", `Assoc [ ("path", `String path); ("old", `String old); ("new", `String new_) ]) ]
    ->
      Ok (Edit { path; old; new_ })
  | `Assoc [ ("grep", `Assoc [ ("pattern", `String pattern); ("glob", `String glob) ]) ] ->
      Ok (Grep { pattern; glob })
  | `Assoc [ ("shell", `String command) ] -> Ok (Shell command)
  | `Assoc [ ("run", `Assoc [ ("root", `String root); ("command", `String command) ]) ] -> Ok (Run { root; command })
  | `Assoc [ ("call", `Assoc [ ("name", `String name); ("argument", argument) ]) ] ->
      Result.map (fun argument -> Call { name; argument }) (of_json argument)
  | `Assoc [ ("enter", `List mounts) ] ->
      List.fold_right
        (fun mount collected ->
          Result.bind collected (fun rest ->
              match mount with
              | `Assoc [ ("path", `String path); ("mount", `String kind) ] -> (
                  match
                    ( Tools.Path.of_string path,
                      List.assoc_opt kind
                        [ ("hidden", Tools.Hidden); ("readonly", Tools.Readonly); ("scratch", Tools.Scratch) ] )
                  with
                  | Ok path, Some mount -> Ok ((path, mount) :: rest)
                  | _ -> Error ("not a recorded mount: " ^ Yojson.Safe.to_string mount))
              | _ -> Error ("not a recorded mount: " ^ Yojson.Safe.to_string mount)))
        mounts (Ok [])
      |> Result.map (fun mounts -> Enter mounts)
  | `Assoc [ ("leave", `Null) ] -> Ok Leave
  | `Assoc [ ("merge", `List patches) ] ->
      List.fold_right
        (fun patch collected ->
          Result.bind collected (fun rest ->
              let text = function `Null -> Some None | `String text -> Some (Some text) | _ -> None in
              match patch with
              | `Assoc [ ("file", `String file); ("base", base); ("content", content) ] -> (
                  match (text base, text content) with
                  | Some base, Some content -> Ok ({ file; base; content } :: rest)
                  | _ -> Error ("not a recorded patch: " ^ Yojson.Safe.to_string patch))
              | _ -> Error ("not a recorded patch: " ^ Yojson.Safe.to_string patch)))
        patches (Ok [])
      |> Result.map (fun patches -> Merge patches)
  | `Assoc [ ("open", `Int number) ] -> Ok (Open number)
  | `Assoc [ ("duplicate", `Assoc [ ("handle", `Int handle); ("copy", `Int copy); ("rights", `List rights) ]) ] ->
      List.fold_right
        (fun right collected ->
          Result.bind collected (fun rest ->
              match right with
              | `String name ->
                  Option.fold ~none:(Error ("not a recorded right: " ^ name))
                    ~some:(fun right -> Ok (right :: rest))
                    (Kernel.Right.of_name name)
              | other -> Error ("not a recorded right: " ^ Yojson.Safe.to_string other)))
        rights (Ok [])
      |> Result.map (fun rights -> Duplicate { handle; copy; rights })
  | `Assoc [ ("send", `Assoc [ ("end", through); ("message", message) ]) ] ->
      Result.bind (end_of_json through) (fun through ->
          Result.map (fun message -> Send { through; message }) (of_json message))
  | `Assoc [ ("receive", at) ] -> Result.map (fun at -> Receive at) (end_of_json at)
  | other -> Error ("not a recorded tool: " ^ Yojson.Safe.to_string other)

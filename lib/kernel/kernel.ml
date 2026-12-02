module Right = struct
  type t = Read | Write | Exec | Call

  let name = function Read -> "read" | Write -> "write" | Exec -> "exec" | Call -> "call"
  let of_name text = List.find_opt (fun right -> String.equal (name right) text) [ Read; Write; Exec; Call ]
end

module Object = struct
  type t = Project | Under of Tools.Path.t | Shell | Server of string

  let holds (directory : Tools.Path.t) path =
    String.equal (directory :> string) path || String.starts_with ~prefix:((directory :> string) ^ "/") path
end

module Handle = struct
  type t = { reaches : Object.t; rights : Right.t list }

  let granted (reaches : Object.t) rights =
    {
      reaches;
      rights =
        List.sort_uniq compare
          (List.filter
             (fun (right : Right.t) ->
               match (reaches, right) with
               | (Project | Under _), (Read | Write) | Shell, Exec | Server _, Call -> true
               | (Project | Under _), (Exec | Call) | Shell, (Read | Write | Call) | Server _, (Read | Write | Exec) ->
                   false)
             rights);
    }

  let duplicate kept handle =
    { handle with rights = List.filter (fun right -> List.mem right kept) handle.rights }

  let derived ~from handle =
    let reach =
      match (from.reaches, handle.reaches) with
      | Project, Project | Shell, Shell -> `Inside
      | Project, Under inner -> (
          match Tools.place (inner :> string) with `Project -> `Inside | `Root _ -> `Outside)
      | Under outer, Under inner when Object.holds outer (inner :> string) -> `Inside
      | Server outer, Server inner when String.equal outer inner -> `Inside
      | Under _, (Project | Under _)
      | Server _, Server _
      | (Project | Under _ | Server _), Shell
      | (Shell | Server _), (Project | Under _)
      | (Project | Under _ | Shell), Server _ ->
          `Outside
    in
    match (reach, List.filter (fun right -> not (List.mem right from.rights)) handle.rights) with
    | `Inside, [] -> Ok handle
    | `Outside, _ -> Error "it reaches further than any handle the OS holds"
    | `Inside, missing ->
        Error
          ("it carries rights the OS does not hold there: "
          ^ String.concat ", " (List.map Right.name missing))
end

module Table = struct
  type t = { handles : (string * Handle.t) array; bound : string list }

  let empty = { handles = [||]; bound = [] }
  let of_named ~bound named = { handles = Array.of_list named; bound }
  let named table = Array.to_list table.handles

  let ambient table path =
    match Tools.place path with
    | `Root name when List.mem name table.bound -> Error ("only a handle reaches " ^ path)
    | `Root _ | `Project -> Ok path

  let merged table path =
    Result.fold ~ok:Result.ok
      ~error:(fun reason ->
        Option.fold ~none:(Error reason)
          ~some:(fun _ -> Ok path)
          (Array.find_opt
             (fun (_, (handle : Handle.t)) ->
               match handle.reaches with
               | Under directory -> List.mem Right.Write handle.rights && Object.holds directory path
               | Project | Shell | Server _ -> false)
             table.handles))
      (ambient table path)

  let reached table ~number ~presented right =
    match number >= 1 && number <= Array.length table.handles with
    | false -> Error (Printf.sprintf "there is no handle numbered %d" number)
    | true -> (
        let name, (handle : Handle.t) = table.handles.(number - 1) in
        match (List.mem right handle.rights, List.mem right presented) with
        | true, true -> Ok handle.reaches
        | false, _ ->
            Error (Printf.sprintf "the handle %s has no right to %s" name (Right.name right))
        | true, false ->
            Error
              (Printf.sprintf "this copy of the handle %s was made without the right to %s" name
                 (Right.name right)))
end

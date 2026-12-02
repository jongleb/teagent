module Right = struct
  type t = Read | Write | Exec

  let name = function Read -> "read" | Write -> "write" | Exec -> "exec"
  let of_name text = List.find_opt (fun right -> String.equal (name right) text) [ Read; Write; Exec ]
end

module Object = struct
  type t = Project | Under of Tools.Path.t | Shell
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
               | (Project | Under _), (Read | Write) | Shell, Exec -> true
               | (Project | Under _), Exec | Shell, (Read | Write) -> false)
             rights);
    }

  let duplicate kept handle =
    { handle with rights = List.filter (fun right -> List.mem right kept) handle.rights }

  let derived ~from handle =
    let reach =
      match (from.reaches, handle.reaches) with
      | Project, (Project | Under _) | Shell, Shell -> `Inside
      | Under outer, Under inner
        when String.equal (outer :> string) (inner :> string)
             || String.starts_with ~prefix:((outer :> string) ^ "/") (inner :> string) ->
          `Inside
      | Under _, (Project | Under _) | (Project | Under _), Shell | Shell, (Project | Under _) -> `Outside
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
  type t = (string * Handle.t) array

  let empty = [||]
  let of_named named = Array.of_list named
  let named table = Array.to_list table

  let reached table ~number ~presented right =
    match number >= 1 && number <= Array.length table with
    | false -> Error (Printf.sprintf "there is no handle numbered %d" number)
    | true -> (
        let name, (handle : Handle.t) = table.(number - 1) in
        match (List.mem right handle.rights, List.mem right presented) with
        | true, true -> Ok handle.reaches
        | false, _ ->
            Error (Printf.sprintf "the handle %s has no right to %s" name (Right.name right))
        | true, false ->
            Error
              (Printf.sprintf "this copy of the handle %s was made without the right to %s" name
                 (Right.name right)))
end

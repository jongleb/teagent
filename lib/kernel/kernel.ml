module Right = struct
  type t = Read | Write | Exec | Call | Send | Receive

  let name = function
    | Read -> "read"
    | Write -> "write"
    | Exec -> "exec"
    | Call -> "call"
    | Send -> "send"
    | Receive -> "receive"

  let of_name text =
    List.find_opt (fun right -> String.equal (name right) text) [ Read; Write; Exec; Call; Send; Receive ]
end

module End = struct
  type channel = Made of int | Hosted of { name : string; protocol : string }
  type side = First | Second
  type t = { channel : channel; side : side }
end

module Object = struct
  type t = Project | Under of Tools.Path.t | Shell | Machine of Tools.Path.t | Server of string | End of End.t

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
               | (Project | Under _), (Read | Write) | (Shell | Machine _), Exec | Server _, Call | End _, (Send | Receive) -> true
               | (Project | Under _), (Exec | Call | Send | Receive)
               | (Shell | Machine _), (Read | Write | Call | Send | Receive)
               | Server _, (Read | Write | Exec | Send | Receive)
               | End _, (Read | Write | Exec | Call) ->
                   false)
             rights);
    }

  let derived ~from handle =
    let reach =
      match (from.reaches, handle.reaches) with
      | Project, Project | Shell, Shell -> `Inside
      | Project, Under inner -> (
          match Tools.place (inner :> string) with `Project -> `Inside | `Root _ -> `Outside)
      | Under outer, Under inner when Object.holds outer (inner :> string) -> `Inside
      | Server outer, Server inner when String.equal outer inner -> `Inside
      | End outer, End inner when outer = inner -> `Inside
      | Machine outer, Machine inner when outer = inner -> `Inside
      | Machine _, _ | _, Machine _
      | Under _, (Project | Under _)
      | Server _, Server _
      | End _, End _
      | (Project | Under _ | Server _ | End _), Shell
      | (Shell | Server _ | End _), (Project | Under _)
      | (Project | Under _ | Shell | End _), Server _
      | (Project | Under _ | Shell | Server _), End _ ->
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
end

module Process = struct
  type entry = Holding of string * Handle.t | Ended of string
  type t = { bound : string list; held : entry Dynarray.t; mutable children : int list }

  let of_table (table : Table.t) =
    {
      bound = table.bound;
      held = Dynarray.of_array (Array.map (fun (name, handle) -> Holding (name, handle)) table.handles);
      children = [];
    }

  let ambient process path =
    match Tools.place path with
    | `Root name when List.mem name process.bound -> Error ("only a handle reaches " ^ path)
    | `Root _ | `Project -> Ok path

  let merged process path =
    Result.fold ~ok:Result.ok
      ~error:(fun reason ->
        Option.fold ~none:(Error reason)
          ~some:(fun _ -> Ok path)
          (Dynarray.find_opt
             (function
               | Holding (_, (handle : Handle.t)) -> (
                   match handle.reaches with
                   | Under directory -> List.mem Right.Write handle.rights && Object.holds directory path
                   | Project | Shell | Machine _ | Server _ | End _ -> false)
               | Ended _ -> false)
             process.held))
      (ambient process path)

  let entry process number =
    match number >= 1 && number <= Dynarray.length process.held with
    | false -> Error (Printf.sprintf "there is no handle numbered %d" number)
    | true -> (
        match Dynarray.get process.held (number - 1) with
        | Holding (name, handle) -> Ok (name, handle)
        | Ended name -> Error (Printf.sprintf "the handle %s was made by a child process and ended with it" name))

  let reached process ~number ~presented right =
    Result.bind (entry process number) (fun (name, (handle : Handle.t)) ->
        match (List.mem right handle.rights, List.mem right presented) with
        | true, true -> Ok handle.reaches
        | false, _ -> Error (Printf.sprintf "the handle %s has no right to %s" name (Right.name right))
        | true, false ->
            Error
              (Printf.sprintf "this copy of the handle %s was made without the right to %s" name
                 (Right.name right)))

  let narrowed process ~number ~presented kept =
    Result.map
      (fun (name, (handle : Handle.t)) ->
        ( name,
          {
            handle with
            rights = List.filter (fun right -> List.mem right presented && List.mem right kept) handle.rights;
          } ))
      (entry process number)

  let next process = Dynarray.length process.held + 1
  let holding process handles =
    Dynarray.append_list process.held (List.map (fun (name, handle) -> Holding (name, handle)) handles)

  let entered process = process.children <- Dynarray.length process.held :: process.children

  let left process =
    match process.children with
    | [] -> ()
    | from :: rest ->
        process.children <- rest;
        Dynarray.iteri
          (fun index -> function
            | Holding (name, _) when index >= from -> Dynarray.set process.held index (Ended name)
            | Holding _ | Ended _ -> ())
          process.held
end

module Channels = struct
  type 'message t = (End.t, 'message Queue.t * unit Lwt_condition.t) Hashtbl.t

  let make () = Hashtbl.create 8

  let inbox channels (at : End.t) =
    match Hashtbl.find_opt channels at with
    | Some found -> found
    | None ->
        let made = (Queue.create (), Lwt_condition.create ()) in
        Hashtbl.replace channels at made;
        made

  let opened channels channel =
    List.iter (fun side -> Queue.clear (fst (inbox channels { End.channel; side }))) [ End.First; Second ]

  let sent channels (through : End.t) message =
    let queue, arrived =
      inbox channels { through with side = (match through.side with First -> Second | Second -> First) }
    in
    Queue.push message queue;
    Lwt_condition.broadcast arrived ()

  let received channels at =
    let queue, arrived = inbox channels at in
    let rec next () =
      match Queue.take_opt queue with
      | Some message -> Lwt.return message
      | None -> Lwt.bind (Lwt_condition.wait arrived) next
    in
    next ()
end

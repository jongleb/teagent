open Lwt.Syntax

module Overlay = struct
  module Paths = Map.Make (String)

  (** What one process sees over the workspace. *)
  type frame = {
    staged : Tools.change Paths.t;  (** Applied when the changes are settled. *)
    scratch : Tools.change Paths.t;  (** Under a [Scratch] mount: seen, never applied. *)
    mounts : (Tools.Path.t * Tools.mount) list;  (** What spawns added to the workspace's. *)
  }

  (** The running process's frame over the frames of the processes that spawned it, nearest first. *)
  type t = {
    frame : frame;
    parents : frame list;
    notes : Tools.note list;  (** What commands wrote and the overlay did not take, newest first. *)
  }

  let empty = { frame = { staged = Paths.empty; scratch = Paths.empty; mounts = [] }; parents = []; notes = [] }

  let notes earlier later =
    List.rev (List.filteri (fun index _ -> index < List.length later.notes - List.length earlier.notes) later.notes)
  let staged frame = List.map snd (Paths.bindings frame.staged)
  let changes overlay = staged (List.fold_left (fun _ parent -> parent) overlay.frame overlay.parents)

  let visible overlay =
    List.map snd
      (Paths.bindings
         (Paths.union (fun _ staged _ -> Some staged) overlay.frame.staged overlay.frame.scratch))

  let found overlay path =
    Option.fold ~none:(Paths.find_opt path overlay.frame.scratch) ~some:Option.some
      (Paths.find_opt path overlay.frame.staged)

  let put paths (change : Tools.change) =
    match change with
    | { before = None; after = None; _ } -> Paths.remove (change.path :> string) paths
    | { before = Some before; after = Some after; _ } when String.equal before after ->
        Paths.remove (change.path :> string) paths
    | { before = Some _; _ } | { after = Some _; _ } -> Paths.add (change.path :> string) change paths

  let added overlay changes =
    { overlay with frame = { overlay.frame with staged = List.fold_left put overlay.frame.staged changes } }

  let since earlier later =
    match Int.equal (List.length earlier.parents) (List.length later.parents) with
    | false -> []
    | true ->
        List.filter (fun change -> not (List.mem change (staged earlier.frame))) (staged later.frame)
        @ List.filter_map
            (fun (gone : Tools.change) ->
              Option.fold
                ~none:(Some { gone with before = None; after = None })
                ~some:(fun _ -> None)
                (List.find_opt
                   (fun (kept : Tools.change) -> kept.path = gone.path)
                   (staged later.frame)))
            (staged earlier.frame)

  let after overlay (tool : Value.tool) changes =
    match tool with
    | Enter mounts ->
        {
          overlay with
          frame = { overlay.frame with mounts = overlay.frame.mounts @ mounts };
          parents = overlay.frame :: overlay.parents;
        }
    | Leave -> (
        match overlay.parents with [] -> overlay | parent :: parents -> { overlay with frame = parent; parents })
    | Read _ | Write _ | Edit _ | Grep _ | Shell _ | Run _ | Call _ | Merge _ | Open _ | Duplicate _ | Send _ | Receive _ ->
        added overlay changes

  type hunk = { old_start : int; new_start : int; lines : line list }
  and line = Kept of string | Removed of string | Added of string

  let hunks ({ before; after; _ } : Tools.change) =
    let lines text =
      match List.rev (String.split_on_char '\n' text) with
      | "" :: rest -> Array.of_list (List.rev rest)
      | all -> Array.of_list (List.rev all)
    in
    let old = lines (Option.value ~default:"" before) and fresh = lines (Option.value ~default:"" after) in
    let rows = Array.length old and columns = Array.length fresh in
    let common = Array.make_matrix (rows + 1) (columns + 1) 0 in
    for row = rows - 1 downto 0 do
      for column = columns - 1 downto 0 do
        common.(row).(column) <-
          (if String.equal old.(row) fresh.(column) then common.(row + 1).(column + 1) + 1
           else max common.(row + 1).(column) common.(row).(column + 1))
      done
    done;
    let rec walked row column found =
      match (row < rows, column < columns) with
      | true, true when String.equal old.(row) fresh.(column) ->
          walked (row + 1) (column + 1) ((Kept old.(row), row, column) :: found)
      | true, _ when column = columns || common.(row + 1).(column) >= common.(row).(column + 1) ->
          walked (row + 1) column ((Removed old.(row), row, column) :: found)
      | _, true -> walked row (column + 1) ((Added fresh.(column), row, column) :: found)
      | false, false | true, false -> Array.of_list (List.rev found)
    in
    let script = walked 0 0 [] in
    let context = 3 in
    let changed =
      List.filter
        (fun index -> match script.(index) with Kept _, _, _ -> false | (Removed _ | Added _), _, _ -> true)
        (List.init (Array.length script) Fun.id)
    in
    List.rev_map
      (fun (first, last) ->
        let low = max 0 (first - context) and high = min (Array.length script - 1) (last + context) in
        let span = Array.to_list (Array.sub script low (high - low + 1)) in
        let lines = List.map (fun (line, _, _) -> line) span in
        let _, old_at, new_at = script.(low) in
        let counted keep = List.length (List.filter keep lines) in
        {
          old_start =
            (match counted (function Kept _ | Removed _ -> true | Added _ -> false) with 0 -> old_at | _ -> old_at + 1);
          new_start =
            (match counted (function Kept _ | Added _ -> true | Removed _ -> false) with 0 -> new_at | _ -> new_at + 1);
          lines;
        })
      (List.fold_left
         (fun groups index ->
           match groups with
           | (first, last) :: rest when index - last <= 2 * context -> (first, index) :: rest
           | _ -> (index, index) :: groups)
         [] changed)

  let diff changes =
    String.concat ""
      (List.map
         (fun (change : Tools.change) ->
           let side prefix =
             Option.fold ~none:"/dev/null" ~some:(fun _ ->
                 match Tools.place (change.path :> string) with
                 | `Project -> prefix ^ (change.path :> string)
                 | `Root _ -> (change.path :> string))
           in
           Printf.sprintf "--- %s\n+++ %s\n%s" (side "a/" change.before) (side "b/" change.after)
             (String.concat ""
                (List.map
                   (fun { old_start; new_start; lines } ->
                     let counted keep = List.length (List.filter keep lines) in
                     Printf.sprintf "@@ -%d,%d +%d,%d @@\n%s" old_start
                       (counted (function Kept _ | Removed _ -> true | Added _ -> false))
                       new_start
                       (counted (function Kept _ | Added _ -> true | Removed _ -> false))
                       (String.concat ""
                          (List.map
                             (function
                               | Kept text -> " " ^ Tools.revealed text ^ "\n"
                               | Removed text -> "-" ^ Tools.revealed text ^ "\n"
                               | Added text -> "+" ^ Tools.revealed text ^ "\n")
                             lines)))
                   (hunks change))))
         changes)
end

type 'state step = Performed of (Value.t, Value.t) result * 'state | Blocked | Exhausted
type 'state t = { perform : Value.tool -> Value.source list -> 'state -> 'state step Lwt.t }

type outcome =
  | Finished of (Value.t, [ `Failed of Value.t | `Interp of Interp.error | `Exhausted ]) result
  | Stopped of Value.task
  | Reached of Value.hole

let seen result =
  Result.map_error
    (fun (`Tools (problem : Tools.error)) ->
      let name, detail =
        match problem with
        | Not_found detail -> ("NotFound", detail)
        | Denied detail -> ("Denied", detail)
        | Conflict detail -> ("Conflict", detail)
        | Unavailable detail -> ("Conflict", detail ^ "; try again later")
      in
      Value.V_constr
        { constructor = { module_name = "Agent"; name }; arguments = [ V_string detail ] })
    result

let matches found =
  Value.V_list
    (List.map
       (fun ({ path; line; text } : Tools.found) ->
         Value.V_record
           [
             ("line", V_number (Float.of_int line));
             ("path", V_string path);
             ("text", V_string text);
           ])
       found)

let maybe text =
  Option.fold
    ~none:(Value.V_constr { constructor = { module_name = "Maybe"; name = "Nothing" }; arguments = [] })
    ~some:(fun text ->
      Value.V_constr { constructor = { module_name = "Maybe"; name = "Just" }; arguments = [ V_string text ] })
    text

let ran ({ out; code } : Tools.ran) =
  Value.V_record [ ("code", V_number (Float.of_int code)); ("out", V_string out) ]

let class_of devices : Value.tool -> Value.class_ = function
  | Read _ | Grep _ | Open _ | Duplicate _ | Send _ | Receive _ -> Pure
  | Write _ | Edit _ | Enter _ | Leave | Merge _ -> Staged
  | Shell _ | Run _ -> Contained
  | Call { name; argument } -> Device.class_of devices ~name argument

let answering answer =
  {
    perform =
      (fun (tool : Value.tool) _ () ->
        match tool with
        | Call { name; argument } -> Lwt.map (fun result -> Performed (result, ())) (answer ~name argument)
        | Open _ | Duplicate _ -> Lwt.return (Performed (Ok Value.V_unit, ()))
        | Read _ | Write _ | Edit _ | Grep _ | Shell _ | Run _ | Enter _ | Leave | Merge _ | Send _ | Receive _ ->
            Lwt.return Blocked);
  }

let unserved =
  Value.V_constr
    {
      constructor = { module_name = "Agent"; name = "Denied" };
      arguments = [ V_string "the host serves no channels to this program" ];
    }

type restart = Never | Up_to of int
type 'state supervised = Running of { server : 'state t; restarted : int } | Down of string

let supervised ~name restart start inner =
  let started restarted =
    match start () with
    | server -> Running { server; restarted }
    | exception problem -> Down (Printexc.to_string problem)
  in
  let current = ref (started 0) in
  {
    perform =
      (fun (tool : Value.tool) sources state ->
        match tool with
        | Call { name = called; _ } when String.starts_with ~prefix:(name ^ ".") called -> (
            let failed reason = Lwt.return (Performed (Error (Device.unreachable ~name:called reason), state)) in
            match !current with
            | Down reason -> failed ("the " ^ name ^ " server is down: " ^ reason)
            | Running { server; restarted } ->
                Lwt.catch
                  (fun () -> server.perform tool sources state)
                  (function
                    | Lwt.Canceled as stop -> Lwt.reraise stop
                    | problem ->
                        let reason = Printexc.to_string problem in
                        current :=
                          (match restart with
                          | Up_to most when restarted < most -> started (restarted + 1)
                          | Up_to _ | Never -> Down reason);
                        failed ("the " ^ name ^ " server failed: " ^ reason)))
        | Read _ | Write _ | Edit _ | Grep _ | Shell _ | Run _ | Call _ | Enter _ | Leave | Merge _ | Open _ | Duplicate _
        | Send _ | Receive _ ->
            inner.perform tool sources state);
  }

let channelled channels inner =
  {
    perform =
      (fun (tool : Value.tool) sources state ->
        match tool with
        | Open number ->
            Kernel.Channels.opened channels (Made number);
            Lwt.return (Performed (Ok Value.V_unit, state))
        | Send { through; message } ->
            Kernel.Channels.sent channels through message;
            Lwt.return (Performed (Ok Value.V_unit, state))
        | Receive at -> Lwt.map (fun message -> Performed (Ok message, state)) (Kernel.Channels.received channels at)
        | Read _ | Write _ | Edit _ | Grep _ | Shell _ | Run _ | Call _ | Enter _ | Leave | Merge _ | Duplicate _ ->
            inner.perform tool sources state);
  }

let run workspace =
  let located path within =
    match Tools.Path.of_rooted path with
    | Error _ as denied -> Lwt.return (seen denied)
    | Ok path -> within path
  in
  let perform (tool : Value.tool) _ () =
    let performed result = Lwt.map (fun result -> Performed (result, ())) result in
    match tool with
    | Enter _ | Leave | Merge _ -> Lwt.return Blocked
    | Read path ->
        performed
          (located path (fun path ->
               Lwt.map
                 (fun read -> seen (Result.map (fun text -> Value.V_string text) read))
                 (Tools.read workspace path)))
    | Write { path; content } ->
        performed
          (located path (fun path ->
               Lwt.map
                 (fun written -> seen (Result.map (fun () -> Value.V_unit) written))
                 (Tools.write workspace path content)))
    | Edit { path; old; new_ } ->
        performed
          (located path (fun path ->
               Lwt.map
                 (fun edited -> seen (Result.map (fun () -> Value.V_unit) edited))
                 (Tools.edit workspace path ~old ~new_)))
    | Grep { pattern; glob } ->
        performed (Lwt.map (fun found -> seen (Result.map (fun (found, _) -> matches found) found)) (Tools.grep workspace ~pattern ~glob))
    | Shell command -> performed (Lwt.map (fun done_ -> Ok (ran done_)) (Tools.shell workspace command))
    | Run _ -> performed (Lwt.return (seen (Error (`Tools (Tools.Denied "a machine runs commands only where changes are staged for review")))))
    | Call { name; argument } -> performed (Device.perform workspace ~name argument)
    | Open _ | Duplicate _ -> performed (Lwt.return (Ok Value.V_unit))
    | Send _ | Receive _ -> performed (Lwt.return (Error unserved))
  in
  { perform }

let judging turn inner =
  {
    perform =
      (fun (tool : Value.tool) sources state ->
        match tool with
        | Call { name = "model.judge"; argument } ->
            Lwt.map
              (fun result -> Performed (result, state))
              (Device.judged turn argument)
        | Read _ | Write _ | Edit _ | Grep _ | Shell _ | Run _ | Enter _ | Leave | Merge _ | Call _ | Open _ | Duplicate _
        | Send _ | Receive _ ->
            inner.perform tool sources state);
  }

let asking person inner =
  {
    perform =
      (fun (tool : Value.tool) sources state ->
        match tool with
        | Call { name = "person.ask"; argument } ->
            Lwt.map (fun result -> Performed (result, state)) (Device.asked person argument)
        | Read _ | Write _ | Edit _ | Grep _ | Shell _ | Run _ | Enter _ | Leave | Merge _ | Call _ | Open _ | Duplicate _
        | Send _ | Receive _ ->
            inner.perform tool sources state);
  }

type shell = Open | Contained | Disabled

let shells = [ ("contained", Contained); ("open", Open); ("off", Disabled) ]

let staged workspace shell =
  let within (overlay : Overlay.t) = Tools.mounting overlay.frame.mounts workspace in
  let current overlay (path : Tools.Path.t) =
    match (Tools.mounted (within overlay) path, Overlay.found overlay (path :> string)) with
    | Some Hidden, _ -> Lwt.return (Error (`Tools (Tools.Denied (path :> string))))
    | (None | Some (Readonly | Scratch)), Some (change : Tools.change) ->
        Lwt.return (Ok (change.before, change.after))
    | (None | Some (Readonly | Scratch)), None ->
        Lwt.map
          (function
            | Ok text -> Ok (Some text, Some text)
            | Error (`Tools (Tools.Not_found _)) -> Ok (None, None)
            | Error _ as failure -> failure)
          (Tools.read (within overlay) path)
  in
  let unhidden overlay =
    List.filter
      (fun (change : Tools.change) ->
        match Tools.mounted (within overlay) change.path with
        | Some Hidden -> false
        | None | Some (Readonly | Scratch) -> true)
      (Overlay.visible overlay)
  in
  let stored (overlay : Overlay.t) (path : Tools.Path.t) before after =
    match Tools.mounted (within overlay) path with
    | Some Scratch ->
        {
          overlay with
          frame =
            { overlay.frame with scratch = Overlay.put overlay.frame.scratch { Tools.path; before; after } };
        }
    | None | Some (Hidden | Readonly) -> Overlay.added overlay [ { Tools.path; before; after } ]
  in
  let writable overlay path =
    Result.bind (Tools.Path.of_rooted path) (fun (path : Tools.Path.t) ->
        match Tools.mounted (within overlay) path with
        | Some (Hidden | Readonly) -> Error (`Tools (Tools.Denied (path :> string)))
        | None | Some Scratch -> Ok path)
  in
  let perform (tool : Value.tool) _ (overlay : Overlay.t) =
    let kept result = Performed (seen result, overlay) in
    let harvested overlay written =
      List.fold_left
        (fun overlay (change : Tools.change) ->
          stored overlay change.path
            (Option.fold ~none:change.before
               ~some:(fun (earlier : Tools.change) -> earlier.before)
               (Overlay.found overlay (change.path :> string)))
            change.after)
        overlay written
    in
    match tool with
    | Open _ | Duplicate _ -> Lwt.return (Performed (Ok Value.V_unit, overlay))
    | Send _ | Receive _ -> Lwt.return (Performed (Error unserved, overlay))
    | Enter _ -> Lwt.return (Performed (Ok Value.V_unit, Overlay.after overlay tool []))
    | Leave -> (
        let left = Overlay.after overlay tool [] in
        let viewed side (file : Tools.Path.t) =
          Lwt.map
            (function Ok (_, after) -> after | Error _ -> None)
            (current side file)
        in
        match overlay.parents with
        | [] -> Lwt.return (Performed (Ok (Value.V_list []), overlay))
        | _ :: _ ->
            let+ patches =
              Lwt_list.map_s
                (fun (change : Tools.change) ->
                  let* base = viewed left change.path in
                  let+ content = viewed overlay change.path in
                  Value.V_record
                    [
                      ("base", maybe base);
                      ("content", maybe content);
                      ("path", V_string (change.path :> string));
                    ])
                (Overlay.since left { overlay with parents = left.parents })
            in
            Performed (Ok (Value.V_list patches), left))
    | Merge patches -> (
        let* checked =
          Lwt_list.map_s
            (fun ({ file; base; content } : Value.patch) ->
              match writable overlay file with
              | Error _ -> Lwt.return (Error { Value.file; base; content })
              | Ok path ->
                  Lwt.map
                    (function
                      | Ok (before, now) when Option.equal String.equal now base -> Ok (path, before, content)
                      | Ok _ | Error _ -> Error { Value.file; base; content })
                    (current overlay path))
            patches
        in
        match List.filter_map (function Ok _ -> None | Error patch -> Some patch) checked with
        | [] ->
            Lwt.return
              (Performed
                 ( Ok Value.V_unit,
                   List.fold_left
                     (fun overlay checked ->
                       match checked with
                       | Ok (path, before, content) -> stored overlay path before content
                       | Error _ -> overlay)
                     overlay checked ))
        | conflicts ->
            Lwt.return
              (Performed
                 ( Error
                     (Value.V_list
                        (List.map
                           (fun ({ file; base; content } : Value.patch) ->
                             Value.V_record
                               [ ("base", maybe base); ("content", maybe content); ("path", V_string file) ])
                           conflicts)),
                   overlay )))
    | Read path -> (
        match Tools.Path.of_rooted path with
        | Error _ as denied -> Lwt.return (kept denied)
        | Ok path ->
            Lwt.map
              (function
                | Ok (_, Some text) -> Performed (Ok (Value.V_string text), overlay)
                | Ok (_, None) -> kept (Error (`Tools (Tools.Not_found (path :> string))))
                | Error _ as failure -> kept failure)
              (current overlay path))
    | Write { path; content } -> (
        match writable overlay path with
        | Error _ as denied -> Lwt.return (kept denied)
        | Ok path ->
            Lwt.map
              (function
                | Ok (before, _) ->
                    Performed (Ok Value.V_unit, stored overlay path before (Some content))
                | Error _ as failure -> kept failure)
              (current overlay path))
    | Edit { path; old; new_ } -> (
        match writable overlay path with
        | Error _ as denied -> Lwt.return (kept denied)
        | Ok path ->
            Lwt.map
              (function
                | Ok (before, Some text) -> (
                    match Tools.replaced path ~old ~new_ text with
                    | Ok after ->
                        Performed (Ok Value.V_unit, stored overlay path before (Some after))
                    | Error _ as failure -> kept failure)
                | Ok (_, None) -> kept (Error (`Tools (Tools.Not_found (path :> string))))
                | Error _ as failure -> kept failure)
              (current overlay path))
    | Grep { pattern; glob } ->
        let+ searched = Tools.grep (within overlay) ~pattern ~glob in
        Performed
          ( seen
          (Result.map
             (fun (on_disk, _) ->
              (matches
                 (List.sort
                    (fun (one : Tools.found) (other : Tools.found) ->
                      compare (one.path, one.line) (other.path, other.line))
                    (List.filter
                       (fun (found : Tools.found) -> Option.is_none (Overlay.found overlay found.path))
                       on_disk
                    @ List.concat_map
                        (fun (change : Tools.change) ->
                          Option.fold ~none:[]
                            ~some:(fun text ->
                              match (Tools.place (change.path :> string), Tools.place glob) with
                              | `Project, `Project -> Tools.search ~pattern ~glob ~path:(change.path :> string) text
                              | `Root changed, `Root searched when String.equal changed searched ->
                                  Tools.search ~pattern ~glob ~path:(change.path :> string) text
                              | (`Project | `Root _), (`Project | `Root _) -> [])
                            change.after)
                        (unhidden overlay)))))
             searched),
            Result.fold ~ok:(fun (_, notes) -> { overlay with notes = List.rev_append notes overlay.notes }) ~error:(fun _ -> overlay) searched )
    | Call { name; argument } ->
        Lwt.map
          (fun result -> Performed (result, overlay))
          (Device.perform (within overlay) ~name argument)
    | Shell command -> (
        match (shell, Overlay.visible overlay, overlay.parents) with
        | Open, _, _ :: _ ->
            Lwt.return
              (Performed
                 ( Ok (ran { out = "a spawned process runs commands only with --shell contained"; code = 126 }),
                   overlay ))
        | Disabled, _, _ ->
            Lwt.return
              (Performed
                 (Ok (ran { out = "shell is disabled in this run"; code = 126 }), overlay))
        | Open, [], [] ->
            Lwt.map
              (fun done_ -> Performed (Ok (ran done_), overlay))
              (Tools.shell workspace command)
        | Open, _ :: _, [] -> Lwt.return Blocked
        | Contained, _, _ ->
            Lwt.map
              (fun (done_, written, notes) ->
                Performed (Ok (ran done_), harvested { overlay with notes = List.rev_append notes overlay.notes } written))
              (Tools.contained (within overlay) (unhidden overlay) command))
    | Run { root; command } -> (
        match Tools.Path.of_rooted root with
        | Error _ as denied -> Lwt.return (kept denied)
        | Ok root ->
            Lwt.map
              (function
                | Ok (done_, written) -> Performed (Ok (ran done_), harvested overlay written)
                | Error _ as failed -> kept failed)
              (Tools.remote (within overlay) root command (unhidden overlay)))
  in
  { perform }

module Boot = struct
  type layer = Budget of int | Policy | Journal
  type t = layer list

  let standard = [ Journal; Policy ]

  let of_layers layers =
    match
      ( List.filter (function Budget _ -> false | Policy | Journal -> true) layers,
        List.filter_map (function Budget calls -> Some calls | Policy | Journal -> None) layers )
    with
    | [ Journal; Policy ], [] -> Ok layers
    | [ Journal; Policy ], [ calls ] when calls >= 0 -> Ok layers
    | [ Journal; Policy ], [ _ ] -> Error "a budget of tool calls cannot be below zero"
    | [ Journal; Policy ], _ :: _ :: _ -> Error "boot has more than one budget"
    | _ ->
        Error
          "boot lists journal once and policy once, journal first, so the log holds every \
           answer the person gives"

  let narrowed earlier later =
    let budget = List.find_map (function Budget calls -> Some calls | Policy | Journal -> None) in
    match (budget earlier, budget later) with
    | None, _ -> later
    | Some calls, None -> Budget calls :: later
    | Some calls, Some fewer ->
        List.map (function Budget _ -> Budget (min calls fewer) | (Policy | Journal) as layer -> layer) later
end

type verdict = Allow | Ask of string | Deny of string

let calls = Hashtbl.create 5
let denials = Atomic.make 0

let named (tool : Value.tool) =
  match (tool, Value.tool_to_json tool) with
  | Call { name; _ }, _ -> name
  | _, `Assoc [ (name, _) ] -> name
  | _, _ -> "a tool"

let refusal (tool : Value.tool) reason : (Value.t, Value.t) result option =
  match tool with
  | Read _ | Write _ | Edit _ ->
      Some
        (Error
           (V_constr { constructor = { module_name = "Agent"; name = "Denied" }; arguments = [ V_string reason ] }))
  | Grep _ -> Some (Ok (V_list []))
  | Shell _ | Run _ -> Some (Ok (V_record [ ("code", V_number 126.); ("out", V_string reason) ]))
  | Call { name; _ } -> Some (Error (Device.refused ~name reason))
  | Enter _ | Leave | Merge _ | Open _ | Duplicate _ | Send _ | Receive _ -> None

module Ceiling = struct
  type access = Reads | Acts
  type grant =
    | Module of { name : string; access : access }
    | Call of string
    | Files of access
    | Commands
    | Hosts of string list
end

let ceiled grants ~class_of inner =
  let within (tool : Value.tool) =
    let class_ = class_of tool in
    List.find_opt
      (fun (grant : Ceiling.grant) ->
        match (grant, tool, class_) with
        | Call named, Call { name; _ }, _ -> String.equal named name
        | Module { name = prefix; access = Acts }, Call { name; _ }, _
        | Module { name = prefix; access = Reads }, Call { name; _ }, Value.Pure ->
            String.starts_with ~prefix:(prefix ^ ".") name
        | Files _, (Read _ | Grep _), _ | Files Acts, (Write _ | Edit _), _ | Commands, (Shell _ | Run _), _ -> true
        | Hosts hosts, Call { name = "fetch.get"; argument = V_string url }, _
        | Hosts hosts, Call { name = "fetch.post"; argument = V_record [ ("body", _); ("url", V_string url) ] }, _ ->
            Result.is_ok (Tools.aimed ~hosts url)
        | (Call _ | Module _ | Files _ | Commands | Hosts _), _, _ -> false)
      grants
  in
  {
    perform =
      (fun tool sources state ->
        match (refusal tool "", within tool) with
        | None, _ | Some _, Some _ -> inner.perform tool sources state
        | Some _, None ->
            Lwt.return
              (Performed
                 ( Option.value ~default:(Error (Value.V_string "outside the manifest"))
                     (refusal tool ("the manifest does not grant " ^ named tool)),
                   state )));
  }

type outside = Answers of string | Root of string

let booted ?(untrusted = []) boot ~class_of ~rules ~person ~journal base =
  let served written =
    match Tools.place written with
    | `Root name -> List.mem (Root name) untrusted
    | `Project -> false
  in
  let denied tool reason =
    let total = Atomic.fetch_and_add denials 1 + 1 in
    if Trace_core.enabled () then begin
      Trace_core.message "handler.denied"
        ~data:(fun () -> [ ("call", `String (named tool)); ("reason", `String reason) ]);
      Trace_core.counter_int "handler.denials" total
    end
  in
  let stacked =
    List.fold_right
      (fun (layer : Boot.layer) inner ->
        match layer with
        | Journal -> journal inner
        | Policy ->
            let answers = ref [] in
            {
              perform =
                (fun tool sources state ->
                  let carried =
                    List.filter_map
                      (fun (source : Value.source) ->
                        match source with
                        | File path -> Some path
                        | Search _ -> Some "lines grep found"
                        | Command -> Some "a shell command's output"
                        | Child -> Some "a child process's changes"
                        | Driver _ -> None)
                      sources
                  and steered =
                    List.filter_map
                      (fun (source : Value.source) ->
                        match source with
                        | Driver name
                          when List.exists
                                 (function
                                   | Answers outside -> String.equal name outside || String.starts_with ~prefix:(outside ^ ".") name
                                   | Root _ -> false)
                                 (Answers "fetch" :: untrusted) ->
                            Some name
                        | (File written | Search written) when served written -> Some written
                        | File _ | Search _ | Command | Child | Driver _ -> None)
                      sources
                  in
                  let posed question : Device.question =
                    match ((class_of tool : Value.class_), steered) with
                    | (Irreversible _ | Egress _), _ :: _ -> Steered { question; by = steered }
                    | (Irreversible _ | Egress _), [] | (Pure | Staged | Contained), _ -> Plain question
                  in
                  let asked question declined agreed =
                    match
                      ( !answers,
                        List.length (List.filter (function `Declined -> true | `Agreed -> false) !answers) )
                    with
                    | `Declined :: `Declined :: `Declined :: _, _ ->
                        denied tool "the person said no three times in a row";
                        Lwt.return (Performed (declined, state))
                    | _, refusals when refusals >= 20 ->
                        denied tool "the person said no twenty times";
                        Lwt.return (Performed (declined, state))
                    | _, _ -> (
                        let* consent = person (posed question) in
                        match consent with
                        | Device.Agrees ->
                            answers := `Agreed :: !answers;
                            agreed ()
                        | Declines ->
                            answers := `Declined :: !answers;
                            denied tool "the person said no";
                            Lwt.return (Performed (declined, state)))
                  in
                  let performed () = inner.perform tool sources state in
                  let checked () =
                    match ((class_of tool : Value.class_), carried) with
                    | Irreversible { question; declined }, [] -> asked question (Error declined) performed
                    | Irreversible { question; declined }, _ :: _ ->
                        asked
                          (question ^ "\n\nIt carries content of the project: " ^ String.concat ", " carried)
                          (Error declined) performed
                    | Egress { declined }, _ :: _ ->
                        asked
                          ("send content of the project (" ^ String.concat ", " carried ^ ") out with "
                          ^ Yojson.Safe.to_string (Value.tool_to_json tool))
                          declined performed
                    | Egress { declined }, [] -> (
                        match steered with
                        | [] -> performed ()
                        | _ :: _ -> asked ("send out with " ^ Yojson.Safe.to_string (Value.tool_to_json tool)) declined performed)
                    | (Pure | Staged | Contained), _ -> performed ()
                  in
                  match Option.map (fun _ -> rules tool sources) (refusal tool "") with
                  | None | Some Allow -> checked ()
                  | Some (Deny reason) ->
                      denied tool reason;
                      Lwt.return
                        (Performed
                           (Option.value ~default:(Error (Value.V_string reason)) (refusal tool reason), state))
                  | Some (Ask question) ->
                      asked question
                        (Option.value ~default:(Error (Value.V_string question))
                           (refusal tool ("the person said no: " ^ question)))
                        checked);
            }
        | Budget calls ->
            let spent = ref 0 in
            {
              perform =
                (fun tool sources state ->
                  match !spent < calls with
                  | false -> Lwt.return Exhausted
                  | true ->
                      let+ step = inner.perform tool sources state in
                      (match step with Performed _ -> incr spent | Blocked | Exhausted -> ());
                      step);
            })
      boot base
  in
  {
    perform =
      (fun tool sources state ->
        match Trace_core.enabled () with
        | false -> stacked.perform tool sources state
        | true ->
            let class_ =
              match (class_of tool : Value.class_) with
              | Pure -> "pure"
              | Staged -> "staged"
              | Contained -> "contained"
              | Egress _ -> "egress"
              | Irreversible _ -> "irreversible"
            in
            let total = 1 + Option.value ~default:0 (Hashtbl.find_opt calls class_) in
            Hashtbl.replace calls class_ total;
            Trace_core.counter_int ("handler.calls." ^ class_) total;
            let span =
              Trace_core.enter_span ~__FILE__ ~__LINE__ ~flavor:`Async
                ~data:(fun () -> [ ("class", `String class_) ])
                ("handler.call " ^ named tool)
            in
            Lwt.finalize
              (fun () ->
                let+ step = stacked.perform tool sources state in
                Trace_core.add_data_to_span span
                  [
                    ( "outcome",
                      `String
                        (match step with
                        | Performed (Ok _, _) -> "ok"
                        | Performed (Error _, _) -> "failed"
                        | Blocked -> "blocked"
                        | Exhausted -> "exhausted") );
                  ];
                step)
              (fun () -> Lwt.return (Trace_core.exit_span span)));
  }

let interpret process handler program state (task : Value.task) =
  let rec interpret ~pc state (task : Value.task) =
    let continued callback value state =
      match Interp.apply program callback value with
      | Ok (V_task next) -> interpret ~pc state next
      | Ok _ ->
          Lwt.return
            (Finished (Error (`Interp (Interp.Stuck "a continuation that is not a task"))), state)
      | Error failure -> Lwt.return (Finished (Error failure), state)
    in
    let resumed rebuild (outcome, state) =
      match outcome with
      | Stopped rest -> (Stopped (rebuild rest), state)
      | Finished _ | Reached _ -> (outcome, state)
    in
    let refused reason =
      Lwt.return
        ( Finished
            (Error
               (`Failed
                 (Value.V_constr
                    { constructor = { module_name = "Agent"; name = "Denied" }; arguments = [ V_string reason ] }))),
          state )
    in
    let called tool seen =
      match
        Interp.fits program ~what:"a call's argument"
          (match (tool : Value.tool) with
          | Read text | Shell text | Run { command = text; _ } -> V_string text
          | Write { path; content } -> V_tuple [ V_string path; V_string content ]
          | Edit { path; old; new_ } -> V_tuple [ V_string path; V_string old; V_string new_ ]
          | Grep { pattern; glob } -> V_tuple [ V_string pattern; V_string glob ]
          | Call { name; argument } -> V_tuple [ V_string name; argument ]
          | Send { message; _ } -> message
          | Enter _ | Leave | Merge _ | Open _ | Duplicate _ | Receive _ -> V_unit)
      with
      | Error failure -> Lwt.return (Finished (Error failure), state)
      | Ok _ -> (
          let+ step = handler.perform tool pc state in
          let stamped value = Value.labelled (Value.sources tool) (seen value) in
          match step with
          | Performed (result, state) ->
              ( Finished
                  (Result.fold
                     ~ok:(fun value -> Ok (stamped value))
                     ~error:(fun value -> Error (`Failed (stamped value)))
                     result),
                state )
          | Blocked -> (Stopped task, state)
          | Exhausted -> (Finished (Error `Exhausted), state))
    in
    match task with
    | Succeed value -> Lwt.return (Finished (Ok value), state)
    | Fail value -> Lwt.return (Finished (Error (`Failed value)), state)
    | Labelled { sources; task } ->
        let+ outcome, state = interpret ~pc:(List.sort_uniq compare (sources @ pc)) state task in
        ( (match outcome with
          | Finished (Ok value) -> Finished (Ok (Value.labelled sources value))
          | Finished (Error (`Failed value)) -> Finished (Error (`Failed (Value.labelled sources value)))
          | Finished (Error (`Interp _ | `Exhausted)) | Reached _ -> outcome
          | Stopped rest -> Stopped (Labelled { sources; task = rest })),
          state )
    | Tool tool -> (
        match
          List.find_map
            (fun checked -> Result.fold ~ok:(fun _ -> None) ~error:Option.some checked)
            (match tool with
            | Read path | Write { path; _ } | Edit { path; _ } | Grep { glob = path; _ } ->
                [ Kernel.Process.ambient process path ]
            | Merge patches -> List.map (fun (patch : Value.patch) -> Kernel.Process.merged process patch.file) patches
            | Open _ | Duplicate _ | Send _ | Receive _ -> [ Error "a channel or a copy is made only by the kernel" ]
            | Shell _ | Run _ | Call _ | Enter _ | Leave -> [])
        with
        | None ->
            let+ outcome, state = called tool Fun.id in
            (match (tool, outcome) with
            | Enter _, Finished (Ok _) -> Kernel.Process.entered process
            | Leave, Finished _ -> Kernel.Process.left process
            | _, (Finished _ | Stopped _ | Reached _) -> ());
            (outcome, state)
        | Some reason -> refused reason)
    | Held { handle; presented; asked } -> (
        let inside (directory : Tools.Path.t) path = (directory :> string) ^ "/" ^ path in
        let placed (reached : Kernel.Object.t) (tool : Value.tool) =
          match (reached, tool) with
          | Project, (Read _ | Write _ | Edit _ | Grep _) | Shell, Shell _ -> Ok (tool, Fun.id)
          | Machine root, Shell command -> Ok (Value.Run { root = (root :> string); command }, Fun.id)
          | Machine _, (Read _ | Write _ | Edit _ | Grep _) -> Error "this handle runs commands on a machine, not files"
          | Server server, Call { name; _ } when String.starts_with ~prefix:(server ^ ".") name -> Ok (tool, Fun.id)
          | Under directory, Read path -> Ok (Value.Read (inside directory path), Fun.id)
          | Under directory, Write { path; content } ->
              Ok (Value.Write { path = inside directory path; content }, Fun.id)
          | Under directory, Edit edit -> Ok (Value.Edit { edit with path = inside directory edit.path }, Fun.id)
          | Under directory, Grep { pattern; glob } ->
              let prefix = (directory :> string) ^ "/" in
              Ok
                ( Value.Grep { pattern; glob = prefix ^ glob },
                  function
                  | Value.V_list found ->
                      Value.V_list
                        (List.map
                           (function
                             | Value.V_record fields ->
                                 Value.V_record
                                   (List.map
                                      (function
                                        | "path", Value.V_string path when String.starts_with ~prefix path ->
                                            ( "path",
                                              Value.V_string
                                                (String.sub path (String.length prefix)
                                                   (String.length path - String.length prefix)) )
                                        | field -> field)
                                      fields)
                             | other -> other)
                           found)
                  | other -> other )
          | (Project | Under _), Shell _ -> Error "this handle reaches files, not commands"
          | Shell, (Read _ | Write _ | Edit _ | Grep _) -> Error "this handle runs commands, not files"
          | Server server, (Read _ | Write _ | Edit _ | Grep _ | Shell _ | Run _ | Call _) ->
              Error ("this handle makes only the calls of the " ^ server ^ " server")
          | (Project | Under _ | Shell | Machine _), Call _ -> Error "this handle reaches no server"
          | _, Run _ -> Error "this call does not go through a handle"
          | End _, (Read _ | Write _ | Edit _ | Grep _ | Shell _ | Call _) ->
              Error "this handle is a channel end: it only sends and receives"
          | _, (Enter _ | Leave | Merge _ | Open _ | Duplicate _ | Send _ | Receive _) ->
              Error "this call does not go through a handle"
        in
        let through right placing =
          match Result.bind (Kernel.Process.reached process ~number:handle ~presented right) placing with
          | Ok (tool, seen) -> called tool seen
          | Error reason -> refused reason
        in
        let channel placing =
          function
          | Kernel.Object.End at -> placing at
          | Project | Under _ | Shell | Machine _ | Server _ -> Error "this handle is not a channel end"
        in
        match asked with
        | Acting tool ->
            Result.fold
              ~ok:(fun right -> through right (fun reached -> placed reached tool))
              ~error:refused
              (match tool with
              | Read _ | Grep _ -> Ok Kernel.Right.Read
              | Write _ | Edit _ -> Ok Write
              | Shell _ | Run _ -> Ok Exec
              | Call _ -> Ok Call
              | Enter _ | Leave | Merge _ | Open _ | Duplicate _ | Send _ | Receive _ ->
                  Error "this call does not go through a handle")
        | Sending message ->
            let rec packed (value : Value.t) : (Value.t, string) result =
              let each items =
                List.fold_right
                  (fun item found -> Result.bind found (fun found -> Result.map (fun item -> item :: found) (packed item)))
                  items (Ok [])
              in
              match value with
              | V_closure _ | V_task _ -> Error "a message cannot carry a function or a task"
              | V_constr
                  { constructor = { module_name = "Agent"; name = "Handle" }; arguments = [ V_number number; V_record tokens ] }
                ->
                  let presented = List.filter_map (fun (token, _) -> Kernel.Right.of_name token) tokens in
                  Result.map
                    (fun (name, handle) -> Value.carried ~name handle)
                    (Kernel.Process.narrowed process ~number:(Float.to_int number) ~presented presented)
              | V_list items -> Result.map (fun items -> Value.V_list items) (each items)
              | V_tuple items -> Result.map (fun items -> Value.V_tuple items) (each items)
              | V_record fields ->
                  Result.map
                    (fun values -> Value.V_record (List.map2 (fun (field, _) value -> (field, value)) fields values))
                    (each (List.map snd fields))
              | V_constr { constructor; arguments } ->
                  Result.map (fun arguments -> Value.V_constr { constructor; arguments }) (each arguments)
              | V_labelled { sources; value } -> Result.map (fun value -> Value.V_labelled { sources; value }) (packed value)
              | V_number _ | V_string _ | V_char _ | V_bool _ | V_unit | V_json _ -> Ok value
            in
            through Send
              (channel (fun through ->
                   Result.map (fun message -> (Value.Send { through; message }, Fun.id)) (packed message)))
        | Receiving ->
            let rec unpacked (value : Value.t) : Value.t =
              match value with
              | V_constr { constructor = { module_name = "Agent"; name = "Carried" }; arguments = [ V_json held; tokens ] } ->
                  Result.fold
                    ~ok:(fun named ->
                      let number = Kernel.Process.next process in
                      Kernel.Process.holding process [ named ];
                      Value.V_constr
                        {
                          constructor = { module_name = "Agent"; name = "Handle" };
                          arguments = [ V_number (Float.of_int number); tokens ];
                        })
                    ~error:(fun _ -> value)
                    (Value.held_of_json held)
              | V_list items -> V_list (List.map unpacked items)
              | V_tuple items -> V_tuple (List.map unpacked items)
              | V_record fields -> V_record (List.map (fun (field, value) -> (field, unpacked value)) fields)
              | V_constr { constructor; arguments } -> V_constr { constructor; arguments = List.map unpacked arguments }
              | V_labelled { sources; value } -> V_labelled { sources; value = unpacked value }
              | V_number _ | V_string _ | V_char _ | V_bool _ | V_unit | V_json _ | V_closure _ | V_task _ -> value
            in
            through Receive (channel (fun at -> Ok (Value.Receive at, unpacked)))
        | Duplicating { kept; record } -> (
            match Kernel.Process.narrowed process ~number:handle ~presented kept with
            | Error reason -> refused reason
            | Ok ((_, (copy : Kernel.Handle.t)) as named) ->
                let number = Kernel.Process.next process in
                let+ outcome, state =
                  called
                    (Duplicate { handle; copy = number; rights = copy.rights })
                    (fun _ ->
                      Value.V_constr
                        { constructor = { module_name = "Agent"; name = "Handle" }; arguments = [ V_number (Float.of_int number); record ] })
                in
                (match outcome with
                | Finished (Ok _) -> Kernel.Process.holding process [ named ]
                | Finished (Error _) | Stopped _ | Reached _ -> ());
                (outcome, state)))
    | Opened ->
        let number = Kernel.Process.next process in
        let ended number =
          Value.V_constr
            {
              constructor = { module_name = "Agent"; name = "Handle" };
              arguments =
                [
                  V_number (Float.of_int number);
                  V_record
                    (List.map
                       (fun name -> (String.uncapitalize_ascii name, Value.V_constr { constructor = { module_name = "Agent"; name }; arguments = [] }))
                       [ "Receive"; "Send" ]);
                ];
            }
        in
        let+ outcome, state = called (Open number) (fun _ -> Value.V_tuple [ ended number; ended (number + 1) ]) in
        (match outcome with
        | Finished (Ok _) ->
            Kernel.Process.holding process
              (List.map
                 (fun side ->
                   ( "a channel end",
                     Kernel.Handle.granted (End { channel = Made number; side }) [ Send; Receive ] ))
                 [ Kernel.End.First; Second ])
        | Finished (Error _) | Stopped _ | Reached _ -> ());
        (outcome, state)
    | Hole hole -> Lwt.return (Reached hole, state)
    | And_then { callback; task } -> (
        let* outcome, state = interpret ~pc state task in
        match outcome with
        | Finished (Ok value) -> continued callback value state
        | Finished (Error _) | Reached _ -> Lwt.return (outcome, state)
        | Stopped rest -> Lwt.return (Stopped (And_then { callback; task = rest }), state))
    | Map { callback; task } ->
        let+ outcome, state = interpret ~pc state task in
        resumed
          (fun rest -> Map { callback; task = rest })
          ( (match outcome with
            | Finished (Ok value) -> Finished (Interp.apply program callback value)
            | Finished (Error _) | Stopped _ | Reached _ -> outcome),
            state )
    | Map_err { callback; task } ->
        let+ outcome, state = interpret ~pc state task in
        resumed
          (fun rest -> Map_err { callback; task = rest })
          ( (match outcome with
            | Finished (Error (`Failed value)) ->
                Finished
                  (Result.bind (Interp.apply program callback value) (fun value ->
                       Error (`Failed value)))
            | Finished (Ok _ | Error (`Interp _ | `Exhausted)) | Stopped _ | Reached _ -> outcome),
            state )
    | On_error { callback; task } -> (
        let* outcome, state = interpret ~pc state task in
        match outcome with
        | Finished (Error (`Failed value)) -> continued callback value state
        | Finished (Ok _ | Error (`Interp _ | `Exhausted)) | Reached _ -> Lwt.return (outcome, state)
        | Stopped rest -> Lwt.return (Stopped (On_error { callback; task = rest }), state))
    | Batch tasks ->
        let rec each done_ state = function
          | [] -> Lwt.return (Finished (Ok (Value.V_list (List.rev done_))), state)
          | task :: rest -> (
              let* outcome, state = interpret ~pc state task in
              match outcome with
              | Finished (Ok value) -> each (value :: done_) state rest
              | Finished (Error _) | Reached _ -> Lwt.return (outcome, state)
              | Stopped remaining ->
                  Lwt.return
                    ( Stopped
                        (Batch (List.rev_map (fun value -> Value.Succeed value) done_ @ (remaining :: rest))),
                      state ))
        in
        each [] state tasks
  in
  let+ outcome, state = interpret ~pc:[] state task in
  ( (match outcome with
    | Finished (Ok value) -> Finished (Interp.fits program ~what:"the task's result" (snd (Value.plain value)))
    | Finished (Error (`Failed value)) ->
        Finished
          (Result.fold
             ~ok:(fun value -> Error (`Failed value))
             ~error:(fun failure -> Error failure)
             (Interp.fits program ~what:"the task's error" (snd (Value.plain value))))
    | Finished (Error (`Interp _ | `Exhausted)) | Stopped _ | Reached _ -> outcome),
    state )

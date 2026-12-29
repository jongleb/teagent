open Lwt.Syntax

type error = Not_found of string | Denied of string | Conflict of string | Unavailable of string

let place written =
  match String.split_on_char '/' written with
  | "" :: name :: _
    when String.length name > 0
         && (match name.[0] with 'a' .. 'z' -> true | _ -> false)
         && String.for_all (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' | '.' -> true | _ -> false) name ->
      `Root name
  | _ -> `Project

module Path = struct
  type t = string

  let rec of_rooted written =
    match (place written, String.split_on_char '/' written) with
    | `Root _, [ _; _ ] -> Ok written
    | `Root name, _ :: _ :: rest ->
        Result.bind (of_string (String.concat "/" rest)) (fun inside ->
            match String.equal ("/" ^ name ^ "/" ^ inside) written with
            | true -> Ok written
            | false -> Error (`Tools (Denied written)))
    | `Root _, ([] | [ _ ]) | `Project, _ -> of_string written

  and of_string written =
    let parts =
      List.filter
        (fun part -> not (String.equal part "" || String.equal part "."))
        (String.split_on_char '/' written)
    in
    match
      ( Filename.is_relative written,
        List.exists (String.equal "..") parts,
        List.exists
          (fun part ->
            List.mem (String.lowercase_ascii part)
              [ ".git"; ".claude"; ".codex"; ".cursor"; ".mcp.json"; ".teagent"; ".envrc"; ".vscode" ])
          parts,
        parts )
    with
    | true, false, false, _ :: _ -> Ok (String.concat "/" parts)
    | _, _, _, _ -> Error (`Tools (Denied written))

  let runner path =
    let parts = String.split_on_char '/' (String.lowercase_ascii path) in
    let rec under = function
      | ".github" :: ("workflows" | "actions") :: _ -> Some "CI"
      | (".husky" | ".githooks") :: _ -> Some "git hooks"
      | (".circleci" | ".buildkite") :: _ -> Some "CI"
      | (".devcontainer" | ".idea") :: _ -> Some "the editor that opens the project"
      | ".continue" :: _ -> Some "other coding agents"
      | _ :: rest -> under rest
      | [] -> None
    in
    match List.rev parts with
    | (".pre-commit-config.yaml" | "lefthook.yml" | ".lefthook.yml" | ".gitattributes"
      | ".gitmodules")
      :: _ ->
        Some "git"
    | (".gitlab-ci.yml" | ".travis.yml" | "azure-pipelines.yml" | "bitbucket-pipelines.yml"
      | "jenkinsfile")
      :: _ ->
        Some "CI"
    | ("package.json" | ".npmrc" | ".yarnrc" | ".yarnrc.yml" | ".pnpmfile.cjs") :: _ ->
        Some "the package manager on install"
    | ("agents.md" | "claude.md" | "gemini.md" | ".cursorrules" | ".windsurfrules" | ".clinerules")
      :: _
    | "copilot-instructions.md" :: ".github" :: _ ->
        Some "other coding agents"
    | _ -> under parts
end

type reads = Anywhere | Within of string list
type mount = Hidden | Readonly | Scratch
type limits = {
  mounts : (Path.t * mount) list;
  reads : reads;
  net : string list;
  seconds : int;
  apis : Api.t list;
}
module Root = struct
  type served = {
    answer : caller:Scheme.caller -> Scheme.request -> Scheme.response Lwt.t;
    versions : (string, Digest.t * string) Hashtbl.t;
  }
  type backing = Directory of string | Served of served
  type t = { name : string; backing : backing }

  let path root = "/" ^ root.name

  let same one other =
    String.equal one.name other.name
    &&
    match (one.backing, other.backing) with
    | Directory one, Directory other -> String.equal one other
    | Served one, Served other -> one == other
    | Directory _, Served _ | Served _, Directory _ -> false
end

type withheld = { path : Path.t; except : Path.t list }
type t = { root : string; roots : Root.t list; limits : limits; withheld : withheld list; caller : Scheme.caller }

let at root =
  {
    root =
      (match Filename.is_relative root with
      | true -> Filename.concat (Sys.getcwd ()) root
      | false -> root);
    roots = [];
    limits = { mounts = []; reads = Anywhere; net = []; seconds = 1800; apis = [] };
    withheld = [];
    caller = Unnamed;
  }

let directories workspace =
  List.filter_map
    (fun (root : Root.t) -> match root.backing with Directory directory -> Some directory | Served _ -> None)
    workspace.roots

let named name =
  match place ("/" ^ name) with
  | `Project -> Error (name ^ " is not a name for a root: start it with a lowercase letter, then letters, digits, -, _ or .")
  | `Root _ -> Ok name

let unbound workspace name =
  match List.exists (fun (root : Root.t) -> String.equal root.name name) workspace.roots with
  | true -> Error ("two roots are called " ^ name)
  | false -> Ok name

let served ~name answer =
  Result.map (fun name -> { Root.name; backing = Served { answer; versions = Hashtbl.create 64 } }) (named name)

let rooted workspace ~name directory =
  let apart one other =
    not (String.equal one other || String.starts_with ~prefix:(one ^ "/") other || String.starts_with ~prefix:(other ^ "/") one)
  in
  match Result.bind (named name) (unbound workspace) with
  | Error _ as refused -> refused
  | Ok name -> (
      let rec real directory =
        match Unix.realpath directory with
        | real when Sys.is_directory real -> Ok real
        | _ -> Error (directory ^ " is not a directory")
        | exception Unix.Unix_error (ENOENT, _, _) -> (
            match (Filename.basename directory, Filename.dirname directory) with
            | ("." | ".."), _ -> Error (directory ^ " names a missing directory through . or ..")
            | _, parent when String.equal parent directory -> Error ("there is no directory " ^ directory)
            | missing, parent -> Result.map (fun parent -> Filename.concat parent missing) (real parent))
        | exception Unix.Unix_error _ -> Error ("there is no directory " ^ directory)
      in
      match (real directory, Unix.realpath workspace.root) with
      | Error _ as refused, _ -> refused
      | Ok real, project
        when List.for_all (apart real) (project :: directories workspace) ->
          Ok { Root.name; backing = Directory real }
      | Ok _, _ -> Error (directory ^ " overlaps the project or another root"))

let binding roots workspace = { workspace with roots }
let calling caller workspace = { workspace with caller }
let withholding withheld workspace = { workspace with withheld = workspace.withheld @ withheld }

let dotenv name =
  let name = String.lowercase_ascii name in
  String.equal name ".env"
  || String.starts_with ~prefix:".env." name
     && not
          (List.exists
             (fun suffix -> String.ends_with ~suffix name)
             [ ".example"; ".sample"; ".template"; ".dist" ])

let mounted workspace (inside : Path.t) =
  let path = String.lowercase_ascii (inside :> string) in
  let under entry =
    let entry = String.lowercase_ascii entry in
    String.equal path entry || String.starts_with ~prefix:(entry ^ "/") path
  in
  match
    ( dotenv (Filename.basename inside),
      List.exists
        (fun { path = kept; except } ->
          under kept && not (List.exists (fun (opened : Path.t) -> under (kept ^ "/" ^ opened)) except))
        workspace.withheld )
  with
  | true, _ | _, true -> Some Hidden
  | false, false ->
      List.fold_left
        (fun strictest ((entry : Path.t), mount) ->
          match (under entry, strictest, mount) with
          | false, _, _ -> strictest
          | true, (Some Hidden as kept), _ | true, (Some Readonly as kept), (Readonly | Scratch) -> kept
          | true, (None | Some Scratch), _ | true, Some Readonly, Hidden -> Some mount)
        None workspace.limits.mounts

let granted hosts host =
  List.find_opt
    (fun entry ->
      String.equal entry host
      || String.starts_with ~prefix:"*." entry
         && String.ends_with ~suffix:(String.sub entry 1 (String.length entry - 1)) host)
    hosts

let hosts workspace = workspace.limits.net
let limited limits workspace = { workspace with limits }
let apis workspace = workspace.limits.apis
let api workspace name = List.find_opt (fun api -> String.equal (Api.name api) name) workspace.limits.apis

let mounting mounts workspace =
  { workspace with limits = { workspace.limits with mounts = workspace.limits.mounts @ mounts } }

let located workspace access (path : Path.t) =
  let denied = Error (`Tools (Denied (path :> string))) in
  let base, prefix, parts =
    match (place path, String.split_on_char '/' path) with
    | `Root name, _ :: _ :: parts ->
        ( Option.bind
            (List.find_opt (fun (root : Root.t) -> String.equal root.name name) workspace.roots)
            (fun (root : Root.t) ->
              match root.backing with Directory directory -> Some (`Root directory) | Served _ -> None),
          "/" ^ name ^ "/",
          parts )
    | `Root _, ([] | [ _ ]) | `Project, _ -> (Some (`Project workspace.root), "", String.split_on_char '/' path)
  in
  let missing = Error (`Tools (Not_found (path :> string))) in
  match Option.map (function `Root directory | `Project directory -> Unix.realpath directory) base with
  | exception Unix.Unix_error (ENOENT, _, _) -> (
      let inside = String.concat "/" parts in
      match (base, access, mounted workspace (prefix ^ inside)) with
      | Some (`Root directory), `Writing, None -> Ok (directory, Filename.concat directory inside)
      | Some (`Root _), `Writing, Some _ | Some (`Root _), `Reading, Some Hidden -> denied
      | Some (`Root _), `Reading, (None | Some (Readonly | Scratch)) | (Some (`Project _) | None), _, _ -> missing)
  | exception Unix.Unix_error _ -> missing
  | None -> denied
  | Some root ->
      let count = List.length parts in
      let resolved kept =
        match
          Unix.realpath (String.concat "/" (root :: List.filteri (fun index _ -> index < kept) parts))
        with
        | exception Unix.Unix_error _ -> None
        | real -> Some (String.concat "/" (real :: List.filteri (fun index _ -> index >= kept) parts))
      in
      Option.fold ~none:denied
        ~some:(fun real ->
          match String.starts_with ~prefix:(root ^ "/") real with
          | false -> denied
          | true ->
              Result.fold
                ~ok:(fun (inside : Path.t) ->
                  match (access, mounted workspace (prefix ^ inside)) with
                  | _, Some Hidden | `Writing, Some (Readonly | Scratch) -> denied
                  | `Reading, (None | Some (Readonly | Scratch)) | `Writing, None ->
                      Ok (root, Filename.concat root (inside :> string)))
                ~error:(fun _ -> denied)
                (Path.of_string
                   (String.sub real (String.length root + 1)
                      (String.length real - String.length root - 1))))
        (List.find_map resolved (List.init (count + 1) (fun index -> count - index)))

type found = { path : string; line : int; text : string }
type ran = { out : string; code : int }
type note = Dotted of string | Ignored of string | Cut of { glob : string; why : string }

let noted notes =
  List.filter_map
    (fun (why, paths) -> match paths with [] -> None | _ :: _ -> Some ("Not kept, because " ^ why ^ ": " ^ String.concat ", " paths))
    [
      ("names starting with a dot are not part of the project", List.filter_map (function Dotted path -> Some path | Ignored _ | Cut _ -> None) notes);
      ("git ignores them", List.filter_map (function Ignored path -> Some path | Dotted _ | Cut _ -> None) notes);
    ]
  @ List.filter_map
      (function
        | Cut { glob; why } -> Some ("The search of " ^ glob ^ " stopped before the end, so its matches are only some of them: " ^ why)
        | Dotted _ | Ignored _ -> None)
      notes
type change = { path : Path.t; before : string option; after : string option }

let failed path = function
  | Unix.Unix_error ((ENOENT | ENOTDIR), _, _) -> `Tools (Not_found path)
  | Unix.Unix_error ((EACCES | EPERM | EROFS), _, _) -> `Tools (Denied path)
  | Unix.Unix_error (problem, _, _) ->
      `Tools (Conflict (path ^ ": " ^ Unix.error_message problem))
  | problem -> `Tools (Conflict (path ^ ": " ^ Printexc.to_string problem))

let serving workspace access (path : Path.t) =
  match (place path, String.split_on_char '/' path) with
  | `Root name, _ :: _ :: parts ->
      Option.bind
        (List.find_opt (fun (root : Root.t) -> String.equal root.name name) workspace.roots)
        (fun (root : Root.t) ->
          match (root.backing, access, mounted workspace path) with
          | Directory _, _, _ -> None
          | Served _, _, Some Hidden | Served _, `Writing, Some (Readonly | Scratch) ->
              Some (Error (`Tools (Denied (path :> string))))
          | Served server, `Reading, (None | Some (Readonly | Scratch)) | Served server, `Writing, None ->
              Some (Ok (server, String.concat "/" parts)))
  | `Root _, ([] | [ _ ]) | `Project, _ -> None

let asked workspace path (server : Root.served) request =
  Lwt.map
    (function
      | Scheme.Refused why -> Error (`Tools (Denied ((path :> string) ^ ": " ^ why)))
      | Missing _ -> Error (`Tools (Not_found (path :> string)))
      | Unavailable why -> Error (`Tools (Unavailable ((path :> string) ^ ": the mount is offline: " ^ why)))
      | (Listing _ | Contents _ | Done | Found _ | Cut _ | Ran _ | Stated _ | Unsupported) as answered -> Ok answered)
    (Lwt.catch
       (fun () -> server.answer ~caller:workspace.caller request)
       (function
         | Lwt.Canceled as stop -> Lwt.reraise stop
         | problem -> Lwt.return (Scheme.Refused ("the server failed: " ^ Printexc.to_string problem))))

let unexpected path = Error (`Tools (Conflict ((path :> string) ^ ": the server answered something else")))

let parallel f items =
  let pool = Lwt_pool.create 8 (fun () -> Lwt.return_unit) in
  Lwt_list.map_p (fun item -> Lwt_pool.use pool (fun () -> f item)) items

let read workspace (path : Path.t) =
  match serving workspace `Reading path with
  | Some (Error _ as denied) -> Lwt.return denied
  | Some (Ok (server, inside)) ->
      Lwt.map
        (function
          | Ok (Scheme.Contents { text; version }) ->
              Option.fold
                ~none:(Hashtbl.remove server.versions inside)
                ~some:(fun version -> Hashtbl.replace server.versions inside (Digest.string text, version))
                version;
              Ok text
          | Ok (Listing _ | Done | Found _ | Cut _ | Ran _ | Stated _ | Missing _ | Refused _ | Unsupported | Unavailable _) ->
              unexpected path
          | Error _ as failed -> failed)
        (asked workspace path server (Read inside))
  | None ->
  match located workspace `Reading path with
  | Error _ as denied -> Lwt.return denied
  | Ok (_, file) ->
      Lwt.catch
        (fun () -> Lwt.map Result.ok (Lwt_io.with_file ~mode:Lwt_io.Input file Lwt_io.read))
        (fun problem -> Lwt.return (Error (failed path problem)))

let stored shown file content =
  let staging = Filename.concat (Filename.dirname file) ("." ^ Filename.basename file ^ ".teagent") in
  let rec made directory =
    Lwt.catch
      (fun () -> Lwt_unix.mkdir directory 0o755)
      (function
        | Unix.Unix_error (EEXIST, _, _) -> Lwt.return_unit
        | Unix.Unix_error (ENOENT, _, _) ->
            let* () = made (Filename.dirname directory) in
            Lwt_unix.mkdir directory 0o755
        | problem -> Lwt.fail problem)
  in
  Lwt.catch
    (fun () ->
      let* () = made (Filename.dirname file) in
      let* () =
        Lwt_io.with_file ~mode:Lwt_io.Output staging (fun channel -> Lwt_io.write channel content)
      in
      let* () = Lwt_unix.rename staging file in
      Lwt.return (Ok ()))
    (fun problem -> Lwt.return (Error (failed shown problem)))

let write workspace (path : Path.t) content =
  match serving workspace `Writing path with
  | Some (Error _ as denied) -> Lwt.return denied
  | Some (Ok (server, inside)) ->
      Lwt.map
        (function
          | Ok Scheme.Done ->
              Hashtbl.remove server.versions inside;
              Ok ()
          | Ok (Listing _ | Contents _ | Found _ | Cut _ | Ran _ | Stated _ | Missing _ | Refused _ | Unsupported | Unavailable _) ->
              unexpected path
          | Error _ as failed -> failed)
        (asked workspace path server (Write { path = inside; text = content }))
  | None ->
  match located workspace `Writing path with
  | Error _ as denied -> Lwt.return denied
  | Ok (_, file) -> stored (path :> string) file content

let keep workspace ~name content =
  match
    List.fold_right
      (fun piece pieces ->
        Option.bind pieces (fun pieces ->
            match String.to_seq piece () with
            | Seq.Cons ('A' .. 'Z', rest)
              when Seq.for_all
                     (function 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '_' -> true | _ -> false)
                     rest ->
                Some (piece :: pieces)
            | Seq.Cons _ | Seq.Nil -> None))
      (String.split_on_char '.' name) (Some [])
  with
  | None -> Lwt.return (Error (`Tools (Denied name)))
  | Some pieces ->
      let shown = String.concat "/" [ ".teagent"; "saved"; String.concat "." pieces ^ ".elm" ] in
      stored shown (Filename.concat workspace.root shown) content

let placed workspace change =
  match change.after with
  | Some text -> write workspace change.path text
  | None -> (
      match serving workspace `Writing change.path with
      | Some (Error _ as denied) -> Lwt.return denied
      | Some (Ok (server, inside)) ->
          Lwt.map
            (function
              | Ok Scheme.Done | Error (`Tools (Not_found _)) ->
                  Hashtbl.remove server.versions inside;
                  Ok ()
              | Ok (Listing _ | Contents _ | Found _ | Cut _ | Ran _ | Stated _ | Missing _ | Refused _ | Unsupported | Unavailable _) ->
                  unexpected change.path
              | Error _ as failed -> failed)
            (asked workspace change.path server (Remove inside))
      | None ->
      match located workspace `Writing change.path with
      | Error _ as denied -> Lwt.return denied
      | Ok (root, file) ->
          Lwt.catch
            (fun () ->
              let* () = Lwt_unix.unlink file in
              let rec emptied directory =
                match String.starts_with ~prefix:(root ^ "/") directory with
                | false -> Lwt.return (Ok ())
                | true ->
                    Lwt.catch
                      (fun () ->
                        let* () = Lwt_unix.rmdir directory in
                        emptied (Filename.dirname directory))
                      (fun _ -> Lwt.return (Ok ()))
              in
              emptied (Filename.dirname file))
            (function
              | Unix.Unix_error (ENOENT, _, _) -> Lwt.return (Ok ())
              | problem -> Lwt.return (Error (failed change.path problem))))

let replaced (path : Path.t) ~old ~new_ text =
  let rec occurrences from found =
    match String.length old > 0 && from + String.length old <= String.length text with
    | false -> List.rev found
    | true when String.equal (String.sub text from (String.length old)) old ->
        occurrences (from + String.length old) (from :: found)
    | true -> occurrences (from + 1) found
  in
  match occurrences 0 [] with
  | [ at ] ->
      Ok
        (String.sub text 0 at ^ new_
        ^ String.sub text (at + String.length old)
            (String.length text - at - String.length old))
  | [] -> Error (`Tools (Conflict (path ^ ": the old text is not in the file")))
  | several ->
      Error
        (`Tools
          (Conflict
             (Printf.sprintf "%s: the old text occurs %d times, not once" path
                (List.length several))))

let edit workspace path ~old ~new_ =
  let* found = read workspace path in
  match Result.bind found (replaced path ~old ~new_) with
  | Error _ as failure -> Lwt.return failure
  | Ok text -> write workspace path text

let search ~pattern ~glob ~path text =
  let rec segments pattern path =
    match (pattern, path) with
    | [], [] -> true
    | "**" :: rest, _ -> (
        segments rest path
        || match path with _ :: deeper -> segments pattern deeper | [] -> false)
    | written :: pattern, name :: path ->
        let rec letters at from =
          match (at < String.length written, from < String.length name) with
          | false, ended -> not ended
          | true, _ when Char.equal written.[at] '*' ->
              letters (at + 1) from
              || (from < String.length name && letters at (from + 1))
          | true, false -> false
          | true, true ->
              (Char.equal written.[at] '?' || Char.equal written.[at] name.[from])
              && letters (at + 1) (from + 1)
        in
        letters 0 0 && segments pattern path
    | [], _ :: _ | _ :: _, [] -> false
  in
  let translated =
    let buffer = Buffer.create (String.length pattern * 2) in
    let classes = function
      | 'd' -> Some ("0-9", false)
      | 'D' -> Some ("0-9", true)
      | 's' -> Some (" \t\r\n", false)
      | 'S' -> Some (" \t\r\n", true)
      | 'w' -> Some ("A-Za-z0-9_", false)
      | 'W' -> Some ("A-Za-z0-9_", true)
      | _ -> None
    in
    let rec outside at =
      match at < String.length pattern with
      | false -> ()
      | true -> (
          match (pattern.[at], at + 1 < String.length pattern) with
          | '\\', true -> (
              let next = pattern.[at + 1] in
              (match (classes next, next) with
              | Some (members, false), _ -> Buffer.add_string buffer ("[" ^ members ^ "]")
              | Some (members, true), _ -> Buffer.add_string buffer ("[^" ^ members ^ "]")
              | None, 'b' -> Buffer.add_string buffer "\\b"
              | None, 't' -> Buffer.add_char buffer '\t'
              | None, 'n' -> Buffer.add_char buffer '\n'
              | None, ('(' | ')' | '|' | '{' | '}') -> Buffer.add_char buffer next
              | None, ('.' | '*' | '+' | '?' | '[' | ']' | '^' | '$' | '\\') ->
                  Buffer.add_char buffer '\\';
                  Buffer.add_char buffer next
              | None, _ -> Buffer.add_char buffer next);
              outside (at + 2))
          | '(', _ ->
              Buffer.add_string buffer "\\(";
              outside (at + 1)
          | ')', _ ->
              Buffer.add_string buffer "\\)";
              outside (at + 1)
          | '|', _ ->
              Buffer.add_string buffer "\\|";
              outside (at + 1)
          | '[', _ ->
              Buffer.add_char buffer '[';
              inside (at + 1) `First
          | char, _ ->
              Buffer.add_char buffer char;
              outside (at + 1))
    and inside at position =
      match at < String.length pattern with
      | false -> ()
      | true -> (
          match (pattern.[at], position) with
          | ']', `Later ->
              Buffer.add_char buffer ']';
              outside (at + 1)
          | '\\', _ when at + 1 < String.length pattern ->
              (match classes pattern.[at + 1] with
              | Some (members, false) -> Buffer.add_string buffer members
              | Some (_, true) | None -> Buffer.add_char buffer pattern.[at + 1]);
              inside (at + 2) `Later
          | '^', `First ->
              Buffer.add_char buffer '^';
              inside (at + 1) `First
          | char, _ ->
              Buffer.add_char buffer char;
              inside (at + 1) `Later)
    in
    outside 0;
    Buffer.contents buffer
  in
  match
    ( segments (String.split_on_char '/' glob) (String.split_on_char '/' path),
      Str.regexp translated )
  with
  | exception Failure _ -> []
  | false, _ -> []
  | true, expression ->
      List.filter_map Fun.id
        (List.mapi
           (fun index line ->
             match Str.search_forward expression line 0 with
             | _ -> Some { path; line = index + 1; text = line }
             | exception Not_found -> None)
           (match List.rev (String.split_on_char '\n' text) with
           | "" :: lines -> List.rev lines
           | lines -> List.rev lines))

let rec walked root relative =
  let* names =
    Lwt.catch
      (fun () -> Lwt_stream.to_list (Lwt_unix.files_of_directory (Filename.concat root relative)))
      (fun _ -> Lwt.return [])
  in
  let* nested =
    Lwt_list.map_s
      (fun name ->
        let path = if String.equal relative "" then name else relative ^ "/" ^ name in
        match
          String.starts_with ~prefix:"." name
          || List.mem name [ "_build"; "node_modules"; "__pycache__" ]
          || List.exists (fun suffix -> String.ends_with ~suffix name) [ ".pyc"; ".pyo" ]
        with
        | true -> Lwt.return []
        | false -> (
            let* stats =
              Lwt.catch
                (fun () -> Lwt.map Option.some (Lwt_unix.lstat (Filename.concat root path)))
                (fun _ -> Lwt.return None)
            in
            match stats with
            | Some { st_kind = S_DIR; _ } -> walked root path
            | Some ({ st_kind = S_REG; _ } as stats) -> Lwt.return [ (path, stats) ]
            | Some { st_kind = S_CHR | S_BLK | S_LNK | S_FIFO | S_SOCK; _ } | None ->
                Lwt.return []))
      (List.sort String.compare names)
  in
  Lwt.return (List.concat nested)

let grep workspace ~pattern ~glob =
  let scanned paths =
    let+ texts = parallel (fun path -> Lwt.map (fun text -> (path, text)) (read workspace path)) paths in
    List.fold_right
      (fun (path, text) found ->
        match (text, found) with
        | _, Error _ -> found
        | Error (`Tools (Unavailable _) as offline), Ok _ -> Error offline
        | Ok text, Ok found -> Ok (search ~pattern ~glob ~path text @ found)
        | Error _, Ok _ -> found)
      texts (Ok [])
  in
  let whole = Lwt.map (Result.map (fun found -> (found, []))) in
  match place glob with
  | `Project -> whole (Lwt.bind (walked workspace.root "") (fun files -> scanned (List.map fst files)))
  | `Root name -> (
      match List.find_opt (fun (root : Root.t) -> String.equal root.name name) workspace.roots with
      | None -> Lwt.return (Ok ([], []))
      | Some { backing = Directory directory; _ } ->
          whole
            (Lwt.bind (walked directory "") (fun files ->
                 scanned (List.map (fun (path, _) -> "/" ^ name ^ "/" ^ path) files)))
      | Some { backing = Served server; _ } -> (
          let prefix = "/" ^ name ^ "/" in
          let inside =
            match String.starts_with ~prefix glob with
            | true -> String.sub glob (String.length prefix) (String.length glob - String.length prefix)
            | false -> ""
          in
          let matched found =
            List.sort compare
            @@ List.filter_map
                 (fun (found : Scheme.found) ->
                   match Result.map (fun path -> (path, mounted workspace path)) (Path.of_rooted (prefix ^ found.path)) with
                   | Ok (path, (None | Some (Readonly | Scratch))) ->
                       Some { path = (path :> string); line = found.line; text = found.text }
                   | Ok (_, Some Hidden) | Error _ -> None)
                 found
          in
          let* searched = asked workspace glob server (Search { pattern; glob = inside }) in
          match searched with
          | Ok (Found found) -> Lwt.return (Ok (matched found, []))
          | Ok (Cut { found; why }) -> Lwt.return (Ok (matched found, [ Cut { glob; why } ]))
          | Ok Unsupported ->
              let rec listed folder =
                let* answered = asked workspace (prefix ^ folder) server (List folder) in
                match answered with
                | Ok (Listing entries) ->
                    let+ nested =
                      parallel
                        (fun (entry : Scheme.entry) ->
                          let path = match folder with "" -> entry.name | _ -> folder ^ "/" ^ entry.name in
                          match entry.kind with File -> Lwt.return (Ok [ prefix ^ path ]) | Folder -> listed path)
                        entries
                    in
                    List.fold_right
                      (fun paths collected -> Result.bind collected (fun collected -> Result.map (fun paths -> paths @ collected) paths))
                      nested (Ok [])
                | Error (`Tools (Unavailable _)) as offline -> Lwt.return offline
                | Ok (Contents _ | Done | Found _ | Cut _ | Ran _ | Stated _ | Missing _ | Refused _ | Unsupported | Unavailable _)
                | Error _ ->
                    Lwt.return (Ok [])
              in
              whole (Lwt.bind (listed "") (function Error _ as offline -> Lwt.return offline | Ok paths -> scanned paths))
          | Error (`Tools (Unavailable _)) as offline -> Lwt.return offline
          | Ok (Listing _ | Contents _ | Done | Ran _ | Stated _ | Missing _ | Refused _ | Unavailable _) | Error _ ->
              Lwt.return (Ok ([], []))))

let remote workspace (root : Path.t) command staged =
  match (serving workspace `Reading root, place root) with
  | None, _ | _, `Project -> Lwt.return (Error (`Tools (Denied ((root :> string) ^ " is not a root a machine serves"))))
  | Some (Error _ as denied), _ -> Lwt.return denied
  | Some (Ok (server, folder)), `Root name -> (
      let prefix = "/" ^ name ^ "/" in
      let under (path : string) =
        match String.starts_with ~prefix path with
        | true -> Some (String.sub path (String.length prefix) (String.length path - String.length prefix))
        | false -> None
      in
      let* answered =
        asked workspace root server
          (Run
             {
               command;
               folder;
               staged =
                 List.filter_map
                   (fun (change : change) ->
                     Option.map (fun path -> { Scheme.path; text = change.after }) (under (change.path :> string)))
                   staged;
               hidden =
                 List.filter_map
                   (fun ((path : Path.t), mount) -> match mount with Hidden -> under (path :> string) | Readonly | Scratch -> None)
                   workspace.limits.mounts;
               hosts = workspace.limits.net;
               seconds = workspace.limits.seconds;
             })
      in
      match answered with
      | Ok (Ran { out; code; changed }) ->
          Lwt.return
            (Ok
               ( { out; code },
                 List.filter_map
                   (fun ({ path; before; after } : Scheme.changed) ->
                     Result.to_option
                       (Result.map (fun path -> { path; before; after }) (Path.of_rooted (prefix ^ path))))
                   changed ))
      | Ok Unsupported -> Lwt.return (Error (`Tools (Denied ((root :> string) ^ ": this machine does not run commands"))))
      | Ok (Listing _ | Contents _ | Done | Found _ | Cut _ | Stated _ | Missing _ | Refused _ | Unavailable _) ->
          Lwt.return (unexpected root)
      | Error _ as failed -> Lwt.return failed)

let ran_in ~cwd ?env program arguments =
  Lwt.catch
    (fun () ->
      Lwt_process.with_process_in ~cwd ?env ~stdin:`Dev_null (program, arguments)
        (fun process ->
          let reading =
            let* out = Lwt_io.read process#stdout in
            let+ status = process#close in
            {
              out;
              code =
                (match status with
                | WEXITED code -> code
                | WSIGNALED signal | WSTOPPED signal -> 128 + abs signal);
            }
          in
          Lwt.on_cancel reading (fun () -> process#terminate);
          reading))
    (fun problem -> Lwt.return { out = Printexc.to_string problem; code = 127 })

let guarded workspace command =
  let+ counted =
    ran_in ~cwd:"/" "/bin/ps" [| "ps"; "-o"; "pid="; "-U"; string_of_int (Unix.getuid ()) |]
  in
  let seconds = workspace.limits.seconds in
  [
    "/bin/sh";
    "-c";
    Printf.sprintf
      "ulimit -t %d 2>/dev/null\n\
       ulimit -f 8388608 2>/dev/null\n\
       %s\
       if command -v setsid >/dev/null 2>&1; then\n\
       setsid /bin/sh -c \"$1\" </dev/null 2>&1 &\n\
       else\n\
       set -m\n\
       /bin/sh -c \"$1\" </dev/null 2>&1 &\n\
       fi\n\
       job=$!\n\
       exec 2>/dev/null\n\
       ( sleep %d; trap '' TERM; kill -9 -$job ) >/dev/null 2>&1 &\n\
       watch=$!\n\
       trap 'kill -9 -$job $watch; exit 143' TERM\n\
       wait $job\n\
       code=$?\n\
       kill -TERM -$watch || kill -TERM $watch\n\
       if wait $watch; then echo \"teagent: the \
       command ran out of its %d seconds and was stopped\"; fi\n\
       exit $code\n"
      seconds
      (match counted.code with
      | 0 ->
          let processes =
            1024
            + List.length
                (List.filter
                   (fun line -> not (String.equal (String.trim line) ""))
                   (String.split_on_char '\n' counted.out))
          in
          Printf.sprintf "ulimit -u %d 2>/dev/null || ulimit -p %d 2>/dev/null\n" processes processes
      | _ -> "")
      seconds seconds;
    "teagent";
    command;
  ]

let shell workspace command =
  match workspace.withheld with
  | _ :: _ ->
      Lwt.return
        { out = "the host keeps files of the project private, so commands run only with --shell contained"; code = 126 }
  | [] ->
      let* arguments = guarded workspace command in
      ran_in ~cwd:workspace.root "/bin/sh" (Array.of_list arguments)

let bridged = 3128

let joined (client_in, client_out) (server_in, server_out) =
  let rec copied input output =
    let* chunk = Lwt_io.read ~count:65536 input in
    match chunk with
    | "" -> Lwt.return_unit
    | _ ->
        let* () = Lwt_io.write output chunk in
        let* () = Lwt_io.flush output in
        copied input output
  in
  Lwt.finalize
    (fun () ->
      Lwt.catch
        (fun () -> Lwt.pick [ copied client_in server_out; copied server_in client_out ])
        (fun _ -> Lwt.return_unit))
    (fun () ->
      Lwt_list.iter_p
        (fun close -> Lwt.catch close (fun _ -> Lwt.return_unit))
        [
          (fun () -> Lwt_io.close client_in);
          (fun () -> Lwt_io.close client_out);
          (fun () -> Lwt_io.close server_in);
          (fun () -> Lwt_io.close server_out);
        ])

let () =
  match Array.to_list Sys.argv with
  | _ :: "--teagent-bridge" :: socket :: program :: arguments ->
      exit
        (Lwt_main.run
           (let listening = Lwt_unix.socket PF_INET SOCK_STREAM 0 in
            Lwt_unix.setsockopt listening SO_REUSEADDR true;
            let* () = Lwt_unix.bind listening (ADDR_INET (Unix.inet_addr_loopback, bridged)) in
            Lwt_unix.listen listening 64;
            let rec accepted () =
              let* client, _ = Lwt_unix.accept listening in
              Lwt.async (fun () ->
                  Lwt.catch
                    (fun () ->
                      let* upstream = Lwt_io.open_connection (ADDR_UNIX socket) in
                      joined
                        (Lwt_io.of_fd ~mode:Lwt_io.Input client, Lwt_io.of_fd ~mode:Lwt_io.Output client)
                        upstream)
                    (fun _ -> Lwt.return_unit));
              accepted ()
            in
            Lwt.async (fun () -> Lwt.catch accepted (fun _ -> Lwt.return_unit));
            let+ status = Lwt_process.exec (program, Array.of_list (program :: arguments)) in
            match status with
            | WEXITED code -> code
            | WSIGNALED signal | WSTOPPED signal -> 128 + abs signal))
  | _ -> ()

let contained workspace staged command =
  let refused out = Lwt.return ({ out; code = 126 }, [], []) in
  let rec removed path =
    let* stats = Lwt_unix.lstat path in
    match stats.st_kind with
    | S_DIR ->
        let* names = Lwt_stream.to_list (Lwt_unix.files_of_directory path) in
        let* () =
          Lwt_list.iter_s
            (fun name ->
              match name with
              | "." | ".." -> Lwt.return_unit
              | _ -> removed (Filename.concat path name))
            names
        in
        Lwt_unix.rmdir path
    | S_REG | S_CHR | S_BLK | S_LNK | S_FIFO | S_SOCK -> Lwt_unix.unlink path
  in
  match
    List.find_opt
      (fun (program, _) -> Sys.file_exists program)
      [ ("/usr/bin/sandbox-exec", `Seatbelt); ("/usr/bin/bwrap", `Bubblewrap) ]
  with
  | None ->
      refused
        "A contained shell needs sandbox-exec (macOS) or bwrap (Linux); run with --shell open."
  | Some (program, sandbox) ->
      let base = Unix.realpath (Filename.temp_dir "teagent-shadow" "") in
      let clone = Filename.concat base "work" and scratch = Filename.concat base "tmp" in
      let shadow = at clone in
      let existing paths =
        List.filter_map
          (fun path ->
            match Unix.realpath path with
            | real -> Some (path, real)
            | exception Unix.Unix_error _ -> None)
          paths
      in
      let home names =
        List.map
          (Filename.concat (Option.value ~default:"/var/empty" (Sys.getenv_opt "HOME")))
          names
      in
      let secrets =
        existing
          (workspace.root
          :: directories workspace
          @ home
               [ ".ssh"; ".aws"; ".gnupg"; ".netrc"; ".config/gh"; ".docker"; ".kube";
                 ".git-credentials"; ".npmrc"; ".pypirc"; ".teagent"; ".claude"; ".codex";
                 "Library/Keychains"; ".config/gcloud"; ".azure"; ".cargo/credentials";
                 ".cargo/credentials.toml"; ".gem/credentials"; ".vault-token";
                 ".terraform.d/credentials.tfrc.json"; ".password-store"; ".config/op";
                 ".config/hub"; ".bash_history"; ".zsh_history"; ".python_history";
                 ".mozilla"; ".config/google-chrome"; ".config/chromium";
                 "Library/Application Support/Google/Chrome"; "Library/Application Support/Firefox";
                 "Library/Application Support/BraveSoftware"; "Library/Cookies"; "Library/Mail";
                 "Library/Messages" ])
      in
      let socket = Filename.concat base "proxy.sock" in
      let* proxy =
        match (workspace.limits.net, sandbox) with
        | [], _ -> Lwt.return_none
        | _ :: _, `Seatbelt ->
            let listening = Lwt_unix.socket ~cloexec:true PF_INET SOCK_STREAM 0 in
            let+ () = Lwt_unix.bind listening (ADDR_INET (Unix.inet_addr_loopback, 0)) in
            Lwt_unix.listen listening 64;
            Some
              ( listening,
                match Lwt_unix.getsockname listening with
                | ADDR_INET (_, port) -> port
                | ADDR_UNIX _ -> bridged )
        | _ :: _, `Bubblewrap ->
            let listening = Lwt_unix.socket ~cloexec:true PF_UNIX SOCK_STREAM 0 in
            let+ () = Lwt_unix.bind listening (ADDR_UNIX socket) in
            Lwt_unix.listen listening 64;
            Some (listening, bridged)
      in
      let readable system =
        match workspace.limits.reads with
        | Anywhere -> None
        | Within extra -> Some (existing (system @ home [ ".gitconfig"; ".config/git" ] @ extra))
      in
      let* guarded = guarded workspace command in
      let copying, arguments =
        match sandbox with
        | `Seatbelt ->
            let subpaths paths =
              String.concat " " (List.map (fun (_, real) -> Printf.sprintf "(subpath %S)" real) paths)
            in
            ( [| "cp"; "-cR"; workspace.root ^ "/."; clone |],
              Array.of_list
                ([
                "sandbox-exec";
                "-p";
                Printf.sprintf
                  "(version 1)\n(deny default)\n(allow process-exec process-fork)\n\
                   (allow signal (target same-sandbox))\n(allow process-info* (target self))\n\
                   (allow sysctl-read)\n(allow file-read*)\n\
                   (allow file-ioctl (literal \"/dev/null\") (regex #\"^/dev/fd/\") \
                   (regex #\"^/dev/tty\"))\n\
                   (allow mach-lookup (global-name \"com.apple.system.opendirectoryd.libinfo\") \
                   (global-name \"com.apple.system.notification_center\") \
                   (global-name \"com.apple.system.logger\"))\n\
                   (allow ipc-posix-shm-read-data ipc-posix-shm-read-metadata)\n\
                   %s%s(deny file-read* %s)\n\
                   (allow file-write* (subpath %S) (literal \"/dev/null\") \
                   (literal \"/dev/zero\") (regex #\"^/dev/fd/\") (regex #\"^/dev/tty\") \
                   (regex #\"^/private/tmp/diff\\.[^/]+$\"))\n"
                  (Option.fold ~none:""
                     ~some:(fun (_, port) ->
                       Printf.sprintf "(allow network-outbound (remote tcp \"localhost:%d\"))\n" port)
                     proxy)
                  (Option.fold ~none:""
                     ~some:(fun paths ->
                       Printf.sprintf
                         "(deny file-read-data)\n(allow file-read-data (literal \"/\") %s)\n"
                         (subpaths paths))
                     (readable
                        [ "/usr"; "/bin"; "/sbin"; "/System"; "/Library"; "/private/etc";
                          "/private/var/select"; "/private/var/db"; "/dev"; "/opt";
                          "/Applications"; base ]))
                  (subpaths secrets) base;
              ]
              @ guarded) )
        | `Bubblewrap ->
            ( [| "cp"; "-a"; "--reflink=auto"; workspace.root ^ "/."; clone |],
              Array.of_list
                ([ "bwrap" ]
                @ Option.fold ~none:[ "--ro-bind"; "/"; "/" ]
                    ~some:(List.concat_map (fun (path, real) -> [ "--ro-bind"; real; path ]))
                    (readable [ "/usr"; "/bin"; "/sbin"; "/lib"; "/lib64"; "/lib32"; "/etc"; "/opt" ])
                @ [ "--dev"; "/dev"; "--proc"; "/proc"; "--tmpfs"; "/tmp" ]
                @ List.concat_map
                    (fun directory ->
                      match Unix.lstat directory with
                      | { st_kind = S_DIR; _ } -> [ "--tmpfs"; directory ]
                      | _ | (exception Unix.Unix_error _) -> [])
                    [ "/run"; "/var/run" ]
                @ List.concat_map
                    (fun (_, real) ->
                      match Sys.is_directory real with
                      | true -> [ "--tmpfs"; real ]
                      | false -> [ "--ro-bind"; "/dev/null"; real ])
                    secrets
                @ Option.fold ~none:[]
                    ~some:(fun _ -> [ "--ro-bind"; Sys.executable_name; Sys.executable_name ])
                    proxy
                @ [ "--bind"; base; base; "--chdir"; clone; "--unshare-all"; "--die-with-parent";
                    "--new-session" ]
                @ Option.fold ~none:[]
                    ~some:(fun _ -> [ Sys.executable_name; "--teagent-bridge"; socket ])
                    proxy
                @ guarded) )
      in
      let diffs () =
        match sandbox with
        | `Bubblewrap -> []
        | `Seatbelt -> (
            match Sys.readdir "/private/tmp" with
            | names ->
                List.filter_map
                  (fun name ->
                    let path = Filename.concat "/private/tmp" name in
                    match (String.starts_with ~prefix:"diff." name, Unix.lstat path) with
                    | true, { st_kind = S_REG; st_uid; _ } when st_uid = Unix.getuid () -> Some path
                    | _ | (exception Unix.Unix_error _) -> None)
                  (Array.to_list names)
            | exception Sys_error _ -> [])
      in
      let earlier = diffs () and started = Unix.gettimeofday () in
      Lwt.finalize
        (fun () ->
          Lwt.catch
            (fun () ->
              let* () = Lwt_unix.mkdir clone 0o700 in
              let* () = Lwt_unix.mkdir scratch 0o700 in
              let* copied =
                ran_in ~cwd:base "/bin/cp" copying
              in
              match copied.code with
              | 0 ->
                  let rec matching directory = function
                    | [] -> Lwt.return []
                    | part :: rest ->
                        let* names =
                          Lwt.catch
                            (fun () -> Lwt_stream.to_list (Lwt_unix.files_of_directory directory))
                            (fun _ -> Lwt.return [])
                        in
                        Lwt.map List.concat
                          (Lwt_list.map_s
                             (fun name ->
                               let path = Filename.concat directory name in
                               match
                                 ( String.equal (String.lowercase_ascii name)
                                     (String.lowercase_ascii part),
                                   rest )
                               with
                               | false, _ -> Lwt.return []
                               | true, [] -> Lwt.return [ path ]
                               | true, _ :: _ -> (
                                   let* stats = Lwt_unix.lstat path in
                                   match stats.st_kind with
                                   | S_DIR -> matching path rest
                                   | S_REG | S_CHR | S_BLK | S_LNK | S_FIFO | S_SOCK -> Lwt.return []))
                             names)
                  in
                  let* () =
                    let rec pruned path exceptions =
                      let* stats = Lwt.catch (fun () -> Lwt.map Option.some (Lwt_unix.lstat path)) (fun _ -> Lwt.return None) in
                      match (stats, exceptions) with
                      | None, _ -> Lwt.return_unit
                      | Some _, _ when List.mem [] exceptions -> Lwt.return_unit
                      | Some { st_kind = S_DIR; _ }, _ :: _ ->
                          let* names =
                            Lwt.catch
                              (fun () -> Lwt_stream.to_list (Lwt_unix.files_of_directory path))
                              (fun _ -> Lwt.return [])
                          in
                          Lwt_list.iter_s
                            (fun name ->
                              match name with
                              | "." | ".." -> Lwt.return_unit
                              | _ ->
                                  pruned (Filename.concat path name)
                                    (List.filter_map
                                       (function
                                         | part :: rest
                                           when String.equal (String.lowercase_ascii part) (String.lowercase_ascii name) ->
                                             Some rest
                                         | _ -> None)
                                       exceptions))
                            names
                      | Some { st_kind = S_DIR | S_REG | S_CHR | S_BLK | S_LNK | S_FIFO | S_SOCK; _ }, _ ->
                          Lwt.catch (fun () -> removed path) (fun _ -> Lwt.return_unit)
                    in
                    Lwt_list.iter_s
                      (fun ((hidden : Path.t), exceptions) ->
                        let* found = matching clone (String.split_on_char '/' (hidden :> string)) in
                        Lwt_list.iter_s (fun path -> pruned path exceptions) found)
                      (List.filter_map
                         (function hidden, Hidden -> Some (hidden, []) | _, (Readonly | Scratch) -> None)
                         workspace.limits.mounts
                      @ List.map
                          (fun { path; except } ->
                            (path, List.map (fun (opened : Path.t) -> String.split_on_char '/' opened) except))
                          workspace.withheld)
                  in
                  let* () =
                    let rec cleared directory =
                      let* names =
                        Lwt.catch
                          (fun () -> Lwt_stream.to_list (Lwt_unix.files_of_directory directory))
                          (fun _ -> Lwt.return [])
                      in
                      Lwt_list.iter_s
                        (fun name ->
                          let path = Filename.concat directory name in
                          match (name, dotenv name) with
                          | ("." | ".."), _ -> Lwt.return_unit
                          | _, true -> Lwt.catch (fun () -> removed path) (fun _ -> Lwt.return_unit)
                          | _, false -> (
                              let* stats =
                                Lwt.catch
                                  (fun () -> Lwt.map Option.some (Lwt_unix.lstat path))
                                  (fun _ -> Lwt.return None)
                              in
                              match stats with
                              | Some { st_kind = S_DIR; _ } -> cleared path
                              | Some { st_kind = S_REG | S_CHR | S_BLK | S_LNK | S_FIFO | S_SOCK; _ }
                              | None ->
                                  Lwt.return_unit))
                        names
                    in
                    cleared clone
                  in
                  let* () =
                    Lwt_list.iter_s (fun change -> Lwt.map ignore (placed shadow change)) staged
                  in
                  let rec dotted relative =
                    let* names =
                      Lwt.catch
                        (fun () ->
                          Lwt_stream.to_list
                            (Lwt_unix.files_of_directory (Filename.concat clone relative)))
                        (fun _ -> Lwt.return [])
                    in
                    Lwt.map List.concat
                      (Lwt_list.map_s
                         (fun name ->
                           let path = if String.equal relative "" then name else relative ^ "/" ^ name in
                           match name with
                           | "." | ".." | "_build" | "node_modules" | "__pycache__" -> Lwt.return []
                           | _ when String.starts_with ~prefix:"." name -> Lwt.return [ path ]
                           | _ -> (
                               let* stats =
                                 Lwt.catch
                                   (fun () -> Lwt.map Option.some (Lwt_unix.lstat (Filename.concat clone path)))
                                   (fun _ -> Lwt.return None)
                               in
                               match stats with
                               | Some { st_kind = S_DIR; _ } -> dotted path
                               | Some { st_kind = S_REG | S_CHR | S_BLK | S_LNK | S_FIFO | S_SOCK; _ }
                               | None ->
                                   Lwt.return []))
                         (List.sort String.compare names))
                  in
                  let* untouched = walked clone "" in
                  let* hidden = dotted "" in
                  let connections = ref [] in
                  let served listening =
                    let rec accepted () =
                      let* client, _ = Lwt_unix.accept listening in
                      Lwt.async (fun () ->
                          let input = Lwt_io.of_fd ~mode:Lwt_io.Input client
                          and output = Lwt_io.of_fd ~mode:Lwt_io.Output client in
                          let answered status =
                            Lwt.catch
                              (fun () ->
                                let* () =
                                  Lwt_io.write output
                                    ("HTTP/1.1 " ^ status
                                   ^ "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                                in
                                Lwt_io.close output)
                              (fun _ -> Lwt.return_unit)
                          in
                          Lwt.catch
                            (fun () ->
                              let* request = Lwt_io.read_line input in
                              let rec headers found =
                                let* line = Lwt_io.read_line input in
                                match String.trim line with
                                | "" -> Lwt.return (List.rev found)
                                | _ -> headers (line :: found)
                              in
                              let* fields = headers [] in
                              let authority text default =
                                match String.rindex_opt text ':' with
                                | Some at ->
                                    Option.map
                                      (fun port -> (String.lowercase_ascii (String.sub text 0 at), port))
                                      (int_of_string_opt
                                         (String.sub text (at + 1) (String.length text - at - 1)))
                                | None -> Some (String.lowercase_ascii text, default)
                              in
                              let destination =
                                match String.split_on_char ' ' (String.trim request) with
                                | [ "CONNECT"; target; _ ] ->
                                    Option.map
                                      (fun (host, port) -> (host, port, `Tunnel))
                                      (authority target 443)
                                | [ verb; target; version ]
                                  when String.starts_with ~prefix:"http://"
                                         (String.lowercase_ascii target) ->
                                    let rest = String.sub target 7 (String.length target - 7) in
                                    let slash =
                                      Option.value ~default:(String.length rest)
                                        (String.index_opt rest '/')
                                    in
                                    Option.map
                                      (fun (host, port) ->
                                        ( host,
                                          port,
                                          `Forward
                                            (String.concat " "
                                               [
                                                 verb;
                                                 (match
                                                    String.sub rest slash (String.length rest - slash)
                                                  with
                                                 | "" -> "/"
                                                 | path -> path);
                                                 version;
                                               ]) ))
                                      (authority (String.sub rest 0 slash) 80)
                                | _ -> None
                              in
                              match destination with
                              | None -> answered "400 Bad Request"
                              | Some (host, port, way) -> (
                                  match granted workspace.limits.net host with
                                  | None ->
                                      connections := (host, port, `Blocked) :: !connections;
                                      answered "403 Forbidden"
                                  | Some _ -> (
                                      connections := (host, port, `Allowed) :: !connections;
                                      let* addresses =
                                        Lwt_unix.getaddrinfo host (string_of_int port)
                                          [ AI_SOCKTYPE SOCK_STREAM ]
                                      in
                                      match addresses with
                                      | [] -> answered "502 Bad Gateway"
                                      | address :: _ ->
                                          let* server_in, server_out =
                                            Lwt_io.open_connection address.ai_addr
                                          in
                                          let* () =
                                            match way with
                                            | `Tunnel ->
                                                Lwt_io.write output
                                                  "HTTP/1.1 200 Connection established\r\n\r\n"
                                            | `Forward line ->
                                                Lwt_io.write server_out
                                                  (String.concat "\r\n"
                                                     ((line
                                                      :: List.filter
                                                           (fun field ->
                                                             match
                                                               Option.map
                                                                 (fun at ->
                                                                   String.lowercase_ascii
                                                                     (String.trim (String.sub field 0 at)))
                                                                 (String.index_opt field ':')
                                                             with
                                                             | Some
                                                                 ( "connection" | "proxy-connection"
                                                                 | "keep-alive" | "proxy-authorization" )
                                                               ->
                                                                 false
                                                             | Some _ | None -> true)
                                                           fields)
                                                     @ [ "Connection: close"; ""; "" ]))
                                          in
                                          let* () = Lwt_io.flush output in
                                          let* () = Lwt_io.flush server_out in
                                          joined (input, output) (server_in, server_out))))
                            (fun _ -> answered "502 Bad Gateway"));
                      accepted ()
                    in
                    Lwt.catch accepted (fun _ -> Lwt.return_unit)
                  in
                  Option.iter (fun (listening, _) -> Lwt.async (fun () -> served listening)) proxy;
                  let* done_ =
                    ran_in ~cwd:clone
                      ~env:
                        (Array.append
                           (Array.of_list
                              (List.map
                                 (fun (name, folder) -> name ^ "=" ^ Filename.concat scratch folder)
                                 [ ("TMPDIR", ""); ("XDG_CACHE_HOME", "cache"); ("PYTHONPYCACHEPREFIX", "pycache");
                                   ("npm_config_cache", "npm"); ("PIP_CACHE_DIR", "pip") ]
                              @ [ "npm_config_ignore_scripts=true" ]
                              @ Option.fold ~none:[]
                                   ~some:(fun (_, port) ->
                                     List.map
                                       (fun name -> Printf.sprintf "%s=http://127.0.0.1:%d" name port)
                                       [ "HTTP_PROXY"; "HTTPS_PROXY"; "ALL_PROXY"; "http_proxy";
                                         "https_proxy"; "all_proxy" ])
                                   proxy))
                           (Array.of_list
                              (List.filter
                                 (fun binding ->
                                   let name =
                                     Option.fold ~none:binding
                                       ~some:(fun at -> String.sub binding 0 at)
                                       (String.index_opt binding '=')
                                   in
                                   String.starts_with ~prefix:"LC_" name
                                   || List.mem name
                                        [ "PATH"; "HOME"; "USER"; "LOGNAME"; "SHELL"; "LANG";
                                          "LANGUAGE"; "TERM"; "TZ"; "OPAMROOT"; "OPAM_SWITCH_PREFIX";
                                          "OCAMLPATH"; "OCAMLFIND_CONF"; "CAML_LD_LIBRARY_PATH";
                                          "OCAML_TOPLEVEL_PATH"; "MANPATH"; "PKG_CONFIG_PATH";
                                          "CARGO_HOME"; "RUSTUP_HOME"; "GOPATH"; "GOROOT";
                                          "JAVA_HOME"; "NVM_DIR"; "NODE_PATH"; "PYENV_ROOT";
                                          "VIRTUAL_ENV"; "DEVELOPER_DIR"; "SDKROOT" ])
                                 (Array.to_list (Unix.environment ())))))
                      program arguments
                  in
                  let done_ =
                    let rec swapped text =
                      match Str.search_forward (Str.regexp_string clone) text 0 with
                      | exception Not_found -> text
                      | at ->
                          swapped
                            (String.sub text 0 at ^ workspace.root
                            ^ String.sub text (at + String.length clone)
                                (String.length text - at - String.length clone))
                    in
                    { done_ with out = swapped done_.out }
                  in
                  let done_ =
                    match
                      List.sort_uniq String.compare
                        (List.filter_map
                           (function
                             | host, port, `Blocked -> Some (Printf.sprintf "%s:%d" host port)
                             | _, _, `Allowed -> None)
                           !connections)
                    with
                    | [] -> done_
                    | blocked ->
                        {
                          done_ with
                          out =
                            done_.out ^ "\nteagent: blocked connections to "
                            ^ String.concat ", " blocked ^ ", which the profile's net does not list\n";
                        }
                  in
                  let* done_ =
                    match (sandbox, Str.string_match (Str.regexp ".*Operation not permitted") (String.concat " " (String.split_on_char '\n' done_.out)) 0) with
                    | `Bubblewrap, _ | `Seatbelt, false -> Lwt.return done_
                    | `Seatbelt, true ->
                        let+ logged =
                          let { Unix.tm_year; tm_mon; tm_mday; tm_hour; tm_min; tm_sec; _ } = Unix.localtime (started -. 1.) in
                          ran_in ~cwd:"/" "/usr/bin/log"
                            [|
                              "log";
                              "show";
                              "--style";
                              "compact";
                              "--start";
                              Printf.sprintf "%04d-%02d-%02d %02d:%02d:%02d" (tm_year + 1900) (tm_mon + 1) tm_mday tm_hour tm_min tm_sec;
                              "--predicate";
                              "sender == \"Sandbox\" AND eventMessage CONTAINS \" file-write\" AND eventMessage CONTAINS \" /private/tmp/\"";
                            |]
                        in
                        match
                          List.sort_uniq String.compare
                            (List.filter_map
                               (fun line ->
                                 match Str.search_forward (Str.regexp "deny([0-9]+) file-write[a-z-]* \\(/private/tmp/.*\\)$") line 0 with
                                 | _ -> Some (Str.matched_group 1 line)
                                 | exception Not_found -> None)
                               (String.split_on_char '\n' logged.out))
                        with
                        | [] -> done_
                        | refused ->
                            {
                              done_ with
                              out =
                                done_.out
                                ^ String.concat ""
                                    (List.map
                                       (fun path ->
                                         "\nteagent: the sandbox refused writing " ^ path
                                         ^ "; outside the copy only /tmp/diff.* may be written\n")
                                       refused);
                            }
                  in
                  let* dropped =
                    let+ appeared = dotted "" in
                    List.filter_map
                      (fun path -> match List.mem path hidden with true -> None | false -> Some (Dotted path))
                      appeared
                  in
                  let* touched = walked clone "" in
                  let* written =
                    Lwt_list.filter_map_s
                      (fun (path, (stats : Unix.stats)) ->
                        match List.assoc_opt path untouched with
                        | Some (old : Unix.stats)
                          when old.st_size = stats.st_size && Float.equal old.st_mtime stats.st_mtime
                          ->
                            Lwt.return None
                        | Some _ | None -> (
                            let* produced = read shadow path in
                            let+ original = read workspace path in
                            let seen =
                              Option.fold
                                ~none:(Result.to_option original)
                                ~some:(fun change -> change.after)
                                (List.find_opt (fun change -> String.equal change.path path) staged)
                            in
                            match (produced, seen) with
                            | Ok text, Some seen when String.equal text seen -> None
                            | Ok text, (Some _ | None) ->
                                Some { path; before = Result.to_option original; after = Some text }
                            | Error _, _ -> None))
                      touched
                  in
                  let* deleted =
                    Lwt_list.filter_map_s
                      (fun (path, _) ->
                        match List.assoc_opt path touched with
                        | Some _ -> Lwt.return None
                        | None ->
                            let+ original = read workspace path in
                            Some { path; before = Result.to_option original; after = None })
                      untouched
                  in
                  let changed = written @ deleted in
                  let+ ignored =
                    match changed with
                    | [] -> Lwt.return []
                    | _ :: _ ->
                        Lwt.catch
                          (fun () ->
                            let+ listed =
                              Lwt_process.pmap ~cwd:workspace.root ~stderr:`Dev_null
                                ( "git",
                                  [| "git"; "-c"; "core.fsmonitor="; "check-ignore"; "--stdin"; "-z" |] )
                                (String.concat "\000" (List.map (fun (change : change) -> (change.path :> string)) changed)
                                ^ "\000")
                            in
                            List.filter (fun path -> path <> "") (String.split_on_char '\000' listed))
                          (fun _ -> Lwt.return [])
                  in
                  ( done_,
                    List.filter (fun (change : change) -> not (List.mem (change.path :> string) ignored)) changed,
                    dropped @ List.map (fun path -> Ignored path) ignored )
              | code ->
                  refused
                    (Printf.sprintf "Could not clone the workspace %s (cp exited with %d)%s"
                       workspace.root code
                       (match String.trim copied.out with "" -> "" | out -> ": " ^ out)))
            (fun problem -> refused ("Could not run the contained shell: " ^ Printexc.to_string problem)))
        (fun () ->
          let* () =
            Option.fold ~none:Lwt.return_unit
              ~some:(fun (listening, _) ->
                Lwt.catch (fun () -> Lwt_unix.close listening) (fun _ -> Lwt.return_unit))
              proxy
          in
          List.iter
            (fun path -> try Unix.unlink path with Unix.Unix_error _ -> ())
            (List.filter (fun path -> not (List.mem path earlier)) (diffs ()));
          Lwt.catch (fun () -> removed base) (fun _ -> Lwt.return_unit))

let commit workspace changes =
  let compared change now =
    match (now, change.before) with
    | Ok text, _ when Option.equal String.equal (Some text) change.after -> `Unchanged
    | Error (`Tools (Not_found _)), _ when Option.is_none change.after -> `Unchanged
    | Ok text, Some before when String.equal text before -> `Unchanged
    | Error (`Tools (Not_found _)), None -> `Unchanged
    | Error (`Tools (Unavailable why)), _ -> `Offline why
    | Error (`Tools (Denied _) as denied), _ -> `Denied denied
    | Ok _, (Some _ | None) | Error _, _ -> `Moved (change.path :> string)
  in
  let checked change =
    match serving workspace `Writing change.path with
    | Some (Error denied) -> Lwt.return (`Denied denied)
    | Some (Ok ((server : Root.served), inside)) -> (
        let expected =
          match change.before with
          | None -> Some `Absent
          | Some before ->
              Option.bind (Hashtbl.find_opt server.versions inside) (fun (digest, version) ->
                  match Digest.equal digest (Digest.string before) with
                  | true -> Some (`Version version)
                  | false -> None)
        in
        let reread () = Lwt.map (compared change) (read workspace change.path) in
        match expected with
        | None -> reread ()
        | Some expected -> (
            let* stated = asked workspace change.path server (Stat inside) in
            match (expected, stated) with
            | `Absent, Error (`Tools (Not_found _)) -> Lwt.return `Unchanged
            | `Version version, Ok (Stated now) when String.equal version now -> Lwt.return `Unchanged
            | _, Ok Unsupported -> reread ()
            | _, Error (`Tools (Unavailable why)) -> Lwt.return (`Offline why)
            | _, Error (`Tools (Denied _) as denied) -> Lwt.return (`Denied denied)
            | _, (Ok (Listing _ | Contents _ | Done | Found _ | Cut _ | Ran _ | Stated _ | Missing _ | Refused _ | Unavailable _) | Error _)
              ->
                Lwt.return (`Moved (change.path :> string))))
    | None ->
        Result.fold
          ~ok:(fun _ -> Lwt.map (compared change) (read workspace change.path))
          ~error:(fun denied -> Lwt.return (`Denied denied))
          (located workspace `Writing change.path)
  in
  let* checked = parallel checked changes in
  let moved = List.filter_map (function `Moved path -> Some path | `Unchanged | `Denied _ | `Offline _ -> None) checked in
  match
    ( List.find_map (function `Offline why -> Some why | `Unchanged | `Moved _ | `Denied _ -> None) checked,
      List.find_map (function `Denied denied -> Some denied | `Unchanged | `Moved _ | `Offline _ -> None) checked,
      moved )
  with
  | Some why, _, _ -> Lwt.return (Error (`Tools (Unavailable (why ^ "; nothing was written, try again later"))))
  | None, Some denied, _ -> Lwt.return (Error denied)
  | None, None, _ :: _ ->
      Lwt.return (Error (`Tools (Conflict ("changed on disk since staged: " ^ String.concat ", " moved))))
  | None, None, [] ->
      let servers, local =
        List.fold_right
          (fun change (servers, local) ->
            match serving workspace `Writing change.path with
            | Some (Ok ((server : Root.served), inside)) ->
                let others = List.filter (fun (other, _) -> other != server) servers in
                let mine = Option.value ~default:[] (List.assq_opt server servers) in
                ((server, (change, inside) :: mine) :: others, local)
            | Some (Error _) | None -> (servers, change :: local))
          changes ([], [])
      in
      let all outcomes = List.fold_left (fun outcome written -> Result.bind outcome (fun () -> written)) (Ok ()) outcomes in
      let* served =
        parallel
          (fun ((server : Root.served), (changes : (change * string) list)) ->
            match changes with
            | [] -> Lwt.return (Ok ())
            | (first, _) :: _ ->
            let first = first.path in
            let* answered =
              asked workspace first server (Commit (List.map (fun ((change : change), inside) -> { Scheme.path = inside; text = change.after }) changes))
            in
            List.iter (fun (_, inside) -> Hashtbl.remove server.versions inside) changes;
            match answered with
            | Ok Done -> Lwt.return (Ok ())
            | Ok Unsupported -> Lwt.map all (parallel (fun (change, _) -> placed workspace change) changes)
            | Error (`Tools (Unavailable why)) ->
                Lwt.return (Error (`Tools (Unavailable (why ^ "; nothing was written there, try again later"))))
            | Error _ as failed -> Lwt.return failed
            | Ok (Listing _ | Contents _ | Found _ | Cut _ | Ran _ | Stated _ | Missing _ | Refused _ | Unavailable _) ->
                Lwt.return (unexpected first))
          servers
      in
      match all served with
      | Error _ as failure -> Lwt.return failure
      | Ok () ->
          let rec applied = function
            | [] -> Lwt.return (Ok ())
            | change :: rest -> (
                let* written = placed workspace change in
                match written with Ok () -> applied rest | Error _ as failure -> Lwt.return failure)
          in
          applied local

type fetched = { status : int; body : string }
type request = Get | Post of string

let transferred url headers configured =
  Lwt_preemptive.detach
    (fun () ->
      let handle = Curl.init () in
      let received = Buffer.create 4096 and limit = 10_000_000 in
      Fun.protect
        ~finally:(fun () -> Curl.cleanup handle)
        (fun () ->
          match
            Curl.set_url handle url;
            configured handle;
            Curl.set_httpheader handle headers;
            Curl.set_proxy handle "";
            Curl.set_followlocation handle false;
            Curl.set_protocols handle [ Curl.CURLPROTO_HTTP; Curl.CURLPROTO_HTTPS ];
            Curl.set_connecttimeout handle 30;
            Curl.set_timeout handle 120;
            Curl.set_writefunction handle (fun chunk ->
                match Buffer.length received + String.length chunk > limit with
                | true -> 0
                | false ->
                    Buffer.add_string received chunk;
                    String.length chunk);
            Curl.perform handle
          with
          | () -> Ok { status = Curl.get_responsecode handle; body = Buffer.contents received }
          | exception Curl.CurlException (_, _, reason) -> Error (`Unreachable reason)))
    ()

let aimed ~hosts url =
  let authority =
    List.find_map
      (fun scheme ->
        Option.map
          (fun rest ->
            List.fold_left
              (fun authority stop ->
                Option.fold ~none:authority
                  ~some:(fun at -> String.sub authority 0 at)
                  (String.index_opt authority stop))
              rest [ '/'; '?'; '#' ])
          (match String.starts_with ~prefix:scheme (String.lowercase_ascii url) with
          | true -> Some (String.sub url (String.length scheme) (String.length url - String.length scheme))
          | false -> None))
      [ "http://"; "https://" ]
  in
  match authority with
  | None -> Error (`Unreachable ("not an http or https URL: " ^ url))
  | Some authority when String.contains authority '@' -> Error (`Unreachable ("a URL with a user in it: " ^ url))
  | Some authority -> (
      let host =
        String.lowercase_ascii
          (Option.fold ~none:authority
             ~some:(fun at -> String.sub authority 0 at)
             (String.index_opt authority ':'))
      in
      match granted hosts host with None -> Error (`Not_granted host) | Some _ -> Ok host)

let fetch ~hosts request url =
  match aimed ~hosts url with
  | Error _ as refused -> Lwt.return refused
  | Ok _ ->
      transferred url [] (fun handle ->
          match request with
          | Get -> ()
          | Post body ->
              Curl.set_post handle true;
              Curl.set_postfields handle body;
              Curl.set_postfieldsize handle (String.length body))

let requested api meth ~target ~body =
  let secret variable header =
    match Sys.getenv_opt variable with
    | Some "" | None -> Error (`Unset variable)
    | Some value -> Ok [ header ^ value ]
  in
  match
    match Api.credential api with
    | Anonymous -> Ok []
    | Bearer variable -> secret variable "Authorization: Bearer "
    | Keyed { header; variable } -> secret variable (header ^ ": ")
  with
  | Error _ as unset -> Lwt.return unset
  | Ok credential ->
      transferred (Api.base api ^ target)
        ([ "Accept: application/json"; "User-Agent: teagent" ]
        @ Option.fold ~none:[] ~some:(fun _ -> [ "Content-Type: application/json" ]) body
        @ credential)
        (fun handle ->
          Curl.set_customrequest handle (Api.method_name meth);
          Option.iter
            (fun body ->
              Curl.set_postfields handle body;
              Curl.set_postfieldsize handle (String.length body))
            body)

let redacted text =
  let hidden = "[redacted secret]" in
  let found piece text from =
    let rec at index =
      match index + String.length piece <= String.length text with
      | false -> None
      | true -> (
          match String.equal (String.sub text index (String.length piece)) piece with
          | true -> Some index
          | false -> at (index + 1))
    in
    at from
  in
  let rec keyless text from =
    match found "-----BEGIN " text from with
    | None -> text
    | Some start -> (
        match found "PRIVATE KEY-----" text start with
        | None -> text
        | Some _ -> (
            match found "-----END " text start with
            | None -> text
            | Some finish ->
                let ending =
                  Option.fold ~none:(String.length text)
                    ~some:(fun at -> at + String.length "-----")
                    (found "-----" text (finish + String.length "-----END "))
                in
                keyless
                  (String.sub text 0 start ^ hidden
                  ^ String.sub text ending (String.length text - ending))
                  (start + String.length hidden)))
  in
  let tokens text =
    let buffer = Buffer.create (String.length text) in
    let token_char = function 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '_' | '-' -> true | _ -> false in
    let shaped token =
      let length = String.length token and starts prefix = String.starts_with ~prefix token in
      (starts "AKIA" || starts "ASIA")
      && length = 20
      && String.for_all (function 'A' .. 'Z' | '0' .. '9' -> true | _ -> false) token
      || List.exists starts [ "ghp_"; "gho_"; "ghu_"; "ghs_"; "ghr_" ] && length >= 40
      || starts "github_pat_" && length >= 30
      || starts "sk-" && length >= 24
      || List.exists starts [ "xoxb-"; "xoxp-"; "xoxa-"; "xoxs-"; "xapp-" ] && length >= 20
      || starts "AIza" && length = 39
      || List.exists starts [ "sk_live_"; "rk_live_"; "glpat-" ] && length >= 20
      || starts "npm_" && length = 40
    in
    let rec scanned index =
      match index < String.length text with
      | false -> ()
      | true -> (
          match token_char text.[index] with
          | false ->
              Buffer.add_char buffer text.[index];
              scanned (index + 1)
          | true ->
              let rec ending at =
                match at < String.length text && token_char text.[at] with
                | true -> ending (at + 1)
                | false -> at
              in
              let stop = ending index in
              let token = String.sub text index (stop - index) in
              Buffer.add_string buffer (match shaped token with true -> hidden | false -> token);
              scanned stop)
    in
    scanned 0;
    Buffer.contents buffer
  in
  tokens (keyless text 0)

let revealed text =
  let buffer = Buffer.create (String.length text) in
  let rec scanned at =
    match at < String.length text with
    | false -> ()
    | true ->
        let decoded = String.get_utf_8_uchar text at in
        let length = Uchar.utf_decode_length decoded in
        let code = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
        (match
           (code = 0xAD || code = 0x180E || code = 0xFEFF)
           || (code >= 0x200B && code <= 0x200F)
           || (code >= 0x202A && code <= 0x202E)
           || (code >= 0x2060 && code <= 0x2064)
           || (code >= 0x2066 && code <= 0x2069)
           || (code >= 0xE0000 && code <= 0xE007F)
         with
        | true -> Buffer.add_string buffer (Printf.sprintf "<U+%04X>" code)
        | false -> Buffer.add_string buffer (String.sub text at length));
        scanned (at + length)
  in
  scanned 0;
  Buffer.contents buffer

let runner (change : change) =
  Option.bind (Path.runner change.path) (fun runner ->
      let scripts text =
        match Option.map Yojson.Safe.from_string text with
        | None -> `Scripts None
        | Some (`Assoc fields) -> `Scripts (List.assoc_opt "scripts" fields)
        | Some _ | (exception Yojson.Json_error _) -> `Unreadable
      in
      match
        ( String.lowercase_ascii (Filename.basename (change.path :> string)),
          scripts change.before,
          scripts change.after )
      with
      | "package.json", `Scripts before, `Scripts after when Option.equal Yojson.Safe.equal before after ->
          None
      | _ -> Some runner)

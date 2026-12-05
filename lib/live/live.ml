type t = {
  program : Interp.t;
  model : Value.t;
  update : Value.closure;
  view : Value.closure;
  subscriptions : Value.closure;
}

type listening = { source : string; task : Value.task }
type power = Reads | Sends | Changes | Asks
type error = [ `Interp of Interp.error | `Undeclared of Value.global | `Live of string ]

let rec plain (value : Value.t) = match value with V_labelled { value; _ } -> plain value | _ -> value

let function_of what (value : Value.t) =
  match plain value with
  | V_closure closure -> Ok closure
  | other -> Error (`Live (what ^ " is not a function: " ^ Value.to_elm other))

let applied program (callee : Value.t) arguments =
  List.fold_left
    (fun result argument ->
      Result.bind result (fun callee ->
          Result.bind (function_of "a call" callee) (fun closure -> Interp.apply program closure argument)))
    (Ok callee) arguments

let identity : Value.closure =
  {
    home = "Basics";
    parameters = [ "value" ];
    scope = Value.Scope.empty;
    body = Ir.Ast.T_return (A_var "value");
    recursion = Anonymous;
  }

let task_of program what (held : Value.t) =
  Result.bind
    (match plain held with
    | V_task _ as task -> Ok task
    | V_closure closure -> Interp.apply program closure (V_closure identity)
    | other -> Ok other)
    (fun built ->
      match plain built with
      | V_task task -> Ok task
      | other -> Error (`Live (what ^ " does not hold a task: " ^ Value.to_elm other)))

let rec commanded program (command : Value.t) =
  match plain command with
  | V_constr { constructor = { module_name = "Platform.Cmd"; name = "None" }; arguments = [] } -> Ok []
  | V_constr { constructor = { module_name = "Platform.Cmd"; name = "Batch" }; arguments = [ batch ] } -> (
      match plain batch with
      | V_list commands ->
          List.fold_left
            (fun found command ->
              Result.bind found (fun found -> Result.map (fun more -> found @ more) (commanded program command)))
            (Ok []) commands
      | other -> Error (`Live ("a Cmd.batch of " ^ Value.to_elm other)))
  | V_constr { constructor = { module_name = "Platform.Cmd"; name = "Perform" }; arguments = [ held ] } ->
      Result.map (fun task -> [ task ]) (task_of program "a command" held)
  | other -> Error (`Live ("not a Cmd: " ^ Value.to_elm other))

let moved program (pair : Value.t) =
  match plain pair with
  | V_tuple [ model; command ] -> Result.map (fun tasks -> (model, tasks)) (commanded program command)
  | other -> Error (`Live ("not a ( model, Cmd msg ) pair: " ^ Value.to_elm other))

let traced name program run =
  Trace_core.with_span ~__FILE__ ~__LINE__ name (fun span ->
      let before = Interp.used program in
      let outcome = run () in
      if Trace_core.enabled () then
        Trace_core.add_data_to_span span [ ("steps", `Int (Interp.used program - before)) ];
      outcome)

let started program main =
  traced "live.init" program @@ fun () ->
  Result.bind (Interp.lookup program main) (fun value ->
      match plain value with
      | V_constr { constructor = { module_name = "Live"; name = "Program" }; arguments = [ fields ] } -> (
          match plain fields with
          | V_record [ ("init", init); ("subscriptions", subscriptions); ("update", update); ("view", view) ]
            ->
              Result.bind (function_of "update" update) (fun update ->
                  Result.bind (function_of "view" view) (fun view ->
                      Result.bind (function_of "subscriptions" subscriptions) (fun subscriptions ->
                          Result.map
                            (fun (model, tasks) -> ({ program; model; update; view; subscriptions }, tasks))
                            (moved program init))))
          | other -> Error (`Live ("not the fields of a Live.program: " ^ Value.to_elm other)))
      | other ->
          Error
            (`Live
               (main.module_name ^ "." ^ main.name ^ " is not a Live.program: " ^ Value.to_elm other)))

let drawn live =
  traced "live.view" live.program (fun () ->
      Result.bind (Interp.apply live.program live.view live.model) (Interp.fits live.program ~what:"the view"))

let updated live message =
  traced "live.update" live.program @@ fun () ->
  Result.bind (applied live.program (V_closure live.update) [ message; live.model ]) (fun pair ->
      Result.map (fun (model, tasks) -> ({ live with model }, tasks)) (moved live.program pair))

let listening live =
  let rec found (subscription : Value.t) =
    match plain subscription with
    | V_constr { constructor = { module_name = "Platform.Sub"; name = "None" }; arguments = [] } -> Ok []
    | V_constr { constructor = { module_name = "Platform.Sub"; name = "Batch" }; arguments = [ batch ] }
      -> (
        match plain batch with
        | V_list subscriptions ->
            List.fold_left
              (fun listened subscription ->
                Result.bind listened (fun listened ->
                    Result.map (fun more -> listened @ more) (found subscription)))
              (Ok []) subscriptions
        | other -> Error (`Live ("a Sub.batch of " ^ Value.to_elm other)))
    | V_constr { constructor = { module_name = "Platform.Sub"; name = "Listen" }; arguments = [ key; start; deliver ] }
      -> (
        match (plain key, plain deliver) with
        | V_string source, V_closure deliver ->
            Result.bind (task_of live.program "a subscription" start) (fun task ->
                Result.bind (Interp.apply live.program deliver (V_closure identity)) (fun tagger ->
                    match plain tagger with
                    | V_closure callback -> Ok [ { source; task = Map { callback; task } } ]
                    | other -> Error (`Live ("a subscription delivers through " ^ Value.to_elm other))))
        | V_string _, other -> Error (`Live ("a subscription delivers through " ^ Value.to_elm other))
        | other, _ -> Error (`Live ("a subscription keyed by " ^ Value.to_elm other)))
    | other -> Error (`Live ("not a Sub: " ^ Value.to_elm other))
  in
  traced "live.listen" live.program (fun () ->
      Result.bind (Interp.apply live.program live.subscriptions live.model) found)

let message live ~view path arguments =
  Option.fold
    ~none:(Error (`Live "the view holds nothing at this path"))
    ~some:(fun held ->
      match (plain held, arguments) with
      | V_closure _, _ :: _ -> applied live.program held arguments
      | V_closure _, [] -> Error (`Live "the view holds a function here, and the event carries nothing")
      | _, [] -> Ok held
      | _, _ :: _ -> Error (`Live "the view holds a message here, not a function of the event"))
    (Wire.at view path)

let powers ~devices modules =
  List.map
    (fun (call : Lang.call) ->
      ( call,
        match call with
        | Kernel (Agent_read | Agent_grep) -> Reads
        | Kernel
            ( Agent_write | Agent_edit | Agent_shell | Agent_hole | Agent_enter | Agent_leave | Agent_merge
            | Agent_call | Agent_through | Agent_channel | Agent_duplicate | Agent_send | Agent_receive | Task_succeed | Task_fail | Task_and_then | Task_map | Task_map_err
            | Task_on_error | Task_batch ) ->
            Changes
        | Driver ("fetch.get" | "model.judge") -> Sends
        | Driver "catalog.search" -> Reads
        | Driver "person.ask" -> Asks
        | Driver name -> (
            match
(Device.declared devices name, String.split_on_char '.' name)
            with
            | Some Pure, _ -> Reads
            | Some (Egress _), _ -> Sends
            | Some (Staged | Contained | Irreversible _), _ -> Changes
            | None, [ "api"; module_name; key ] ->
                Option.fold ~none:Changes
                  ~some:(fun (operation : Api.operation) ->
                    match operation.meth with Get | Head -> Sends | Post | Put | Patch | Delete -> Changes)
                  (Option.bind
                     (List.find_map
                        (function
                          | Device.Api api when String.equal (Api.name api) module_name -> Some api
                          | _ -> None)
                        devices)
                     (fun api -> Api.operation api key))
            | None, _ -> Changes)
        | Computed -> Changes ))
    (Lang.calls modules)

module Server = struct
  type t = { program : Interp.t; scheme : string; model : Value.t; answer : Value.closure; update : Value.closure }
  type reply = Answer of Scheme.response | Wait

  let started program (server : Value.global) =
    Result.bind (Interp.lookup program server) (fun value ->
        match plain value with
        | V_constr { constructor = { module_name = "Scheme"; name = "Server" }; arguments = [ fields ] } -> (
            match plain fields with
            | V_record [ ("answer", answer); ("init", model); ("scheme", scheme); ("update", update) ] -> (
                match plain scheme with
                | V_string scheme ->
                    Result.bind (function_of "answer" answer) (fun answer ->
                        Result.map (fun update -> { program; scheme; model; answer; update }) (function_of "update" update))
                | other -> Error (`Live ("the scheme of a server is not text: " ^ Value.to_elm other)))
            | other -> Error (`Live ("not the fields of a Scheme.server: " ^ Value.to_elm other)))
        | other ->
            Error (`Live (server.module_name ^ "." ^ server.name ^ " is not a Scheme.server: " ^ Value.to_elm other)))

  let scheme server = server.scheme

  let replied server read (answered : Value.t) =
    let text what value =
      match plain value with V_string text -> Ok text | other -> Error (`Live (what ^ " is not text: " ^ Value.to_elm other))
    in
    let entry value =
      match plain value with
      | V_record [ ("kind", kind); ("name", name); ("size", size) ] -> (
          match (plain kind, plain size) with
          | V_constr { constructor = { module_name = "Scheme"; name = ("File" | "Folder") as kind }; arguments = [] }, V_number size
            when Float.is_integer size && size >= 0. ->
              Result.map
                (fun name : Scheme.entry ->
                  { name; kind = (match kind with "File" -> File | _ -> Folder); size = Float.to_int size })
                (text "the name of an entry" name)
          | _ -> Error (`Live ("not an entry: " ^ Value.to_elm value)))
      | other -> Error (`Live ("not an entry: " ^ Value.to_elm other))
    in
    let reply value =
      match plain value with
      | V_constr { constructor = { module_name = "Scheme"; name }; arguments } -> (
          match (name, arguments) with
          | "Listing", [ entries ] -> (
              match plain entries with
              | V_list entries ->
                  Result.map
                    (fun entries -> Answer (Scheme.Listing entries))
                    (List.fold_right
                       (fun item listed -> Result.bind listed (fun listed -> Result.map (fun item -> item :: listed) (entry item)))
                       entries (Ok []))
              | other -> Error (`Live ("a listing that is not a list: " ^ Value.to_elm other)))
          | "Contents", [ held ] ->
              Result.map (fun text -> Answer (Scheme.Contents { text; version = None })) (text "the contents" held)
          | "Done", [] -> Ok (Answer Done)
          | "Missing", [ path ] -> Result.map (fun path -> Answer (Scheme.Missing path)) (text "a missing path" path)
          | "Refused", [ why ] -> Result.map (fun why -> Answer (Scheme.Refused why)) (text "a refusal" why)
          | "Wait", [] -> Ok Wait
          | _ -> Error (`Live ("not a Scheme.Response: " ^ Value.to_elm value)))
      | other -> Error (`Live ("not a Scheme.Response: " ^ Value.to_elm other))
    in
    match plain answered with
    | V_tuple [ answer; model; command ] ->
        Result.bind (commanded server.program command) (fun tasks ->
            Result.map (fun reply -> (reply, { server with model }, tasks)) (read reply answer))
    | other -> Error (`Live ("not a ( Response, model, Cmd msg ): " ^ Value.to_elm other))

  let answered server ~key (request : Scheme.request) =
    let made name arguments : Value.t = V_constr { constructor = { module_name = "Scheme"; name }; arguments } in
    let asked =
      match request with
      | List path -> Some (made "List" [ V_string path ])
      | Read path -> Some (made "Read" [ V_string path ])
      | Write { path; text } -> Some (made "Write" [ V_string path; V_string text ])
      | Remove path -> Some (made "Remove" [ V_string path ])
      | Search _ | Stat _ | Commit _ | Run _ -> None
    in
    match asked with
    | None -> Ok (Answer Scheme.Unsupported, server, [])
    | Some asked ->
        traced "live.answer" server.program @@ fun () ->
        Result.bind
          (applied server.program (V_closure server.answer) [ made "Key" [ V_number (Float.of_int key) ]; asked; server.model ])
          (replied server Fun.id)

  let updated server message =
    let keyed reply (answers : Value.t) =
      match plain answers with
      | V_list answers ->
          List.fold_right
            (fun pair found ->
              Result.bind found (fun found ->
                  match plain pair with
                  | V_tuple [ key; answer ] -> (
                      match (plain key, reply answer) with
                      | V_constr { constructor = { module_name = "Scheme"; name = "Key" }; arguments = [ number ] }, Ok (Answer response) -> (
                          match plain number with
                          | V_number key when Float.is_integer key -> Ok ((Float.to_int key, response) :: found)
                          | other -> Error (`Live ("not a key: " ^ Value.to_elm other)))
                      | _, Ok Wait -> Error (`Live "Wait answers no request: update gives responses")
                      | _, (Error _ as failed) -> failed
                      | other, Ok (Answer _) -> Error (`Live ("not a key: " ^ Value.to_elm other)))
                  | other -> Error (`Live ("not a ( Key, Response ): " ^ Value.to_elm other))))
            answers (Ok [])
      | other -> Error (`Live ("not a list of ( Key, Response ): " ^ Value.to_elm other))
    in
    traced "live.answer" server.program @@ fun () ->
    Result.bind (applied server.program (V_closure server.update) [ message; server.model ]) (replied server keyed)
end

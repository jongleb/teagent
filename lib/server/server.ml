open Lwt.Syntax

module Model = struct
  type warmth = Cold | Warm of { until : float }  (** Whether the provider keeps a prompt, and until when. *)
  type measured = { sent : int; read : int }

  type t = {
    longest : int;
    cache_life : float;
    clock : unit -> float;
    answer : system:string -> limit:int -> Llm.message list -> (Llm.reply, [ `Llm of Llm.error ]) result Lwt.t;
    mutable known : (string * (Llm.message list * int * warmth)) list;
    mutable measured : measured;
  }

  let served ~longest ~cache_life ~clock answer =
    { longest; cache_life; clock; answer; known = []; measured = { sent = 0; read = 0 } }

  let of_llm ~clock provider =
    served ~longest:Llm.longest ~cache_life:(Llm.cache_life provider) ~clock (fun ~system ~limit messages ->
        Llm.answered provider ~limit ~system messages)

  let turn model job ~system messages =
    let stopped : Job.ending -> _ = function
      | Exhausted { counted; _ } -> `Exhausted counted
      | (Killed _ | Spent _ | Overtime) as ending -> `Killed (Job.explained ending)
    in
    let written (message : Llm.message) =
      String.concat ""
        (List.map
           (function
             | Llm.Text text -> text
             | Image { media; data } -> "<" ^ media ^ " " ^ Digest.to_hex (Digest.string data) ^ ">")
           message.parts)
    in
    let bytes =
      List.fold_left
        (fun total (message : Llm.message) ->
          total + String.length (written message)
          + (3200 * List.length (List.filter (function Llm.Image _ -> true | Text _ -> false) message.parts)))
        0
    in
    let rec beyond before asked =
      match (before, asked) with
      | [], tail -> Some tail
      | said :: earlier, sent :: later when said = sent -> beyond earlier later
      | _ :: _, _ -> None
    in
    let tokens bytes =
      match model.measured with
      | { read = 0; _ } -> (bytes + 2) / 3
      | { sent; read } -> ((bytes * read * 11) + (sent * 10) - 1) / (sent * 10)
    in
    let asked = model.clock () in
    let estimate =
      1
      + Option.value
          ~default:(tokens (String.length system + bytes messages))
          (Option.bind (List.assoc_opt system model.known) (fun (before, counted, warmth) ->
               Option.map
                 (fun tail ->
                   (match warmth with Warm { until } when asked < until -> (counted + 9) / 10 | Warm _ | Cold -> counted)
                   + tokens (bytes tail))
                 (beyond before messages)))
    in
    let tool =
      Value.Call
        {
          name = "model.turn";
          argument =
            V_record
              [
                ( "asked",
                  V_string
                    (Digest.to_hex
                       (Digest.string
                          (String.concat ""
                             (List.map
                                (fun text -> Printf.sprintf "%d:%s" (String.length text) text)
                                (system
                                :: List.concat_map
                                     (fun (message : Llm.message) ->
                                       [ (match message.role with User -> "user" | Assistant -> "assistant"); written message ])
                                     messages))))) );
              ];
        }
    in
    match Job.hold job Tokens ~least:(estimate + 1) ~most:(estimate + min model.longest (max_int - estimate)) with
    | Error ending -> Lwt.return (Error (stopped ending))
    | Ok held -> (
        let settled = function
          | Ok (reply : Llm.reply) ->
              let prompt = reply.usage.input + reply.usage.cached + reply.usage.written in
              Job.spend held (reply.usage.input + reply.usage.written + reply.usage.output + ((reply.usage.cached + 9) / 10));
              model.measured <-
                { sent = model.measured.sent + String.length system + bytes messages; read = model.measured.read + prompt };
              model.known <-
                List.take 16
                  (( system,
                     ( messages,
                       prompt,
                       match reply.usage.cached + reply.usage.written with
                       | 0 -> Cold
                       | _ -> Warm { until = asked +. model.cache_life } ) )
                  :: List.remove_assoc system model.known);
              Ok reply
          | Error problem ->
              Job.spend held 0;
              Error problem
        in
        match Job.recalled job tool with
        | Ended ending -> Lwt.return (settled (Error (stopped ending)))
        | Answered recorded ->
            Lwt.return
              (settled
                 (match recorded with
                 | Ok
                     (V_record
                       [
                         ("cached", V_number cached);
                         ("input", V_number input);
                         ("output", V_number output);
                         ("text", V_string text);
                         ("written", V_number written);
                       ]) ->
                     Ok
                       {
                         Llm.text;
                         usage =
                           {
                             input = Float.to_int input;
                             output = Float.to_int output;
                             cached = Float.to_int cached;
                             written = Float.to_int written;
                           };
                       }
                 | Error (V_record [ ("body", V_string body); ("code", V_number code) ]) ->
                     Error (`Llm (Llm.Status { code = Float.to_int code; body }))
                 | Error (V_record [ ("transport", V_string problem) ]) -> Error (`Llm (Llm.Transport problem))
                 | Error (V_record [ ("refusal", V_string problem) ]) -> Error (`Llm (Llm.Refusal problem))
                 | Error (V_record [ ("unreadable", V_string problem) ]) -> Error (`Llm (Llm.Unreadable problem))
                 | Ok _ | Error _ -> Error (`Llm (Llm.Unreadable "the journal's entry for this turn is not a reply"))))
        | Live ->
            Lwt.catch
              (fun () ->
                let* outcome =
                  Lwt.pick
                    [
                      Lwt.map
                        (fun replied -> `Replied replied)
                        (Lwt.catch
                           (fun () -> model.answer ~system ~limit:(Job.held held - estimate) messages)
                           (function
                             | Lwt.Canceled as stop -> Lwt.reraise stop
                             | problem ->
                                 Lwt.return
                                   (Error (`Llm (Llm.Transport ("the model server failed: " ^ Printexc.to_string problem))))));
                      Lwt.map (fun ending -> `Ended ending) (Lwt.no_cancel (Job.ended job));
                    ]
                in
                match outcome with
                | `Replied replied ->
                    let result = settled (Result.map_error (fun (`Llm problem) -> `Llm problem) replied) in
                    let+ () =
                      Job.logged job
                        (Performed
                           {
                             tool;
                             result =
                               (match replied with
                               | Ok (reply : Llm.reply) ->
                                   Ok
                                     (V_record
                                        [
                                          ("cached", V_number (Float.of_int reply.usage.cached));
                                          ("input", V_number (Float.of_int reply.usage.input));
                                          ("output", V_number (Float.of_int reply.usage.output));
                                          ("text", V_string reply.text);
                                          ("written", V_number (Float.of_int reply.usage.written));
                                        ])
                               | Error (`Llm (Status { code; body })) ->
                                   Error (V_record [ ("body", V_string body); ("code", V_number (Float.of_int code)) ])
                               | Error (`Llm (Transport problem)) -> Error (V_record [ ("transport", V_string problem) ])
                               | Error (`Llm (Refusal problem)) -> Error (V_record [ ("refusal", V_string problem) ])
                               | Error (`Llm (Unreadable problem)) -> Error (V_record [ ("unreadable", V_string problem) ]));
                             staged = [];
                             notes = [];
                           })
                    in
                    result
                | `Ended ending ->
                    let result = settled (Error (stopped ending)) in
                    let+ () = Job.logged job (Killed (Job.explained ending)) in
                    result)
              (function
                | Lwt.Canceled as stop ->
                    Job.spend held 0;
                    Lwt.reraise stop
                | problem -> Lwt.reraise problem))

  let asking model job ~system messages =
    let* turned = turn model job ~system messages in
    match turned with
    | Ok reply -> Lwt.return (Ok reply)
    | Error (`Llm problem) -> Lwt.return (Error (`Llm problem))
    | Error (`Killed _ | `Exhausted _) -> Lwt.fail Lwt.Canceled
end

module Program = struct
  type tasks = { handler : Handler.Overlay.t Handler.t; process : Kernel.Process.t }

  type t = {
    program : Interp.t;
    job : Job.t;
    tasks : tasks option;
    mutable server : Live.Server.t;
    mutable next : int;
    mutable waiting : (int * Scheme.response Lwt.u) list;
    mutable running : int;
    mutable charged : int;
    mutable trouble : string list;
  }

  let started ?tasks program server job =
    Result.map
      (fun server ->
        { program; job; tasks; server; next = 1; waiting = []; running = 0; charged = Interp.used program; trouble = [] })
      (Live.Server.started program server)

  let scheme served = Live.Server.scheme served.server

  let answered served request =
    let stopped ending = Scheme.Refused ("the server stopped: " ^ Job.explained ending) in
    let failure problem =
      "the server failed: "
      ^
      match problem with
      | `Interp Interp.Budget_exhausted -> "it ran out of steps"
      | `Interp (Interp.Crashed reason | Stuck reason | Too_large reason) | `Live reason -> reason
      | `Undeclared (global : Value.global) -> global.module_name ^ "." ^ global.name ^ " is not declared"
    in
    let charge () =
      let now = Interp.used served.program in
      Job.charge served.job Steps (now - served.charged);
      served.charged <- now
    in
    let respond key response =
      Option.iter
        (fun wakener ->
          served.waiting <- List.remove_assoc key served.waiting;
          Lwt.wakeup_later wakener response)
        (List.assoc_opt key served.waiting)
    in
    let settled () =
      match served.running with
      | 0 ->
          let why =
            String.concat "; " ("the server waited, and no task brought its response" :: List.rev served.trouble)
          in
          served.trouble <- [];
          List.iter (fun (key, _) -> respond key (Scheme.Refused why)) served.waiting
      | _ -> ()
    in
    let rec launched { handler; process } task =
      served.running <- served.running + 1;
      Lwt.async (fun () ->
          let* outcome =
            Lwt.catch
              (fun () -> Lwt.map Result.ok (Handler.interpret process handler served.program Handler.Overlay.empty task))
              (fun problem -> Lwt.return (Error (Printexc.to_string problem)))
          in
          charge ();
          served.running <- served.running - 1;
          let troubled why = served.trouble <- why :: served.trouble in
          (match outcome with
          | Ok (Finished (Ok message), overlay) when Handler.Overlay.changes overlay = [] -> (
              match Live.Server.updated served.server message with
              | Ok (answers, server, more) ->
                  served.server <- server;
                  charge ();
                  List.iter (fun (key, response) -> respond key response) answers;
                  List.iter (launched { handler; process }) more
              | Error problem ->
                  charge ();
                  troubled (failure problem))
          | Ok (Finished (Ok _), _) -> troubled "a task of the server changed files, and a server's tasks may only read"
          | Ok (Finished (Error (`Failed value)), _) -> troubled ("a task of the server failed: " ^ Value.to_elm value)
          | Ok (Finished (Error (`Interp problem)), _) -> troubled (failure (`Interp problem))
          | Ok (Finished (Error `Exhausted), _) -> troubled "a task of the server used up its tool calls"
          | Ok (Stopped _, _) -> troubled "a task of the server was held back"
          | Ok (Reached _, _) -> troubled "a task of the server reached a hole"
          | Error problem -> troubled ("a task of the server raised " ^ problem));
          settled ();
          Lwt.return_unit)
    in
    match Lwt.state (Job.ended served.job) with
    | Return ending -> Lwt.return (stopped ending)
    | Sleep | Fail _ -> (
        let key = served.next in
        served.next <- key + 1;
        let answered = Live.Server.answered served.server ~key request in
        charge ();
        match (answered, served.tasks) with
        | Error problem, _ -> Lwt.return (Scheme.Refused (failure problem))
        | Ok (_, _, _ :: _), None -> Lwt.return (Scheme.Refused "the server asked for tasks, and its host runs none for it")
        | Ok (reply, server, tasks), _ ->
            served.server <- server;
            let response =
              match reply with
              | Answer response -> Lwt.return response
              | Wait ->
                  let waiter, wakener = Lwt.wait () in
                  served.waiting <- (key, wakener) :: served.waiting;
                  Lwt.choose [ waiter; Lwt.map stopped (Job.ended served.job) ]
            in
            Option.iter (fun tasked -> List.iter (launched tasked) tasks) served.tasks;
            settled ();
            response)
end

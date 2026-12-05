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
  type t = { program : Interp.t; job : Job.t; tasks : tasks option; lock : Lwt_mutex.t; mutable server : Live.Server.t }

  let started ?tasks program server job =
    Result.map (fun server -> { program; job; tasks; lock = Lwt_mutex.create (); server }) (Live.Server.started program server)

  let scheme served = Live.Server.scheme served.server

  let answered served request =
    let stopped ending = Scheme.Refused ("the server stopped: " ^ Job.explained ending) in
    let failed problem =
      Scheme.Refused
        ("the server failed: "
        ^
        match problem with
        | `Interp Interp.Budget_exhausted -> "it ran out of steps"
        | `Interp (Interp.Crashed reason | Stuck reason | Too_large reason) | `Live reason -> reason
        | `Undeclared (global : Value.global) -> global.module_name ^ "." ^ global.name ^ " is not declared")
    in
    let charged run =
      let before = Interp.used served.program in
      let* outcome = run () in
      Job.charge served.job Steps (Interp.used served.program - before);
      Lwt.return outcome
    in
    let rec settled (pending : Live.Server.reply) queue =
      match (Lwt.state (Job.ended served.job), queue, pending, served.tasks) with
      | Return ending, _, _, _ -> Lwt.return (stopped ending)
      | (Sleep | Fail _), [], Answer response, _ -> Lwt.return response
      | (Sleep | Fail _), [], Wait, _ -> Lwt.return (Scheme.Refused "the server waited, and no task brought its response")
      | (Sleep | Fail _), _ :: _, _, None ->
          Lwt.return (Scheme.Refused "the server asked for tasks, and its host runs none for it")
      | (Sleep | Fail _), task :: rest, _, Some { handler; process } -> (
          let* outcome, overlay =
            charged (fun () -> Handler.interpret process handler served.program Handler.Overlay.empty task)
          in
          match (outcome, Handler.Overlay.changes overlay) with
          | Finished (Ok message), [] -> (
              let* updated = charged (fun () -> Lwt.return (Live.Server.updated served.server message)) in
              match updated with
              | Ok (reply, server, more) ->
                  served.server <- server;
                  settled (match pending with Wait -> reply | Answer _ -> pending) (rest @ more)
              | Error problem -> Lwt.return (failed problem))
          | Finished (Ok _), _ :: _ -> Lwt.return (Scheme.Refused "a task of the server changed files, and a server's tasks may only read")
          | Finished (Error (`Failed value)), _ -> Lwt.return (Scheme.Refused ("a task of the server failed: " ^ Value.to_elm value))
          | Finished (Error (`Interp problem)), _ -> Lwt.return (failed (`Interp problem))
          | Finished (Error `Exhausted), _ -> Lwt.return (Scheme.Refused "a task of the server used up its tool calls")
          | Stopped _, _ -> Lwt.return (Scheme.Refused "a task of the server was held back")
          | Reached _, _ -> Lwt.return (Scheme.Refused "a task of the server reached a hole"))
    in
    Lwt_mutex.with_lock served.lock (fun () ->
        match Lwt.state (Job.ended served.job) with
        | Return ending -> Lwt.return (stopped ending)
        | Sleep | Fail _ -> (
            let* answered = charged (fun () -> Lwt.return (Live.Server.answered served.server request)) in
            match answered with
            | Ok (reply, server, tasks) ->
                served.server <- server;
                settled reply tasks
            | Error problem -> Lwt.return (failed problem)))
end

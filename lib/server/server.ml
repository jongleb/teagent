open Lwt.Syntax

module Model = struct
  type t = {
    longest : int;
    answer : system:string -> limit:int -> Llm.message list -> (Llm.reply, [ `Llm of Llm.error ]) result Lwt.t;
  }

  let served ~longest answer = { longest; answer }

  let of_llm provider =
    { longest = Llm.longest; answer = (fun ~system ~limit messages -> Llm.answered provider ~limit ~system messages) }

  let turn model job ~system messages =
    let estimate =
      ((String.length system
       + List.fold_left (fun total (message : Llm.message) -> total + String.length message.text) 0 messages)
      / 2)
      + 1
    in
    match Job.hold job Tokens ~least:(estimate + 1) ~most:(estimate + min model.longest (max_int - estimate)) with
    | Error ending -> Lwt.return (Error (`Killed (Job.explained ending)))
    | Ok held -> (
        let+ outcome =
          Lwt.pick
            [
              Lwt.map (fun replied -> `Replied replied) (model.answer ~system ~limit:(Job.held held - estimate) messages);
              Lwt.map (fun ending -> `Ended ending) (Lwt.no_cancel (Job.ended job));
            ]
        in
        match outcome with
        | `Replied (Ok (reply : Llm.reply)) ->
            Job.spend held (reply.usage.input + reply.usage.output);
            Ok reply
        | `Replied (Error (`Llm problem)) ->
            Job.spend held 0;
            Error (`Llm problem)
        | `Ended ending ->
            Job.spend held 0;
            Error (`Killed (Job.explained ending)))

  let asking model job ~system messages =
    let* turned = turn model job ~system messages in
    match turned with
    | Ok reply -> Lwt.return (Ok reply)
    | Error (`Llm problem) -> Lwt.return (Error (`Llm problem))
    | Error (`Killed _) -> Lwt.fail Lwt.Canceled
end

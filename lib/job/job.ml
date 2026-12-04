module Quota = struct
  type t = { steps : int; tokens : int; seconds : int; shells : int }

  let unlimited = { steps = max_int; tokens = max_int; seconds = max_int; shells = max_int }

  let of_limits ~steps ~tokens ~seconds ~shells =
    match List.for_all (fun limit -> limit >= 0) [ steps; tokens; seconds; shells ] with
    | true -> Ok { steps; tokens; seconds; shells }
    | false -> Error "a quota cannot be below zero"
end

type counted = Steps | Tokens | Shells
type ending = Killed of string | Spent of counted | Exhausted of counted | Overtime
type kind = Owned | Donated

module Journal = struct
  type t = Unkept | Kept of (Driver.event -> unit Lwt.t) | Replayed of Driver.event list ref

  let unkept = Unkept
  let kept write = Kept write
  let replayed recorded = Replayed (ref recorded)
end

type recall = Live | Answered of (Value.t, Value.t) result | Ended of ending

type t = {
  os : Os.t;
  quota : Quota.t;
  above : t list;
  clock : float -> unit Lwt.t;
  journal : Journal.t;
  kind : kind;
  mutable below : t list;
  mutable spent : (counted * int) list;
  ended : ending Lwt.t;
  finish : ending Lwt.u;
}

let limit (quota : Quota.t) = function
  | Steps -> quota.steps
  | Tokens -> quota.tokens
  | Shells -> quota.shells

let ran_out job counted = match job.kind with Owned -> Spent counted | Donated -> Exhausted counted

let rec finished job ending =
  match Lwt.is_sleeping job.ended with
  | false -> ()
  | true ->
      Lwt.wakeup job.finish ending;
      List.iter (fun below -> finished below ending) job.below

let started ~clock ~journal ~kind os quota above =
  let ended, finish = Lwt.wait () in
  let job = { os; quota; above; clock; journal; kind; below = []; spent = []; ended; finish } in
  (match quota.seconds with
  | seconds when seconds = max_int -> ()
  | seconds -> Lwt.async (fun () -> Lwt.map (fun () -> finished job Overtime) (clock (Float.of_int seconds))));
  job

let root ~clock ~journal os quota = started ~clock ~journal ~kind:Owned os quota []

let child parent ~journal os (quota : Quota.t) =
  match Lwt.is_sleeping parent.ended with
  | false -> Error "the job has ended, so nothing more starts under it"
  | true ->
      Result.map
        (fun os ->
          let job =
            started ~clock:parent.clock ~journal ~kind:Owned os
              {
                steps = min quota.steps parent.quota.steps;
                tokens = min quota.tokens parent.quota.tokens;
                seconds = min quota.seconds parent.quota.seconds;
                shells = min quota.shells parent.quota.shells;
              }
              (parent :: parent.above)
          in
          parent.below <- job :: parent.below;
          job)
        (Os.within ~parent:parent.os os)

let os job = job.os
let kill job reason = finished job (Killed reason)
let ended job = job.ended
let used job counted = Option.value ~default:0 (List.assoc_opt counted job.spent)

let charge job counted amount =
  match (Lwt.is_sleeping job.ended, amount < 0) with
  | false, false -> ()
  | true, _ | false, true ->
      List.iter
        (fun charged ->
          let total = used charged counted + amount in
          charged.spent <- (counted, total) :: List.remove_assoc counted charged.spent;
          match total > limit charged.quota counted with
          | true -> finished charged (ran_out charged counted)
          | false -> ())
        (List.rev (job :: job.above))

let left job counted =
  List.fold_left
    (fun least charged -> min least (max 0 (limit charged.quota counted - used charged counted)))
    max_int (job :: job.above)

let donated giver (quota : Quota.t) =
  match Lwt.is_sleeping giver.ended with
  | false -> Error "the job has ended, so it has nothing to give"
  | true ->
      let gift =
        started ~clock:giver.clock ~journal:giver.journal ~kind:Donated giver.os
          {
            steps = min quota.steps (left giver Steps);
            tokens = min quota.tokens (left giver Tokens);
            seconds = min quota.seconds giver.quota.seconds;
            shells = min quota.shells (left giver Shells);
          }
          (giver :: giver.above)
      in
      giver.below <- gift :: giver.below;
      Ok gift

type settlement = Holding | Settled
type held = { job : t; counted : counted; amount : int; mutable settlement : settlement }

let hold job counted ~least ~most =
  match (Lwt.state job.ended, min most (left job counted)) with
  | Return ending, _ -> Error ending
  | (Sleep | Fail _), amount when amount >= least ->
      charge job counted amount;
      Ok { job; counted; amount; settlement = Holding }
  | (Sleep | Fail _), _ ->
      finished job (ran_out job counted);
      Error (ran_out job counted)

let logged job event =
  match job.journal with Kept write -> write event | Unkept | Replayed _ -> Lwt.return_unit

let recalled job (tool : Value.tool) =
  match job.journal with
  | Unkept | Kept _ -> Live
  | Replayed left -> (
      let rec taken = function
        | [] -> None
        | (entry : Driver.event) :: rest -> (
            match entry with
            | Performed { tool = recorded; result; _ } when recorded = tool -> Some (Answered result, rest)
            | Killed reason ->
                finished job (Killed reason);
                Some (Ended (Killed reason), rest)
            | _ -> Option.map (fun (recall, others) -> (recall, entry :: others)) (taken rest))
      in
      match taken !left with
      | Some (recall, rest) ->
          left := rest;
          recall
      | None -> Answered (Error (V_string "the journal has no such call here")))

let held hold = hold.amount
let spend hold used =
  match hold.settlement with
  | Settled -> ()
  | Holding ->
      hold.settlement <- Settled;
      charge hold.job hold.counted (used - hold.amount)

let explained = function
  | Killed reason -> reason
  | Spent Steps -> "the job used up its steps"
  | Spent Tokens -> "the job used up its tokens"
  | Spent Shells -> "the job used up its shell commands"
  | Exhausted Steps -> "the donation ran out of steps"
  | Exhausted Tokens -> "the donation ran out of tokens"
  | Exhausted Shells -> "the donation ran out of shell commands"
  | Overtime -> "the job ran out of time"

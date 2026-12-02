module Quota = struct
  type t = { steps : int; tokens : int; seconds : int; shells : int }

  let unlimited = { steps = max_int; tokens = max_int; seconds = max_int; shells = max_int }

  let of_limits ~steps ~tokens ~seconds ~shells =
    match List.for_all (fun limit -> limit >= 0) [ steps; tokens; seconds; shells ] with
    | true -> Ok { steps; tokens; seconds; shells }
    | false -> Error "a quota cannot be below zero"
end

type counted = Steps | Tokens | Shells
type ending = Killed of string | Spent of counted | Overtime

type t = {
  os : Os.t;
  quota : Quota.t;
  above : t list;
  clock : float -> unit Lwt.t;
  mutable below : t list;
  mutable spent : (counted * int) list;
  ended : ending Lwt.t;
  finish : ending Lwt.u;
}

let limit (quota : Quota.t) = function
  | Steps -> quota.steps
  | Tokens -> quota.tokens
  | Shells -> quota.shells

let rec finished job ending =
  match Lwt.is_sleeping job.ended with
  | false -> ()
  | true ->
      Lwt.wakeup job.finish ending;
      List.iter (fun below -> finished below ending) job.below

let started ~clock os quota above =
  let ended, finish = Lwt.wait () in
  let job = { os; quota; above; clock; below = []; spent = []; ended; finish } in
  (match quota.seconds with
  | seconds when seconds = max_int -> ()
  | seconds -> Lwt.async (fun () -> Lwt.map (fun () -> finished job Overtime) (clock (Float.of_int seconds))));
  job

let root ~clock os quota = started ~clock os quota []

let child parent os (quota : Quota.t) =
  match Lwt.is_sleeping parent.ended with
  | false -> Error "the job has ended, so nothing more starts under it"
  | true ->
      Result.map
        (fun os ->
          let job =
            started ~clock:parent.clock os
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
  match Lwt.is_sleeping job.ended with
  | false -> ()
  | true ->
      List.iter
        (fun charged ->
          let total = used charged counted + amount in
          charged.spent <- (counted, total) :: List.remove_assoc counted charged.spent;
          match total > limit charged.quota counted with
          | true -> finished charged (Spent counted)
          | false -> ())
        (List.rev (job :: job.above))

let left job counted =
  List.fold_left
    (fun least charged -> min least (max 0 (limit charged.quota counted - used charged counted)))
    max_int (job :: job.above)

type held = { job : t; counted : counted; amount : int }

let hold job counted ~least ~most =
  match (Lwt.state job.ended, min most (left job counted)) with
  | Return ending, _ -> Error ending
  | (Sleep | Fail _), amount when amount >= least ->
      charge job counted amount;
      Ok { job; counted; amount }
  | (Sleep | Fail _), _ ->
      finished job (Spent counted);
      Error (Spent counted)

let held hold = hold.amount
let spend hold used = charge hold.job hold.counted (used - hold.amount)

let explained = function
  | Killed reason -> reason
  | Spent Steps -> "the job used up its steps"
  | Spent Tokens -> "the job used up its tokens"
  | Spent Shells -> "the job used up its shell commands"
  | Overtime -> "the job ran out of time"

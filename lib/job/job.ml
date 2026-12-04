module Quota = struct
  type t = { steps : int; tokens : int; seconds : int; shells : int }

  let unlimited = { steps = max_int; tokens = max_int; seconds = max_int; shells = max_int }

  let of_limits ~steps ~tokens ~seconds ~shells =
    match List.for_all (fun limit -> limit >= 0) [ steps; tokens; seconds; shells ] with
    | true -> Ok { steps; tokens; seconds; shells }
    | false -> Error "a quota cannot be below zero"
end

type counted = Steps | Tokens | Shells
type ending =
  | Killed of string
  | Spent of { counted : counted; over : int }
  | Exhausted of { counted : counted; over : int }
  | Overtime
type kind = Owned | Donated

module Journal = struct
  type t = Unkept | Kept of (Driver.event -> unit Lwt.t) | Replayed of Driver.event list ref

  let unkept = Unkept
  let kept write = Kept write
  let replayed recorded = Replayed (ref recorded)
end

type recall = Live | Answered of (Value.t, Value.t) result | Ended of ending

type happening =
  | Began of { name : string; above : int option }
  | Tasked of string
  | Forked of { process : int; parent : int }
  | Heard of { process : int; event : Driver.event }
  | Finished of ending

type seen = {
  number : int;
  name : string;
  quota : Quota.t;
  used : (counted * int) list;
  ending : ending option;
  tasks : string list;
  below : seen list;
}

type t = {
  number : int;
  name : string;
  mutable watchers : (int -> happening -> unit) list;
  mutable tasks : string list;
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

let ran_out job counted ~over =
  match job.kind with Owned -> Spent { counted; over } | Donated -> Exhausted { counted; over }

let heard job happening =
  List.iter (fun watched -> List.iter (fun watcher -> watcher job.number happening) watched.watchers) (job :: job.above)

let rec finished job ending =
  match Lwt.is_sleeping job.ended with
  | false -> ()
  | true ->
      Lwt.wakeup job.finish ending;
      List.iter (fun below -> finished below ending) job.below;
      heard job (Finished ending)

let numbers = Atomic.make 0

let started ~name ~clock ~journal ~kind os quota above =
  let ended, finish = Lwt.wait () in
  let job =
    {
      number = Atomic.fetch_and_add numbers 1 + 1;
      name;
      watchers = [];
      tasks = [];
      os;
      quota;
      above;
      clock;
      journal;
      kind;
      below = [];
      spent = [];
      ended;
      finish;
    }
  in
  heard job (Began { name; above = Option.map (fun (parent : t) -> parent.number) (List.nth_opt above 0) });
  (match quota.seconds with
  | seconds when seconds = max_int -> ()
  | seconds -> Lwt.async (fun () -> Lwt.map (fun () -> finished job Overtime) (clock (Float.of_int seconds))));
  job

let root ?(name = "job") ~clock ~journal os quota = started ~name ~clock ~journal ~kind:Owned os quota []

let child ?(name = "job") parent ~journal os (quota : Quota.t) =
  match Lwt.is_sleeping parent.ended with
  | false -> Error "the job has ended, so nothing more starts under it"
  | true ->
      Result.map
        (fun os ->
          let job =
            started ~name ~clock:parent.clock ~journal ~kind:Owned os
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
          | true -> finished charged (ran_out charged counted ~over:(total - limit charged.quota counted))
          | false -> ())
        (List.rev (job :: job.above))

let left job counted =
  List.fold_left
    (fun least charged -> min least (max 0 (limit charged.quota counted - used charged counted)))
    max_int (job :: job.above)

let donated ?(name = "donation") giver (quota : Quota.t) =
  match Lwt.is_sleeping giver.ended with
  | false -> Error "the job has ended, so it has nothing to give"
  | true ->
      let gift =
        started ~name ~clock:giver.clock ~journal:giver.journal ~kind:Donated giver.os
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
      finished job (ran_out job counted ~over:0);
      Error (ran_out job counted ~over:0)

let logged job event =
  heard job (Heard { process = 0; event });
  match job.journal with Kept write -> write event | Unkept | Replayed _ -> Lwt.return_unit

let tasked job task =
  job.tasks <- job.tasks @ [ task ];
  heard job (Tasked task)

let watching job watcher = job.watchers <- job.watchers @ [ watcher ]
let number (job : t) = job.number

let rec seen (job : t) =
  {
    number = job.number;
    name = job.name;
    quota = job.quota;
    used = List.sort compare job.spent;
    ending = (match Lwt.state job.ended with Return ending -> Some ending | Sleep | Fail _ -> None);
    tasks = job.tasks;
    below = List.rev_map seen job.below;
  }

let rec found (job : t) number =
  match job.number = number with
  | true -> Some job
  | false -> List.find_map (fun below -> found below number) job.below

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

let explained ending =
  let past = function 0 -> "" | over -> Printf.sprintf ", %d past its quota" over in
  match ending with
  | Killed reason -> reason
  | Spent { counted = Steps; over } -> "the job used up its steps" ^ past over
  | Spent { counted = Tokens; over } -> "the job used up its tokens" ^ past over
  | Spent { counted = Shells; over } -> "the job used up its shell commands" ^ past over
  | Exhausted { counted = Steps; over } -> "the donation ran out of steps" ^ past over
  | Exhausted { counted = Tokens; over } -> "the donation ran out of tokens" ^ past over
  | Exhausted { counted = Shells; over } -> "the donation ran out of shell commands" ^ past over
  | Overtime -> "the job ran out of time"

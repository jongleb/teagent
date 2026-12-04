# Embedding a session

`Driver.solve` runs a session and hands each event of its log to a callback. A host such as an
IDE needs more than the log: who did each thing, what the model says it is doing, what it has
cost, which files it touched, and the staged changes as data. `Session.solve` (library
`teagent.session`) runs the same session and gives each event that context.

```ocaml
Session.solve world ~on ~cancelled task : Driver.report Lwt.t
```

| Field of `Session.event` | What it holds |
| --- | --- |
| `agent` | `Main`, the program the model wrote, or `Spawned { id; parent }`, a process `spawn` began; ids count from 1 in a session |
| `step` | the last line the model wrote before its program, or the goal `Aimed` named, or the hole being filled |
| `spent` | the session's `Llm.usage` so far; it grows after each reply of the model |
| `touched` | the paths this event read (`read`, the files `grep` matched) and changed (what it staged) |
| `happened` | what happened, below |

| `happened` | When |
| --- | --- |
| `Logged event` | every `Driver.event`, in log order |
| `Began id` | the agent spawned the child `id`; the child's own events follow under `Spawned { id; ... }` |
| `Merged id` | the agent took in the changes of the child `id` |
| `Proposed files` | before the person is asked to apply staged changes: each file's `Tools.change`, with before and after, and its hunks |
| `Asking { question; answers }` | the agent asks the person; it comes before the host's `Handler.asking` is called |

A hunk is `{ old_start; new_start; lines }`, with each line `Kept`, `Removed` or `Added`, as in a
unified diff; `Handler.Overlay.hunks` computes them for any change.

The events of one session come in order, each after the callback for the one before has
returned. Sessions share no state, so several can run at once in one process.

## Questions to the person

A program asks the person with `Person.ask question answers`, which waits for one of the
answers. The OS offers it only when the host can answer (`Os.Person` among the offers), and the
host answers through `Handler.asking`: a function from the question and the answers to the one
picked, or `None`. Just before that function is called, the stream gets `Asking` with the agent
that asks: the tasks of a session run one at a time, so the question is the next thing the host
hears from that session. A replayed call is answered from the log and does not ask. Only the
asking program waits; other sessions go on. The question and the
answer reach the log, and the stream, as a `Performed` call to `person.ask`.

## Cancelling

When `cancelled` resolves, the call the session is waiting on (the model, a tool, the person) is
abandoned, nothing staged is written, and the session ends with `Error Cancelled` and a last
`Logged (Ended "Stopped from outside.")`. A commit that has begun finishes first.

## Jobs

`Session.within job world ~on task` runs the session under a job instead of a `cancelled`
promise. A job (`Job.t`) is a node of a tree: an OS, a quota, and the jobs under it.

```ocaml
let root = Job.root ~clock:Lwt_unix.sleep os Job.Quota.unlimited
let quota = Result.get_ok (Job.Quota.of_limits ~steps:5_000_000 ~tokens:200_000 ~seconds:600 ~shells:20)
let maker = Result.get_ok (Job.child root maker_os quota)
let model = Server.Model.served ~longest:16_000 ~cache_life:300. ~clock:Unix.gettimeofday host_turn
let world =
  { world with
    ask = Server.Model.asking model maker;
    handler = Handler.judging (Server.Model.asking model maker) world.handler }
let report = Session.within maker world ~on task
(* the Stop button *)
let () = Job.kill maker "Stopped by the person"
```

- `Job.child` refuses an OS wider than its parent's (`Os.within` says why) and caps each limit at
  the parent's. Every charge counts against the job and every job above it.
- A child may work in another directory, such as a git worktree of the parent's (R-T173):
  `Os.moved worktree parent_os` is the parent's OS working there, and the host vouches for the
  directory by moving it. `Job.child goal (Os.only [ Bash; Read ] moved)` is then accepted; an OS
  granted in that directory from scratch, or moved from another one, is not. The directory must
  exist and overlap no root the OS binds. A session under the child works in the worktree, and
  its steps and commands are charged to the goal's job as they happen.
- The host's private state is withheld from the root job's OS (R-T140):
  `Os.withholding [ { path = path ".teaide"; except = List.map path [ "rules"; "threads"; "workspace" ] } ] os`.
  No tool reads, writes or greps a withheld path, through any link or spelling, the contained
  shell's copy lacks it, and every child job must withhold it too.
- The session uses the job's OS in place of `world.os`. It charges interpreter steps and each
  shell command to the job.
- Tokens are the model server's to charge. `Server.Model.served ~longest ~cache_life ~clock turn`
  wraps the host's own model call, which takes a `~limit` on the tokens it may write;
  `cache_life` is how many seconds the provider keeps a prompt in its cache after a turn uses it
  (300 for Anthropic's default cache, 3600 for its hour-long one; `Llm.cache_life` for teagent's
  client). `Server.Model.asking model
  job` is a `world.ask`, and `Handler.judging` takes it too, so the session's turns and its
  programs' `Model.judge` calls both count. Each turn first holds its tokens in the job: an
  estimate of what it reads (the provider's count for the conversation's last turn under the
  same system prompt, a tenth of it if that turn used the provider's cache less than
  `cache_life` ago, plus what is new at the bytes per token this server has measured) and up to `longest` written, cut to what the job has left, and
  the cut is the `limit` the host's call gets. On the reply the job is charged what the reply
  read and wrote, a token read from the provider's cache counting a tenth, as the provider
  prices it, and the rest goes back. A turn that cannot hold
  its estimate and one token ends the job with `Spent { counted = Tokens; over = 0 }`. A plain `ask` that does not go
  through the server is not counted.
- A host's server can be supervised: `Handler.supervised ~name restart start handler` answers
  the calls `name.*` with the server `start ()` makes, turns its exceptions into failed calls,
  and starts it again or leaves it down as `restart` says. A session whose world raises ends with
  `Error (Crashed reason)` and an `ended` event, instead of the exception.
- Channels are the host's too. `Handler.channelled channels handler` serves the channel calls
  of the session's programs from `channels : Value.t Kernel.Channels.t`, which the host keeps for
  the session. To steer a running session (R-T12), the host grants an end of a channel it opened
  (`Kernel.Object.End { channel = Hosted { name; protocol }; side = Second }`) and writes into
  the other end with `Kernel.Channels.sent channels`; a program waiting in `receive` gets it.
  A message may carry a handle: `Kernel.Channels.sent channels end (Value.carried ~name handle)`
  gives the session that handle under its next number, which is how one person shares a thing
  with another's running session.
- `Server.Model.turn model job ~system messages` is the same turn for the host's own calls, such
  as a planner's: it returns `Error (`Killed reason)` when the job ends before the reply. Given a
  donation (`Job.donated job quota`) in place of the job, the turn is charged to the job, and one
  that does not fit the donation returns `Error (`Exhausted Tokens)` and leaves the job running.
- A turn settles what it held exactly once (R-T172). A reply charges what it used, a failure
  nothing; so does a turn whose promise the caller cancels, and one the job's kill ended: the
  refund reaches every job above even when the job itself has ended. A turn cancelled while its
  journal entry is being written keeps the charge of the reply it already had.
- A job ends when it is killed, when it or a job above it goes past a quota (`Spent { counted;
  over }`, `counted` being `Steps`, `Tokens` or `Shells`), or when its seconds run out
  (`Overtime`, timed by `clock`). `over` is how far past the quota the last charge took it, as
  when a turn read more than it held: `0` when the job stopped short of the quota, and
  `Job.explained` adds it (", 1200 past its quota").
  Its whole subtree ends with it, and `Job.ended` resolves for each of them.
- A session whose job ends stops at once, even while it waits on the model, the person, a
  consent or a command; a running command is terminated. Nothing staged is written. Every
  process still open, from the innermost spawned child out to `Main`, gets a
  `Logged (Killed reason)`, and nothing is delivered after them. The report is
  `Error (Killed reason)`.
- A log that ends in `killed` events replays under `Session.within`: the replay kills the job at
  the same place, so the events and the report come out the same. `teagent --replay` does the
  same and stops at the `killed` event.

`Session.solve ~cancelled` is unchanged: it runs under a root job of its own with no limits.

### Attaching from outside (K6)

Each job has a number, unique in the process, and a name (`Job.root ~name`, `Job.child ~name`).
`Job.seen` is the tree as it stands: quota, what was used, the ending, the tasks of the sessions
in it, and the jobs below. `Job.watching root f` hears, for the root and every job under it, that
a job began, that a session took a task, that a process forked, each session event and journaled
server call (`Heard { process; event }`, the main program is process 0), and that a job ended.

`Attach.served root ~socket` serves that over a Unix socket only this user can open, one JSON
request per connection:

- `{"jobs":null}` answers the tree;
- `{"follow":N}` answers what job N and the jobs under it heard, the last 10 000 things kept,
  then each new one, and closes when the job ends; a job that went past its quota ends with
  `"over"` beside `"finished"`, and has it in the tree too;
- `{"kill":N,"reason":"…"}` answers `{"killed":N}` and kills the job and everything under it.

`Attach.attached ~socket request ~on` is the client. Every live `teagent` run and `teagent --mcp`
serves its root job at the session log's name with `.sock`, so `teagent --attach 3 follow 1`
streams session 3 as JSON lines, and `teagent --attach 3 kill 1` stops it (an MCP server exits).
A host such as TeaIDE serves its own root job the same way.

## Space and manifests

A host that runs programs it did not write gives each one a space and a ceiling (R-T141):

```ocaml
let program = Interp.load ~budget:(Each 5_000_000) ~space:(64 * 1024 * 1024) modules in
let handler =
  Handler.ceiled
    [ Module { name = "jira"; access = Reads }; Call "slack.send"; Module { name = "listen"; access = Reads } ]
    ~class_of (Handler.booted Handler.Boot.standard ~class_of ~rules ~person ~journal answering)
```

- A string or list grown past the space by `++`, or a JSON encoded past it, stops the program
  with `Interp.Too_large "it made more than … bytes of text and lists"`; so does a view, a
  tool's argument or a task's result larger than the space, with the reason naming which.
- `Interp.fits program ~what value` measures any other value the host takes from the program.
- A session's programs get the space of their OS (R-T175): 64 MiB, which the host sets with
  `Os.spaced bytes os`, a profile only lowers (`"space"`, in MiB), and a child OS may not
  exceed. `teagent` and `teagent --mcp` run every program the agent sends with it.
- A call outside the ceiling is refused before `person` is ever asked: a file call fails with
  `Denied`, a driver call with the driver's refusal, `grep` finds nothing and `shell` exits 126.

## Images

A model's message is a list of parts (R-T160): `{ role; parts = [ Text "…"; Image { media; data } ] }`,
with `data` in base64. teagent's Anthropic client sends an image as an `image` block and the
OpenAI-compatible one as an `image_url` part with a data URL; a message of one text part goes out
as plain text, as before.

A program shows the model a picture by returning it: any string in its result, in a record, a
list or JSON, that is a data URL of a PNG, JPEG, GIF or WebP (`data:image/png;base64,…`)
becomes an image part of the next message, and the text says `<image 1>` in its place. So a host
whose call answers a screenshot as a data URL, such as `design.screenshot`, needs nothing more:
the agent's program returns it and the model sees it. The log keeps the placeholder in `Ran`;
the picture itself is in the logged answer of the call, so a replay and a resume show it again.

## Text from outside

`world.person` gets a `Device.question`. A `Plain` one the host may answer from a remembered
choice; a `Steered { question; by }` one follows text from outside (R-T142) and only the person
answers it, every time. The host names the calls whose answers are such text on the OS:
`Os.untrusting [ "github"; "linear"; "sentry" ] os`; `fetch` answers always are. A widget host
that boots its own handler passes the same list as `Handler.booted ~untrusted`.

## Resuming and forking

A session's state is its task and its log (`Driver.event list`, kept as JSON with
`Driver.event_to_json`): replaying the log rebuilds its conversation, its overlay, its process
tables and the messages of its own channels, with no model and no disk.

- **Resume (R-T14).** `Session.solve ~resumed:log` (or `Session.within ~resumed:log job`) runs
  the same task again with the log in place of `world.recorded`. The `ended` and `killed` events
  that close the log are dropped, so a session that was killed, cancelled or left when the host
  stopped goes on from where its log ends, with the live model and tools. `on` gets only what
  comes after the log, so the host appends it to the same journal. A property test kills a
  session at every point, resumes it under a fresh job, and checks that the log it keeps plus
  what the resume delivers is the log of a run that was never stopped.
- **Fork (R-T13).** `Session.forked log ~replies:n` is the log up to the model's reply after the
  first `n`. Resumed, it replays those replies and what they did, then asks the model with the
  very history the first run asked with there; the world may be another workspace, such as a
  second worktree, and another model. A property test forks at each reply. A fork made after a
  `committed` event needs its workspace to hold that commit, since the replay does not write it
  again.
- Hosted channel ends keep what the host sent in the host's `Kernel.Channels`; a host that
  restarts sends again what the session had not received.

## Programs the host writes

`Session.solve ~author` (and `Session.within ~author`) runs a session whose programs the host
writes, as TeaIDE's widget maker does (R-T170). `author previous` returns the next
`Driver.Program source` or `Driver.Answer text`, and `previous` says what the last program did:
`Begun`, `Rejected report` when it did not compile, `Returned text` when it ran. Each program
goes through everything a model's does: the OS and its boot layers, the journal, the staged
writes, the approval, the commit, `cancelled` and the job. There is no model: `world.ask` is
asked only for the code of a hole a program reaches, and the system prompt is never built. There
is no limit of 8 programs and no nudge. The log records each program as a `wrote` event and the
answer as `answered`, so the log replays under any `~author`, which is asked only past its end.
A property test runs up to 12 programs, some that do not compile, and replays them.

## A layer outside the project

A host gives a session a directory outside the project by binding it as a root and granting a
handle on it. The program then reaches the layer only through that handle, and the project
only through a read-only one:

```ocaml
let os =
  let* os, widgets = Os.binding "widgets" (Filename.concat config "widgets") (Os.granted project ~net:[]) in
  let* os =
    Os.granting
      [ ("layer", Kernel.Handle.granted (Under widgets) [ Read; Write ]);
        ("project", Kernel.Handle.granted Project [ Read ]) ]
      (Os.mounting [ (Result.get_ok (Tools.Path.of_rooted "/widgets/private"), Tools.Hidden) ] os)
  in
  Ok (Os.only [ Os.Run ] os)
```

Files of the layer are `/widgets/...` in events, in `Proposed` files and in `Tools.commit`,
which writes them into the layer. Mounts with rooted paths hide the host's private files there.

The directory need not exist yet (R-T171). `Os.binding` then binds the real path of its nearest
existing parent with the missing names after it, and checks that it overlaps nothing, as for one
that exists; a missing name may not be `.` or `..`, and a parent that is a file is refused. Until
the first commit, a read in the root fails with `NotFound`, and a write is staged as usual;
`Tools.commit` makes the directory and its parents.

## The world

`Driver.world.ask` returns an `Llm.reply`, text and usage; `Llm.answered` is one. A replay's
replies cost `Llm.unused`. `Driver.world.approve` gets the staged changes, and the log gets their
diff as `Staged`.

# teagent as a micro-OS

Design note, 2026-11-07, updated 2026-11-11 and 2026-12-02. It describes how teagent went from a harness with a
JSON list of restrictions to a small operating system assembled per task, where the system
itself is a typed value. All eight steps are built; the last sections say in what order, how
each step was tested, and what is still open.

## The idea in one paragraph

Today every session runs against the same fixed system: five tools, one overlay, one sandbox,
and a profile that can only take things away. A micro-OS turns that system into a program. A
task gets an OS described in Dartea: which calls exist, which drivers implement them, what the
file system and the network look like, and how much the task may spend. teagent typechecks the
agent's program against that OS before anything runs, then boots it. A sub-agent gets an OS
that is derived from its parent's and can only be narrower. This is the MirageOS idea, a system
assembled from modules for one application, applied to agents: the kernel is teagent, and the
system calls are typed effects.

## What maps to what

| Operating system | teagent today | teagent as a micro-OS |
| --- | --- | --- |
| kernel | the interpreter and the handlers, about 3,500 lines | the same; it stays the only trusted part |
| system call table | `Agent.elm`, fixed | generated from the OS value; a call that is not there does not compile |
| drivers | `Handler.run`, `Handler.staged` | modules that each implement some calls, stacked in order |
| file system | one overlay over the project | mounts: overlay, read-only, hidden, scratch, per mount point |
| network | the egress proxy and `net` | a driver with its own policy, so `http` becomes a typed call |
| permissions | the profile, narrowing only | the OS value; `spawn` takes a narrower one |
| processes | one session | sessions with O(1) fork of overlay, log and budget |
| journal | the session log, replay, resume | the same, per OS instance |
| packages | — | skills as pure Dartea modules, typechecked against the OS |

## The OS as a value

An OS is a record in a module the user or the harness writes. The agent never writes it.

```elm
module Os exposing (os)

import Os.Kernel exposing (..)


os : Os
os =
    { calls = [ read, edit, grep, shell, http ]
    , mounts =
        [ overlay "."
        , hidden "secrets"
        , readonly "vendor"
        , scratch "/tmp"
        ]
    , net = allow [ "registry.npmjs.org", "*.crates.io" ]
    , budget = { steps = 10000000, shells = 20, seconds = 1800, tokens = 200000 }
    , drivers = [ sqlite "app.db" ]
    }
```

Three properties make it more than a config file:

1. **It typechecks.** A mount that names a path outside the project, a budget with a negative
   number, a driver that needs a call the OS does not list: each is a compile error, reported
   the way the agent's own errors are.
2. **It generates the call table.** teagent builds the agent's `Agent` module from `calls`. If
   `shell` is not listed, `Agent.shell` does not exist, and a program that uses it is refused
   before it runs. This is `pledge` checked ahead of time instead of at the first violation.
3. **It only narrows downwards.** `Os.Kernel` exposes no way to widen an OS, only functions
   that take one and return a smaller one (`withoutCall`, `hide`, `readonlyAll`, `cap`). The
   OS a user hands to teagent is the widest any part of the session will ever see.

The JSON profile stays as a shorthand: teagent reads it into the same value.

## Drivers without touching the compiler

`Value.tool` is a closed variant today, and every new effect means a new kernel in
`vendor/dartea`'s `Data.Kernel`. That does not scale to drivers. Instead:

- Add one generic kernel, `Agent_call : String -> Json -> Task Json Json`, once.
- A driver is a pair: an OCaml handler that answers calls under one name (`"sqlite.query"`),
  and a Dartea module that wraps `Agent_call` in typed functions and decoders.

```elm
query : String -> List Value -> Task SqlErr (List Row)
query sql arguments =
    call "sqlite.query" (encode sql arguments)
        |> mapErr decodeErr
        |> andThen (fromResult << decodeRows)
```

The agent sees only the typed module. The handler sees only well-formed JSON, because the
wrapper is the only code that can build the call, and the wrapper is part of the OS, not of the
agent's program. Every driver call goes through the same stack as the built-in tools, so plan,
log, replay and policy work for it with no extra code.

Each call carries a class, as a constructor and not a flag: `Pure`, `Staged`, `Contained` or
`Irreversible` (the classes from `docs/research/sandboxing.md`). Planning speculates through
the first two, replay answers all four from the log, and an `Irreversible` call is held for
approval unless the OS says otherwise.

## Drivers stack like handlers

A handler is already `{ perform : tool -> state -> step }`. A driver is a function from a
handler to a handler, so the boot order is plain composition:

```
budget ∘ journal ∘ policy ∘ tools
```

The order is part of the OS and visible in it. Moving `journal` outward logs the calls the budget
stopped too; moving `budget` inside `policy` stops counting calls the person declined. Nothing
else changes. The journal always sits outside the policy: the person's answers are then in the
log, and a replay never asks again.

## Processes: spawn and fork

- `spawn : Os -> Task e a -> Task Never (Handle a)` starts a child with an OS derived from the
  current one. Because `Os.Kernel` only narrows, a child can never hold a right its parent lacks.
- The child's state is a value: its own overlay, log and budget. `fork` copies the value in
  O(1); `merge` is an explicit call whose conflicts come back as data, not as markers in files.
- `batch [ spawn os1 try1, spawn os2 try2, spawn os3 try3 ]` with a test inside each is
  best-of-N as a property of the runtime.

## The boundary for agents that do not write Dartea

Claude Code and Codex reach teagent over MCP, which plays the part of a POSIX compatibility
layer: the same calls with untyped arguments. The OS still decides which of them exist and how
each is carried out. What the micro-OS cannot do by itself is stop such an agent from acting
outside it, because the agent is a separate process with the user's rights. That needs an
operating-system boundary around the agent process; it is a separate piece of work, tracked on
its own, and this design assumes it rather than describes it.

## A runtime for other agents

Codemode, where a model writes code instead of calling tools one by one, runs elsewhere in
V8 isolates or containers: the effects show only after the code runs, the isolation is the
sandbox's and not the language's, and nothing replays. teagent offers the same thing as a
runtime any agent can call. Over MCP, `run` takes a Dartea program, typechecks it, runs it
against the OS and applies its changes together only if `main` succeeds. A `hole` in it stops
the run and hands the values in scope to the calling agent, which sends the missing code back
with `fill`; the tools that already ran answer from what they returned, so nothing runs twice.
The calling agent is the hole's filler, so the model inside the program is whatever agent
called it.

What would make this a standard and not one program:

- **A versioned ABI.** The `Agent` call table, the JSON of `Value`, and the session log, written
  down as a specification with a version, so another runtime can implement it and another agent
  can target it without teagent's source.
- **Images.** An OS value with its drivers and skills, addressed by the hash of its content. A
  session is an image, a program and a log; `--replay` checks it on any machine.
- **Layers.** The overlay as a stack: a checkpoint is a layer, `fork` copies the stack, and
  `merge` returns conflicts as data.

## Isolation of our own

Decided 2026-11-12: commands run in isolation teagent builds itself, not through Docker; a
`--container` flag that shelled out to Docker was built and dropped (`958037b`). What stays the
same is everything around the command: the clone of the project with the staged changes, hidden
paths removed, the changes harvested back into the overlay, and one commit at the end. What
changes is how the command is sealed:

- **Linux.** Namespaces of teagent's own (user, mount, PID, network, IPC, UTS) instead of bwrap:
  the clone as the only writable mount, the host read-only or an image's root, no network but
  the egress proxy.
- **macOS.** A small Linux virtual machine through Virtualization.framework, booted per session
  and reused across commands, with the clone shared over virtiofs. It gives the same Linux tools
  on both systems, which ends the BSD `sed` and `cat -A` misses the bench recorded.
- **Root file systems.** An image's root comes from OCI layers that teagent fetches and unpacks
  itself, addressed by hash and pinned in the OS value, so the image hash covers the toolchain.

Open: the VM helper needs Swift and the virtualization entitlement; the kernel and init to
ship; how long a boot may take before a first command.

## The far end: a real unikernel

The handlers are OCaml and the OS is a list of modules, which is the shape MirageOS builds
unikernels from. A later backend could compile one micro-OS into a MirageOS image and run it on
Solo5 or Firecracker: isolation at the level of a virtual machine, with no general-purpose
kernel inside and nothing in the image that the OS value did not ask for. This is a research
direction, not a plan.

## Order of work, and how to tell it worked

| Step | Content | Done when |
| --- | --- | --- |
| 1 | `Os` record and `Os.Kernel` with narrowing functions only; the JSON profile parsed into it | every profile test passes through the new value unchanged |
| 2 | Generate the `Agent` module from `calls` | a program that calls a missing tool is refused at compile time with a report naming the OS |
| 3 | `Agent_call` kernel and the driver pair; first driver `http` over the existing proxy | `http` shows in plan, log and replay with no driver-specific code in those parts |
| 4 | Mounts as a list with per-mount kinds; `scratch` and `readonly` as real mounts | the escape demo passes with the profile expressed as mounts |
| 5 | Drivers as handler transformers; boot order taken from the OS | reordering `journal` and `budget` changes only what the log and the budget count |
| 6 | `spawn` with narrowing, per-child overlay and log; explicit `merge` | a child cannot read a path the parent hid, shown by a test |
| 7 | Call classes as constructors; plan and replay keyed on them | an `Irreversible` driver call is held for approval in every mode |
| 8 | ABI document with a version; image hash over OS, drivers and skills | a log made by one build replays under another build of the same ABI version |

All eight steps are done. The OS is `Os.t`, built only by `granted` and narrowed by the profile;
`Os.table` turns it into `Lang.Calls.t`, which can only lose calls, and every program, the
model's prompt and the MCP `run` tool see the `Agent` module cut to that table. Drivers go
through one kernel, `Agent.call`; the first is `Fetch`, whose handler checks the host against
the hosts granted with `--net`, as the proxy for commands does, and fetches with curl directly.
A program cannot name `Elm.Kernel` itself, so the call table and the types hold. Mounts are
`Tools.mount` (`Hidden`, `Readonly`, `Scratch`) over paths of the project; the overlay keeps
scratch writes apart from the changes to apply, and the escape demo runs with its profile
written as mounts. Processes are frames of the overlay: `spawn` pushes a copy of the
running frame with more mounts, `leave` pops it and hands its changes to the program as
`List Change`, and `merge` takes them only where the file is still what the child started
from. Settling and the diff look at the root frame only, so a child that is never merged leaves
nothing behind. Every tool has a class, `Value.class_`: `Pure`, `Staged`, `Contained` or
`Irreversible`, and a driver states the class of each of its calls. An irreversible call, the
first is `Fetch.post`, asks the person through the handler; with no person it is declined, and
the answer is logged, so a replay neither asks nor sends. Skills are Elm modules in
`.teagent/skills`. A skill needs the calls its `import Agent exposing (...)` names (all of them
when it imports `Agent` whole) and the drivers and skills it imports. `Lang.Calls` installs only
the skills whose needs the OS meets, and importing any other is a compile error that names the
skill and what it lacks. The OS boots `Handler.Boot.t` around the tools: `budget`, `policy` and
`journal` in the order the profile gives, outermost first. The journal sits outside the policy,
so the log holds every answer of the person and a replay never asks; a replay answers at the
journal's place, and only the layers outside it run again. Moving the journal inside the budget
logs the call the budget stopped; moving the budget inside the policy stops counting the calls
the person declined. Mounts and the net stay in the tools: they shape what a command's copy
holds and which hosts its proxy reaches, which a wrapper around a call cannot do.
[`abi.md`](abi.md) writes down the ABI, then version 2: the call table, the JSON of values, the
session log and the image. The image is a BLAKE2 hash over the OS without its path: calls,
mounts, reads, net, boot order, drivers and skills. Every log names its ABI version and image,
`--replay` and `--resume` refuse a log made on another, and `test/sessions/abi2.jsonl`, a session
logged under version 2, must replay exactly under every build of it.

## Handles and jobs: the OS as a capability system

Added 2026-12-02. TeaIDE wants teagent to be its kernel (`~/Home/teaide/docs/kernel.md`): every
effect in TeaIDE goes through teagent, whoever causes it. That turns the OS value into a
capability system, the way seL4 and Zircon are built. Seven pieces are built: handles (R-T163),
jobs (R-T164), roots outside the project (R-T168), the model, the person and fetch as servers
(R-T166), channels (R-T165), donated quotas (R-T167) and supervision (R-T169).

### Handles

A handle is an object and the rights to it (`Kernel.Handle.t`). The objects are the project, one
directory of it or of a root, and the session's shell; the rights are `read`, `write` and `exec`.
`Os.granting [ ("layer", handle) ] os` names a handle in the OS. It must derive from what the OS
already holds, either its calls or a handle named before, so naming one never widens the OS.
`Os.keeping names` drops the others. `Os.only [ Run ]` after granting takes the ambient calls
away, and a program then has no authority but its handles.

A program sees each handle as a value of `Agent` whose type shows the rights:
`layer : Handle Fs { read : Read, write : Write }`. The rights are a record of tokens that no
program can make. `writeIn : Handle Fs { r | write : Write } -> ...` needs the field, so writing
through a read-only handle is a type error that names the missing `write`. The kernel does not
trust the types: at run time a call through a handle carries the handle's number and the rights
its copy kept, and `Handler.interpret` checks both against the process's table before the call
reaches any layer. A refused call fails with `Denied`, reaches
nothing and is not logged. An allowed one becomes the plain call with the directory joined to
its path, so the journal, the person's rules, the budget and replay see what they always saw.
Types are a check ahead of time; the table is the authority.

The table belongs to the process, not the OS (`Kernel.Process`): a run starts with the OS's
handles, numbered from 1 in order, and the copies and channel ends it makes are numbered on.
`duplicate` is a call, logged like any other: `{"duplicate": {"handle", "copy", "rights"}}`. The
kernel gives the copy the rights the original holds in the table, the copy presented and the
function kept, all three, so a copy is never wider than the entry it came from, whatever tokens
the function returns. That closed the known issue of the pure `duplicate`, whose function could
hand one handle's tokens to a copy of another: such a copy now gets only what the table gives
it. The kernel test makes a copy of a read-only `project` presenting `write` and checks that a
write through it is refused without an effect.

`spawn` narrows by mounts, and mounts apply to every call of the child, through handles too. So a
child never holds a right its parent lacks. A child job's OS goes through `Os.within ~parent`,
which refuses an OS that offers a call, a mount, a read path, a host, a budget, an API, a rule, a
handle, a root or a skill its parent's does not.

An OS without handles builds the same `Agent` module, the same image under ABI 2 and the same
results as before. `test/legacy.golden` holds what the build before handles gave for 300 random
call-list OSes and programs, and the kernel test checks every one of them.

The drivers `Model`, `Person` and `Fetch` are servers behind handles (R-T166, below); the APIs
and the modules hosts write are still ambient: an OS offers them or not.

### Roots

A root is a directory outside the project that the host binds under a name when it makes the OS:
`Os.binding "widgets" dir os` gives the OS and the path `/widgets`, and a handle on
`Under /widgets` (or a directory in it) is granted like any other. TeaIDE binds the person's
layer this way (`<config>/widgets`, `<config>/workspace`), grants `layer : Handle Fs { read,
write }` on it and a read-only `project`, and keeps nothing else. `Os.binding` refuses a name a
program could not use, a directory that is missing, and one that overlaps the project or another
root, so a file has one name.

A file in a root is `/widgets/...` everywhere after the kernel: in the overlay, the log, the
person's rules and the diff the person approves; `Tools.commit` writes it into the root. The
path rules are the project's: `Tools.located` resolves the path through its links and refuses
one that ends outside the root; `.git`, `.env` and the other tooling files are refused or hidden
in a root too; and mounts take rooted paths, so the host's private files in a root
(R-T140) are `Hidden` mounts such as `/widgets/private`, compared in lowercase after the links
are resolved. A contained shell cannot read a root.

The host's own state in the project, such as TeaIDE's `.teaide/`, is withheld rather than mounted
(R-T140): `Os.withholding [ { path = ".teaide"; except = [ "rules"; "threads"; "workspace" ] } ]`.
A withheld path is `Hidden` to every tool, compared in lowercase after the links are resolved, but
the paths under it in `except` are not, which a `Hidden` mount cannot say because the strictest
mount holds. The contained shell's copy keeps only the excepted paths, an open shell refuses to
run while anything is withheld, and a child OS must withhold everything its parent does. Programs
never see the list: it is the host's, not a mount they can narrow.

Only handles reach roots. Every plain call goes through `Kernel.Table.ambient` first, which
refuses a path in a bound root, so `read "/widgets/a.elm"` fails with `Denied` and reaches nothing.
A `merge` may take a child's change in a root only if the OS holds a handle with `write` on it,
since a program can build the changes it merges. An OS that binds no root sees no difference:
the check lets every path through, and a path starting with `/` is refused further down as
before.

### Served roots

A root can be a server instead of a directory: `Os.serving "scratch" answer os` gives the OS and
the path `/scratch`, where `answer : caller:Scheme.caller -> Scheme.request -> Scheme.response Lwt.t` answers the scheme
protocol (`docs/live.md`, "Servers of a scheme"), and a program's server is mounted with
`fun ~caller:_ -> Server.Program.answered served`. To the kernel it is a root like any other: only a handle on
`Under /scratch` reaches it, with the rights the handle holds, an ambient `read "/scratch/a"` is
`Denied`, mounts such as `Hidden` on `/scratch/private` hold, and every call through it is
journaled as the plain call it became. `Tools.read` asks `Read`, and keeps the version a
`Contents` carries. `Tools.grep` asks `Search` once; a server that answers `Unsupported` is walked
with `List` and `Read` instead. A server that stops a search early answers `Cut { found; why }`:
the program gets the lines found, and the run's report says the matches are only some of them,
and why (a `Tools.Cut` note). A write or an edit is staged in the overlay like any other: the
server sees it only when the person approves the diff and `Tools.commit` asks `Write` or `Remove`,
after checking that the file is still what the overlay started from: by `Stat` against the version
kept from the read, or, when there is none or the server does not answer `Stat`, by reading it
again. Then each server gets one `Commit [{ path; text }]` with all its files (`text = None`
removes one), which it applies whole or not at all (R-T180); a server that answers `Unsupported`
gets a `Write` or a `Remove` per file instead. Served roots are written before the project's
files, so a server that cannot be reached leaves the project untouched too; a commit that spans
two servers is whole on each, not across them. A grep's reads and a commit's checks and per-file
writes to a server go eight at a time. `Missing` is
a missing file, `Refused why` is `Denied` with the reason, and a server that raises is refused the
same way. `Unavailable why` (a remote server whose link dropped) is `Tools.Unavailable`: the
program sees `Conflict "…: the mount is offline: why; try again later"`, a grep fails the same way
rather than finding less, and a commit writes nothing and says to try again later, never that the
file changed. A contained shell does not see a served root, as it sees no root. Each `Os.serving` makes a new
root, and `Os.within` takes a child's served root as its parent's only when it is the same one: a
host that builds the OSes of a parent and a child apart makes the root once with
`Tools.served ~name answer` and mounts it in each with `Os.rooting root os` (R-T179). A root's name is
its path, so it may be the name the person knows, such as `build-box` (a lowercase letter, then
letters, digits, `-`, `_` or `.`); the handle on it has a name of its own that a program can use,
such as `buildBox` (R-T182). A server is told who asks: `answer ~caller request`, where `caller` is the name
the host gave the OS the call runs in with `Os.calling (Named "agentA") os`, or `Unnamed`. The
host built that OS, so it knows its rights from the name, and one root such as `/ui` can answer
each process with only what that process may see (R-T183); an OS made from another, such as a
spawned child's, keeps its name until the host gives it another.

A served root can also be a machine: the object `Machine /box`, reached with the right `exec`
and typed `Handle Shell` in `Agent`, so `shellIn box "make"` runs `make` there. It is the call
`Run { root; command }`, and the server gets `Scheme.Run { command; folder; staged; hidden;
hosts; seconds }`: it runs the command with `sh` in a copy of its files with the program's staged
changes under the root written over them, the hidden mounts taken out, no network but `hosts`
(the OS's), for at most `seconds`, and answers `Ran { out; code; changed }`, each changed file
with what it held before and after. teagent stages those changes like a local contained
command's, so they reach the machine only through the diff and a `Commit`. Keeping the copy
apart, the network shut and the time bounded is the server's work (TeaIDE's daemon): teagent
cannot sandbox another machine. `Unavailable` is `Conflict "…: the mount is offline: …"` and
`Unsupported` is `Denied`. What the command prints counts as the root's text, from outside. An
OS that offers `bash` holds `exec` on the machine of every served root, so a handle on it can be
derived; the output streams only to the host, which owns the link. A property test
checks that a served root reads, writes, removes and greps like the folder its program keeps; a
second test checks a remote server: one `Search` per grep, `Stat` and `Write` alone on commit, and
the offline answers.

### Jobs

A job (`Job.t`) is a node of a tree: an OS, a quota of steps, tokens, seconds and shell commands,
and the jobs under it. `Job.child` refuses an OS wider than its parent's and caps each limit at
the parent's. The one difference it allows is the directory: an OS that `Os.moved` took from the
parent's to another directory, such as a worktree of it, may be a child's, since the host
vouched for that directory by moving it (R-T173); a property test checks that no other directory
passes. Every charge counts against the job and every job above it. A job ends when it is
killed, when it or a job above it goes past a quota, or when its seconds run out, and its subtree
ends with it.

`Session.within job` runs a session under a job: it charges interpreter steps (through
`Run.fuel`) and each shell command; the model server charges the tokens (below). When the job ends, the session stops
at once, also while it waits on the model, the person, a consent or a command; a running command
is terminated. Each process still open gets a `killed` event, innermost first, and nothing is
delivered after them. A replay kills the job at the same place again, and so does `--replay`,
which runs under a job of its own and stops at the `killed` event instead of going on live. This
is what TeaIDE's Stop and budgets become (holes D55 and D56).

### What moved into the kernel

| Part | Where | Lines |
| --- | --- | --- |
| Rights, objects, handles, the handle table | `lib/kernel` | 70, and 37 of interface |
| The job tree, quotas, kill | `lib/job` | 96, and 33 of interface |
| The `through` kernel | `vendor/dartea` `Data.Kernel`, `lib/interp` | 2 and 33 |
| The check and the path a call through a handle takes | `Handler.interpret` | 59 |
| Running a session under a job, settling it on a kill | `Session.within` | 52 |
| Granting handles, `Os.within`, the image of version 3 | `lib/os` | 151 |
| Handles in the `Agent` module | `lib/agent/Handles.elm`, `Lang.Calls` | 52 and 54 |
| Roots: `/name/...` paths, binding, resolving and searching a root | `lib/tools` | 62 |
| The check of plain calls against roots, `merge` into a root | `Kernel.Table`, `Handler.interpret` | 21 and 12 |
| `Os.binding`, roots and skills in `Os.within`, the image of version 4 | `lib/os` | 30 |
| Tokens held and given back | `Job.hold`, `Job.spend` | 15 |
| The model server: hold, cut the limit, race a kill, charge | `lib/server` | 48, and 21 of interface |
| A job's journal of host turns, replaying them, the last count of a prompt | `lib/job`, `lib/server` | 34 and 107 |
| The `call` right, `Server` objects, a call through a server handle | `lib/kernel`, `Handler.interpret` | 16 and 11 |
| The model handle in the OS: ambient handle, the `Model` module it plugs, image of version 5 | `lib/os` | 24 |
| The process's table, channel ends, the messages waiting at them | `lib/kernel` (`Process`, `End`, `Channels`) | 95 |
| `channel`, `send`, `receive`, `duplicate` as calls; the channel layer | `lib/interp`, `Handler` | 36 and 125 |
| Ends granted by the host, the image of version 6 | `lib/os` | 36 |
| `Person` and `Fetch` behind handles: their modules, ambient handles, plugging | `lib/device`, `lib/os` | 36 and 25 |
| Donations: a job of kind `Donated`, `Exhausted`, `Job.donated` | `lib/job` | 25 |
| Supervision: `Handler.supervised`, a raising model, `Crashed` | `Handler`, `lib/server`, `Session` | 35, 9 and 4 |

The per-call path that is new is about 120 lines: the table lookup, the handler's check, and the
check of plain calls against roots, which lets every path through when the OS binds none. The
rest runs when an OS or a job is made. A call through a handle costs 0.03 µs more than an ambient
call at the median, through a handle on a root too (`bench/kernel_bench.exe`), against a target
of 50 µs.

### Servers: the model, the person and fetch (R-T166)

The model is the first server the host implements. `Server.Model.served ~longest ~cache_life ~clock turn` wraps
the host's own call (TeaIDE's `Model.turn`; `Server.Model.of_llm` wraps teagent's client), which
takes the most tokens the reply may write. Every turn through it is held against a job's tokens
before it starts, cut to fit, raced against the job's end, and charged what it used:

- `Server.Model.turn model job` for the host's own turns: TeaIDE's planner and critic (K2).
- `Server.Model.asking model job` as a session's `world.ask`, for its turns, and in
  `Handler.judging`, for its programs' `Model.judge` calls; before this, those calls counted
  against nothing.

Holding is the decision for R-T167: a turn holds an estimate of what it reads, plus up to
`longest` written, as much as the job and every job above it have left, and the host's call gets
the rest as its limit. A turn that cannot hold its estimate and one more token ends the job with
`Spent { counted = Tokens; over = 0 }`: that is the job's own quota running out.

The estimate is the provider's own count where there is one. The server keeps, for each of the
last 16 system prompts, the messages of its last turn and what the provider said that turn read
(input, cached and written). A turn with the same system prompt whose messages start with those
messages reads that count, a tenth of it when that turn read from or wrote to the provider's
cache less than `cache_life` seconds before this one, plus the bytes after them at the server's
measured rate; any other turn counts all of it at
that rate. The rate is the bytes of every prompt the server sent over the tokens the provider
said they read, plus a tenth, and a token per three bytes before the first reply. A token read
from the cache is charged a tenth, as the provider prices it. So a conversation's prompt is
guessed only once, and after that only its new tail: a turn overshoots its tokens by at most the
error in estimating that tail, a model whose tokens per byte hold steady never overshoots after
its first turn, and property tests check both over interleaved conversations whose caches expire
between turns. `cache_life` is the provider's: 300 seconds for Anthropic's default cache, an hour
for its long one. A prompt older than that counts in full, so only a cache miss inside it, which
the provider does not promise against, overshoots: by the rest of the prompt, and the job then
ends `Spent { counted = Tokens; over }` after that turn instead of before, `over` saying by how
much. Asking the provider to count before each turn
would cost a request per turn and is not done.

Each job has a journal (`Job.Journal`): `unkept`, `kept` with a writer, or `replayed` from the
events a kept one wrote. A host turn is logged in its job's journal as a `model.turn` call keyed
by a digest of its prompt, with the reply or the error as its result, and a kill during the turn
is logged as `killed`. Under a replayed journal the turn takes its answer from the log and does
not call the model, and the job ends where the log says it was killed. So the host's planner and
critic replay like a session (Q2), and a property test checks that a replayed job gives the same
answers and the same tokens left with the model never called.

The person and the network are servers the same way. `("person", granted (Server "person") [
Call ])` makes `Person.ask person question answers`, and `("fetch", granted (Server "fetch") [
Call ])` makes `Fetch.get fetch url` and `Fetch.post fetch url body`; each derives from an OS that
offers `Person` or `Fetch`, and the hosts `Fetch` reaches are still those of `--net`. A handle
reaches only its own server's calls, so a `person` handle presented for `fetch.get` is refused.

Programs reach the model through a handle when the OS grants one: `("model", granted (Server
"model") [ Call ])`. Then `Model.judge model question answers` takes the handle first, and the
plain `Model.judge question answers` is gone from that OS, so a sealed OS (`Os.only [ Run ]`)
reaches the model only through what it was handed. A call through it is checked like
`readIn`: it must be a `model.*` call and the copy must hold `call`. An OS without a model handle
keeps the plain module, so nothing changes for it. The model handle derives from an OS that
offers `Model`.

### Donations (R-T167)

`Job.donated job quota` gives part of a job's quota to a server for one request. The donation is
a job under the giver, with the giver's OS and journal, and a quota of what was asked, cut to
what the giver has left. Every charge goes up the tree, so the server's steps, tokens and
commands are charged to the giver and never to the server. A donation that runs out ends with
`Exhausted`, a value for the server, and the giver goes on; a job ends with `Spent` only when its
own quota runs out, a donation's spending included.

The model server answers in whatever job it is given, so a host donates to a turn by passing a
donation: `Server.Model.turn model donation` holds its tokens there, and when the turn does not
fit, it returns `` `Exhausted Tokens `` and the giver is untouched (the donation ends
`Exhausted { counted = Tokens; over = 0 }`). A property test checks that
a donation charges its giver exactly, is never larger than it was given, and that running out of
it ends only itself; another checks a model turn that does not fit its donation.

### Supervision (R-T169)

A server's failure reaches whoever called it as a value, and never as an exception in the host.

- **Servers the host answers.** `Handler.supervised ~name restart start inner` runs the server
  `start ()` makes for the calls `name.*` and passes every other call to `inner`. When the server
  raises, the call that met the failure gets it as its error (`Unreachable` for `Fetch` and
  `Model`, the module's own refusal otherwise), the journal logs it as the call's result, so a
  replay gives the same failure, and the server is started again from `start`, its last good
  state, or stays down, as `restart` says: `Never`, or `Up_to n` restarts in all. A server that is
  down fails its calls with why. A kill is not a failure: it ends the call as before.
- **The model server.** A host's `answer` that raises gives the turn `Error (`Llm (Transport
  reason))`, logged like any failed reply, and the turn is charged nothing.
- **A child.** A session whose world raises (its handler, the model, the person) ends with
  `Crashed reason` as its report and an `ended` event in its log, so the host that ran it under a
  job gets a value. A spawned child's failure was already a value: its task's error.

A property test drives a server that fails on a random script under each policy and checks what
each call gets and how often the server starts; others crash a session at each of its calls and
make the model server raise.

### Channels (R-T165)

A channel end is an object (`Kernel.Object.End`) with the rights `send` and `receive`, and its
protocol is a type parameter: `Handle (End p) { send : Send }`. `channel` opens a channel and
gives its two ends; `send` and `receive` are calls through handles and pass the same check as
`readIn`. A message of a type other than `p` does not compile, and a property test checks that
for program channels and for ends the host grants.

- **Numbering.** `channel` adds two entries to the process's table and is logged as `{"open":
  n}`, the ends being `n` and `n + 1`; `duplicate` logs the number of its copy. A replay that
  numbered them otherwise would not match the log, and a property test checks that a replay
  numbers them the same and answers every call from the log.
- **Messages.** They wait in `Kernel.Channels`, which the host keeps for the session and puts
  under the journal with `Handler.channelled channels`. A sent message is logged as the call's
  argument, a received one as its result, so a replay answers `receive` from the log and sends
  nothing. A message cannot carry a function or a task, since the log could not hold it.
- **Blocking and kill.** `receive` waits until a message arrives. Like any call it races the
  job's end, so a kill ends a blocked `receive`: the session logs `killed` for each open process,
  innermost first, and the `receive` itself is not logged. A property test kills sessions
  blocked in `receive` at several depths of `spawn`, after several messages already received,
  and checks the journal and its replay.
- **Handles in messages.** `send` takes each `Handle` in the message out of the sender's table,
  narrowed to the copy presented, and logs it as `Agent.Carried` with the handle's JSON;
  `receive` gives it the receiver's next number. So a handle moves to another process with at
  most its rights, and the log and its replay number it the same. A host hands a handle to a
  running session the same way, with `Value.carried`: this is sharing as a handle (TeaIDE's
  collaboration design). A property test sends handles with random rights from the host and
  checks that the program can do exactly what they allow, live and in replay.
- **A child's table.** A spawned child starts with its parent's handles (what its task can
  name), and what it makes or receives ends with it at `Leave`: the parent that uses one is
  `Denied`, and numbers are never given twice. To give its parent a handle, the child sends it
  through a channel. A test checks the numbering, the ended handle and the one sent out.
- **Resuming.** The journal answers `open`, `send` and `receive` on a program's own channel from
  the log and still makes them through the host's channels, so a session resumed at any point of
  its log finds the messages sent before that point. A property test resumes from every cut.
- **Steering (R-T12).** The host opens a channel of its own, `End { channel = Hosted { name;
  protocol }; side }`, grants one end to the OS by name (`Os.granting [ ("steer", ...) ]`, which
  needs no other handle to derive it from, and refuses an end of a program's channel), and
  writes into the other with `Kernel.Channels.sent`; what the program sends back it reads with
  `Kernel.Channels.received`. A property test steers a running session this way.

A call through the kernel adds at most 0.34 µs at the median (`bench/kernel_bench.exe`:
`duplicate` 0.16, `channel` 0.34, `send` 0.13, `receive` 0.12), against a target of 50 µs. ABI 6
is these calls and the `end` handles of the image.

### Space and manifests (R-T141)

Steps alone bound neither memory nor time: `s ++ s` doubles a string in one step, and a JSON
array built by `Json.Encode.list` copies itself on every push. So copying costs steps too (one
step per 8 list or JSON items, or 64 bytes), and `Interp.load ~space` gives a program its space:
the bytes it may make by `++` and `Json.Encode.encode` in the same span as its steps (each call
for `Each`, the whole run for `Total`), and the most any value it hands out may take, measured
with every shared part counted where it appears. A view (`Live.drawn`), a tool's argument and a
task's result larger than that end the run with `Too_large`, and the reason names what grew. A
value within its space takes at most six times it as wire JSON, whatever it shares. An agent's
programs get the space of their OS (`Os.view os`.space, R-T175): 64 MiB unless the host sets it
with `Os.spaced`; a profile's `"space"` (MiB) and a child OS only lower it. Like the step budget,
it is not part of the image.

A pack's manifest is a list of `Handler.Ceiling.grant`s: a driver module with `Reads` (its
`Pure` calls) or `Acts` (all of them), one call by name, `Files`, `Commands`, or `Hosts`
(`fetch` to those hosts alone).
`Handler.ceiled grants ~class_of handler` refuses every other call before the handler sees it, so
the policy layer never asks the person about a call outside the manifest, and the program gets
the same refusal a rule would give. Ceilings stack: two of them allow only what both grant.

### Text from outside (R-T142)

Every value carries where its content came from, and the policy layer sees the sources of each
call's arguments and of the choice to make it. Some of those sources are text from outside that
may carry instructions: what `fetch` brought, always, and what the calls a host names with
`Os.untrusting [ "github"; "sentry" ]` answered, a name covering its module's calls, and every
file read or searched under a served root (an app, an ssh machine), whatever the server is.
`Os.untrusted os` lists both for `Handler.booted ~untrusted`: `Answers "github"` and
`Root "work"`. A changing call (`Irreversible` or `Egress`) steered by such text always goes
to the person, even an `Egress` that carries nothing of the project, and the question is
`Device.Steered { question; by }` instead of `Plain`: a host must not settle it with a remembered
answer or an allow-list. A child OS must distrust everything its parent does. The sources are
stamped again from the calls on replay, so a resumed session asks the same way.

### How the next pieces attach

- **Ports, after channels.** There is no seL4 revocation tree: a handle goes away by `close`
  (not built) or by killing its job. Killing a child from a program comes with ports, through a
  handle on an object `Process` with the right `kill`.
- **R-T166, servers the host writes.** The model, the person and fetch are built (above), and a
  program's `Scheme.server` is served and mounted as a root (above).
  `Device.Hosted` already pairs an OCaml handler with an Elm module; it goes behind an object
  `Server name` with the right `call` the same way: the module's functions take `Handle Server {
  r | call : Call }` and go through `through` like `readIn`. The APIs are next; after them
  `Os.only [ Run ]` leaves no ambient authority at all.
- **R-T167, donated quotas.** Built (above). What is left: the hosted servers (`Device.Hosted`)
  answer in a donation too, once they are behind handles, and a program donates through a
  handle when it calls one.

### Open questions

- Where the OS value comes from when the user has none: a default OS equal to today's behaviour,
  or a refusal to start.
- How big an OS value may get before typechecking it at every boot is noticeable.
- A pure loop is stopped by its steps, not by a kill: Lwt switches only at a call (R-T30).
- `spawn` mounts are project paths, so a child cannot be given a root `Hidden` or `Readonly`
  through them; it gets the narrower handle instead. Should mounts take rooted paths too?
- A shell sees no root. A command that has to work on the person's layer, such as a formatter,
  would need the root in its clone; that is a handle with `exec` over a root, not built yet.
- The profile JSON and the command line bind no roots; only a host does, through `Os.binding`.
- A handle on a root reaches files only in a session whose workspace binds that root. Should a
  carried handle bring its root with it?
- A child starts with all its parent's handles, not only those its task names; finding the
  handles a closure holds would narrow it further.
- Budgets are now both: the boot layer's count of calls belongs to the OS, the quota to the job,
  and each stops work on its own.

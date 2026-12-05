# teagent ABI, version 6

This is the contract between a program, the runtime that performs its calls, and the log that
records them. Another runtime that implements it can run the same programs, and a log written by
one build replays under any build of the same version. The version is `Os.abi`; every session
log names it on its first line. A build of version 6 also replays logs of versions 2 to 5 (see
the end).

The ABI has four parts: the call table, the JSON of values, the session log, and the image.

## 1. The call table

A program reaches the world only through the `Agent` module and the driver modules. Each
function below becomes one call; the column on the right is its JSON in the log.

| Function | Class | Call |
| --- | --- | --- |
| `read : String -> Task IoErr String` | Pure | `{"read": path}` |
| `write : String -> String -> Task IoErr ()` | Staged | `{"write": {"path", "content"}}` |
| `edit : { path, old, new } -> Task IoErr ()` | Staged | `{"edit": {"path", "old", "new"}}` |
| `grep : { pattern, glob } -> Task e (List Match)` | Pure | `{"grep": {"pattern", "glob"}}` |
| `shell : String -> Task e { out, code }` | Contained, or Egress when `--net` grants hosts | `{"shell": command}` |
| `spawn mounts task`, on entry | Staged | `{"enter": [{"path", "mount"}]}` with `mount` one of `hidden`, `readonly`, `scratch` |
| `spawn mounts task`, on exit | Staged | `{"leave": null}` |
| `merge : Child a -> Task (List Change) a` | Staged | `{"merge": [{"file", "base", "content"}]}`, `null` for a missing file |
| `Fetch.get : String -> Task FetchErr Response` | Egress | `{"call": {"name": "fetch.get", "argument": value}}` |
| `Fetch.post : String -> String -> Task FetchErr Response` | Irreversible | `{"call": {"name": "fetch.post", "argument": value}}` |
| `Model.judge : String -> List String -> Task ModelErr String` | Pure | `{"call": {"name": "model.judge", "argument": value}}` |
| `Person.ask : String -> List String -> Task PersonErr String` | Pure | `{"call": {"name": "person.ask", "argument": value}}` |

`IoErr` is `NotFound String | Denied String | Conflict String`. `Model.judge question answers`
sends the question and the answers to the model teagent runs with and returns the answer it
picks, as written; a reply that is none of them is `Unclear reply`, and a run with no model is
`Unreachable`. It is `Pure` because that model is the one the session already shows the project
to; a replay answers it from the log. `Person.ask question answers` asks the person and returns
the answer they pick; `Unanswered reason` when they pick none. Only an OS whose host can ask
someone offers it (the command line with `--ask`), so a program that asks where nobody answers
does not compile. The classes are `Pure` (reads
only), `Staged` (changes the overlay), `Contained` (a sandboxed command whose writes are staged),
`Egress` (sends data to a granted host) and `Irreversible` (asks the person first). A driver adds calls only through
`call` with a dotted name. Its Elm module is part of the image (section 4), so a driver can
change without a new ABI version, but sessions logged against the old driver no longer replay
under the new image. A driver added within a version, such as `Person`, gets its row in this
table and changes only the image of an OS that offers it: logs of an OS without it replay as
before.

`hole`, `succeed`, `fail`, `andThen`, `map`, `mapErr`, `onError` and `batch` are not calls.
They shape the task and never reach the runtime.

### Calls through handles

When the OS grants handles, `Agent` also exposes them and the calls that take them. A handle is
an object and the rights to it; a program holds one only if the OS names it, and the type shows
its rights, so a call that needs a right the handle lacks does not compile:

```elm
type Handle object rights   -- built only by teagent
type Fs                     -- the files of the project, of one directory in it, or of a root
type Shell                  -- the session's shell, or a machine that serves a root
type Server                 -- a server the host implements, such as the model
type Read                   -- rights; no program can make one
type Write
type Exec
type Call
type End p                  -- one end of a channel whose messages have the type p
type Send
type Receive

layer : Handle Fs { read : Read, write : Write }   -- one value per handle the OS grants

readIn : Handle Fs { r | read : Read } -> String -> Task IoErr String
writeIn : Handle Fs { r | write : Write } -> String -> String -> Task IoErr ()
editIn : Handle Fs { r | write : Write } -> { path : String, old : String, new : String } -> Task IoErr ()
grepIn : Handle Fs { r | read : Read } -> { pattern : String, glob : String } -> Task IoErr (List Match)
shellIn : Handle Shell { r | exec : Exec } -> String -> Task IoErr { out : String, code : Int }
Model.judge : Handle Server { r | call : Call } -> String -> List String -> Task ModelErr String
Person.ask : Handle Server { r | call : Call } -> String -> List String -> Task PersonErr String
Fetch.get : Handle Server { r | call : Call } -> String -> Task FetchErr Response
Fetch.post : Handle Server { r | call : Call } -> String -> String -> Task FetchErr Response
                            -- each in place of the plain one, when the OS grants a handle on
                            -- the model, person or fetch server
duplicate : (r -> s) -> Handle o r -> Task IoErr (Handle o s)
channel : Task IoErr ( Handle (End p) { receive : Receive, send : Send }, Handle (End p) { receive : Receive, send : Send } )
send : Handle (End p) { r | send : Send } -> p -> Task IoErr ()
receive : Handle (End p) { r | receive : Receive } -> Task IoErr p
```

`shellIn` on a handle that reaches a machine (`box : Handle Shell { exec : Exec }`, granted as
`Machine /box` on a root a server mounts) is the call `{"run": {"root": "/box", "command": ...}}`,
class `Contained` (`Egress` when the OS grants hosts): the server runs the command with `sh` in a
copy of the root's files with the program's staged changes written over them and its hidden
mounts taken out, reaching only the OS's hosts, and the files the command changed come back as
staged changes for the person to review. A machine that cannot be reached is `Conflict` saying
so. Only a handle makes this call; a log of an earlier ABI has none.

`duplicate (\r -> { read = r.read }) layer` makes a copy of `layer` with only `read`. It is a
call: the runtime numbers the copy next in the process's table, with the rights that the original
holds there, the copy presented and the function kept, so a copy is never wider than what it was
made from, whatever tokens the function returns.

`channel` opens a channel and gives its two ends, numbered next in the process's table; what one
end sends, the other receives, in order. `p` is the channel's protocol: a message of another
type does not compile. A host may grant an end of a channel it opened, with the protocol it
chose: `steer : Handle (End String) { receive : Receive }`; the host writes into the other end,
which is how it steers a running session. `receive` waits until a message arrives. A message
cannot hold a function or a task (`Denied`). It may hold handles: `send` takes each one out of
the sender's table, no wider than the copy presented, and `receive` puts it in the receiver's
under the next number, so a handle moves to another process with at most the rights it had. A
host hands one over the same way, putting `Value.carried ~name handle` into the end it writes. A host that serves no channels refuses `send` and
`receive` with `Denied`. A path through a handle
on a directory is relative to that directory; `..` is refused, and `grepIn` gives paths relative
to it too.

A handle may reach a root: a directory outside the project that the host binds under a name,
such as `widgets` for the person's widget folder. The directory may not exist yet: a read in it then
fails with `NotFound`, and the first committed write makes it. A program sees no difference: `layer` has the
same type and its paths are relative to it. The runtime names a file in a root `/widgets/...`,
and that is the path the log, the person's rules and the diff the person approves show. In a
root as in the project, a path is resolved through its links and refused if it ends outside,
and the same files are refused or hidden (`.git`, `.env` and the others, and what the OS mounts
`Hidden`, such as `/widgets/private`). No call but one through a handle reaches a root: a plain
`read "/widgets/a.elm"` fails with `Denied` before it reaches anything, and so does a `merge` of
a change in a root unless the OS holds a handle with `write` on it. A contained shell cannot
read a root.

At run time the handle carries its number and the rights its copy kept. Before anything else,
the runtime checks the number against the OS's table, and the right the call needs (`read` for
`readIn` and `grepIn`, `write` for `writeIn` and `editIn`, `exec` for `shellIn`, `call` for a
server's call, which must also be one of that server's, `model.*` for the model, `send` and
`receive` on a channel end) against both the table and the copy. The table belongs to the running
program: it starts as the OS's handles, numbered from 1 in order, and grows with each copy and
each channel and handle the program makes or receives. A spawned child starts with its parent's
table, and what it makes or receives ends when it does: a parent that uses such a handle after
the child returned it is `Denied`, and no number is ever given twice. To keep a handle a child
made, the child sends it to its parent through a channel. A call that fails the check fails with `Denied` and reaches nothing: not the
person's rules, not the budget, not the journal. A call that passes becomes the plain call of the
table above, with the directory joined to its path, and goes on from there; the log records that
plain call. The calls of the table below have no plain form and are made only this way:

| Function | Class | Call |
| --- | --- | --- |
| `duplicate` | Pure | `{"duplicate": {"handle": n, "copy": m, "rights": ["read", ...]}}` |
| `channel` | Pure | `{"open": n}`, the ends numbered `n` and `n + 1` |
| `send` | Pure | `{"send": {"end": end, "message": value}}` |
| `receive` | Pure | `{"receive": end}`, the message as its result |

A handle inside a message is logged in the sender's form, as the value
`{"constr": {"module": "Agent", "name": "Carried", "arguments": [{"json": handle}, rights]}}`,
where `handle` is the form of the image's `handles` (`{"name", "fs" | "shell" | "server" |
"end", "rights"}`) and `rights` the record of tokens. A replay answers `receive` with it and
numbers the handle the same. When a session resumes from a log, the calls on a channel whose
two ends the program opened are made again through the host's channels as the log answers
them, so a message sent before the end of the log is still there to receive after it.

An `end` is `{"made": n, "side": "first"}` for a channel the program opened at `n`, or
`{"hosted": name, "protocol": type, "side": "second"}` for one the host opened; `first` is the
end numbered `n`. Since the numbers are in the calls, a replay that numbered a channel or a copy
otherwise would leave the log there. `through` is the one kernel all of these share; like `andThen`, it is not a call.

The ambient calls (`read`, `write`, `edit`, `grep`, `shell`) remain for an OS that offers them,
and act on the whole project. An OS that offers none of them leaves a program only its handles.

## 2. The JSON of values

Every value is an object with a single key that names its kind.

| Value | JSON |
| --- | --- |
| `Int`, `Float` | `{"number": 1}` |
| `String` | `{"string": "text"}` |
| `Char` | `{"char": "c"}` |
| `Bool` | `{"bool": true}` |
| `()` | `{"unit": null}` |
| `List a` | `{"list": [...]}` |
| a tuple | `{"tuple": [...]}` |
| a record | `{"record": {"label": value, ...}}`, labels sorted |
| a constructor | `{"constr": {"module": "Agent", "name": "Denied", "arguments": [...]}}` |
| a `Json.Encode.Value` | `{"json": ...}`, the JSON as is |
| a function or a task | `{"opaque": null}` |

The log needs the kinds to read values back without their types. A host that knows the types,
such as a view drawn in an IDE, takes the compact form from `Wire.json` instead; it is never
logged and is not part of this ABI.

| Value | Compact JSON |
| --- | --- |
| `Int`, `Float` | `1`, `1.5` |
| `String`, `Char` | `"text"` |
| `Bool` | `true` |
| `()`, a function, a task | `null` |
| a list, a tuple | `[...]` |
| a record | `{"label": value, ...}`, labels sorted |
| a constructor | `"Nothing"`, or `["Just", argument, ...]` |

A path walks this JSON: a number indexes an array, a string names a member of an object. In a
constructor with arguments the name is element 0, so argument n is at index n + 1. For example,
`[Shown 3 "hi", Button { label = "+", onPress = Clicked }, Field Typed]` is
`[["Shown",3,"hi"],["Button",{"label":"+","onPress":"Clicked"}],["Field",null]]`. The message
`Clicked` is at `[1, 1, "onPress"]`, and the function `Typed : String -> Msg` is at `[2, 1]`; a
function shows as `null`, but its path still finds it. `Wire.at` follows the same path through the
`Value.t` the JSON came from.

`Wire.diff old new` gives the edits that turn one compact tree into the other, applied in order:
`{"path": [3, "name"], "set": value}` replaces the node at the path (numbers index arrays,
strings name members), and `{"path": [...], "at": 2, "removed": 1, "inserted": [...]}` splices
the array at the path. In an array, the elements equal at both ends are kept; the run between
them is edited element by element when its length did not change, and spliced when it did.

## 3. The session log

A log is JSON lines. The first line is the header:

```json
{"task": "...", "directory": "/path", "abi": 6, "image": "<64 hex digits>"}
```

Each later line is one event, an object with a single key:

| Event | JSON |
| --- | --- |
| A model reply that carries a program | `{"wrote": reply}` |
| The compiler's report | `{"refused": report}` |
| A call performed | `{"performed": {"tool": call, "result": {"ok": value} or {"error": value}, "staged": [{"path", "before", "after"}]}}` |
| A call held until the changes are settled | `{"deferred": call}` |
| A call the budget stopped | `{"exhausted": call}` |
| The diff shown for approval | `{"staged": diff}` |
| The person's decision | `{"decided": "apply"}` or `{"decided": "discard"}` |
| Changes to files other programs run, shown apart, and the person's answer | `{"held": {"diff": diff, "decision": "apply" or "discard"}}` |
| A program that can leak, shown to the person before it ran, and their answer | `{"exposed": {"summary": text, "decision": "apply" or "discard"}}` |
| The commit | `{"committed": ["path", ...]}`, the paths written, or `{"committed": reason}` |
| What main returned | `{"ran": text}` |
| A reply without a program before any program ran | `{"guessed": reply}` |
| The final reply | `{"answered": reply}` |
| The code for a hole | `{"filled": {"hole": description, "reply": reply}}` |
| A module an agent saved | `{"saved": {"name": name, "source": source}}` |
| The goal an agent named for its next program | `{"aimed": goal}` |
| Why a session ended without an answer | `{"ended": reason}` |
| The job the session ran in was killed, once per process still open, innermost first | `{"killed": reason}` |

When changes settle, those to files that other programs run or obey outside the sandbox are
shown apart (`held`), and only the person can allow them; the rest are approved as before
(`staged`, `decided`). In version 2 those files are, at any depth and in any case: `.husky/`,
`.githooks/`, `.pre-commit-config.yaml`, `lefthook.yml`, `.lefthook.yml`, `.gitattributes`,
`.gitmodules` (git); `.github/workflows/`, `.github/actions/`, `.circleci/`, `.buildkite/`,
`.gitlab-ci.yml`, `.travis.yml`, `azure-pipelines.yml`, `bitbucket-pipelines.yml`, `Jenkinsfile`
(CI); `.npmrc`, `.yarnrc`, `.yarnrc.yml`, `.pnpmfile.cjs`, and `package.json` when its
`scripts` change (install);
`.devcontainer/`, `.idea/` (editors); `AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, `.cursorrules`,
`.windsurfrules`, `.clinerules`, `.github/copilot-instructions.md`, `.continue/` (other agents).
No path may contain `.git`, `.claude`, `.codex`, `.cursor`, `.mcp.json`, `.teagent`, `.envrc` or
`.vscode` at any depth. A file named `.env` or `.env.*`, at any depth, is hidden as if mounted
`hidden`, except names ending in `.example`, `.sample`, `.template` or `.dist`. Paths the host
withholds (`Os.withholding`) are hidden the same way, but for the paths it excepts under them;
while any are withheld, `--shell open` answers code 126.

A replay answers each call from the log at the journal's place among the boot layers, in log
order. The first call that differs from the log ends the replay; from there the session runs
live.

Nothing follows the `killed` events. A replay of a log that ends with them kills the session's job
at the same place again: at the first point after the last recorded event where the session
would deliver an event or wait on the model, the person or a tool.

## 4. The image

The image is the BLAKE2b-256 hash, in hex, of this JSON, written without spaces and with the
keys in this order:

```json
{"abi": 6,
 "offers": ["bash", "read", "write", "edit", "grep", "run", "fetch", "model", "person"],
 "mounts": [["path", "hidden"], ...],
 "reads": "anywhere" or ["/abs/path", ...],
 "net": ["host", ...],
 "boot": [{"budget": 200}, "journal", "policy"],
 "drivers": ["<Elm source of each offered driver>"],
 "skills": ["<Elm source of each skill>"],
 "seconds": 1800,
 "rules": ["<Elm source of each rules module>"],
 "handles": [{"name": "layer", "fs": "layers/x", "rights": ["read", "write"]},
             {"name": "project", "fs": ".", "rights": ["read"]},
             {"name": "sh", "shell": null, "rights": ["exec"]},
             {"name": "box", "machine": "/box", "rights": ["exec"]},
             {"name": "widget", "fs": "/widgets", "rights": ["read", "write"]},
             {"name": "model", "server": "model", "rights": ["call"]},
             {"name": "steer", "end": {"hosted": "steer", "protocol": "String", "side": "second"},
              "rights": ["receive", "send"]}],
 "roots": ["widgets"]}
```

`handles` keeps the order the OS grants them in, since that order numbers them. `roots` names the
roots the OS binds, in order; the directories they stand for are not part of the image, like the
project's.

`offers` follows the order above. `mounts`, `reads`, `net` and `skills` are sorted. The project's
own path is not part of the image, so the same OS has the same image on any machine.
`--replay` and `--resume` refuse a log whose image differs from the OS they would run. The image
of a log of version 2 is computed as version 2 did: `"abi": 2` and no `handles`; that of a log of
version 3 as version 3 did: `"abi": 3` and no `roots`.

## What needs a new version

A new version is needed for any change to the call table (a call added, removed or retyped, or
a class changed), to the JSON of values, calls or events, to the meaning of an event, or to how
the image is computed. The list of files other programs run is part of the
version too. A change to a driver's or a skill's source changes only the image.
`test/sessions/abi6.jsonl` is a session logged under version 6: a program receives its goal
through an end the host granted, copies the end with only `send`, passes the goal through a
channel of its own and sends its answer back. Every build of version 6 must replay it exactly.
`test/sessions/abi5.jsonl` (a program reads the project and asks `Model.judge` through the model
handle), `test/sessions/abi4.jsonl` (a spawned child writes a root through a handle, and the parent
merges it and searches the root), `abi3.jsonl` and `abi2.jsonl`, logged under versions 5, 4, 3 and
2, must replay exactly too. In version 6 `duplicate` became a call that returns a task, so a
program of an older log that copies a handle no longer compiles, and its replay leaves the log
at that program.

Before a program or the code for a hole runs, teagent looks at the calls it can reach. If it
can read the project (`read`, `grep`, `shell`), take in text from outside (a driver call, a
`hole`, `shell` when `--net` grants hosts) and send data out (`shell` when `--net` grants
hosts, or a driver call whose name is not written out), it runs only if the person says yes,
and the answer is logged as `exposed`.

While a program runs, the interpreter labels each value with where its content came from: a
file `read` returned, lines `grep` found, a command's output, a child's changes, a driver's
answer. Labels pass through every operation, and an `if` or `case` on a labelled value labels
what its branch returns. A call is performed with the labels of its arguments and of the
choices that led to it. An `Egress` call that carries labels of the project, or an
`Irreversible` one, asks the person; a refusal is the call's result and is logged as any other.
The model writes each program and each hole's code after
seeing what earlier calls of the session returned, so `main` runs labelled with the sources of
every call performed before it in the session. Labels are never logged: the interpreter
computes them again on replay.

Before teagent's own checks, every `read`, `write`, `edit`, `grep`, `shell` and driver call is
put to the person's rules (`Rules.decide` over the types of the `Policy` module), with its
labels and the session's earlier calls. `Deny` refuses the call, `Ask` asks the person first,
and `Allow` leaves it to teagent's checks.

Version 2 added the `Egress` class, the `held` and `exposed` events, the paths in `committed`,
hidden `.env` files, and `seconds` and `rules` in the image.

Version 3 added handles: the `Handle`, `Fs`, `Shell`, `Read`, `Write` and `Exec` types, the calls
`readIn`, `writeIn`, `editIn`, `grepIn` and `shellIn`, `duplicate`, the granted handles as values
of `Agent`, and `handles` in the image; and the `killed` event. Nothing else in the log changed:
a call through a handle is logged as the plain call it became. So a log of version 2 is a log of
version 3 with an older image. A build of version 3 replays it when the OS grants no handles and
its image, computed as version 2 did, matches; an OS that grants handles refuses it with "the log
speaks ABI 2, which has no handles". Any other version is refused with the versions this build
replays.

Version 4 added roots: paths `/name/...` in calls, results and events, and `roots` in the image.
A program sees nothing new. A build of version 4 replays a log of version 3 when the OS binds no
roots and its image, computed as version 3 did, matches; an OS that binds roots refuses it with
"the log speaks ABI 3, which has no roots".

Version 5 added servers: the `Server` and `Call` types, handles on the model server (`"server":
"model"` in `handles`), and the `Model` module whose `judge` takes such a handle, whose source is
among the image's `drivers` when the OS grants one. A call through it is logged as the
`model.judge` call it became. A build of version 5 replays a log of version 4 when the OS grants
no server handle and its image, computed as version 4 did, matches.

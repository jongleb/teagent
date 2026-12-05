# Long-lived programs

An agent's program runs once: `main : Task e a`. A long-lived program, such as a widget in an
IDE, keeps a model, draws a view of it, and changes it on messages, as an Elm program does. Its
effects are the same Agent tasks as an agent's, so they go through the same handler: budget,
journal, the person's rules, and the classes that decide when to ask.

## The program

```elm
module Counter exposing (main)

import Agent
import Live


main : Live.Program Model Msg (List View)
main =
    Live.program
        { init = ( { count = 0 }, Live.perform Loaded (Agent.succeed 40) )
        , update = update
        , view = view
        , subscriptions = \_ -> Live.listen "agents" Heard
        }
```

| Function | Type | What it does |
| --- | --- | --- |
| `Live.program` | `{ init, update, view, subscriptions } -> Live.Program model msg view` | the program; `view` returns any type the host knows how to draw |
| `Live.perform` | `(a -> msg) -> Task Never a -> Cmd msg` | runs a task and sends its value as a message |
| `Live.attempt` | `(Result e a -> msg) -> Task e a -> Cmd msg` | the same for a task that can fail |
| `Live.listen` | `String -> (Json.Decode.Value -> msg) -> Sub msg` | a message each time the host's source of that name changes |

`Cmd` and `Sub` are Elm's own, so `Cmd.none`, `Cmd.batch`, `Cmd.map` and their `Sub` twins work.
Write the type as `Live.Program`: with `import Live exposing (..)`, a bare `Program` is ambiguous
with Elm's.

## Rights

`Lang.compile_modules calls sources ~entries` compiles a program's modules against a call table, and
the table is the program's rights. `Lang.Calls.pure` has Agent's tasks and none of its tools, and no
driver; `Lang.Calls.plugging [ Device.Fetch ] Lang.Calls.pure` adds one. A module that imports a
driver the table does not have, or calls a tool it dropped, does not compile. `Live.powers` lists
what the compiled calls can do, `Reads`, `Sends`, `Changes` or `Asks` (`Person.ask`, with
`Device.Person` plugged), so a host can ask the person before it runs anything.

A program with `Device.Fetch` plugged reaches the network through `Fetch.get` and `Fetch.post`.
The host answers them with `Device.fetched ~hosts ~name argument`, which reaches only the hosts
listed (`api.example.org`, or `*.example.org` for every name under it), never follows a redirect,
and answers `NotGranted` for any other host before a byte goes out. In a manifest's ceiling,
`Handler.Ceiling.Hosts hosts` grants those two calls to those hosts alone, so a call elsewhere is
refused before the person is asked; the host passes the same list to both. What `fetch` answers
is text from outside (R-T142).

A host adds its own calls, such as actions through its integrations, with a module it writes:

```ocaml
Device.hosted ~name:"Slack" ~source
  ~calls:[ ("slack.post", Irreversible { question = "post to Slack"; declined }) ]
```

The source is an Elm module named `name` whose functions wrap `Elm.Kernel.Agent.call` with a
name written out, as `Fetch` does. `Device.hosted` refuses a module that uses any other kernel,
makes a call missing from `calls`, names a call that does not start with the module's name in
lower case (`slack.`), or takes the name of a module of teagent. The device plugs in like any
other (`Lang.Calls.plugging [ slack ]`), and no program can take its name. Its classes reach the
handler through `Handler.class_of [ slack ]`, which adds the argument to an irreversible call's
question, and `Live.powers ~devices:[ slack ]`. The host answers the calls with
`Handler.answering`.

## The host

| Call | What it does |
| --- | --- |
| `Interp.load ~budget:(Each n)` | every entry into the program gets `n` steps afresh |
| `Live.started program main` | runs `init`: the program and the tasks of its commands |
| `Live.drawn live` | the view of the model; `Wire.json` and `Wire.diff` send it |
| `Live.message live ~view path arguments` | the message the view holds at a `Wire` path, applied to the event's arguments when it is a function |
| `Live.updated live message` | runs `update`: the next program and the tasks of its commands |
| `Live.listening live` | the sources the model listens to, each with its task |

The host runs each task with `Handler.interpret`, through `Handler.booted` for the budget, the
journal and the rules; `Handler.answering` answers driver calls from a function. A task ends in one
message, which goes to `Live.updated`. A listen is a task around the call `listen.<source>`: the
host answers it with the source's data as `Value.V_json`, and runs it again each time that data
changes. Subscriptions depend on the model, so the host reads `Live.listening` again after each
update.

## Canvas

A view may hold a canvas (R-T174), built with the `Canvas` module every long-lived program can
import, as an ordinary value:

```elm
view model =
    Canvas.gl
        { width = 320
        , height = 240
        , vertex = "attribute vec2 position; uniform float time; void main() { … }"
        , fragment = "precision mediump float; void main() { … }"
        , meshes = [ { mode = Triangles, attributes = [ { name = "position", size = 2, data = [ 0, 0, 1, 0, 0, 1 ] } ] } ]
        , uniforms = [ ( "time", Time ) ]
        }
        |> Canvas.onPointer Pointed
```

`Canvas.draw { width, height } shapes` is the same for Canvas 2D: `Path` (segments, a fill, a
stroke), `Text` and `Image`. Shader source is a string and a mesh is a flat list of floats per
attribute.

The program is asked only for events. Frames run in the shell: a `Time` uniform is the seconds since the
canvas was first drawn, set by the shell on every frame, so an animation needs no `update`.
On the host, `Canvas.of_value` parses the canvas in a view into `Canvas.t`, refusing a mesh whose
attributes disagree on the vertex count, a part of a vertex, a size outside 1 to 4, a `mat4`
without 16 floats, a name that is not GLSL, a name used twice, an empty shader or a number that
is not finite. The shaders are checked as strictly as a compiled `WebGL.entity`, with Dartea's
`Dartea.Glsl`: each must parse (the error is the compiler's own `SHADER PROBLEM` report), the pair
must link (no attribute in the fragment shader, no varying in one shader alone, varyings and
uniforms of one type in both), and every mesh must give each attribute the program reads with its
type (size 1 to 4 is `float` to `vec4`) and the uniforms every one it reads (`Time` is a
`float`). `Canvas.to_json` is what the display channel carries and `Canvas.of_json` reads it
back unchanged. `pointer` is the `Wire` path from the canvas to its handler: the shell sends it
with `Canvas.pointer Down ~x ~y` as the argument, and `Live.message` turns it into the message.
Shaders and meshes are part of the view, so they count against the program's space (R-T141): a
view whose meshes outgrow it fails with `Too_large` before the host sees it.

## Servers of a scheme

A long-lived program can serve a scheme (`recipes:`, `scratch:`, later `s3:`) with the `Scheme`
module, as an ordinary value:

```elm
server : Scheme.Server Files Never
server =
    Scheme.server { scheme = "scratch", init = Dict.empty, answer = answer }


answer : Scheme.Request -> Files -> ( Scheme.Response, Files, Cmd Never )
```

A request names a path under the scheme, `""` for its root: `List folder`, `Read path`,
`Write path text` (the file's whole text) and `Remove path`. The answer is `Listing entries`
(each `{ name, kind = File | Folder, size }`), `Contents text`, `Done`, `Missing path`,
`Refused why` or `Wait`, the next model, and commands. `Scheme.Server` is built only with
`Scheme.server` or `Scheme.serverWith`, so it can grow fields without breaking a program that
serves one.

A server that needs the world to answer, such as one that shows an S3 bucket or a SQLite file as
a folder, is built with `Scheme.serverWith { scheme, init, answer, update }`. Its
`answer : Key -> Request -> model -> ( Response, model, Cmd msg )` gets the request's key, and
returns `Wait` with the tasks to run (`Live.attempt`, `Live.perform`), keeping the key in their
messages. `update : msg -> model -> ( List ( Key, Response ), model, Cmd msg )` gets each task's
result and answers any waiting requests by their keys, with more tasks if it needs them. Many
requests may wait at once, and their tasks run side by side, so the eight requests teagent sends
a folder at a time are not a queue; the model still sees one answer or update at a time. A
request still waiting when no task of the server is left running is refused, with what went wrong
in the tasks. A server built with `Scheme.server` has no update.

On the host, `Live.Server.started program server` reads the value; `Live.Server.answered server
~key request` gives the reply (`Answer response` or `Wait`), the server with its next model, and
the tasks, and `Live.Server.updated` gives the keyed responses instead of a reply. `Server.Program.started ~tasks:{ handler; process } program server job`
keeps that model between requests and runs the tasks with `handler`, which the host builds under
the manifest's ceiling and with its journal (`Handler.ceiled grants`, so a `fetch` to a host the
manifest does not list is refused before anything goes out), holding the handles of `process`.
Each request's steps, the tasks' included, are charged to the job (the program's own budget,
`Each n`, bounds one evaluation), and once the job ends the server answers `Refused`. A task that
fails, is held back or changes files gives no message, and a request it left waiting is refused
saying why: a server's tasks may read and fetch, not write. Without `~tasks`, a server that asks for tasks is refused.
`Os.serving name (fun ~caller:_ -> Server.Program.answered served) os` mounts it as the root
`/name` (R-T168): see `docs/micro-os.md`, "Served roots".

A host can also mount a server it writes itself, such as one that reaches a remote daemon over
ssh (R-T178). The OCaml protocol, `Scheme.request` and `Scheme.response`, has more than an Elm
server speaks: `Search { pattern; glob }` answered by `Found` lines, or by `Cut { found; why }`
when the server stopped early (R-T181), `Stat path` answered by `Stated version`,
`Commit [{ path; text }]`, which the server applies whole and answers `Done` or does not apply at
all (R-T180), `Contents { text; version }` with the version `Stat` would give, `Unsupported` for a
request a server does not answer, and `Unavailable why` when it cannot be reached now. An Elm
server answers `Search`, `Stat` and `Commit` with `Unsupported` and its contents carry no
version, so teagent walks, reads and writes it file by file instead; the keys of an ssh link stay in the host's closure.

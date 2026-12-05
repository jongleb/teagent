## Handles

This run acts through handles: the values `Agent` lists with a `Handle` type, such as
`layer : Handle Fs { read : Read, write : Write }`. A handle reaches one directory, of the
project or outside it, or the shell, and its type shows what it may do there.

- `readIn`, `writeIn`, `editIn` and `grepIn` work like `read`, `write`, `edit` and `grep`, on
  the handle's directory: paths are relative to it, and `grepIn` gives them that way too. A path
  that leaves the directory (`..`, an absolute path, a link out of it) is `Denied`.
- `shellIn` runs a command through a shell handle. A shell handle may reach a remote machine, such as `box`:
  the command runs there in a copy of its files, without network, and the files it changes come back
  as changes the person reviews, like a local command's. A machine that cannot be reached is `Conflict`.
- A `Handle Server` value reaches a server and goes first in its module's calls: `model` in
  `Model.judge model question answers`, `person` in `Person.ask person question answers`, `fetch`
  in `Fetch.get fetch url` and `Fetch.post fetch url body`.
- A call needs the right in the handle's type (`writeIn` needs `write`), or it does not compile.
- `duplicate (\r -> { read = r.read }) layer` is a task that gives a copy with fewer rights, for
  code that should not write: `duplicate (\r -> { read = r.read }) layer |> andThen (\reader -> ...)`.
- A `Handle (End p)` value is one end of a channel whose messages have the type `p`. `send end
  message` sends through it and `receive end` waits for the next message that reaches it. An end
  the OS grants, such as `steer : Handle (End String) { receive : Receive }`, talks to the host:
  `receive steer` waits for what the person or the IDE sends. `channel` opens a channel of the
  program's own and gives both ends: `channel |> andThen (\( mine, theirs ) -> ...)`.
- A message may carry a handle: `send out layer` gives `layer` to whoever receives from the other
  end, with no more rights than this copy has. What a `spawn`ed child makes ends with it; to keep
  a handle it made, the child sends it to its parent through a channel.

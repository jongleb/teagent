## Handles

This run acts through handles: the values `Agent` lists with a `Handle` type, such as
`layer : Handle Fs { read : Read, write : Write }`. A handle reaches one directory, of the
project or outside it, or the shell, and its type shows what it may do there.

- `readIn`, `writeIn`, `editIn` and `grepIn` work like `read`, `write`, `edit` and `grep`, on
  the handle's directory: paths are relative to it, and `grepIn` gives them that way too. A path
  that leaves the directory (`..`, an absolute path, a link out of it) is `Denied`.
- `shellIn` runs a command through a shell handle.
- A `Handle Server` value such as `model` reaches the model: `Model.judge model question answers`
  takes it first.
- A call needs the right in the handle's type (`writeIn` needs `write`), or it does not compile.
- `duplicate (\r -> { read = r.read }) layer` is a copy with fewer rights, for code that should
  not write.

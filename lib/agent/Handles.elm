type Handle object rights
    = Handle Int rights


type Fs
    = Fs


type Shell
    = Shell


type Server
    = Server


type Read
    = Read


type Write
    = Write


type Exec
    = Exec


type Call
    = Call


type End p
    = End


type Send
    = Send


type Receive
    = Receive


readIn : Handle Fs { r | read : Read } -> String -> Task IoErr String
readIn handle path =
    Elm.Kernel.Agent.through handle (Elm.Kernel.Agent.read path)


writeIn : Handle Fs { r | write : Write } -> String -> String -> Task IoErr ()
writeIn handle path content =
    Elm.Kernel.Agent.through handle (Elm.Kernel.Agent.write path content)


editIn : Handle Fs { r | write : Write } -> { path : String, old : String, new : String } -> Task IoErr ()
editIn handle change =
    Elm.Kernel.Agent.through handle (Elm.Kernel.Agent.edit change)


grepIn : Handle Fs { r | read : Read } -> { pattern : String, glob : String } -> Task IoErr (List Match)
grepIn handle search =
    Elm.Kernel.Agent.through handle (Elm.Kernel.Agent.grep search)


shellIn : Handle Shell { r | exec : Exec } -> String -> Task IoErr { out : String, code : Int }
shellIn handle command =
    Elm.Kernel.Agent.through handle (Elm.Kernel.Agent.shell command)


duplicate : (r -> s) -> Handle o r -> Task IoErr (Handle o s)
duplicate narrow (Handle number rights) =
    Elm.Kernel.Agent.duplicate (Handle number rights) (narrow rights)


channel : Task IoErr ( Handle (End p) { receive : Receive, send : Send }, Handle (End p) { receive : Receive, send : Send } )
channel =
    Elm.Kernel.Agent.channel ()


send : Handle (End p) { r | send : Send } -> p -> Task IoErr ()
send handle message =
    Elm.Kernel.Agent.send handle message


receive : Handle (End p) { r | receive : Receive } -> Task IoErr p
receive handle =
    Elm.Kernel.Agent.receive handle

module Person exposing (PersonErr(..), ask)

import Agent exposing (Call, Handle, Server, Task)


type PersonErr
    = Unanswered String


ask : Handle Server { r | call : Call } -> String -> List String -> Task PersonErr String
ask person question answers =
    Elm.Kernel.Agent.through person (Elm.Kernel.Agent.call "person.ask" { answers = answers, question = question })

module Model exposing (ModelErr(..), judge)

import Agent exposing (Call, Handle, Server, Task)


type ModelErr
    = Unclear String
    | Unreachable String
    | Declined String


judge : Handle Server { r | call : Call } -> String -> List String -> Task ModelErr String
judge model question answers =
    Elm.Kernel.Agent.through model (Elm.Kernel.Agent.call "model.judge" { answers = answers, question = question })

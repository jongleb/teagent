module Fetch exposing (Response, FetchErr(..), get, post)

import Agent exposing (Call, Handle, Server, Task)


type alias Response =
    { status : Int, body : String }


type FetchErr
    = NotGranted String
    | Unreachable String
    | Declined String


get : Handle Server { r | call : Call } -> String -> Task FetchErr Response
get fetch url =
    Elm.Kernel.Agent.through fetch (Elm.Kernel.Agent.call "fetch.get" url)


post : Handle Server { r | call : Call } -> String -> String -> Task FetchErr Response
post fetch url body =
    Elm.Kernel.Agent.through fetch (Elm.Kernel.Agent.call "fetch.post" { url = url, body = body })

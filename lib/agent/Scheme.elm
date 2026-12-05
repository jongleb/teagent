module Scheme exposing
    ( Entry
    , Kind(..)
    , Request(..)
    , Response(..)
    , Server
    , server
    , serverWith
    )


type Request
    = List String
    | Read String
    | Write String String
    | Remove String


type Response
    = Listing (List Entry)
    | Contents String
    | Done
    | Missing String
    | Refused String
    | Wait


type Kind
    = File
    | Folder


type alias Entry =
    { name : String, kind : Kind, size : Int }


type Server model msg
    = Server
        { scheme : String
        , init : model
        , answer : Request -> model -> ( Response, model, Cmd msg )
        , update : msg -> model -> ( Response, model, Cmd msg )
        }


server :
    { scheme : String
    , init : model
    , answer : Request -> model -> ( Response, model, Cmd msg )
    }
    -> Server model msg
server served =
    Server
        { scheme = served.scheme
        , init = served.init
        , answer = served.answer
        , update = \_ model -> ( Refused "this server has no update for the result of a task", model, Cmd.none )
        }


serverWith :
    { scheme : String
    , init : model
    , answer : Request -> model -> ( Response, model, Cmd msg )
    , update : msg -> model -> ( Response, model, Cmd msg )
    }
    -> Server model msg
serverWith served =
    Server { scheme = served.scheme, init = served.init, answer = served.answer, update = served.update }

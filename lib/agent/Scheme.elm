module Scheme exposing
    ( Entry
    , Kind(..)
    , Request(..)
    , Response(..)
    , Server
    , server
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
        }


server :
    { scheme : String
    , init : model
    , answer : Request -> model -> ( Response, model, Cmd msg )
    }
    -> Server model msg
server served =
    Server { scheme = served.scheme, init = served.init, answer = served.answer }

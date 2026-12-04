module Canvas exposing
    ( Attribute
    , Canvas
    , Color
    , Mesh
    , Mode(..)
    , Pointer
    , Press(..)
    , Segment(..)
    , Shape(..)
    , Uniform(..)
    , draw
    , gl
    , onPointer
    )


type Canvas msg
    = Gl
        { width : Int
        , height : Int
        , vertex : String
        , fragment : String
        , meshes : List Mesh
        , uniforms : List ( String, Uniform )
        , pointer : Maybe (Pointer -> msg)
        }
    | Draw
        { width : Int
        , height : Int
        , shapes : List Shape
        , pointer : Maybe (Pointer -> msg)
        }


type Mode
    = Triangles
    | TriangleStrip
    | TriangleFan
    | Lines
    | LineStrip
    | Points


type alias Attribute =
    { name : String, size : Int, data : List Float }


type alias Mesh =
    { mode : Mode, attributes : List Attribute }


type Uniform
    = Float Float
    | Vec2 Float Float
    | Vec3 Float Float Float
    | Vec4 Float Float Float Float
    | Mat4 (List Float)
    | Time


type alias Color =
    { red : Float, green : Float, blue : Float, alpha : Float }


type Segment
    = MoveTo Float Float
    | LineTo Float Float
    | QuadTo Float Float Float Float
    | CubicTo Float Float Float Float Float Float
    | Arc { x : Float, y : Float, radius : Float, from : Float, to : Float }
    | Close


type Shape
    = Path { segments : List Segment, fill : Maybe Color, stroke : Maybe { color : Color, width : Float } }
    | Text { x : Float, y : Float, text : String, size : Float, color : Color }
    | Image { x : Float, y : Float, width : Float, height : Float, source : String }


type Press
    = Down
    | Up
    | Move


type alias Pointer =
    { press : Press, x : Float, y : Float }


gl :
    { width : Int
    , height : Int
    , vertex : String
    , fragment : String
    , meshes : List Mesh
    , uniforms : List ( String, Uniform )
    }
    -> Canvas msg
gl drawn =
    Gl
        { width = drawn.width
        , height = drawn.height
        , vertex = drawn.vertex
        , fragment = drawn.fragment
        , meshes = drawn.meshes
        , uniforms = drawn.uniforms
        , pointer = Nothing
        }


draw : { width : Int, height : Int } -> List Shape -> Canvas msg
draw size shapes =
    Draw { width = size.width, height = size.height, shapes = shapes, pointer = Nothing }


onPointer : (Pointer -> msg) -> Canvas msg -> Canvas msg
onPointer toMsg canvas =
    case canvas of
        Gl drawn ->
            Gl { drawn | pointer = Just toMsg }

        Draw drawn ->
            Draw { drawn | pointer = Just toMsg }


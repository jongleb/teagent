type mode = Triangles | Triangle_strip | Triangle_fan | Lines | Line_strip | Points
type attribute = { name : string; size : int; data : float array }
type mesh = { mode : mode; vertices : int; attributes : attribute list }

type uniform =
  | Float of float
  | Vec2 of float * float
  | Vec3 of float * float * float
  | Vec4 of float * float * float * float
  | Mat4 of float array
  | Time

type color = { red : float; green : float; blue : float; alpha : float }

type segment =
  | Move_to of float * float
  | Line_to of float * float
  | Quad_to of float * float * float * float
  | Cubic_to of float * float * float * float * float * float
  | Arc of { x : float; y : float; radius : float; from : float; to_ : float }
  | Close

type shape =
  | Path of { segments : segment list; fill : color option; stroke : (color * float) option }
  | Text of { x : float; y : float; text : string; size : float; color : color }
  | Image of { x : float; y : float; width : float; height : float; source : string }

type picture =
  | Gl of { vertex : string; fragment : string; meshes : mesh list; uniforms : (string * uniform) list }
  | Drawn of shape list

type t = { width : int; height : int; picture : picture; pointer : Wire.step list option }
type press = Down | Up | Move

let modes =
  [
    ("triangles", Triangles);
    ("triangleStrip", Triangle_strip);
    ("triangleFan", Triangle_fan);
    ("lines", Lines);
    ("lineStrip", Line_strip);
    ("points", Points);
  ]

let all parse items =
  List.fold_right
    (fun item parsed -> Result.bind parsed (fun parsed -> Result.map (fun item -> item :: parsed) (parse item)))
    items (Ok [])

let finite number =
  match Float.is_finite number with true -> Ok number | false -> Error "a number that is not finite"

let named what name =
  match
    ( String.length name > 0,
      String.for_all (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false) name,
      name.[0] )
  with
  | true, true, ('a' .. 'z' | 'A' .. 'Z' | '_') -> Ok name
  | _ -> Error (Printf.sprintf "%s %S is not a GLSL name" what name)
  | exception Invalid_argument _ -> Error (what ^ " has no name")

let once what names =
  match List.length (List.sort_uniq String.compare names) = List.length names with
  | true -> Ok names
  | false -> Error ("two " ^ what ^ "s share a name")

let sized width height =
  match (width, height) with
  | width, height when width >= 1 && width <= 16384 && height >= 1 && height <= 16384 -> Ok (width, height)
  | _ -> Error (Printf.sprintf "a canvas of %d by %d: each side is from 1 to 16384" width height)

let meshed mode attributes =
  match attributes with
  | [] -> Error "a mesh without attributes"
  | first :: _ ->
      Result.bind (once "attribute" (List.map (fun attribute -> attribute.name) attributes)) (fun _ ->
          let vertices = Array.length first.data / first.size in
          match List.for_all (fun attribute -> Array.length attribute.data = vertices * attribute.size) attributes with
          | true -> Ok { mode; vertices; attributes }
          | false -> Error "the attributes of a mesh hold different numbers of vertices")

let attributed name size data =
  Result.bind (named "an attribute" name) (fun name ->
      match (size >= 1 && size <= 4, Array.length data mod max size 1) with
      | true, 0 -> Ok { name; size; data }
      | true, _ -> Error (Printf.sprintf "the attribute %s holds a part of a vertex" name)
      | false, _ -> Error (Printf.sprintf "the attribute %s has %d floats a vertex, not 1 to 4" name size))

let uniformed name uniform =
  Result.bind (named "a uniform" name) (fun name ->
      match uniform with
      | Mat4 values when Array.length values <> 16 -> Error ("the uniform " ^ name ^ " is a mat4 without 16 floats")
      | Float _ | Vec2 _ | Vec3 _ | Vec4 _ | Mat4 _ | Time -> Ok (name, uniform))

let pictured picture =
  match picture with
  | Gl { vertex = ""; _ } | Gl { fragment = ""; _ } -> Error "a shader with no source"
  | Gl { vertex; fragment; meshes; uniforms } ->
      let linked =
        Result.bind (Dartea.Glsl.parse ~file:"vertex" vertex) (fun vertex ->
            Result.bind (Dartea.Glsl.parse ~file:"fragment" fragment) (fun fragment ->
                Result.map_error
                  (fun mismatches -> String.concat "\n" (List.map Dartea.Glsl.mismatch_text mismatches))
                  (Dartea.Glsl.link ~vertex ~fragment)))
      in
      let given =
        List.map
          (fun (name, uniform) ->
            ( name,
              match uniform with
              | Float _ | Time -> Data.Shader.Float
              | Vec2 _ -> Vec2
              | Vec3 _ -> Vec3
              | Vec4 _ -> Vec4
              | Mat4 _ -> Mat4 ))
          uniforms
      in
      Result.bind (once "uniform" (List.map fst uniforms)) (fun _ ->
          Result.bind linked (fun program ->
              Result.map
                (fun _ -> picture)
                (all
                   (fun mesh ->
                     Result.map_error
                       (fun gaps -> String.concat "\n" (List.map Dartea.Glsl.gap_text gaps))
                       (Dartea.Glsl.entity program
                          ~attributes:
                            (List.map
                               (fun attribute ->
                                 ( attribute.name,
                                   match attribute.size with
                                   | 1 -> Data.Shader.Float
                                   | 2 -> Vec2
                                   | 3 -> Vec3
                                   | _ -> Vec4 ))
                               mesh.attributes)
                          ~uniforms:given))
                   meshes)))
  | Drawn _ -> Ok picture

let of_value value =
  let rec plain (value : Value.t) = match value with V_labelled { value; _ } -> plain value | _ -> value in
  let number value =
    match plain value with V_number number -> finite number | _ -> Error "a number where the canvas has none"
  in
  let whole value =
    Result.bind (number value) (fun number ->
        match Float.is_integer number && Float.abs number < 1e9 with
        | true -> Ok (Float.to_int number)
        | false -> Error "a fraction where the canvas needs a whole number")
  in
  let text value = match plain value with V_string text -> Ok text | _ -> Error "text where the canvas has none" in
  let listed value = match plain value with V_list items -> Ok items | _ -> Error "a list where the canvas has none" in
  let fields value = match plain value with V_record fields -> Ok fields | _ -> Error "a record where the canvas has none" in
  let field name fields =
    Option.fold ~none:(Error ("no field " ^ name)) ~some:Result.ok (List.assoc_opt name fields)
  in
  let constructor value =
    match plain value with
    | V_constr { constructor = { name; _ }; arguments } -> Ok (name, arguments)
    | _ -> Error "a constructor where the canvas has none"
  in
  let maybe parse value =
    Result.bind (constructor value) (function
      | "Nothing", [] -> Ok None
      | "Just", [ held ] -> Result.map Option.some (parse held)
      | _ -> Error "a Maybe where the canvas has none")
  in
  let color value =
    Result.bind (fields value) (fun fields ->
        Result.bind (Result.bind (field "red" fields) number) (fun red ->
            Result.bind (Result.bind (field "green" fields) number) (fun green ->
                Result.bind (Result.bind (field "blue" fields) number) (fun blue ->
                    Result.map (fun alpha -> { red; green; blue; alpha }) (Result.bind (field "alpha" fields) number)))))
  in
  let numbers count arguments =
    match List.length arguments = count with
    | true -> all number arguments
    | false -> Error "a constructor with the wrong number of floats"
  in
  let segment value =
    Result.bind (constructor value) (fun (name, arguments) ->
        match (name, arguments) with
        | "Arc", [ arc ] ->
            Result.bind (fields arc) (fun fields ->
                Result.bind
                  (all (fun name -> Result.bind (field name fields) number) [ "x"; "y"; "radius"; "from"; "to" ])
                  (function
                    | [ x; y; radius; from; to_ ] -> Ok (Arc { x; y; radius; from; to_ })
                    | _ -> Error "an arc without its place"))
        | "Close", [] -> Ok Close
        | ("MoveTo" | "LineTo"), _ ->
            Result.bind (numbers 2 arguments) (function
              | [ x; y ] -> Ok (match name with "MoveTo" -> Move_to (x, y) | _ -> Line_to (x, y))
              | _ -> Error "a segment without its point")
        | "QuadTo", _ ->
            Result.bind (numbers 4 arguments) (function
              | [ cx; cy; x; y ] -> Ok (Quad_to (cx, cy, x, y))
              | _ -> Error "a curve without its points")
        | "CubicTo", _ ->
            Result.bind (numbers 6 arguments) (function
              | [ ax; ay; bx; by; x; y ] -> Ok (Cubic_to (ax, ay, bx, by, x, y))
              | _ -> Error "a curve without its points")
        | _ -> Error ("an unknown segment " ^ name))
  in
  let shape value =
    Result.bind (constructor value) (fun (name, arguments) ->
        match (name, arguments) with
        | "Path", [ path ] ->
            Result.bind (fields path) (fun drawn ->
                Result.bind (Result.bind (field "segments" drawn) (fun segments -> Result.bind (listed segments) (all segment)))
                  (fun segments ->
                    Result.bind (Result.bind (field "fill" drawn) (maybe color)) (fun fill ->
                        Result.map
                          (fun stroke -> Path { segments; fill; stroke })
                          (Result.bind (field "stroke" drawn)
                             (maybe (fun stroke ->
                                  Result.bind (fields stroke) (fun stroke ->
                                      Result.bind (Result.bind (field "color" stroke) color) (fun color ->
                                          Result.map (fun width -> (color, width)) (Result.bind (field "width" stroke) number)))))))))
        | "Text", [ shown ] ->
            Result.bind (fields shown) (fun fields ->
                Result.bind (all (fun name -> Result.bind (field name fields) number) [ "x"; "y"; "size" ]) (function
                  | [ x; y; size ] ->
                      Result.bind (Result.bind (field "text" fields) text) (fun text ->
                          Result.map (fun color -> Text { x; y; text; size; color }) (Result.bind (field "color" fields) color))
                  | _ -> Error "a text without its place"))
        | "Image", [ shown ] ->
            Result.bind (fields shown) (fun fields ->
                Result.bind (all (fun name -> Result.bind (field name fields) number) [ "x"; "y"; "width"; "height" ])
                  (function
                    | [ x; y; width; height ] ->
                        Result.map (fun source -> Image { x; y; width; height; source }) (Result.bind (field "source" fields) text)
                    | _ -> Error "an image without its place"))
        | _ -> Error ("an unknown shape " ^ name))
  in
  let uniform value =
    Result.bind (constructor value) (fun (name, arguments) ->
        match (name, arguments) with
        | "Time", [] -> Ok Time
        | "Mat4", [ values ] -> Result.map (fun values -> Mat4 (Array.of_list values)) (Result.bind (listed values) (all number))
        | "Float", _ -> Result.bind (numbers 1 arguments) (function [ a ] -> Ok (Float a) | _ -> Error "a float without its value")
        | "Vec2", _ -> Result.bind (numbers 2 arguments) (function [ a; b ] -> Ok (Vec2 (a, b)) | _ -> Error "a short vec2")
        | "Vec3", _ ->
            Result.bind (numbers 3 arguments) (function [ a; b; c ] -> Ok (Vec3 (a, b, c)) | _ -> Error "a short vec3")
        | "Vec4", _ ->
            Result.bind (numbers 4 arguments) (function
              | [ a; b; c; d ] -> Ok (Vec4 (a, b, c, d))
              | _ -> Error "a short vec4")
        | _ -> Error ("an unknown uniform " ^ name))
  in
  let mesh value =
    Result.bind (fields value) (fun described ->
        Result.bind
          (Result.bind (Result.bind (field "mode" described) constructor) (fun (name, _) ->
               Option.fold ~none:(Error ("an unknown mode " ^ name)) ~some:Result.ok
                 (List.find_map
                    (fun (written, mode) ->
                      match String.equal (String.capitalize_ascii written) name with true -> Some mode | false -> None)
                    modes)))
          (fun mode ->
            Result.bind
              (Result.bind (Result.bind (field "attributes" described) listed)
                 (all (fun attribute ->
                      Result.bind (fields attribute) (fun held ->
                          Result.bind (Result.bind (field "name" held) text) (fun name ->
                              Result.bind (Result.bind (field "size" held) whole) (fun size ->
                                  Result.bind
                                    (Result.bind (Result.bind (field "data" held) listed) (all number))
                                    (fun data -> attributed name size (Array.of_list data))))))))
              (meshed mode)))
  in
  let canvas name fields =
    Result.bind (Result.bind (field "width" fields) whole) (fun width ->
        Result.bind (Result.bind (field "height" fields) whole) (fun height ->
            Result.bind (sized width height) (fun (width, height) ->
                Result.bind
                  (Result.bind (field "pointer" fields)
                     (maybe (fun handler ->
                          match plain handler with
                          | V_closure _ -> Ok [ Wire.Index 1; Key "pointer"; Index 1 ]
                          | _ -> Error "a pointer handler that is not a function")))
                  (fun pointer ->
                    Result.bind
                      (match name with
                      | "Gl" ->
                          Result.bind (Result.bind (field "vertex" fields) text) (fun vertex ->
                              Result.bind (Result.bind (field "fragment" fields) text) (fun fragment ->
                                  Result.bind (Result.bind (Result.bind (field "meshes" fields) listed) (all mesh)) (fun meshes ->
                                      Result.map
                                        (fun uniforms -> Gl { vertex; fragment; meshes; uniforms })
                                        (Result.bind (Result.bind (field "uniforms" fields) listed)
                                           (all (fun pair ->
                                                match plain pair with
                                                | V_tuple [ name; value ] ->
                                                    Result.bind (text name) (fun name ->
                                                        Result.bind (uniform value) (uniformed name))
                                                | _ -> Error "a uniform that is not a pair"))))))
                      | _ ->
                          Result.map
                            (fun shapes -> Drawn shapes)
                            (Result.bind (Result.bind (field "shapes" fields) listed) (all shape)))
                      (fun picture -> Result.map (fun picture -> { width; height; picture; pointer }) (pictured picture))))))
  in
  Result.bind (constructor value) (function
    | (("Gl" | "Draw") as name), [ record ] -> Result.bind (fields record) (canvas name)
    | name, _ -> Error ("a view holds " ^ name ^ " where a canvas belongs"))

let to_json canvas =
  let floats values = `List (List.map (fun value -> `Float value) values) in
  let color { red; green; blue; alpha } = floats [ red; green; blue; alpha ] in
  `Assoc
    [
      ("width", `Int canvas.width);
      ("height", `Int canvas.height);
      ( "pointer",
        Option.fold ~none:`Null
          ~some:(fun steps ->
            `List (List.map (function Wire.Index index -> `Int index | Key key -> `String key) steps))
          canvas.pointer );
      ( "picture",
        match canvas.picture with
        | Gl { vertex; fragment; meshes; uniforms } ->
            `Assoc
              [
                ("vertex", `String vertex);
                ("fragment", `String fragment);
                ( "meshes",
                  `List
                    (List.map
                       (fun mesh ->
                         `Assoc
                           [
                             ("mode", `String (fst (List.find (fun (_, mode) -> mode = mesh.mode) modes)));
                             ("vertices", `Int mesh.vertices);
                             ( "attributes",
                               `List
                                 (List.map
                                    (fun attribute ->
                                      `Assoc
                                        [
                                          ("name", `String attribute.name);
                                          ("size", `Int attribute.size);
                                          ("data", floats (Array.to_list attribute.data));
                                        ])
                                    mesh.attributes) );
                           ])
                       meshes) );
                ( "uniforms",
                  `List
                    (List.map
                       (fun (name, uniform) ->
                         let kind, values =
                           match uniform with
                           | Float a -> ("float", [ a ])
                           | Vec2 (a, b) -> ("vec2", [ a; b ])
                           | Vec3 (a, b, c) -> ("vec3", [ a; b; c ])
                           | Vec4 (a, b, c, d) -> ("vec4", [ a; b; c; d ])
                           | Mat4 values -> ("mat4", Array.to_list values)
                           | Time -> ("time", [])
                         in
                         `Assoc [ ("name", `String name); ("kind", `String kind); ("values", floats values) ])
                       uniforms) );
              ]
        | Drawn shapes ->
            `Assoc
              [
                ( "shapes",
                  `List
                    (List.map
                       (function
                         | Path { segments; fill; stroke } ->
                             `Assoc
                               [
                                 ( "path",
                                   `List
                                     (List.map
                                        (function
                                          | Move_to (x, y) -> `List (`String "move" :: [ `Float x; `Float y ])
                                          | Line_to (x, y) -> `List (`String "line" :: [ `Float x; `Float y ])
                                          | Quad_to (cx, cy, x, y) ->
                                              `List (`String "quad" :: List.map (fun value -> `Float value) [ cx; cy; x; y ])
                                          | Cubic_to (ax, ay, bx, by, x, y) ->
                                              `List
                                                (`String "cubic"
                                                :: List.map (fun value -> `Float value) [ ax; ay; bx; by; x; y ])
                                          | Arc { x; y; radius; from; to_ } ->
                                              `List
                                                (`String "arc" :: List.map (fun value -> `Float value) [ x; y; radius; from; to_ ])
                                          | Close -> `List [ `String "close" ])
                                        segments) );
                                 ("fill", Option.fold ~none:`Null ~some:color fill);
                                 ( "stroke",
                                   Option.fold ~none:`Null
                                     ~some:(fun (shade, width) -> `Assoc [ ("color", color shade); ("width", `Float width) ])
                                     stroke );
                               ]
                         | Text { x; y; text; size; color = shade } ->
                             `Assoc
                               [
                                 ( "text",
                                   `Assoc
                                     [
                                       ("x", `Float x);
                                       ("y", `Float y);
                                       ("text", `String text);
                                       ("size", `Float size);
                                       ("color", color shade);
                                     ] );
                               ]
                         | Image { x; y; width; height; source } ->
                             `Assoc
                               [
                                 ( "image",
                                   `Assoc
                                     [
                                       ("x", `Float x);
                                       ("y", `Float y);
                                       ("width", `Float width);
                                       ("height", `Float height);
                                       ("source", `String source);
                                     ] );
                               ])
                       shapes) );
              ] );
    ]

let of_json json =
  let number : Yojson.Safe.t -> (float, string) result = function
    | `Float value -> finite value
    | `Int value -> Ok (Float.of_int value)
    | _ -> Error "a number where the canvas has none"
  in
  let whole : Yojson.Safe.t -> (int, string) result = function
    | `Int value -> Ok value
    | _ -> Error "a whole number where the canvas has none"
  in
  let text : Yojson.Safe.t -> (string, string) result = function
    | `String text -> Ok text
    | _ -> Error "text where the canvas has none"
  in
  let listed : Yojson.Safe.t -> (Yojson.Safe.t list, string) result = function
    | `List items -> Ok items
    | _ -> Error "a list where the canvas has none"
  in
  let field name : Yojson.Safe.t -> (Yojson.Safe.t, string) result = function
    | `Assoc fields -> Option.fold ~none:(Error ("no member " ^ name)) ~some:Result.ok (List.assoc_opt name fields)
    | _ -> Error "an object where the canvas has none"
  in
  let at name json parse = Result.bind (field name json) parse in
  let nullable parse (json : Yojson.Safe.t) =
    match json with `Null -> Ok None | json -> Result.map Option.some (parse json)
  in
  let color json =
    Result.bind (Result.bind (listed json) (all number)) (function
      | [ red; green; blue; alpha ] -> Ok { red; green; blue; alpha }
      | _ -> Error "a color without four floats")
  in
  let segment json =
    Result.bind (listed json) (function
      | `String kind :: values -> (
          Result.bind (all number values) (fun values ->
              match (kind, values) with
              | "move", [ x; y ] -> Ok (Move_to (x, y))
              | "line", [ x; y ] -> Ok (Line_to (x, y))
              | "quad", [ cx; cy; x; y ] -> Ok (Quad_to (cx, cy, x, y))
              | "cubic", [ ax; ay; bx; by; x; y ] -> Ok (Cubic_to (ax, ay, bx, by, x, y))
              | "arc", [ x; y; radius; from; to_ ] -> Ok (Arc { x; y; radius; from; to_ })
              | "close", [] -> Ok Close
              | _ -> Error ("a malformed segment " ^ kind)))
      | _ -> Error "a segment without its kind")
  in
  let shape : Yojson.Safe.t -> (shape, string) result = function
    | `Assoc [ ("path", segments); ("fill", fill); ("stroke", stroke) ] ->
        Result.bind (Result.bind (listed segments) (all segment)) (fun segments ->
            Result.bind (nullable color fill) (fun fill ->
                Result.map
                  (fun stroke -> Path { segments; fill; stroke })
                  (nullable
                     (fun stroke ->
                       Result.bind (at "color" stroke color) (fun shade ->
                           Result.map (fun width -> (shade, width)) (at "width" stroke number)))
                     stroke)))
    | `Assoc [ ("text", shown) ] ->
        Result.bind (all (fun name -> at name shown number) [ "x"; "y"; "size" ]) (function
          | [ x; y; size ] ->
              Result.bind (at "text" shown text) (fun text ->
                  Result.map (fun color -> Text { x; y; text; size; color }) (at "color" shown color))
          | _ -> Error "a text without its place")
    | `Assoc [ ("image", shown) ] ->
        Result.bind (all (fun name -> at name shown number) [ "x"; "y"; "width"; "height" ]) (function
          | [ x; y; width; height ] -> Result.map (fun source -> Image { x; y; width; height; source }) (at "source" shown text)
          | _ -> Error "an image without its place")
    | _ -> Error "an unknown shape"
  in
  let mesh json =
    Result.bind
      (at "mode" json (fun mode ->
           Result.bind (text mode) (fun mode ->
               Option.fold ~none:(Error ("an unknown mode " ^ mode)) ~some:Result.ok (List.assoc_opt mode modes))))
      (fun mode ->
        Result.bind
          (at "attributes" json (fun attributes ->
               Result.bind (listed attributes)
                 (all (fun attribute ->
                      Result.bind (at "name" attribute text) (fun name ->
                          Result.bind (at "size" attribute whole) (fun size ->
                              Result.bind (at "data" attribute (fun data -> Result.bind (listed data) (all number)))
                                (fun data -> attributed name size (Array.of_list data))))))))
          (meshed mode))
  in
  let uniform json =
    Result.bind (at "name" json text) (fun name ->
        Result.bind (at "values" json (fun values -> Result.bind (listed values) (all number))) (fun values ->
            Result.bind
              (Result.bind (at "kind" json text) (fun kind ->
                   match (kind, values) with
                   | "float", [ a ] -> Ok (Float a)
                   | "vec2", [ a; b ] -> Ok (Vec2 (a, b))
                   | "vec3", [ a; b; c ] -> Ok (Vec3 (a, b, c))
                   | "vec4", [ a; b; c; d ] -> Ok (Vec4 (a, b, c, d))
                   | "mat4", values -> Ok (Mat4 (Array.of_list values))
                   | "time", [] -> Ok Time
                   | _ -> Error ("a malformed uniform " ^ name)))
              (uniformed name)))
  in
  Result.bind (at "width" json whole) (fun width ->
      Result.bind (at "height" json whole) (fun height ->
          Result.bind (sized width height) (fun (width, height) ->
              Result.bind
                (at "pointer" json
                   (nullable (fun steps ->
                        Result.bind (listed steps)
                          (all (function
                            | `Int index -> Ok (Wire.Index index)
                            | `String key -> Ok (Wire.Key key)
                            | _ -> Error "a malformed step")))))
                (fun pointer ->
                  Result.bind
                    (at "picture" json (fun picture ->
                         match picture with
                         | `Assoc [ ("shapes", shapes) ] ->
                             Result.map (fun shapes -> Drawn shapes) (Result.bind (listed shapes) (all shape))
                         | _ ->
                             Result.bind (at "vertex" picture text) (fun vertex ->
                                 Result.bind (at "fragment" picture text) (fun fragment ->
                                     Result.bind (at "meshes" picture (fun meshes -> Result.bind (listed meshes) (all mesh)))
                                       (fun meshes ->
                                         Result.map
                                           (fun uniforms -> Gl { vertex; fragment; meshes; uniforms })
                                           (at "uniforms" picture (fun uniforms -> Result.bind (listed uniforms) (all uniform))))))))
                    (fun picture -> Result.map (fun picture -> { width; height; picture; pointer }) (pictured picture))))))

let pointer press ~x ~y : Value.t =
  V_record
    [
      ( "press",
        V_constr
          {
            constructor = { module_name = "Canvas"; name = (match press with Down -> "Down" | Up -> "Up" | Move -> "Move") };
            arguments = [];
          } );
      ("x", V_number x);
      ("y", V_number y);
    ]

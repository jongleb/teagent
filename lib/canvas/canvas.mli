(** How a mesh's vertices join. *)
type mode = Triangles | Triangle_strip | Triangle_fan | Lines | Line_strip | Points

(** One attribute of a mesh: [size] floats for each vertex, [data] holding them in order. *)
type attribute = private { name : string; size : int; data : float array }

(** Attributes that agree on how many vertices there are. *)
type mesh = private { mode : mode; vertices : int; attributes : attribute list }

(** A value a shader reads, the same for every vertex. *)
type uniform =
  | Float of float
  | Vec2 of float * float
  | Vec3 of float * float * float
  | Vec4 of float * float * float * float
  | Mat4 of float array  (** Sixteen floats, column by column. *)
  | Time  (** The seconds since the canvas was first drawn; the shell sets it on every frame. *)

type color = { red : float; green : float; blue : float; alpha : float }

(** One piece of a path. *)
type segment =
  | Move_to of float * float
  | Line_to of float * float
  | Quad_to of float * float * float * float
  | Cubic_to of float * float * float * float * float * float
  | Arc of { x : float; y : float; radius : float; from : float; to_ : float }
  | Close

(** One thing drawn in 2D, in order. *)
type shape =
  | Path of { segments : segment list; fill : color option; stroke : (color * float) option }
  | Text of { x : float; y : float; text : string; size : float; color : color }
  | Image of { x : float; y : float; width : float; height : float; source : string }

(** What a canvas draws. *)
type picture =
  | Gl of { vertex : string; fragment : string; meshes : mesh list; uniforms : (string * uniform) list }
      (** WebGL: the shaders' GLSL, and what they read. *)
  | Drawn of shape list  (** Canvas 2D. *)

(** A canvas in a view; [pointer] is where its pointer handler sits, from the canvas down. *)
type t = private { width : int; height : int; picture : picture; pointer : Wire.step list option }

(** What the pointer did, as a program's [Pointer] gets it. *)
type press = Down | Up | Move

val of_value : Value.t -> (t, string) result
val to_json : t -> Yojson.Safe.t
val of_json : Yojson.Safe.t -> (t, string) result
val pointer : press -> x:float -> y:float -> Value.t

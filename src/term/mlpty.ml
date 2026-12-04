(* PTY: one child shell per terminal, nonblocking master fd. *)

external spawn : shell:string -> cols:int -> rows:int -> int * int = "mlpty_spawn"
external read : int -> int -> string = "mlpty_read"
external write_from : int -> bytes -> int -> int = "mlpty_write_from"
external write : int -> bytes -> int = "mlpty_write"
external resize : int -> cols:int -> rows:int -> unit = "mlpty_resize"
external child_status : int -> int = "mlpty_child_status"
external close : int -> unit = "mlpty_close"

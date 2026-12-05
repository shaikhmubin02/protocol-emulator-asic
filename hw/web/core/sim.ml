(* One engine of the reference model, run for a number of cycles from a program, a fabric
   configuration, the CRC settings, the words the host writes and the input pins; the result is
   every pin in every cycle and every word the engine pushed to the host. The playground and its
   native check both run this, so they run the same code. *)
open! Core

type inputs =
  | Fixed of int (* the ui pins, all the time *)
  | Loopback of int (* the same, but uo pin 0 wired to ui pin 3, one cycle later *)
  | Random of int (* ui pins from a 32-bit xorshift with this seed, new every 7 cycles *)

type result =
  { uo : int array
  ; uio : int array (* what each uio pad shows: the engine's output, or 1 (a pull-up) *)
  ; oe : int array
  ; pc : int array
  ; pushed : (int * int) list (* (cycle, word) *)
  ; halted : bool
  ; regs : int array
  ; left_in_host : int (* host words the inbox never took *)
  }

(* xorshift32, kept to 32 bits so it gives the same bits in 63-bit native and 32-bit JavaScript
   integers *)
let xorshift x =
  let m = 0xffff_ffff in
  let x = x lxor ((x lsl 13) land m) in
  let x = x lxor ((x land m) lsr 17) in
  x lxor ((x lsl 5) land m) land m
;;

let run ~words ~fabric ~crc_poly ~crc_init ~host ~inputs ~cycles =
  let m = Model.create words in
  Model.set_fabric m fabric;
  Model.set_crc m ~poly:crc_poly ~init:crc_init;
  let host = Queue.of_list host in
  let uo = Array.create ~len:cycles 0
  and uio = Array.create ~len:cycles 0
  and oe = Array.create ~len:cycles 0
  and pc = Array.create ~len:cycles 0 in
  let pushed = ref [] in
  let uio_in = ref 0xff in
  let rng =
    ref
      (match inputs with
       | Random seed -> if seed land 0xffff_ffff = 0 then 1 else seed
       | Fixed _ | Loopback _ -> 1)
  in
  let ui_in =
    ref
      (match inputs with
       | Fixed v | Loopback v -> v land 0xff
       | Random _ -> 0xff)
  in
  for c = 0 to cycles - 1 do
    Option.iter (Queue.peek host) ~f:(fun w ->
      if Model.host_send m w then ignore (Queue.dequeue_exn host : int));
    pc.(c) <- Model.pc m;
    Model.step m { Model.Pads.uio_in = !uio_in; ui_in = !ui_in };
    Option.iter (Model.host_receive m) ~f:(fun w -> pushed := (c, w) :: !pushed);
    uo.(c) <- Model.uo_out m;
    oe.(c) <- Model.uio_oe m;
    uio.(c) <- Model.uio_out m land oe.(c) lor (0xff land lnot oe.(c));
    uio_in := uio.(c);
    match inputs with
    | Fixed _ -> ()
    | Loopback v -> ui_in := v land lnot 8 lor ((uo.(c) land 1) lsl 3)
    | Random _ ->
      if c % 7 = 6
      then (
        rng := xorshift !rng;
        ui_in := (!rng lsr 8) land 0xff)
  done;
  { uo
  ; uio
  ; oe
  ; pc
  ; pushed = List.rev !pushed
  ; halted = Model.halted m
  ; regs = Array.init 8 ~f:(Model.reg m)
  ; left_in_host = Queue.length host
  }
;;

(* the result as one line of text: what the native check and the browser check both hash *)
let to_text r =
  let ints a = String.concat_array ~sep:"," (Array.map a ~f:Int.to_string) in
  String.concat
    ~sep:";"
    [ ints r.uo
    ; ints r.uio
    ; ints r.oe
    ; ints r.pc
    ; String.concat ~sep:"," (List.map r.pushed ~f:(fun (c, w) -> sprintf "%d:%d" c w))
    ; Bool.to_string r.halted
    ; ints r.regs
    ; Int.to_string r.left_in_host
    ]
;;

(* The playground's interface for JavaScript: assemble a program, list the fabric configurations
   the chip's programs use, and run one engine of the reference model (Sim, in hw/web/core). *)
open! Core
open Js_of_ocaml

(* the fabric configurations in hw/src/bitstream.ml and hw/post/fabric_post.ml, by name *)
let fabrics =
  let n_le = Model.n_le in
  [ "usb_tx", "USB transmit: NRZI and bit stuffing", Bitstream.usb_tx ~n_le
  ; "usb_rx", "USB receive: NRZI decoding and stuff-bit removal", Fabric_post.usb_rx ~n_le
  ; "eth_tx", "10BASE-T transmit: Manchester", Bitstream.eth_tx ~n_le
  ; "eth_rx", "10BASE-T receive: Manchester", Bitstream.eth_rx ~n_le
  ; "can_rx", "CAN receive: stuff-bit removal", Fabric_post.can_rx ~n_le
  ; "hdlc_tx", "HDLC transmit: zero insertion", Fabric_post.hdlc_tx ~n_le
  ; "hdlc_rx", "HDLC receive: zero removal and flags", Fabric_post.hdlc_rx ~n_le
  ; "bmc_tx", "S/PDIF and Qi: biphase-mark", Fabric_post.bmc_tx ~n_le
  ; "ir_carrier", "Infrared: a carrier while the bit is 1", Fabric_post.ir_carrier ~n_le
  ; "ax25_tx", "AX.25 transmit: zero insertion and NRZI", Fabric_post.ax25_tx ~n_le
  ; "ax25_rx", "AX.25 receive: NRZI decoding and zero removal", Fabric_post.ax25_rx ~n_le
  ]
;;

let num x = Js.number_of_float (Float.of_int x)
(* JavaScript numbers to OCaml ints, which are 32 bits wide here: a 32-bit value of 2^31 or more
   (a CRC polynomial, a seed) becomes the int with the same 32 bits *)
let int_of x =
  let f = Js.float_of_number x in
  Int.of_float (if Float.(f >= 2147483648.) then f -. 4294967296. else f)
;;
let js_ints a = Js.array (Array.map a ~f:num)
let ints_of_js (a : Js.number Js.t Js.js_array Js.t) = Array.map (Js.to_array a) ~f:int_of
let i = Js.Unsafe.inject
let obj fields = Js.Unsafe.obj (Array.of_list fields)

let assemble src =
  match Asm.assemble (Js.to_string src) with
  | Ok words -> obj [ "ok", i (Js.bool true); "words", i (js_ints words); "error", i (Js.string "") ]
  | Error e -> obj [ "ok", i (Js.bool false); "words", i (js_ints [||]); "error", i (Js.string e) ]
;;

let fabric_list () =
  Js.array
    (Array.of_list
       (List.map fabrics ~f:(fun (name, what, words) ->
          obj [ "name", i (Js.string name); "what", i (Js.string what); "words", i (js_ints words) ])))
;;

(* [mode] is "fixed", "loopback" or "random", with [value] the ui pins or the seed *)
let sim words fabric crc_poly crc_init host mode value cycles =
  let value = int_of value in
  let inputs : Sim.inputs =
    match Js.to_string mode with
    | "loopback" -> Loopback value
    | "random" -> Random value
    | _ -> Fixed value
  in
  Sim.run
    ~words:(ints_of_js words)
    ~fabric:(ints_of_js fabric)
    ~crc_poly:(int_of crc_poly)
    ~crc_init:(int_of crc_init)
    ~host:(Array.to_list (ints_of_js host))
    ~inputs
    ~cycles:(Int.clamp_exn (int_of cycles) ~min:0 ~max:2_000_000)
;;

let run words fabric crc_poly crc_init host mode value cycles =
  let r = sim words fabric crc_poly crc_init host mode value cycles in
  obj
    [ "uo", i (js_ints r.uo)
    ; "uio", i (js_ints r.uio)
    ; "oe", i (js_ints r.oe)
    ; "pc", i (js_ints r.pc)
    ; "pushedAt", i (js_ints (Array.of_list (List.map r.pushed ~f:fst)))
    ; "pushed", i (js_ints (Array.of_list (List.map r.pushed ~f:snd)))
    ; "halted", i (Js.bool r.halted)
    ; "regs", i (js_ints r.regs)
    ; "leftInHost", i (num r.left_in_host)
    ]
;;

(* the same run as one line of text, for the check against the native build *)
let run_text words fabric crc_poly crc_init host mode value cycles =
  Js.string (Sim.to_text (sim words fabric crc_poly crc_init host mode value cycles))
;;

let () =
  Js.export
    "pemu"
    (obj
       [ "assemble", i (Js.wrap_callback assemble)
       ; "fabrics", i (Js.wrap_callback fabric_list)
       ; "run", i (Js.wrap_callback run)
       ; "runText", i (Js.wrap_callback run_text)
       ; "nLe", i (num Model.n_le)
       ])
;;

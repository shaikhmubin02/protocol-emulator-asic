(* More protocols of docs/post-freeze/next.md (test_next.ml to test_next4.ml have the first
   ones): firmware and configuration only, on the chip as it was taped out, each run on the engine
   RTL in lockstep with the model against a model of the other end written from the protocol's
   specification. *)
open! Core
open Pemu

(* ---------------- KNX TP1 ---------------- *)

type knx_step =
  | Knx_host of int list * int (* words to the chip, replies to wait for *)
  | Knx_node_sends of bool * int list * int (* with a right check byte?, bytes, replies *)
  | Knx_both of int list * int list (* the node joins the chip's first pulse: (node's, chip's) *)

(* knx.s, used by a host that follows the program's host note: TX on uo[0], RX on ui[3], both high
   during the active pulse, through transceivers with [delay] cycles each way. *)
let knx_run ?(delay = 50) ?(ack_value = Some 0xCC) steps =
  let ls = Lockstep.create (Post_util.load "knx.s") in
  let node = Knx_node.create ~tx_delay:delay ~rx_delay:delay ~ack_value ~address:0x1101 () in
  let rx = ref 0
  and cycle = ref 0 in
  let out = ref [] in
  let tick pending got =
    let send = Queue.peek pending in
    let read, wrote = Lockstep.step ?send ~receive:true ls { Model.Pads.zero with ui_in = !rx lsl 3 } in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    Option.iter read ~f:(Queue.enqueue got);
    rx := Knx_node.step node ~cycle:!cycle ~chip_tx:(Lockstep.uo ls land 1);
    incr cycle
  in
  let finish got ~start ~n =
    let stuck = !cycle - start > 3_000_000 in
    out := ((if stuck then [ -1 ] else []) @ Queue.to_list got) :: !out;
    ignore n
  in
  List.iter steps ~f:(fun step ->
    let pending = Queue.create ()
    and got = Queue.create () in
    let start = !cycle in
    let go n = while Queue.length got < n && !cycle - start <= 3_000_000 do tick pending got done in
    (match step with
     | Knx_host (words, n) ->
       List.iter words ~f:(Queue.enqueue pending);
       go n
     | Knx_node_sends (check, bytes, n) ->
       if check then Knx_node.send node ~at:(!cycle + 10) bytes
       else Knx_node.send node ~check:false ~at:(!cycle + 10) bytes;
       go n
     | Knx_both (theirs, mine) ->
       List.iter ((0x3000 + List.length mine) :: mine) ~f:(Queue.enqueue pending);
       let started = ref false in
       while Queue.length got < 1 && !cycle - start <= 3_000_000 do
         if (not !started) && Lockstep.uo ls land 1 = 1
         then (
           started := true;
           Knx_node.send node ~at:(!cycle + 1) theirs);
         tick pending got
       done;
       (* then until the node's frame and its acknowledge are over *)
       while (not (List.is_empty node.sends)) && !cycle - start <= 3_000_000 do tick pending got done);
    (* then 8 bit times more: the last stop bit and the 4 bit times that end a frame *)
    for _ = 1 to 8 * Knx_node.bit_t do tick pending got done;
    finish got ~start ~n:0);
  node, List.rev !out
;;

let knx_report ?delay ?ack_value steps =
  let node, out = knx_run ?delay ?ack_value steps in
  List.iter out ~f:(fun ws ->
    printf "  chip: %s
" (String.concat ~sep:" " (List.map ws ~f:(fun w -> if w < 0 then "STUCK" else sprintf "%04x" w))));
  List.iter (Knx_node.frames node) ~f:(fun (chip, bytes) ->
    printf "  on the bus, from the %s: %s
" (if chip then "chip" else "node")
      (String.concat ~sep:" " (List.map bytes ~f:(sprintf "%02x"))));
  List.iter (Knx_node.acks node) ~f:(fun (chip, v, gap) ->
    printf "  acknowledge %02x from the %s, %.2f bit times after the frame's last stop bit
" v
      (if chip then "chip" else "node") (Float.of_int gap /. Float.of_int Knx_node.bit_t));
  let range l f =
    match l with
    | [] -> "none"
    | l -> sprintf "%s to %s" (f (List.reduce_exn l ~f:Int.min)) (f (List.reduce_exn l ~f:Int.max))
  in
  printf "  the chip's pulses: %s long, starting %s from their bit's place; idle before its frames %s bit times
"
    (range node.chip_widths (fun c -> sprintf "%.2f us" (Float.of_int c /. 50.)))
    (range node.chip_offsets (fun c -> sprintf "%.2f us" (Float.of_int c /. 50.)))
    (range node.idle_before_chip Int.to_string);
  match Knx_node.errors node with
  | [] -> print_endline "  the node saw no error"
  | e -> List.iter (List.take e 6) ~f:(printf "  node: %s
")
;;

let%expect_test "knx.s, written from isa.md, info.md and the KNX TP1 documents alone, against a node and bus written from them, within their timing limits" =
  (* the chip is 1.1.5, the node 1.1.1; frames: control BC (low priority, not repeated), source,
     destination, N_PDU, data *)
  let to_chip = [ 0xBC; 0x11; 0x01; 0x11; 0x05; 0x61; 0x43; 0x00 ] in
  knx_report
    [ Knx_host ([ 0x1000; 0x11; 0x05 ], 0)
    ; Knx_node_sends (true, [ 0xBC; 0x11; 0x01; 0x09; 0x01; 0xE1; 0x00; 0x81 ], 10) (* group 1/1/1 *)
    ; Knx_node_sends (true, to_chip, 10)
    ; Knx_node_sends (true, [ 0xBC; 0x11; 0x01; 0x11; 0x07; 0x61; 0x43; 0x00 ], 10) (* to 1.1.7 *)
    ; Knx_node_sends (false, to_chip @ [ 0x00 ], 10) (* a wrong check byte *)
    ; Knx_host ((0x3000 + 8) :: [ 0xBC; 0x11; 0x05; 0x11; 0x01; 0x61; 0x43; 0x80 ], 1)
    ; Knx_both ([ 0xBC; 0x11; 0x01; 0x09; 0x01; 0xE1; 0x00; 0x80 ], [ 0xBC; 0x11; 0x05; 0x11; 0x01; 0x61; 0x43; 0x80 ])
    ];
  [%expect {|
    chip:
    chip: 00bc 0011 0001 0009 0001 00e1 0000 0081 003b 0216
    chip: 00bc 0011 0001 0011 0005 0061 0043 0000 0065 0210
    chip: 00bc 0011 0001 0011 0007 0061 0043 0000 0067 0204
    chip: 00bc 0011 0001 0011 0005 0061 0043 0000 0000 0221
    chip: 30cc
    chip: 3200
    on the bus, from the node: bc 11 01 09 01 e1 00 81 3b
    on the bus, from the node: bc 11 01 11 05 61 43 00 65
    on the bus, from the node: bc 11 01 11 07 61 43 00 67
    on the bus, from the node: bc 11 01 11 05 61 43 00 00
    on the bus, from the chip: bc 11 05 11 01 61 43 80 e5
    on the bus, from the node: bc 11 01 09 01 e1 00 80 3a
    acknowledge cc from the chip, 15.06 bit times after the frame's last stop bit
    acknowledge cc from the chip, 15.06 bit times after the frame's last stop bit
    acknowledge 0c from the chip, 15.06 bit times after the frame's last stop bit
    acknowledge cc from the node, 15.00 bit times after the frame's last stop bit
    the chip's pulses: 34.58 us to 34.98 us long, starting -0.24 us to 1.44 us from their bit's place; idle before its frames 62 to 62 bit times
    node: cycle 2998107: check field wrong in bc 11 01 11 05 61 43 00 00
    |}];
  (* the node answers NACK, then not at all; and the slowest bus: 5 us each way (10 in all) *)
  knx_report ~ack_value:(Some 0x0C) [ Knx_host ((0x3000 + 8) :: [ 0xBC; 0x11; 0x05; 0x11; 0x01; 0x61; 0x43; 0x80 ], 1) ];
  knx_report ~ack_value:None [ Knx_host ((0x3000 + 8) :: [ 0xBC; 0x11; 0x05; 0x11; 0x01; 0x61; 0x43; 0x80 ], 1) ];
  knx_report ~delay:250 [ Knx_host ([ 0x1000; 0x11; 0x05 ], 0); Knx_node_sends (true, to_chip, 10); Knx_host ((0x3000 + 8) :: [ 0xBC; 0x11; 0x05; 0x11; 0x01; 0x61; 0x43; 0x80 ], 1) ];
  [%expect {|
    chip: 300c
    on the bus, from the chip: bc 11 05 11 01 61 43 80 e5
    acknowledge 0c from the node, 15.00 bit times after the frame's last stop bit
    the chip's pulses: 34.58 us to 34.98 us long, starting -0.24 us to 1.44 us from their bit's place; idle before its frames 245 to 245 bit times
    the node saw no error
    chip: 3100
    on the bus, from the chip: bc 11 05 11 01 61 43 80 e5
    the chip's pulses: 34.58 us to 34.98 us long, starting -0.24 us to 1.44 us from their bit's place; idle before its frames 245 to 245 bit times
    the node saw no error
    chip:
    chip: 00bc 0011 0001 0011 0005 0061 0043 0000 0065 0210
    chip: 30cc
    on the bus, from the node: bc 11 01 11 05 61 43 00 65
    on the bus, from the chip: bc 11 05 11 01 61 43 80 e5
    acknowledge cc from the chip, 15.14 bit times after the frame's last stop bit
    acknowledge cc from the node, 15.00 bit times after the frame's last stop bit
    the chip's pulses: 34.58 us to 34.98 us long, starting -0.24 us to 1.44 us from their bit's place; idle before its frames 62 to 62 bit times
    the node saw no error
    |}]
;;

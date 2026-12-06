(* More protocols of docs/post-freeze/next.md (test_next.ml to test_next3.ml have the first
   ones): firmware and configuration only, on the chip as it was taped out, each run on the engine
   RTL in lockstep with the model against a model of the other end written from the protocol's
   specification. *)
open! Core
open Pemu

(* ---------------- SAE J1850 VPW ---------------- *)

type vpw_step =
  | Chip_sends of int list (* the host asks the chip to send these bytes (it adds the CRC) *)
  | Node_sends of int * int * int * int list (* short, long, SOF (us), bytes (the CRC is added) *)
  | Node_sends_raw of int list (* sent as given: a bad CRC on purpose *)
  | Both_send of int list * int list (* the node joins the chip's SOF: (node's, chip's) *)

(* j1850.s, used by a host that follows the program's host note: TX on uo[0], RX on ui[3], both
   high for an active bus, through a transceiver with the MC33390's delays. *)
let vpw_run ?(tx_delay = 17 * Vpw_node.us) ?(rx_delay = Vpw_node.us / 2) steps =
  let ls = Lockstep.create (Post_util.load "j1850.s") in
  let node = Vpw_node.create ~tx_delay ~rx_delay () in
  let rx = ref 0
  and cycle = ref 0 in
  let out = ref [] in
  let run_until pending ~until =
    let start = !cycle in
    let got = Queue.create () in
    let stuck = ref false in
    while (not !stuck) && not (until (Queue.to_list got)) do
      let send = Queue.peek pending in
      let read, wrote = Lockstep.step ?send ~receive:true ls { Model.Pads.zero with ui_in = !rx lsl 3 } in
      if wrote then ignore (Queue.dequeue_exn pending : int);
      Option.iter read ~f:(Queue.enqueue got);
      rx := Vpw_node.step node ~cycle:!cycle ~chip_tx:(Lockstep.uo ls land 1);
      incr cycle;
      if !cycle - start > 1_500_000 then stuck := true
    done;
    (* then 400 us more, so that the EOF and IFS pass *)
    for _ = 1 to 400 * Vpw_node.us do
      let read, _ = Lockstep.step ~receive:true ls { Model.Pads.zero with ui_in = !rx lsl 3 } in
      Option.iter read ~f:(Queue.enqueue got);
      rx := Vpw_node.step node ~cycle:!cycle ~chip_tx:(Lockstep.uo ls land 1);
      incr cycle
    done;
    if !stuck then out := [ -1 ] :: !out;
    out := Queue.to_list got :: !out
  in
  let ended l = List.exists l ~f:(fun w -> w land 0x8000 <> 0) in
  let sent l = List.exists l ~f:(fun w -> w = 0x4001) in
  List.iter steps ~f:(function
    | Chip_sends bytes ->
      run_until (Queue.of_list ((0x4100 + List.length bytes) :: bytes)) ~until:sent
    | Node_sends (short, long, sof, bytes) ->
      Vpw_node.send node ~short ~long ~sof ~at:(!cycle + 10) bytes;
      run_until (Queue.create ()) ~until:ended
    | Node_sends_raw bytes ->
      (* the CRC the node adds is replaced: send the bytes with a wrong last byte *)
      Vpw_node.send node ~crc:false ~at:(!cycle + 10) bytes;
      run_until (Queue.create ()) ~until:ended
    | Both_send (theirs, mine) ->
      (* the node starts its SOF when the chip's TX pin goes high: on the bus it leads by the
         transceiver's delay, inside the same SOF *)
      let pending = Queue.of_list ((0x4100 + List.length mine) :: mine) in
      let started = ref false in
      let start = !cycle in
      let got = Queue.create () in
      while not (ended (Queue.to_list got)) && !cycle - start < 1_500_000 do
        let send = Queue.peek pending in
        let read, wrote = Lockstep.step ?send ~receive:true ls { Model.Pads.zero with ui_in = !rx lsl 3 } in
        if wrote then ignore (Queue.dequeue_exn pending : int);
        Option.iter read ~f:(Queue.enqueue got);
        if (not !started) && Lockstep.uo ls land 1 = 1
        then (
          started := true;
          Vpw_node.send node ~at:(!cycle + 1) theirs);
        rx := Vpw_node.step node ~cycle:!cycle ~chip_tx:(Lockstep.uo ls land 1);
        incr cycle
      done;
      for _ = 1 to 400 * Vpw_node.us do
        let read, _ = Lockstep.step ~receive:true ls { Model.Pads.zero with ui_in = !rx lsl 3 } in
        Option.iter read ~f:(Queue.enqueue got);
        rx := Vpw_node.step node ~cycle:!cycle ~chip_tx:(Lockstep.uo ls land 1);
        incr cycle
      done;
      out := Queue.to_list got :: !out);
  node, List.rev !out
;;

let vpw_report ?tx_delay ?rx_delay steps =
  let node, out = vpw_run ?tx_delay ?rx_delay steps in
  List.iter out ~f:(fun ws ->
    printf "  chip: %s
" (String.concat ~sep:" " (List.map ws ~f:(fun w -> if w < 0 then "STUCK" else sprintf "%04x" w))));
  List.iter (Vpw_node.frames node) ~f:(fun (chip, bytes) ->
    printf "  on the bus, from the %s: %s
" (if chip then "chip" else "node")
      (String.concat ~sep:" " (List.map bytes ~f:(sprintf "%02x"))));
  let widths kind =
    match List.filter_map node.widths ~f:(fun (k, w) -> if String.equal k kind then Some w else None) with
    | [] -> "none"
    | l ->
      let lo = List.reduce_exn l ~f:Int.min and hi = List.reduce_exn l ~f:Int.max in
      sprintf "%.2f to %.2f us" (Float.of_int lo /. 50.) (Float.of_int hi /. 50.)
  in
  printf "  the chip's pulses on the bus: SOF %s, short %s, long %s; passive before its SOFs at least %s
"
    (widths "SOF") (widths "short") (widths "long")
    (Option.value_map node.ifs_min ~default:"-" ~f:(fun g -> sprintf "%.1f us" (Float.of_int g /. 50.)));
  match Vpw_node.errors node with
  | [] -> print_endline "  the node saw no error"
  | e -> List.iter (List.take e 6) ~f:(printf "  node: %s
")
;;

let%expect_test "j1850.s, written from isa.md, info.md and the J1850 VPW documents alone, against a node and bus written from them, within the timing limits they share" =
  let obd = [ 0x68; 0x6A; 0xF1; 0x01; 0x00 ] in
  vpw_report
    [ Chip_sends obd
    ; Node_sends (64, 128, 200, [ 0x48; 0x6B; 0x10; 0x41; 0x00; 0xBE; 0x1F; 0xB8; 0x10 ])
    ; Chip_sends [ 0x68; 0x6A; 0xF1; 0x01; 0x0C ] (* right after a received frame: the IFS *)
    ; Node_sends (60, 134, 207, [ 0x48; 0x6B; 0x10; 0x41; 0x0C; 0x1A; 0xF8 ]) (* Intel's limits *)
    ; Node_sends (68, 122, 193, [ 0x48; 0x6B; 0x10; 0x41; 0x0D; 0x32 ])
    ; Node_sends (49, 145, 218, [ 0x88; 0x55; 0xAA ]) (* AN1731's widest *)
    ; Node_sends (79, 112, 182, [ 0x88; 0x55; 0xAA ])
    ; Node_sends_raw [ 0x48; 0x6B; 0x10; 0x41; 0x00; 0x00 ] (* a wrong CRC byte *)
    ; Both_send ([ 0x68; 0x6A; 0x10; 0x07 ], [ 0x68; 0x6B; 0xF1; 0x09 ]) (* the node wins in byte 1 *)
    ; Chip_sends [ 0x68; 0x6B; 0xF1; 0x09 ] (* and the chip sends again *)
    ];
  [%expect {|
    chip: 4001
    chip: 0148 016b 0110 0141 0100 01be 011f 01b8 0110 0158 8a01
    chip: 4001
    chip: 0148 016b 0110 0141 010c 011a 01f8 01b2 8801
    chip: 0148 016b 0110 0141 010d 0132 01ba 8701
    chip: 0188 0155 01aa 0171 8401
    chip: 0188 0155 01aa 0171 8401
    chip: 0148 016b 0110 0141 0100 0100 8600
    chip: 4172 016a 0110 0107 01a3 8501
    chip: 4001
    on the bus, from the chip: 68 6a f1 01 00 17
    on the bus, from the node: 48 6b 10 41 00 be 1f b8 10 58
    on the bus, from the chip: 68 6a f1 01 0c 8b
    on the bus, from the node: 48 6b 10 41 0c 1a f8 b2
    on the bus, from the node: 48 6b 10 41 0d 32 ba
    on the bus, from the node: 88 55 aa 71
    on the bus, from the node: 88 55 aa 71
    on the bus, from the node: 48 6b 10 41 00 00
    on the bus, from the node: 68 6a 10 07 a3
    on the bus, from the chip: 68 6b f1 09 90
    the chip's pulses on the bus: SOF 199.98 to 199.98 us, short 64.00 to 64.00 us, long 128.00 to 128.00 us; passive before its SOFs at least 583.0 us
    node: cycle 2259844: CRC wrong in 48 6b 10 41 00 00
    |}];
  (* the slowest transceiver the MC33390's table allows: 24 us out, 2 us back *)
  vpw_report ~tx_delay:(24 * Vpw_node.us) ~rx_delay:(2 * Vpw_node.us)
    [ Chip_sends obd; Both_send ([ 0x68; 0x6A; 0x10; 0x07 ], [ 0x68; 0x6B; 0xF1; 0x09 ]) ];
  [%expect {|
    chip: 4001
    chip: 4172 016a 0110 0107 01a3 8501
    on the bus, from the chip: 68 6a f1 01 00 17
    on the bus, from the node: 68 6a 10 07 a3
    the chip's pulses on the bus: SOF 199.98 to 199.98 us, short 64.00 to 64.00 us, long 128.00 to 128.00 us; passive before its SOFs at least 20024.6 us
    the node saw no error
    |}]
;;

(* More protocols of docs/post-freeze/next.md (test_next.ml and test_next2.ml have the first
   ones): firmware and configuration only, on the chip as it was taped out, each run on the engine
   RTL in lockstep with the model against a model of the other end written from the protocol's
   specification. *)
open! Core
open Pemu

(* ---------------- SSI absolute encoder ---------------- *)

(* The encoder turns: a new position every 97 cycles, a large odd step so that every bit
   changes often. *)
let ssi_position ~bits cycle = (0x15A5A5 + (cycle / 97 * 0x9E3779)) land ((1 lsl bits) - 1)

let of_gray g =
  let rec go v s = if s = 0 then v else go (v lxor s) (s lsr 1) in
  go g (g lsr 1)
;;

(* The encoder model, read by a reader written here: it waits for the data line to be HIGH,
   then sends [pulses] clock pulses of [half] cycles each half and takes the data on each falling
   edge after the first (with [pulses] = n, the LSB half a period after the last rising edge). *)
let ssi_model_check ?(gray = false) ?(restart_early = false) ~bits ~tm ~tv ~half ~pulses ~reads () =
  let enc = Ssi_node.create ~gray ~bits ~tm ~tv ~position:(ssi_position ~bits) () in
  let cycle = ref 0
  and clk = ref 1
  and data = ref 1 in
  let tick n =
    for _ = 1 to n do
      data := Ssi_node.step enc ~cycle:!cycle ~clk:!clk;
      incr cycle
    done
  in
  (* a loop, not List.init: Core's List.init calls its function from the last index first *)
  let got = ref [] in
  for _ = 1 to reads do
    got
    := (tick 1;
      if not restart_early then while !data = 0 do tick 1 done;
      let v = ref 0 in
      for k = 1 to pulses do
        clk := 0;
        tick 1;
        if k >= 2 then v := (!v lsl 1) lor !data;
        tick (half - 1);
        clk := 1;
        tick half
      done;
      if pulses = bits
      then (
        tick (half - 1);
        v := (!v lsl 1) lor !data);
      tick (if restart_early then 2 * half else tm + 10);
      if gray then of_gray !v else !v)
       :: !got
  done;
  let got = List.rev !got in
  tick (tm + 10);
  let want = List.map (Ssi_node.reads enc) ~f:snd in
  if not ([%equal: int list] got want)
  then
    printf "got  %s
want %s
"
      (String.concat ~sep:" " (List.map got ~f:(sprintf "%07x")))
      (String.concat ~sep:" " (List.map want ~f:(sprintf "%07x")));
  printf "%d bits%s, %d pulses of %.2f us, tv %d ns, tm %.0f us: %s; %d errors%s\n" bits
    (if gray then " Gray" else "")
    pulses (Float.of_int (2 * half) *. 0.02) (tv * 20) (Float.of_int tm *. 0.02)
    (if [%equal: int list] got want then "every position read right" else "WRONG positions")
    (List.length (Ssi_node.errors enc))
    (match Ssi_node.errors enc with
     | e :: _ -> ", first: " ^ e
     | [] -> "")
;;

let%expect_test "the SSI encoder model, read by a reader written in the test" =
  ssi_model_check ~bits:25 ~gray:true ~tm:1000 ~tv:1 ~half:25 ~pulses:26 ~reads:5 ();
  ssi_model_check ~bits:13 ~tm:1500 ~tv:20 ~half:25 ~pulses:14 ~reads:5 ();
  ssi_model_check ~bits:13 ~tm:1500 ~tv:20 ~half:25 ~pulses:13 ~reads:5 ();
  ssi_model_check ~bits:25 ~gray:true ~tm:1000 ~tv:240 ~half:250 ~pulses:26 ~reads:3 ();
  (* what the model must refuse *)
  ssi_model_check ~bits:13 ~tm:1000 ~tv:1 ~half:12 ~pulses:14 ~reads:2 ();
  ssi_model_check ~bits:13 ~tm:1000 ~tv:1 ~half:25 ~pulses:12 ~reads:2 ();
  ssi_model_check ~restart_early:true ~bits:13 ~tm:1000 ~tv:1 ~half:25 ~pulses:14 ~reads:2 ();
  [%expect {|
    25 bits Gray, 26 pulses of 1.00 us, tv 20 ns, tm 20 us: every position read right; 0 errors
    13 bits, 14 pulses of 1.00 us, tv 400 ns, tm 30 us: every position read right; 0 errors
    13 bits, 13 pulses of 1.00 us, tv 400 ns, tm 30 us: every position read right; 0 errors
    25 bits Gray, 26 pulses of 10.00 us, tv 4800 ns, tm 20 us: every position read right; 0 errors
    13 bits, 14 pulses of 0.48 us, tv 20 ns, tm 20 us: every position read right; 52 errors, first: cycle 25: clock period 0.48 us (falling edge to falling edge), outside 1 to 10 us
    got  0000169 000074d
    want 00005a5 0001d35
    13 bits, 12 pulses of 1.00 us, tv 20 ns, tm 20 us: WRONG positions; 2 errors, first: cycle 1576: transfer of 12 clock pulses; 13 bits need 13 or 14
    got  00005a5 0000000
    want 00005a5
    13 bits, 14 pulses of 1.00 us, tv 20 ns, tm 20 us: WRONG positions; 1 errors, first: cycle 2427: transfer of 28 clock pulses; 13 bits need 13 or 14
    |}]
;;

(* ssi.s, read by a host that follows the program's host note: optional settings (0x8000 + half
   period, 0x4000 + number of bits, 0x2000 + Gray), then one 0x0000 per read; three words back
   per read (status, value bits 31:16, value bits 15:0). The clock is uo[0], the data ui[3]. All
   the requests are queued at once, so the reads come back to back. *)
let ssi_run ?record ?half ?(settings = true) ?(gray = false) ~bits ~tm ~tv ~reads () =
  let ls = Lockstep.create (Post_util.load "ssi.s") in
  Option.iter record ~f:(fun name -> Lockstep.record ls ~ns_per_cycle:20. name);
  let enc = Ssi_node.create ~gray ~bits ~tm ~tv ~position:(ssi_position ~bits) () in
  let pending =
    Queue.of_list
      ((if settings
        then
          Option.to_list (Option.map half ~f:(fun h -> 0x8000 + h))
          @ [ 0x4000 + bits; 0x2000 + Bool.to_int gray ]
        else [])
       @ List.init reads ~f:(fun _ -> 0))
  in
  let words = Queue.create () in
  let data = ref 1
  and cycle = ref 0 in
  while Queue.length words < 3 * reads do
    let send = Queue.peek pending in
    let read, wrote = Lockstep.step ?send ~receive:true ls { Model.Pads.zero with ui_in = !data lsl 3 } in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    Option.iter read ~f:(Queue.enqueue words);
    data := Ssi_node.step enc ~cycle:!cycle ~clk:(Lockstep.uo ls land 1);
    incr cycle;
    if !cycle > 3_000_000 then failwith "ssi: the reads did not finish"
  done;
  let rec triples = function
    | st :: hi :: lo :: rest -> (st, (hi lsl 16) lor lo) :: triples rest
    | _ -> []
  in
  let got = triples (Queue.to_list words) in
  let want = List.map (Ssi_node.reads enc) ~f:snd in
  let statuses = List.map got ~f:fst |> List.dedup_and_sort ~compare in
  let us c = Float.of_int c *. 0.02 in
  printf "%d reads of %d bits%s, half period %s: %s; status %s
" reads bits
    (if gray then " Gray" else "")
    (Option.value_map half ~default:"default" ~f:Int.to_string)
    (if [%equal: int list] (List.map got ~f:snd) want then "every position right"
     else
       sprintf "WRONG: got %s, the encoder stored %s"
         (String.concat ~sep:" " (List.map got ~f:(fun (_, v) -> sprintf "%x" v)))
         (String.concat ~sep:" " (List.map want ~f:(sprintf "%x"))))
    (String.concat ~sep:"," (List.map statuses ~f:Int.to_string));
  printf "  clock period %.2f to %.2f us; %s clock pulses per read; data %d ns after the rising edge, tm %.0f us; shortest wait from the data line HIGH to the next read %.1f us
"
    (us enc.min_period) (us enc.max_period)
    (String.concat ~sep:"," (List.map (List.dedup_and_sort ~compare (Ssi_node.pulses enc)) ~f:Int.to_string))
    (tv * 20) (us tm)
    (us (Option.value enc.min_pause ~default:0));
  (match Ssi_node.errors enc with
   | [] -> print_endline "  the encoder saw no timing error"
   | e -> List.iter (List.take e 5) ~f:(printf "  encoder: %s
"));
  ls
;;

let%expect_test "ssi.s, written from isa.md, info.md and the SSI specification alone, read against an SSI encoder written from the manufacturers' documents, within the timing limits they share" =
  (* the program's defaults: 1 MHz, 13 bits, binary *)
  ignore (ssi_run ~settings:false ~bits:13 ~tm:1000 ~tv:1 ~reads:5 () : Lockstep.t);
  (* a 25-bit Gray multiturn encoder, the slowest data the sources allow at 1 MHz (0.4 us) *)
  ignore (ssi_run ~half:25 ~gray:true ~bits:25 ~tm:1500 ~tv:20 ~reads:5 () : Lockstep.t);
  (* the slowest clock every source accepts, 100 kHz: half period 249, see below for 250 *)
  ignore (ssi_run ~half:249 ~bits:13 ~tm:1000 ~tv:20 ~reads:3 () : Lockstep.t);
  (* 32 bits, and the longest monoflop time in the sources (200 us) *)
  ignore (ssi_run ~half:50 ~bits:32 ~tm:10000 ~tv:20 ~reads:3 () : Lockstep.t);
  [%expect {|
    5 reads of 13 bits, half period default: every position right; status 0
      clock period 1.00 to 1.02 us; 13 clock pulses per read; data 20 ns after the rising edge, tm 20 us; shortest wait from the data line HIGH to the next read 226.8 us
      the encoder saw no timing error
    5 reads of 25 bits Gray, half period 25: every position right; status 0
      clock period 1.00 to 1.02 us; 25 clock pulses per read; data 400 ns after the rising edge, tm 30 us; shortest wait from the data line HIGH to the next read 216.8 us
      the encoder saw no timing error
    3 reads of 13 bits, half period 249: every position right; status 0
      clock period 9.96 to 9.98 us; 13 clock pulses per read; data 400 ns after the rising edge, tm 20 us; shortest wait from the data line HIGH to the next read 231.2 us
      the encoder saw no timing error
    3 reads of 32 bits, half period 50: every position right; status 0
      clock period 2.00 to 2.02 us; 32 clock pulses per read; data 400 ns after the rising edge, tm 200 us; shortest wait from the data line HIGH to the next read 47.3 us
      the encoder saw no timing error
    |}]
;;

let%expect_test "ssi.s: its limits" =
  (* the first clock period is one cycle longer than the rest, so half period 250 is 20 ns over
     the 10 us limit once per read *)
  ignore (ssi_run ~half:250 ~bits:13 ~tm:1000 ~tv:1 ~reads:2 () : Lockstep.t);
  (* the latest the data can come after the rising clock edge at 1 MHz; SICK allows up to T/2
     (25 cycles) *)
  List.iter [ 22; 23; 24 ] ~f:(fun tv ->
    ignore (ssi_run ~half:25 ~bits:13 ~tm:1000 ~tv ~reads:3 () : Lockstep.t));
  [%expect {|
    2 reads of 13 bits, half period 250: every position right; status 0
      clock period 10.00 to 10.02 us; 13 clock pulses per read; data 20 ns after the rising edge, tm 20 us; shortest wait from the data line HIGH to the next read 231.3 us
      encoder: cycle 556: clock period 10.02 us (falling edge to falling edge), outside 1 to 10 us
      encoder: cycle 19369: clock period 10.02 us (falling edge to falling edge), outside 1 to 10 us
    3 reads of 13 bits, half period 25: every position right; status 0
      clock period 1.00 to 1.02 us; 13 clock pulses per read; data 440 ns after the rising edge, tm 20 us; shortest wait from the data line HIGH to the next read 226.8 us
      the encoder saw no timing error
    3 reads of 13 bits, half period 25: WRONG: got 12d2 177d 106c, the encoder stored 5a5 efb d8; status 0
      clock period 1.00 to 1.02 us; 13 clock pulses per read; data 460 ns after the rising edge, tm 20 us; shortest wait from the data line HIGH to the next read 226.8 us
      the encoder saw no timing error
    3 reads of 13 bits, half period 25: WRONG: got 12d2 177d 106c, the encoder stored 5a5 efb d8; status 0
      clock period 1.00 to 1.02 us; 13 clock pulses per read; data 480 ns after the rising edge, tm 20 us; shortest wait from the data line HIGH to the next read 226.8 us
      the encoder saw no timing error
    |}]
;;

(* ---------------- STM8 SWIM ---------------- *)

(* The SWIM target model, driven by a host written here: the entry sequence, the sync frame, then
   WOTF and ROTF in low speed, bits at a fixed time (a '1' 13 cycles low, a '0' 120, 140 a bit). *)
let swim_model_check ?(one_low = 13) ?(p2 = 12_500) ~clk_ns () =
  let m = Swim_node.create ~clk_ns () in
  let cycle = ref 0
  and line = ref 1 in
  let tick ~low n =
    for _ = 1 to n do
      line := Swim_node.step m ~cycle:!cycle ~host_low:low;
      incr cycle
    done
  in
  let guard_sync f = try ignore (f () : bool); true with _ -> false in
  let send_bit b =
    let low = if b then one_low else 120 in
    tick ~low:true low;
    tick ~low:false (140 - low)
  in
  (* a bit from the target: wait for its falling edge, time the low *)
  let recv_bit () =
    let start = !cycle in
    while !line = 1 do
      tick ~low:false 1;
      if !cycle - start > 100_000 then failwith "swim: no bit from the target"
    done;
    let f = !cycle in
    while !line = 0 do tick ~low:false 1 done;
    !cycle - f < 50
  in
  let parity v = Int.popcount v land 1 = 1 in
  let bits v n = List.init n ~f:(fun i -> (v lsr (n - 1 - i)) land 1 = 1) in
  (* the last bit of a frame: its low, then listen at once for the target's ack *)
  let frame v n =
    List.iter (false :: bits v n) ~f:send_bit;
    tick ~low:true (if parity v then one_low else 120);
    tick ~low:false 1;
    recv_bit ()
  in
  let command c params = frame c 3 && List.for_all params ~f:(fun v -> frame v 8) in
  let address a = [ (a lsr 16) land 0xFF; (a lsr 8) land 0xFF; a land 0xFF ] in
  let wotf a data =
    command 2 ((List.length data :: address a)) && List.for_all data ~f:(fun v -> frame v 8)
  in
  let rotf a n =
    if not (command 1 (n :: address a)) then []
    else
      List.init n ~f:(fun _ -> ())
      |> List.map ~f:(fun () ->
        let header = recv_bit () in
        let v = List.fold (List.init 8 ~f:(fun _ -> ())) ~init:0 ~f:(fun v () ->
          (v lsl 1) lor Bool.to_int (recv_bit ())) in
        let p = recv_bit () in
        if (not header) || Bool.( <> ) p (parity v) then failwith "swim: bad frame from the target";
        send_bit true;
        v)
  in
  tick ~low:false 100;
  tick ~low:true 800;
  tick ~low:false 5000;
  for _ = 1 to 4 do tick ~low:true 25_000; tick ~low:false 25_000 done;
  for _ = 1 to 3 do tick ~low:true p2; tick ~low:false p2 done;
  (* the last pulse: low, then listen at once, as UM0470 gives no time for the sync frame *)
  tick ~low:true p2;
  tick ~low:false 1;
  if not (guard_sync (fun () -> recv_bit ())) then printf "no sync frame
";
  tick ~low:false 50;
  let guard what f default =
    try f () with
    | e ->
      printf "FAILED %s (%s) at cycle %d; errors: %s; log: %s; acks %d nacks %d
" what
        (Exn.to_string e) !cycle
        (String.concat ~sep:" | " (Swim_node.errors m))
        (String.concat ~sep:" | " (Swim_node.log_lines m)) m.acks_to_host m.nacks_to_host;
      default
  in
  let ok1 = guard "WOTF SWIM_CSR" (fun () -> wotf 0x7F80 [ 0xA0 ]) false in
  let ok2 = guard "WOTF 4" (fun () -> wotf 0x000100 [ 0x11; 0x22; 0x33; 0x44 ]) false in
  let got = guard "ROTF 4" (fun () -> rotf 0x000100 4) [] in
  tick ~low:false 500;
  printf "SWIM clock %.0f ns: entry %s; acks %b %b; read back %s; %d errors%s
" clk_ns m.entry_report ok1 ok2
    (String.concat ~sep:" " (List.map got ~f:(sprintf "%02x")))
    (List.length (Swim_node.errors m))
    (match Swim_node.errors m with e :: _ -> ", first: " ^ e | [] -> "");
  List.iter (List.take (Swim_node.log_lines m) 13) ~f:(printf "  %s
")
;;

let%expect_test "the SWIM target model, driven by a host written in the test" =
  swim_model_check ~clk_ns:125. ();
  swim_model_check ~clk_ns:100. ();
  (* what the model must refuse: a '1' 1 us low (8 samples at 8 MHz, still a 1; 10 at 10 MHz, a
     0), and 2 kHz entry pulses 20% slow *)
  swim_model_check ~one_low:50 ~clk_ns:125. ();
  swim_model_check ~one_low:50 ~clk_ns:100. ();
  swim_model_check ~p2:15_000 ~clk_ns:125. ();
  [%expect {|
    SWIM clock 125 ns: entry first low 16.0 us; lows 500 500 500 500 250 250 250 250 us; highs between 500 500 500 500 250 250 250 us; acks true true; read back 11 22 33 44; 0 errors
      WOTF 1 at 007f80
        wrote a0
      WOTF 4 at 000100
        wrote 11
        wrote 22
        wrote 33
        wrote 44
      ROTF 4 at 000100
        read 11
        read 22
        read 33
        read 44
    SWIM clock 100 ns: entry first low 16.0 us; lows 500 500 500 500 250 250 250 250 us; highs between 500 500 500 500 250 250 250 us; acks true true; read back 11 22 33 44; 0 errors
      WOTF 1 at 007f80
        wrote a0
      WOTF 4 at 000100
        wrote 11
        wrote 22
        wrote 33
        wrote 44
      ROTF 4 at 000100
        read 11
        read 22
        read 33
        read 44
    SWIM clock 125 ns: entry first low 16.0 us; lows 500 500 500 500 250 250 250 250 us; highs between 500 500 500 500 250 250 250 us; acks true true; read back 11 22 33 44; 0 errors
      WOTF 1 at 007f80
        wrote a0
      WOTF 4 at 000100
        wrote 11
        wrote 22
        wrote 33
        wrote 44
      ROTF 4 at 000100
        read 11
        read 22
        read 33
        read 44
    FAILED ROTF 4 ((Failure "swim: no bit from the target")) at cycle 422312; errors: ; log: SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0) | SRST (no effect: SWIM_DM is 0); acks 37 nacks 0
    SWIM clock 100 ns: entry first low 16.0 us; lows 500 500 500 500 250 250 250 250 us; highs between 500 500 500 500 250 250 250 us; acks true true; read back ; 0 errors
      SRST (no effect: SWIM_DM is 0)
      SRST (no effect: SWIM_DM is 0)
      SRST (no effect: SWIM_DM is 0)
      SRST (no effect: SWIM_DM is 0)
      SRST (no effect: SWIM_DM is 0)
      SRST (no effect: SWIM_DM is 0)
      SRST (no effect: SWIM_DM is 0)
      SRST (no effect: SWIM_DM is 0)
      SRST (no effect: SWIM_DM is 0)
      SRST (no effect: SWIM_DM is 0)
      SRST (no effect: SWIM_DM is 0)
      SRST (no effect: SWIM_DM is 0)
      SRST (no effect: SWIM_DM is 0)
    no sync frame
    FAILED WOTF SWIM_CSR ((Failure "swim: no bit from the target")) at cycle 511527; errors: cycle 310900: entry sequence not accepted: first low 16.0 us; lows 500 500 500 500 300 300 300 300 us; highs between 500 500 500 500 300 300 300 us; log: ; acks 0 nacks 0
    FAILED WOTF 4 ((Failure "swim: no bit from the target")) at cycle 612102; errors: cycle 310900: entry sequence not accepted: first low 16.0 us; lows 500 500 500 500 300 300 300 300 us; highs between 500 500 500 500 300 300 300 us; log: ; acks 0 nacks 0
    FAILED ROTF 4 ((Failure "swim: no bit from the target")) at cycle 712677; errors: cycle 310900: entry sequence not accepted: first low 16.0 us; lows 500 500 500 500 300 300 300 300 us; highs between 500 500 500 500 300 300 300 us; log: ; acks 0 nacks 0
    SWIM clock 125 ns: entry first low 16.0 us; lows 500 500 500 500 300 300 300 300 us; highs between 500 500 500 500 300 300 300 us; acks false false; read back ; 1 errors, first: cycle 310900: entry sequence not accepted: first low 16.0 us; lows 500 500 500 500 300 300 300 300 us; highs between 500 500 500 500 300 300 300 us
    |}]
;;

(* swim.s, used by a host that follows the program's host note: one command at a time, each
   with its words, waiting for its replies. SWIM on uio[0] (open drain), NRST on uio[1]. *)
let swim_run ?record ?(early = false) ?(entry_delay = 2500) ?(nack_once = []) ~clk_ns steps =
  let ls = Lockstep.create (Post_util.load "swim.s") in
  Option.iter record ~f:(fun name -> Lockstep.record ls ~ns_per_cycle:20. name);
  let m = Swim_node.create ~early ~entry_delay ~clk_ns () in
  m.nack_once <- nack_once;
  List.iteri [ 0x80; 0x81; 0x82; 0x83; 0x84; 0x85; 0x86; 0x87 ] ~f:(fun i v ->
    Hashtbl.set m.mem ~key:(0x008000 + i) ~data:v);
  let line = ref 1
  and cycle = ref 0 in
  let replies = ref [] in
  let stuck = ref false in
  List.iteri steps ~f:(fun i (words, n) ->
    let pending = Queue.of_list words in
    let got = Queue.create () in
    let start = !cycle in
    while (not !stuck) && Queue.length got < n do
      if !cycle - start > 1_500_000
      then (
        stuck := true;
        printf "STUCK at step %d (%s), replies so far %s; target errors: %s; log: %s
" i
          (String.concat ~sep:" " (List.map words ~f:(sprintf "%04x")))
          (String.concat ~sep:" " (List.map (Queue.to_list got) ~f:(sprintf "%04x")))
          (String.concat ~sep:" | " (List.take (Swim_node.errors m) 4))
          (String.concat ~sep:" | " (List.take (List.rev (Swim_node.log_lines m)) 4)));
      let send = Queue.peek pending in
      let read, wrote =
        Lockstep.step ?send ~receive:true ls { Model.Pads.zero with uio_in = !line lor 2 }
      in
      if wrote then ignore (Queue.dequeue_exn pending : int);
      Option.iter read ~f:(Queue.enqueue got);
      let host_low = Lockstep.uio_oe ls land 1 = 1 && Lockstep.uio_out ls land 1 = 0 in
      line := Swim_node.step m ~cycle:!cycle ~host_low;
      incr cycle
    done;
    replies := Queue.to_list got :: !replies);
  (* a recording goes on for 100 us of idle line, as a capture would, so that a decoder sees the
     last acknowledge end *)
  if Option.is_some record && Option.is_some Pad_vcd.dir
  then
    for _ = 1 to 5000 do
      ignore (Lockstep.step ls { Model.Pads.zero with uio_in = !line lor 2 } : int option * bool);
      let host_low = Lockstep.uio_oe ls land 1 = 1 && Lockstep.uio_out ls land 1 = 0 in
      line := Swim_node.step m ~cycle:!cycle ~host_low;
      incr cycle
    done;
  let replies = List.rev !replies in
  (* for the sigrok check: the commands (SRST 0, ROTF 1, WOTF 2), byte counts, addresses and data
     the host was given, and the bytes it read (each reply word but the last, which is the status) *)
  let commands =
    List.filter_map steps ~f:(fun (words, _) ->
      match words with
      | w :: rest when w lsr 12 >= 4 -> Some ((w lsr 12) - 4, w land 0xFF, rest)
      | _ -> None)
  in
  Lockstep.note ls "commands" (List.map commands ~f:(fun (c, _, _) -> c));
  Lockstep.note ls "counts" (List.filter_map commands ~f:(fun (c, n, _) -> Option.some_if (c > 0) n));
  Lockstep.note ls "addresses" (List.concat_map commands ~f:(fun (c, _, rest) -> if c > 0 then List.take rest 3 else []));
  Lockstep.note ls "writes" (List.concat_map commands ~f:(fun (c, _, rest) -> if c = 2 then List.drop rest 3 else []));
  Lockstep.note
    ls
    "reads"
    (List.concat
       (List.map2_exn steps replies ~f:(fun (words, _) r ->
          match words with
          | w :: _ when w lsr 12 = 5 ->
            List.map (Option.value (List.drop_last r) ~default:[]) ~f:(fun v -> v land 0xFF)
          | _ -> [])));
  m, replies
;;

let swim_session =
  let addr a = [ (a lsr 16) land 0xFF; (a lsr 8) land 0xFF; a land 0xFF ] in
  let wotf a data = (0x6000 + List.length data) :: (addr a @ data), 1 in
  let rotf a n = (0x5000 + n) :: addr a, n + 1 in
  [ [ 0x1000 ], 1 (* entry *)
  ; wotf 0x7F80 [ 0xA0 ] (* SWIM_DM and SAFE_MASK *)
  ; [ 0x1100 ], 1 (* release NRST *)
  ; rotf 0x7F80 1
  ; wotf 0x000100 [ 0x11; 0x22; 0x33; 0x44 ]
  ; rotf 0x000100 4
  ; rotf 0x008000 8
  ; wotf 0x7F80 [ 0xB0 ] (* HS *)
  ; [ 0x2001 ], 1
  ; wotf 0x000104 [ 0x55; 0x66; 0x77 ]
  ; rotf 0x000100 7
  ; [ 0x3000 ], 1 (* communication reset: back to low speed *)
  ; [ 0x2000 ], 1
  ; rotf 0x000102 2
  ; [ 0x4000 ], 1 (* SRST *)
  ]
;;

let swim_report ?record ?early ?entry_delay ?nack_once ~clk_ns () =
  let m, replies = swim_run ?record ?early ?entry_delay ?nack_once ~clk_ns swim_session in
  let hex l = String.concat ~sep:" " (List.map l ~f:(sprintf "%04x")) in
  let ns (lo, hi) = sprintf "%d to %d ns" (lo * 20) (hi * 20) in
  printf "SWIM clock %.1f ns%s%s: entry %s
" clk_ns
    (if Option.value early ~default:false then ", ack at once" else "")
    (Option.value_map entry_delay ~default:"" ~f:(fun d -> sprintf ", sync %d us after entry" (d / 50)))
    m.entry_report;
  List.iter replies ~f:(fun r -> printf "  %s
" (hex r));
  ignore ns;
  printf "  the host's bits, low for: %s; target acks %d, NACKs %d, host NACKs %d
"
    (List.sort m.host_lows ~compare:Poly.compare
     |> List.map ~f:(fun (k, c) -> sprintf "%s: %d ns" k (c * 20))
     |> String.concat ~sep:", ")
    m.acks_to_host m.nacks_to_host m.host_nacks;
  printf "  the target's memory at 100: %s
"
    (String.concat ~sep:" "
       (List.init 7 ~f:(fun i -> sprintf "%02x" (Hashtbl.find m.mem (0x100 + i) |> Option.value ~default:0))));
  match Swim_node.errors m with
  | [] -> print_endline "  the target saw no error"
  | e -> List.iter (List.take e 5) ~f:(printf "  target: %s
")
;;

let%expect_test "swim.s, written from isa.md, info.md and ST's SWIM documents alone, against an STM8 written from UM0470, with its timing limits" =
  (* UM0470's two SWIM clocks: 8 MHz (HSI/2) and the pin table's 10 MHz *)
  swim_report ~clk_ns:125. ();
  (* recorded for the sigrok check: see scripts/sigrok_check.py for why at this clock *)
  swim_report ~record:"swim" ~clk_ns:100. ();
  (* a factory-trimmed HSI is good to +-5% (DS7147): 8 MHz 5% fast and 5% slow *)
  swim_report ~clk_ns:119.0 ();
  swim_report ~clk_ns:131.6 ();
  (* the target's acks as soon as the host's low ends, and its sync frame 1 ms after entry *)
  swim_report ~early:true ~entry_delay:50_000 ~clk_ns:125. ();
  (* the target NACKs the third byte of the first 4-byte WOTF once *)
  swim_report ~nack_once:[ 2 ] ~clk_ns:125. ();
  [%expect {|
    SWIM clock 125.0 ns: entry first low 16.0 us; lows 500 500 500 500 250 250 250 250 us; highs between 500 500 500 250 250 250 250 us
      0000
      0000
      0000
      01a2 0000
      0000
      0111 0122 0133 0144 0000
      0180 0181 0182 0183 0184 0185 0186 0187 0000
      0000
      0000
      0000
      0111 0122 0133 0144 0155 0166 0177 0000
      0000
      0000
      0133 0144 0000
      0000
      the host's bits, low for: high speed 0: 800 ns, high speed 1: 200 ns, low speed 0: 2000 ns, low speed 1: 200 ns; target acks 55, NACKs 0, host NACKs 0
      the target's memory at 100: 11 22 33 44 55 66 77
      the target saw no error
    SWIM clock 100.0 ns: entry first low 16.0 us; lows 500 500 500 500 250 250 250 250 us; highs between 500 500 500 250 250 250 250 us
      0000
      0000
      0000
      01a2 0000
      0000
      0111 0122 0133 0144 0000
      0180 0181 0182 0183 0184 0185 0186 0187 0000
      0000
      0000
      0000
      0111 0122 0133 0144 0155 0166 0177 0000
      0000
      0000
      0133 0144 0000
      0000
      the host's bits, low for: high speed 0: 800 ns, high speed 1: 200 ns, low speed 0: 2000 ns, low speed 1: 200 ns; target acks 55, NACKs 0, host NACKs 0
      the target's memory at 100: 11 22 33 44 55 66 77
      the target saw no error
    SWIM clock 119.0 ns: entry first low 16.0 us; lows 500 500 500 500 250 250 250 250 us; highs between 500 500 500 250 250 250 250 us
      0000
      0000
      0000
      01a2 0000
      0000
      0111 0122 0133 0144 0000
      0180 0181 0182 0183 0184 0185 0186 0187 0000
      0000
      0000
      0000
      0111 0122 0133 0144 0155 0166 0177 0000
      0000
      0000
      0133 0144 0000
      0000
      the host's bits, low for: high speed 0: 800 ns, high speed 1: 200 ns, low speed 0: 2000 ns, low speed 1: 200 ns; target acks 55, NACKs 0, host NACKs 0
      the target's memory at 100: 11 22 33 44 55 66 77
      the target saw no error
    SWIM clock 131.6 ns: entry first low 16.0 us; lows 500 500 500 500 250 250 250 250 us; highs between 500 500 500 250 250 250 250 us
      0000
      0000
      0000
      01a2 0000
      0000
      0111 0122 0133 0144 0000
      0180 0181 0182 0183 0184 0185 0186 0187 0000
      0000
      0000
      0000
      0111 0122 0133 0144 0155 0166 0177 0000
      0000
      0000
      0133 0144 0000
      0000
      the host's bits, low for: high speed 0: 800 ns, high speed 1: 200 ns, low speed 0: 2000 ns, low speed 1: 200 ns; target acks 55, NACKs 0, host NACKs 0
      the target's memory at 100: 11 22 33 44 55 66 77
      the target saw no error
    SWIM clock 125.0 ns, ack at once, sync 1000 us after entry: entry first low 16.0 us; lows 500 500 500 500 250 250 250 250 us; highs between 500 500 500 250 250 250 250 us
      0000
      0000
      0000
      01a2 0000
      0000
      0111 0122 0133 0144 0000
      0180 0181 0182 0183 0184 0185 0186 0187 0000
      0000
      0000
      0000
      0111 0122 0133 0144 0155 0166 0177 0000
      0000
      0000
      0133 0144 0000
      0000
      the host's bits, low for: high speed 0: 800 ns, high speed 1: 200 ns, low speed 0: 2000 ns, low speed 1: 200 ns; target acks 55, NACKs 0, host NACKs 0
      the target's memory at 100: 11 22 33 44 55 66 77
      the target saw no error
    SWIM clock 125.0 ns: entry first low 16.0 us; lows 500 500 500 500 250 250 250 250 us; highs between 500 500 500 250 250 250 250 us
      0000
      0000
      0000
      01a2 0000
      0000
      0111 0122 0133 0144 0000
      0180 0181 0182 0183 0184 0185 0186 0187 0000
      0000
      0000
      0000
      0111 0122 0133 0144 0155 0166 0177 0000
      0000
      0000
      0133 0144 0000
      0000
      the host's bits, low for: high speed 0: 800 ns, high speed 1: 200 ns, low speed 0: 2000 ns, low speed 1: 200 ns; target acks 55, NACKs 1, host NACKs 0
      the target's memory at 100: 11 22 33 44 55 66 77
      the target saw no error
    |}]
;;

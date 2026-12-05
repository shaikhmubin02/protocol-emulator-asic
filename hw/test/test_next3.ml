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

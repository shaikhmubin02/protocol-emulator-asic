(* More protocols of docs/post-freeze/next.md (test_next.ml to test_next5.ml have the first
   ones): firmware and configuration only, on the chip as it was taped out, each run on the engine
   RTL in lockstep with the model against a model of the other end written from the protocol's
   specification. *)
open! Core
open Pemu

(* ---------------- XY2-100 ---------------- *)

(* The receiver model first, against a stream made by hand from the documents: a 25-cycle clock
   (12 high), every line changing with the rising edge, SYNC high for bits 1 to 19. [late] moves
   one data change of bit 10 to the cycle before the falling edge, which must break the setup. *)
let xy2_model_check ?(late = false) frames =
  let m = Xy2_node.create () in
  let cycle = ref 0 in
  let word v =
    let w = (0b001 lsl 17) lor (v lsl 1) in
    w lor (Int.popcount w land 1)
  in
  let cur = ref (0, 0, 0) in
  List.iter frames ~f:(fun (x, y) ->
    let wx = word x
    and wy = word y in
    for k = 1 to 20 do
      let bit w = (w lsr (20 - k)) land 1 in
      let target = (if k < 20 then 1 else 0), bit wx, bit wy in
      for c = 0 to 24 do
        let change_at = if late && k = 10 then 11 else 0 in
        if c = change_at then cur := target;
        let s, x, y = !cur in
        Xy2_node.step m ~cycle:!cycle ~clk:(if c < 12 then 1 else 0) ~sync:s ~data:[ x; y ];
        incr cycle
      done
    done);
  let got = List.map (Xy2_node.frames m) ~f:(fun f -> Xy2_node.position f.Xy2_node.words.(0), Xy2_node.position f.Xy2_node.words.(1)) in
  printf "model check%s: %s; errors: %s\n" (if late then " (one late change)" else "")
    (if [%equal: (int * int) list] got frames then "every frame read right" else "WRONG")
    (match Xy2_node.errors m with [] -> "none" | e -> String.concat ~sep:" | " (List.take e 2))
;;

(* xy2.s, used by a host that follows the program's host note: CLK, SYNC, X and Y on uo[0..3],
   STATUS in on ui[3]. A head drives STATUS with a 20-bit status frame in every frame, control
   011, its 16 bits the frame's number (so a reply shows which frame it came from), even parity;
   bit k goes on the line [status_delay] cycles after the falling edge of clock k ("During the
   negative edge of the CLK+ line, data changes on the X_stat-, Y_stat- and Z_stat-line pairs
   from the deflection unit", RAYLASE). The host writes a pair only when the inbox is empty (three
   frames after the last), and reads each reply before the next pair unless [read_replies] is
   false, in which case it reads them all at the end. *)
let xy2_run ?(status_delay = 1) ?(read_replies = true) pairs =
  let ls = Lockstep.create (Post_util.load "xy2.s") in
  let m = Xy2_node.create () in
  let cycle = ref 0 in
  let status = ref 0
  and sched = Queue.create () in
  let prev_clk = ref 0
  and prev_sync = ref 0
  and k = ref 0
  and frame_no = ref 0 in
  let status_word n =
    let w = (0b011 lsl 17) lor ((n land 0xFFFF) lsl 1) in
    w lor (Int.popcount w land 1)
  in
  let replies = ref [] in
  let tick ?send ?(receive = read_replies) () =
    while (not (Queue.is_empty sched)) && fst (Queue.peek_exn sched) <= !cycle do
      status := snd (Queue.dequeue_exn sched)
    done;
    let read, wrote = Lockstep.step ?send ~receive ls { Model.Pads.zero with ui_in = !status lsl 3 } in
    Option.iter read ~f:(fun r -> replies := r :: !replies);
    let uo = Lockstep.uo ls in
    let clk = uo land 1
    and sync = (uo lsr 1) land 1 in
    Xy2_node.step m ~cycle:!cycle ~clk ~sync ~data:[ (uo lsr 2) land 1; (uo lsr 3) land 1 ];
    if !prev_clk = 1 && clk = 0
    then (
      if sync = 1 && !prev_sync = 0
      then (
        k := 1;
        incr frame_no)
      else if !k > 0
      then incr k;
      prev_sync := sync;
      if !k >= 1 && !k <= 20
      then Queue.enqueue sched (!cycle + status_delay, (status_word !frame_no lsr (20 - !k)) land 1));
    prev_clk := clk;
    incr cycle;
    wrote
  in
  let send v =
    let n = ref 0 in
    while not (tick ~send:v ()) do
      incr n;
      if !n > 100_000 then failwith "the inbox never took a word"
    done
  in
  let wait n = for _ = 1 to n do ignore (tick () : bool) done in
  wait 2000;
  List.iter pairs ~f:(fun (x, y) ->
    send x;
    send y;
    if read_replies
    then (
      let have = List.length !replies in
      let n = ref 0 in
      while List.length !replies = have && !n < 10_000 do
        ignore (tick () : bool);
        incr n
      done);
    wait 1500);
  wait 2000;
  if not read_replies
  then (
    (* now read the outbox for three frames: what it holds, then any reply the program had waiting *)
    for _ = 1 to 1500 do
      ignore (tick ~receive:true () : bool)
    done);
  m, List.rev !replies
;;

let xy2_report ?status_delay ?read_replies pairs =
  let m, replies = xy2_run ?status_delay ?read_replies pairs in
  let frames = Xy2_node.frames m in
  let pos f = Xy2_node.position f.Xy2_node.words.(0), Xy2_node.position f.words.(1) in
  let seen = List.remove_consecutive_duplicates (List.map frames ~f:pos) ~equal:[%equal: int * int] in
  let want = (0x8000, 0x8000) :: pairs in
  (* the reply to each pair: the status of the first frame that carried it (frames are numbered
     from 1, as the head counts them) *)
  let first_frames =
    List.filter_mapi frames ~f:(fun i f ->
      if i > 0 && not ([%equal: int * int] (pos f) (pos (List.nth_exn frames (i - 1)))) then Some (i + 1) else None)
  in
  let starts = List.map frames ~f:(fun f -> f.Xy2_node.start) in
  let gaps = List.map2_exn (List.drop_last_exn starts) (List.tl_exn starts) ~f:(fun a b -> b - a) in
  printf "%s, STATUS %d ns after the falling edge:\n"
    (if Option.value read_replies ~default:true then "replies read after each pair" else "no replies read until the end")
    (Option.value status_delay ~default:1 * 20);
  printf "  clock: period %s cycles, high %s, low %s; setup at least %d ns, hold at least %d ns\n"
    (Xy2_node.range m.Xy2_node.periods) (Xy2_node.range m.Xy2_node.highs) (Xy2_node.range m.Xy2_node.lows)
    (m.Xy2_node.min_setup * 20) (m.Xy2_node.min_hold * 20);
  printf "  %d frames, %s cycles from start to start; positions in order: %s\n" (List.length frames) (Xy2_node.range gaps)
    (if [%equal: (int * int) list] seen want
     then "every pair, X and Y in the same frame, nothing else"
     else String.concat ~sep:" " (List.map seen ~f:(fun (x, y) -> sprintf "%04x/%04x" x y)));
  printf "  parity even over all 20 bits: %d of %d frames; over the 16 data bits and the parity bit: %d\n"
    (List.count frames ~f:(fun f -> Array.for_all f.Xy2_node.words ~f:Xy2_node.even_over_all))
    (List.length frames)
    (List.count frames ~f:(fun f -> Array.for_all f.Xy2_node.words ~f:Xy2_node.even_over_data));
  printf "  replies: %s\n"
    (if Option.value read_replies ~default:true
     then
       if [%equal: int list] replies (List.map first_frames ~f:(fun n -> n land 0xFFFF))
       then sprintf "%d, each the status of the frame that first carried its pair" (List.length replies)
       else
         sprintf "%s against the frames' numbers %s"
           (String.concat ~sep:" " (List.map replies ~f:(sprintf "%04x")))
           (String.concat ~sep:" " (List.map first_frames ~f:(sprintf "%04x")))
     else
       sprintf "%d at the end (%s); frames carrying pairs: %s"
         (List.length replies)
         (String.concat ~sep:" " (List.map replies ~f:(sprintf "%04x")))
         (String.concat ~sep:" " (List.map first_frames ~f:(sprintf "%04x"))));
  match Xy2_node.errors m with
  | [] -> print_endline "  the receiver saw no error"
  | e -> List.iter (List.take e 5) ~f:(printf "  receiver: %s\n")
;;

let xy2_pairs =
  [ 0x0000, 0xFFFF
  ; 0xFFFF, 0x0000
  ; 0x1234, 0xABCD
  ; 0x8001, 0x7FFF
  ; 0x5555, 0xAAAA
  ; 0x0001, 0x8000
  ; 0xC3A5, 0x3C5A
  ; 0x7FFF, 0x8001
  ]
;;

let%expect_test "xy2.s, written from isa.md, info.md and the XY2-100 documents alone, against a scanner driver written from them, within their timing limits" =
  xy2_model_check [ 0x8000, 0x8000; 0x1234, 0xFEDC; 0x0000, 0xFFFF ];
  xy2_model_check ~late:true [ 0x8000, 0x8000; 0x1234, 0xFEDC ];
  xy2_report xy2_pairs;
  (* the head answering later: the program reads STATUS 100 ns after the falling edge *)
  xy2_report ~status_delay:5 (List.take xy2_pairs 3);
  xy2_report ~status_delay:6 (List.take xy2_pairs 3);
  (* the host not reading the outbox: the clock must not stop *)
  xy2_report ~read_replies:false (List.take xy2_pairs 5);
  [%expect {|
    model check: every frame read right; errors: none
    model check (one late change): every frame read right; errors: cycle 737: data line 1 changed 20 ns before the falling edge (50 ns setup)
    replies read after each pair, STATUS 20 ns after the falling edge:
      clock: period 25 cycles, high 12, low 13; setup at least 240 ns, hold at least 260 ns
      47 frames, 500 cycles from start to start; positions in order: every pair, X and Y in the same frame, nothing else
      parity even over all 20 bits: 47 of 47 frames; over the 16 data bits and the parity bit: 0
      replies: 8, each the status of the frame that first carried its pair
      the receiver saw no error
    replies read after each pair, STATUS 100 ns after the falling edge:
      clock: period 25 cycles, high 12, low 13; setup at least 240 ns, hold at least 260 ns
      22 frames, 500 cycles from start to start; positions in order: every pair, X and Y in the same frame, nothing else
      parity even over all 20 bits: 22 of 22 frames; over the 16 data bits and the parity bit: 0
      replies: 3, each the status of the frame that first carried its pair
      the receiver saw no error
    replies read after each pair, STATUS 120 ns after the falling edge:
      clock: period 25 cycles, high 12, low 13; setup at least 240 ns, hold at least 260 ns
      22 frames, 500 cycles from start to start; positions in order: every pair, X and Y in the same frame, nothing else
      parity even over all 20 bits: 22 of 22 frames; over the 16 data bits and the parity bit: 0
      replies: 8003 8005 8008 against the frames' numbers 0006 000b 0010
      the receiver saw no error
    no replies read until the end, STATUS 20 ns after the falling edge:
      clock: period 25 cycles, high 12, low 13; setup at least 240 ns, hold at least 260 ns
      25 frames, 500 cycles from start to start; positions in order: every pair, X and Y in the same frame, nothing else
      parity even over all 20 bits: 25 of 25 frames; over the 16 data bits and the parity bit: 0
      replies: 3 at the end (0006 0009 0017); frames carrying pairs: 0006 0009 000c 000f 0012
      the receiver saw no error
    |}]
;;

(* ---------------- SBUS ---------------- *)

(* sbus.s, used by a host that follows the program's host note: the line on uo[0]; 17 words a
   frame (16 channels, then the flags), written whenever the inbox has room; [first] words before
   the frames (the period control word). *)
let sbus_run ?record ?(first = []) frames =
  let ls = Lockstep.create (Post_util.load "sbus.s") in
  Option.iter record ~f:(fun name -> Lockstep.record ls ~ns_per_cycle:20. name);
  let m = Sbus_node.create () in
  let pending = Queue.of_list (first @ List.concat_map frames ~f:(fun (chs, fl) -> chs @ [ fl ])) in
  let cycle = ref 0 in
  let n = List.length frames in
  while List.length (Sbus_node.frames m) < n && !cycle < 10_000_000 do
    let send = Queue.peek pending in
    let _, wrote = Lockstep.step ?send ls Model.Pads.zero in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    Sbus_node.step m ~cycle:!cycle ~line:(Lockstep.uo ls land 1);
    incr cycle
  done;
  (* for the sigrok check: every byte the reader took *)
  Lockstep.note ls "bytes" (List.concat_map (Sbus_node.frames m) ~f:(fun f -> f.Sbus_node.bytes));
  m
;;

let sbus_report ?record ?first frames =
  let m = sbus_run ?record ?first frames in
  let got = Sbus_node.frames m in
  let ms c = Float.of_int c /. 50_000. in
  let right =
    List.length got = List.length frames
    && List.for_all2_exn got frames ~f:(fun f (chs, fl) ->
      [%equal: int list] (Sbus_node.channels f) (List.map chs ~f:(fun c -> c land 0x7FF))
      && Sbus_node.flags f = fl land 0xF)
  in
  let starts = List.map got ~f:(fun f -> f.Sbus_node.start) in
  let periods =
    match starts with
    | [] | [ _ ] -> []
    | _ -> List.map2_exn (List.drop_last_exn starts) (List.tl_exn starts) ~f:(fun a b -> b - a)
  in
  printf "%s:\n" (match first with Some [ w ] -> sprintf "period word %04x" w | _ -> "default period");
  printf "  %d frames: %s\n" (List.length got)
    (if right then "every channel and flag as the host gave it, header 0F, end byte 00" else "WRONG");
  printf "  frame starts %s ms apart; idle before each frame %s ms; gaps between bytes %s us\n"
    (String.concat ~sep:" " (List.map periods ~f:(fun p -> sprintf "%.3f" (ms p))))
    (String.concat ~sep:" " (List.map (List.rev m.Sbus_node.gaps_between) ~f:(fun p -> sprintf "%.3f" (ms p))))
    (String.concat ~sep:" " (List.map (List.sort m.Sbus_node.gaps_inside ~compare:Int.compare) ~f:(fun g -> sprintf "%.0f" (Float.of_int g /. 50.))));
  printf "  every edge within %d ns of its byte's 10 us grid\n" (m.Sbus_node.max_edge_off * 20);
  match Sbus_node.errors m with
  | [] -> print_endline "  the reader saw no error"
  | e -> List.iter (List.take e 5) ~f:(printf "  reader: %s\n")
;;

let sbus_frames =
  let ramp k = List.init 16 ~f:(fun i -> ((i * 131) + (k * 37)) land 0x7FF) in
  [ [ 0; 2047; 1024; 172; 1811; 0x555; 0x2AA; 1; 2046; 992; 192; 1792; 0x400; 0x3FF; 7; 0x7F8 ], 0
  ; (* upper bits that the host note says are ignored *)
    List.mapi (ramp 1) ~f:(fun i c -> if i = 0 then c else c lor 0x7800), 0xFFFF
  ; ramp 2, 0x5
  ; ramp 3, 0xA
  ]
;;

let%expect_test "sbus.s, written from isa.md, info.md and the SBUS documents alone, against a reader written from them, within the limits the readers state" =
  sbus_report ~record:"sbus" sbus_frames;
  (* 7 ms: "The minimum frame spacing is 7ms" (PX4) *)
  sbus_report ~first:[ 0x800E ] (List.take sbus_frames 3);
  [%expect {|
    default period:
      4 frames: every channel and flag as the host gave it, header 0F, end byte 00
      frame starts 14.000 14.000 14.000 ms apart; idle before each frame 11.000 11.000 11.000 ms; gaps between bytes 0 us
      every edge within 0 ns of its byte's 10 us grid
      the reader saw no error
    period word 800e:
      3 frames: every channel and flag as the host gave it, header 0F, end byte 00
      frame starts 7.000 7.000 ms apart; idle before each frame 4.000 4.000 ms; gaps between bytes 0 us
      every edge within 0 ns of its byte's 10 us grid
      the reader saw no error
    |}]
;;

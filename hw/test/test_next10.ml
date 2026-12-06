(* More protocols of docs/post-freeze/next.md: bidirectional DShot and the Dreamcast Maple bus.
   Firmware only, on the chip as it was frozen, run on the engine RTL in lockstep with the model
   against a model of the other end written from the protocol's public documents. *)
open! Core
open Pemu

(* ---------------- Bidirectional DShot ---------------- *)

(* bdshot.s, used by a host that follows the program's host note: the wire on uio[0], driven by
   the chip or the ESC, pulled up otherwise. Each step: the ESC's period in us (65535: stopped),
   then the frame word; the host reads the two words of each frame. [first] words go before the
   frames (the rate). *)
let bdshot_run ?(first = []) ~esc steps =
  let ls = Lockstep.create (Post_util.load "bdshot.s") in
  let line = ref 1
  and cycle = ref 0 in
  let tick ?send () =
    let read, wrote = Lockstep.step ?send ~receive:true ls { Model.Pads.zero with uio_in = !line } in
    line := Bdshot_node.step esc ~cycle:!cycle ~oe:(Lockstep.uio_oe ls land 1) ~out:(Lockstep.uio_out ls land 1);
    incr cycle;
    read, wrote
  in
  let send w =
    let n = ref 0 in
    while not (snd (tick ~send:w ())) do
      incr n;
      if !n > 100_000 then failwith "the inbox never took a word"
    done
  in
  List.iter first ~f:send;
  List.map steps ~f:(fun (period, word) ->
    esc.Bdshot_node.period_us <- period;
    send word;
    let got = ref [] and n = ref 0 in
    while List.length !got < 2 && !n < 50_000 do
      Option.iter (fst (tick ())) ~f:(fun r -> got := r :: !got);
      incr n
    done;
    List.rev !got)
;;

let bdshot_steps =
  [ 1000, 0x0800 lor 48 (* the lowest throttle, telemetry asked *)
  ; 65535, 0x0000 (* stopped, a command frame *)
  ; 100, 0x0800 lor 1046
  ; 37, 2047
  ; 20000, 0x0800 lor 500
  ; 511, 1500
  ; 512, 0x0800 lor 1000
  ]
;;

let bdshot_report ?(rate = 600) ?first ?reply_us ?(reply = true) name =
  let esc = Bdshot_node.create ~rate ?reply_us ~reply ~period_us:0 () in
  let got = bdshot_run ?first ~esc bdshot_steps in
  let want =
    List.map bdshot_steps ~f:(fun (p, _) ->
      if not reply then [ 1; 0 ] else [ 0; (if p >= 65535 then 0xFFF else Bdshot_node.encode_period p) ])
  in
  let frames = Bdshot_node.frames esc in
  let sent = List.map frames ~f:(fun f -> f.Bdshot_node.bits lsr 4) in
  let asked = List.map bdshot_steps ~f:(fun (_, w) -> ((w land 0x7FF) lsl 1) lor ((w lsr 11) land 1)) in
  printf "%s:\n" name;
  printf "  frames: %s; replies read back: %s\n"
    (if [%equal: int list] sent asked then sprintf "%d, each the throttle and telemetry bit asked for" (List.length frames)
     else "WRONG: " ^ String.concat ~sep:" " (List.map sent ~f:(sprintf "%03x")))
    (if [%equal: int list list] got want then "every one right"
     else "WRONG: " ^ String.concat ~sep:" | " (List.map got ~f:(fun l -> String.concat ~sep:" " (List.map l ~f:(sprintf "%04x")))));
  let us c = Float.of_int c /. 50. in
  let r l = String.concat ~sep:" " (List.map (List.sort l ~compare:Int.compare) ~f:(fun c -> sprintf "%.2f" (us c))) in
  printf "  low for a 0: %s us; for a 1: %s us; frame %s us; from a frame's end to the next frame %s\n"
    (r esc.Bdshot_node.low0) (r esc.Bdshot_node.low1)
    (r (List.dedup_and_sort (List.map frames ~f:(fun f -> f.Bdshot_node.length)) ~compare:Int.compare))
    (match esc.Bdshot_node.gaps with [] -> "-" | g -> sprintf "at least %.1f us" (us (List.fold g ~init:Int.max_value ~f:Int.min)));
  match Bdshot_node.errors esc with
  | [] -> print_endline "  the ESC saw no error"
  | e -> List.iter (List.take e 5) ~f:(printf "  ESC: %s\n")
;;

let%expect_test "bdshot.s, written from isa.md, info.md and the bidirectional DShot documents alone, against an ESC written from them" =
  bdshot_report "DShot600, the ESC answering 30 us after the frame";
  (* the sources give 30, 30 to 40, and 20 to 35 us *)
  bdshot_report ~reply_us:20. "DShot600, the ESC answering after 20 us";
  bdshot_report ~reply_us:40. "DShot600, the ESC answering after 40 us";
  bdshot_report ~rate:150 ~first:[ 0x8000 ] "DShot150";
  bdshot_report ~rate:300 ~first:[ 0x8001 ] "DShot300";
  bdshot_report ~rate:1200 ~first:[ 0x8003 ] "DShot1200";
  bdshot_report ~reply:false "DShot600, an ESC that does not answer";
  [%expect {|
    DShot600, the ESC answering 30 us after the frame:
      frames: 7, each the throttle and telemetry bit asked for; replies read back: every one right
      low for a 0: 0.62 0.64 us; for a 1: 1.24 1.26 us; frame 26.66 us; from a frame's end to the next frame at least 80.9 us
      the ESC saw no error
    DShot600, the ESC answering after 20 us:
      frames: 7, each the throttle and telemetry bit asked for; replies read back: every one right
      low for a 0: 0.62 0.64 us; for a 1: 1.24 1.26 us; frame 26.66 us; from a frame's end to the next frame at least 70.9 us
      the ESC saw no error
    DShot600, the ESC answering after 40 us:
      frames: 7, each the throttle and telemetry bit asked for; replies read back: every one right
      low for a 0: 0.62 0.64 us; for a 1: 1.24 1.26 us; frame 26.66 us; from a frame's end to the next frame at least 90.9 us
      the ESC saw no error
    DShot150:
      frames: 7, each the throttle and telemetry bit asked for; replies read back: every one right
      low for a 0: 2.50 us; for a 1: 5.00 us; frame 106.66 us; from a frame's end to the next frame at least 163.4 us
      the ESC saw no error
    DShot300:
      frames: 7, each the throttle and telemetry bit asked for; replies read back: every one right
      low for a 0: 1.24 1.26 us; for a 1: 2.50 us; frame 53.34 us; from a frame's end to the next frame at least 108.4 us
      the ESC saw no error
    DShot1200:
      frames: 7, each the throttle and telemetry bit asked for; replies read back: every one right
      low for a 0: 0.30 0.32 us; for a 1: 0.62 0.64 us; frame 13.34 us; from a frame's end to the next frame at least 67.1 us
      the ESC saw no error
    DShot600, an ESC that does not answer:
      frames: 7, each the throttle and telemetry bit asked for; replies read back: every one right
      low for a 0: 0.62 0.64 us; for a 1: 1.24 1.26 us; frame 26.66 us; from a frame's end to the next frame at least 123.7 us
      the ESC saw no error
    |}]
;;

(* ---------------- Dreamcast Maple bus ---------------- *)

(* maple.s, used by a host that follows the program's host note: SDCKA on uio[0], SDCKB on uio[1],
   driven by the chip while it sends and released while it listens; the controller drives them
   while it answers; pull-ups otherwise. Each step: a change to the pad, the words, and how many
   words come back. *)
let maple_run ?record ?reply_us ?phase_ns pad steps =
  let ls = Lockstep.create (Post_util.load "maple.s") in
  Option.iter record ~f:(fun name -> Lockstep.record ls ~ns_per_cycle:20. name);
  let m = Maple_node.create ?reply_us ?phase_ns pad in
  let a = ref 1
  and b = ref 1
  and cycle = ref 0 in
  let out =
    List.map steps ~f:(fun (before, words, n) ->
      before ();
      let pending = Queue.of_list words in
      let got = Queue.create () in
      let start = !cycle in
      while ((not (Queue.is_empty pending)) || Queue.length got < n) && !cycle - start < 400_000 do
        let send = Queue.peek pending in
        let read, wrote = Lockstep.step ?send ~receive:true ls { Model.Pads.zero with uio_in = !a lor (!b lsl 1) } in
        if wrote then ignore (Queue.dequeue_exn pending : int);
        Option.iter read ~f:(Queue.enqueue got);
        let oe = Lockstep.uio_oe ls
        and o = Lockstep.uio_out ls in
        let drive k = if (oe lsr k) land 1 = 1 then Some ((o lsr k) land 1) else None in
        let na, nb = Maple_node.step m ~cycle:!cycle ~host_a:(drive 0) ~host_b:(drive 1) in
        a := na;
        b := nb;
        incr cycle
      done;
      Queue.to_list got)
  in
  (* for the sigrok check: every byte of every frame on the bus, in order *)
  Lockstep.note ls "bytes" (List.concat (List.rev m.Maple_node.bus));
  m, out
;;

(* what the host note says the program pushes for a reply frame (its wire bytes) *)
let maple_expect bytes =
  let b = Array.of_list bytes in
  let n = b.(0) in
  let words = List.init n ~f:(fun k -> b.(4 + (4 * k)) lor (b.(5 + (4 * k)) lsl 8) lor (b.(6 + (4 * k)) lsl 16) lor (b.(7 + (4 * k)) lsl 24)) in
  [ (b.(3) lsl 8) lor b.(2); (b.(1) lsl 8) lor n ] @ List.concat_map words ~f:(fun w -> [ w lsr 16; w land 0xFFFF ]) @ [ 0 ]
;;

let no_reply = [ 0xFFFF; 0x0000; 0x0004 ]

let maple_report ?record ?reply_us ?phase_ns name =
  let pad = { Maple_node.buttons = 0; ltrig = 0; rtrig = 0; lx = 128; ly = 128; rx = 128; ry = 128 } in
  let set ~buttons ~l ~r ~lx ~ly () =
    pad.buttons <- buttons;
    pad.ltrig <- l;
    pad.rtrig <- r;
    pad.lx <- lx;
    pad.ly <- ly
  in
  let nothing () = () in
  let txn ?(before = nothing) ~cmd ~dst payload n = before, [ 0x1000 lor List.length payload; (cmd lsl 8) lor dst; 0x0000 ] @ List.concat_map payload ~f:(fun w -> [ w lsr 16; w land 0xFFFF ]), n in
  let cond = 2 + 6 + 1 in
  let steps =
    [ txn ~cmd:0x09 ~dst:0x20 [ 1 ] 3 (* before any device info: no answer *)
    ; txn ~cmd:0x01 ~dst:0x20 [] (2 + 56 + 1)
    ; txn ~before:(set ~buttons:0x040C ~l:0 ~r:255 ~lx:10 ~ly:250) ~cmd:0x09 ~dst:0x20 [ 1 ] cond (* A, Start, X *)
    ; txn ~before:(set ~buttons:0x00F3 ~l:128 ~r:0 ~lx:128 ~ly:0) ~cmd:0x09 ~dst:0x20 [ 1 ] cond (* C, B, the pad *)
    ; txn ~cmd:0x09 ~dst:0x20 [ 2 ] 3 (* a function code it does not have *)
    ; txn ~cmd:0x0B ~dst:0x20 [] 3 (* a command it does not know *)
    ; txn ~cmd:0x01 ~dst:0x60 [] 3 (* port B: nobody there *)
    ]
  in
  let m, got = maple_run ?record ?reply_us ?phase_ns pad steps in
  let replies = Maple_node.replies m in
  (* the expected words: the controller's replies, in order, and no-reply where there was none *)
  let answered = [ false; true; true; true; true; true; false ] in
  let rec pair ans reps =
    match ans, reps with
    | false :: rest, _ -> no_reply :: pair rest reps
    | true :: rest, r :: reps -> maple_expect r :: pair rest reps
    | true :: _, [] -> [ [] ]
    | [], _ -> []
  in
  let want = pair answered replies in
  let ok = List.length got = List.length want && List.for_all2_exn got want ~f:[%equal: int list] in
  printf "%s:\n" name;
  printf "  %d transactions, %d answered: %s\n" (List.length steps) (List.length replies)
    (if ok then "every word the program pushed as its host note says, statuses included"
     else "WRONG:\n    " ^ String.concat ~sep:"\n    " (List.map got ~f:(fun l -> String.concat ~sep:" " (List.map (List.take l 8) ~f:(sprintf "%04x")))));
  printf "  host frames the controller read: %s\n"
    (String.concat ~sep:", " (List.map (Maple_node.frames m) ~f:(fun f -> sprintf "%02x to %02x" (List.nth_exn f 3) (List.nth_exn f 2))));
  printf "  the host's edges: at least %d ns apart on one line, %d ns between the lines\n" (m.Maple_node.min_same * 20)
    (m.Maple_node.min_other * 20);
  match Maple_node.errors m with
  | [] -> print_endline "  the controller saw no error"
  | e -> List.iter (List.take e 5) ~f:(printf "  controller: %s\n")
;;

let%expect_test "maple.s, written from isa.md, info.md and the public Maple bus documents alone, against a controller written from them" =
  maple_report ~record:"maple" "a controller answering 56 us after the host's frame, 250 ns phases";
  maple_report ~reply_us:159. "a slower one: 159 us";
  maple_report ~phase_ns:500 "a controller with 500 ns phases";
  [%expect {|
    a controller answering 56 us after the host's frame, 250 ns phases:
      7 transactions, 5 answered: every word the program pushed as its host note says, statuses included
      host frames the controller read: 09 to 20, 01 to 20, 09 to 20, 09 to 20, 09 to 20, 0b to 20, 01 to 60
      the host's edges: at least 260 ns apart on one line, 260 ns between the lines
      the controller saw no error
    a slower one: 159 us:
      7 transactions, 5 answered: every word the program pushed as its host note says, statuses included
      host frames the controller read: 09 to 20, 01 to 20, 09 to 20, 09 to 20, 09 to 20, 0b to 20, 01 to 60
      the host's edges: at least 260 ns apart on one line, 260 ns between the lines
      the controller saw no error
    a controller with 500 ns phases:
      7 transactions, 5 answered: every word the program pushed as its host note says, statuses included
      host frames the controller read: 09 to 20, 01 to 20, 09 to 20, 09 to 20, 09 to 20, 0b to 20, 01 to 60
      the host's edges: at least 260 ns apart on one line, 260 ns between the lines
      the controller saw no error
    |}]
;;

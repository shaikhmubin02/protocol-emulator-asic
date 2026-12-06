(* More protocols of docs/post-freeze/next.md: a digital caliper's clock-and-data output.
   Firmware only, on the chip as it was taped out, run on the engine RTL in lockstep with the model
   against a reader written from the protocol's documents. The program stays quiet for its first
   300 ms, so this run is long (about 16 million cycles). *)
open! Core
open Pemu

(* caliper.s, used by a host that follows the program's host note: CLK on uo[0], DATA on uo[1].
   [setup] pairs are written during the first 300 ms, 2 ms apart (the program looks at the inbox
   every 0.5 ms, so the inbox is empty each time); after the first burst the [switch] pairs are
   written, and the reader is told the format from then on. The run ends when the reader has
   seen [n] bursts. *)
let caliper_run ~setup ~switch ~n =
  let ls = Lockstep.create (Post_util.load "caliper.s") in
  let m = Caliper_node.create Caliper_node.A in
  let cycle = ref 0 in
  let pending = Queue.create () in
  List.iteri setup ~f:(fun i (a, b) -> Queue.enqueue pending ((i + 1) * 100_000, a); Queue.enqueue pending ((i + 1) * 100_000, b));
  let switched = ref false in
  while List.length (Caliper_node.bursts m) < n && !cycle < 25_000_000 do
    if (not !switched) && List.length (Caliper_node.bursts m) = 1
    then (
      switched := true;
      let fmt, pairs = switch in
      m.format <- fmt;
      List.iter pairs ~f:(fun (a, b) -> Queue.enqueue pending (!cycle, a); Queue.enqueue pending (!cycle, b)));
    let send =
      match Queue.peek pending with
      | Some (at, w) when !cycle >= at -> Some w
      | _ -> None
    in
    let _, wrote = Lockstep.step ?send ls Model.Pads.zero in
    if wrote then ignore (Queue.dequeue_exn pending : int * int);
    let uo = Lockstep.uo ls in
    Caliper_node.step m ~cycle:!cycle ~clk:(uo land 1) ~data:((uo lsr 1) land 1);
    incr cycle
  done;
  m
;;

let%expect_test "caliper.s, written from isa.md, info.md and the caliper documents alone, against a reader written from them" =
  let m =
    caliper_run
      ~setup:
        [ 0x3456, 0x0012 (* word 1 = 123456h *)
        ; 0xFEDC, 0x1000 (* word 2 = 00FEDCh *)
        ; 0x0002, 0x2001 (* format A, word 2 inverted (Robot Room: "the second group has the bits inverted"), 2 ms idle *)
        ]
      ~switch:
        ( Caliper_node.B
        , [ 0x04D2, 0x0010 (* the stream: -12.34 mm, 1234 with the sign bit (bit 20) set *)
          ; 0x0001, 0x200A (* format B, 20 ms idle after its burst *)
          ] )
      ~n:2
  in
  let us c = Float.of_int c /. 50. in
  List.iter (Caliper_node.bursts m) ~f:(fun b ->
    printf "burst at %.3f ms: %s; start pause %.2f us%s\n"
      (Float.of_int b.Caliper_node.start /. 50_000.)
      (String.concat ~sep:" " (List.map b.Caliper_node.words ~f:(sprintf "%06x")))
      (us b.Caliper_node.start_pause)
      (match b.Caliper_node.word_gaps with [] -> "" | g -> sprintf ", between the words %s us" (String.concat ~sep:" " (List.map g ~f:(fun g -> sprintf "%.2f" (us g))))));
  printf "bit periods %s us; clock high %s us\n"
    (String.concat ~sep:" " (List.map (List.sort m.Caliper_node.periods ~compare:Int.compare) ~f:(fun p -> sprintf "%.2f" (us p))))
    (String.concat ~sep:" " (List.map (List.sort m.Caliper_node.highs ~compare:Int.compare) ~f:(fun p -> sprintf "%.2f" (us p))));
  (match Caliper_node.errors m with
   | [] -> print_endline "the reader saw no error"
   | e -> List.iter (List.take e 5) ~f:(printf "reader: %s\n"));
  [%expect {|
    burst at 300.057 ms: 123456 ff0123; start pause 55.00 us, between the words 110.00 us
    burst at 302.854 ms: 1004d2; start pause 574.94 us
    bit periods 13.02 300.00 800.00 us; clock high 6.50 150.00 650.00 us
    the reader saw no error
    |}]
;;

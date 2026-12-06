(* More protocols of docs/post-freeze/next.md: Sony SIRC. Firmware only, on the chip as it was
   taped out, run on the engine RTL in lockstep with the model against a receiver written from
   the protocol's documents. A frame repeats every 45 ms (2,250,000 cycles), so these runs are
   long. *)
open! Core
open Pemu

(* sirc.s, used by a host that follows the program's host note: the LED on uo[0], active high.
   [words] are (cycle, word): the word is written at that many cycles after the LED's first
   rising edge (the first at once). The run ends [until] cycles after that edge. *)
let sirc_run words ~until =
  let ls = Lockstep.create (Post_util.load "sirc.s") in
  let m = Sirc_node.create () in
  let cycle = ref 0
  and first = ref None in
  let pending = Queue.of_list words in
  let continue = ref true in
  while !continue do
    let send =
      match Queue.peek pending with
      | Some (at, w) when at = 0 || Option.value_map !first ~default:false ~f:(fun f -> !cycle >= f + at) -> Some w
      | _ -> None
    in
    let _, wrote = Lockstep.step ?send ls Model.Pads.zero in
    if wrote then ignore (Queue.dequeue_exn pending : int * int);
    let led = Lockstep.uo ls land 1 in
    if led = 1 && Option.is_none !first then first := Some !cycle;
    Sirc_node.step m ~cycle:!cycle ~led;
    incr cycle;
    match !first with
    | Some f when !cycle >= f + until -> continue := false
    | None when !cycle > 1_000_000 -> failwith "the LED never came on"
    | _ -> ()
  done;
  m, Option.value_exn !first
;;

let sirc_report words ~until ~want =
  let m, first = sirc_run words ~until in
  let frames = Sirc_node.frames m in
  let got = List.map frames ~f:(fun f -> Sirc_node.command_address f.Sirc_node.bits) in
  printf "words %s:\n" (String.concat ~sep:", " (List.map words ~f:(fun (_, w) -> sprintf "%04x" w)));
  List.iter frames ~f:(fun f ->
    let c, a = Sirc_node.command_address f.Sirc_node.bits in
    printf "  frame at %.3f ms: %d bits%s\n"
      (Float.of_int (f.Sirc_node.f_start - first) /. 50_000.)
      (List.length f.Sirc_node.bits)
      (if List.length f.Sirc_node.bits = 12 then sprintf ", command %02x, address %02x" c a else ""));
  printf "  the frames the host asked for, and no others: %s\n"
    (if [%equal: (int * int) list] got want then "yes" else "NO");
  let us c = Float.of_int c /. 50. in
  printf "  carrier periods %s us; pulses high %s us; pulses per burst: %s\n"
    (String.concat ~sep:" " (List.map (List.sort m.Sirc_node.periods ~compare:Int.compare) ~f:(fun p -> sprintf "%.2f" (us p))))
    (String.concat ~sep:" " (List.map (List.sort m.Sirc_node.highs ~compare:Int.compare) ~f:(fun p -> sprintf "%.2f" (us p))))
    (String.concat ~sep:" " (List.map (List.sort m.Sirc_node.burst_pulses ~compare:Int.compare) ~f:Int.to_string));
  printf "  longest burst %.0f us; shortest gap between frames %s\n" (us m.Sirc_node.longest_burst)
    (Option.value_map m.Sirc_node.shortest_gap_between_frames ~default:"-" ~f:(fun g -> sprintf "%.2f ms" (us g /. 1000.)));
  match Sirc_node.errors m with
  | [] -> print_endline "  the receiver saw no error"
  | e -> List.iter (List.take e 5) ~f:(printf "  receiver: %s\n")
;;

let%expect_test "sirc.s, written from isa.md, info.md and the SIRC documents alone, against a receiver written from them, within their timing limits" =
  (* the example of ST's AN4834: command 26h, address Ah; two frames *)
  sirc_report [ 0, 0x2526 ] ~until:3_500_000 ~want:[ 0x26, 0x0a; 0x26, 0x0a ];
  (* repeat until stopped; during the first frame a new code (all ones, the longest frame), during
     the second a stop: the second frame must carry the new code on the 45 ms grid, and no third
     frame follow *)
  sirc_report [ 0, 0xF526; 500_000, 0xFFFF; 2_750_000, 0x0000 ] ~until:4_600_000 ~want:[ 0x26, 0x0a; 0x7f, 0x1f ];
  [%expect {|
    words 2526:
      frame at 0.000 ms: 12 bits, command 26, address 0a
      frame at 45.000 ms: 12 bits, command 26, address 0a
      the frames the host asked for, and no others: yes
      carrier periods 24.88 25.00 us; pulses high 6.12 6.24 us; pulses per burst: 24 48 96
      longest burst 2400 us; shortest gap between frames 25.20 ms
      the receiver saw no error
    words f526, ffff, 0000:
      frame at 0.000 ms: 12 bits, command 26, address 0a
      frame at 45.000 ms: 12 bits, command 7f, address 1f
      the frames the host asked for, and no others: yes
      carrier periods 24.88 25.00 us; pulses high 6.12 6.24 us; pulses per burst: 24 48 96
      longest burst 2400 us; shortest gap between frames 25.20 ms
      the receiver saw no error
    |}]
;;

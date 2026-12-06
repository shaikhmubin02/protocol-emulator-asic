(* More protocols of docs/post-freeze/next.md: ISO/IEC 14443 type A reader-to-card frames.
   Firmware only, on the chip as it was frozen, run on the engine RTL in lockstep with the model
   against a card's receiver written from the protocol's free documents. *)
open! Core
open Pemu

(* miller.s, used by a host that follows the program's host note: the envelope on uo[0]. Each
   frame: its header word and data words; the host waits for the 0x0001 the program pushes after
   each frame, then 200 us more, the room a card's answer needs ("must keep at least 1172/fc
   (86.4 us) between the card's last modulation and the next start of communication"). *)
let miller_run ?record frames =
  let ls = Lockstep.create (Post_util.load "miller.s") in
  Option.iter record ~f:(fun name -> Lockstep.record ls ~ns_per_cycle:20. name);
  let m = Miller_node.create () in
  let cycle = ref 0 in
  let replies =
    List.map frames ~f:(fun words ->
      let pending = Queue.of_list words in
      let got = ref None
      and start = !cycle in
      while (Option.is_none !got || not (Queue.is_empty pending)) && !cycle - start < 1_500_000 do
        let send = Queue.peek pending in
        let read, wrote = Lockstep.step ?send ~receive:true ls Model.Pads.zero in
        if wrote then ignore (Queue.dequeue_exn pending : int);
        Option.iter read ~f:(fun r -> got := Some r);
        Miller_node.step m ~cycle:!cycle ~env:(Lockstep.uo ls land 1);
        incr cycle
      done;
      for _ = 1 to 10_000 do
        ignore (Lockstep.step ls Model.Pads.zero : int option * bool);
        Miller_node.step m ~cycle:!cycle ~env:(Lockstep.uo ls land 1);
        incr cycle
      done;
      Option.value !got ~default:(-1))
  in
  (* the line after the last frame, so the card sees it end *)
  for _ = 1 to 5000 do
    ignore (Lockstep.step ls Model.Pads.zero : int option * bool);
    Miller_node.step m ~cycle:!cycle ~env:(Lockstep.uo ls land 1);
    incr cycle
  done;
  (* for the sigrok check: each frame's bits as the card read them *)
  Lockstep.note ls "bits" (List.concat_map (Miller_node.frames m) ~f:(fun f -> f.Miller_node.bits));
  m, replies
;;

(* a frame as the host note writes it: N bits, the CRC flag, the bytes *)
let frame ?(crc = false) n bytes = (0x1000 lor (if crc then 0x100 else 0) lor n) :: bytes

let%expect_test "miller.s, written from isa.md, info.md and the ISO 14443-A documents that are free alone, against a card's receiver written from them" =
  (* the model's CRC_A on ECMA-340's two worked examples *)
  printf "CRC_A of 00 00: %s; of 12 34: %s (ECMA-340: A0 1E and 26 CF)\n"
    (String.concat ~sep:" " (List.map (Miller_node.crc_a [ 0; 0 ]) ~f:(sprintf "%02X")))
    (String.concat ~sep:" " (List.map (Miller_node.crc_a [ 0x12; 0x34 ]) ~f:(sprintf "%02X")));
  let uid = [ 0x35; 0x20; 0xEF; 0xAD; 0x35 lxor 0x20 lxor 0xEF lxor 0xAD ] in
  let frames =
    [ "REQA", frame 7 [ 0x26 ], `Short 0x26
    ; "WUPA", frame 7 [ 0x52 ], `Short 0x52
    ; "anticollision", frame 16 [ 0x93; 0x20 ], `Bytes [ 0x93; 0x20 ]
    ; "anticollision, split inside a byte", frame 20 [ 0x93; 0x24; 0x05 ], `Bits ([ 0x93; 0x24 ], [ 1; 0; 1; 0 ])
    ; "select", frame ~crc:true 56 (0x93 :: 0x70 :: uid), `Bytes ((0x93 :: 0x70 :: uid) @ Miller_node.crc_a (0x93 :: 0x70 :: uid))
    ; "HLTA", frame ~crc:true 16 [ 0x50; 0x00 ], `Bytes [ 0x50; 0x00; 0x57; 0xCD ]
    ; "ECMA-340 example 1", frame ~crc:true 16 [ 0x00; 0x00 ], `Bytes [ 0x00; 0x00; 0xA0; 0x1E ]
    ; "ECMA-340 example 2", frame ~crc:true 16 [ 0x12; 0x34 ], `Bytes [ 0x12; 0x34; 0x26; 0xCF ]
    ]
  in
  let m, replies = miller_run ~record:"miller" (List.map frames ~f:(fun (_, w, _) -> w)) in
  let got = Miller_node.frames m in
  let first = (List.hd_exn got).Miller_node.start in
  printf "first frame %.2f ms after the start; replies %s\n" (Float.of_int first /. 50_000.)
    (String.concat ~sep:" " (List.map replies ~f:(sprintf "%04x")));
  if List.length got <> List.length frames
  then
    List.iter got ~f:(fun f ->
      printf "  seen at %d: %d bits, %s\n" f.Miller_node.start (List.length f.Miller_node.bits) f.Miller_node.seqs);
  List.iter2_exn (List.take frames (List.length got)) (List.take got (List.length frames)) ~f:(fun (name, _, want) f ->
    let bits_of bytes = List.concat_map bytes ~f:(fun b -> List.init 8 ~f:(fun i -> (b lsr i) land 1) @ [ 1 - (Int.popcount b land 1) ]) in
    let ok =
      match want with
      | `Short v -> f.Miller_node.short && [%equal: int list] f.Miller_node.bits (List.init 7 ~f:(fun i -> (v lsr i) land 1))
      | `Bytes b -> [%equal: int list] f.Miller_node.bytes b && f.Miller_node.parity_ok
      | `Bits (b, rest) -> [%equal: int list] f.Miller_node.bits (bits_of b @ rest)
    in
    printf "  %-36s %s  %s\n" name (if ok then "read right" else "WRONG") f.Miller_node.seqs);
  if List.length got <> List.length frames then printf "  %d frames seen, %d sent\n" (List.length got) (List.length frames);
  let gaps = List.map2_exn (List.drop_last_exn got) (List.tl_exn got) ~f:(fun a b -> b.Miller_node.start - a.Miller_node.start) in
  printf "pauses %s us; each within %d ns of its place; frames %.1f us apart at least, start to start\n"
    (String.concat ~sep:" " (List.map (List.sort m.Miller_node.widths ~compare:Int.compare) ~f:(fun w -> sprintf "%.2f" (Float.of_int w /. 50.))))
    (20 * List.fold m.Miller_node.offs ~init:0 ~f:(fun a o -> Int.max a (abs o)))
    (Float.of_int (List.fold gaps ~init:Int.max_value ~f:Int.min) /. 50.);
  (match Miller_node.errors m with
   | [] -> print_endline "the card saw no error"
   | e -> List.iter (List.take e 5) ~f:(printf "card: %s\n"));
  [%expect {|
    CRC_A of 00 00: A0 1E; of 12 34: 26 CF (ECMA-340: A0 1E and 26 CF)
    first frame 5.20 ms after the start; replies 0001 0001 0001 0001 0001 0001 0001 0001
      REQA                                 read right  ZZXXYZXYZYY
      WUPA                                 read right  ZZXYZXYXYY
      anticollision                        read right  ZXXYZXYZXXYZZZZXYZZZYY
      anticollision, split inside a byte   read right  ZXXYZXYZXXYZXYZXYZXXYXYZYY
      select                               read right  ZXXYZXYZXXYZZZXXXYZXYXYXXYZXYZZZZXYZZXXXXYXXXYXYXXYXYXYXXXYXYXYZXYZZXYZXYZXXXXYXXXYY
      HLTA                                 read right  ZZZZZXYXYXYZZZZZZZXXXXYXYXYZXYXXYZXXYZYY
      ECMA-340 example 1                   read right  ZZZZZZZZZXYZZZZZZZXYZZZZXYXXYXXXXYZZXYY
      ECMA-340 example 2                   read right  ZZXYZXYZZXYZXYXXYZZZXXYZXYZZXXXXYZXXXYY
    pauses 2.50 us; each within 40 ns of its place; frames 517.9 us apart at least, start to start
    the card saw no error
    |}]
;;

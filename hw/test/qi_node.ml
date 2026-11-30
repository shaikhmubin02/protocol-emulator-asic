(* The demodulated side of a Qi power transmitter: it reads the packets a power receiver sends, as
   The Qi Wireless Power Transfer System, Power Class 0 Specification, Parts 1 and 2: Interface
   Definitions, version 1.2.3 (Wireless Power Consortium) describes them:
   - 5.2.2.2: differential bi-phase, f_CLK = 2 kHz +- 4%: a ONE is two transitions, at the start
     and in the middle of the bit; a ZERO is one, at the start;
   - 5.2.2.3: 11-bit bytes, a ZERO start bit, 8 data bits LSB first, odd parity, a ONE stop bit;
   - 5.2.2.4: a packet is correct if at least 4 preamble bits are followed by a start bit, no byte
     has a parity error, the checksum byte's stop bit is there, and the checksum (the XOR of the
     header and the message bytes, 5.2.2.4.3) is consistent; Table 25 gives the message size from
     the header;
   - 5.1.3: the start of a packet is the first edge of the header's start bit, its end the second
     edge of the checksum's stop bit, the start of its preamble the first edge of the preamble's
     first bit; Table 17: the next preamble does not start within t_silent (6 ms at least) after
     the end of a packet, and the next packet starts t_start (11.5 to 19 ms) after it.
   The line is one value a cycle; [bit] is the nominal bit time in cycles. A transition counts as
   in the middle of a bit if it comes 3/8 to 5/8 of a bit after the bit's start, and as the next
   bit's start 3/4 to 5/4 of a bit after it: the 4% tolerance is well inside both. *)
open! Core

let message_size h =
  if h < 0x20 then 1 + (h / 32)
  else if h < 0x80 then 2 + ((h - 32) / 16)
  else if h < 0xE0 then 8 + ((h - 128) / 8)
  else 20 + ((h - 224) / 4)
;;

type packet =
  { preamble_start : int
  ; start : int
  ; end_ : int
  ; preamble_bits : int
  ; header : int
  ; message : int list
  ; checksum : int
  }

type t =
  { packets : packet list (* the ones received correctly *)
  ; errors : string list (* why a packet was discarded *)
  ; intervals : int list (* cycles between transitions inside packets, each length once *)
  }

let read ~bit line =
  let n = Array.length line in
  let edges = Queue.create () in
  for c = 1 to n - 1 do
    if line.(c) <> line.(c - 1) then Queue.enqueue edges c
  done;
  let edges = Queue.to_array edges in
  let ne = Array.length edges in
  let within lo hi d = d * 8 >= lo * bit && d * 8 <= hi * bit in
  let errors = ref []
  and packets = ref []
  and intervals = Int.Hash_set.create () in
  (* bits from edge i: (value, index of the next bit's start edge, index of the bit's last edge) *)
  let bit_at i =
    if i + 1 >= ne
    then None
    else (
      let d = edges.(i + 1) - edges.(i) in
      if within 3 5 d then Some (1, i + 2, i + 1)
      else if within 6 10 d then Some (0, i + 1, i)
      else None)
  in
  let i = ref 0 in
  while !i < ne do
    (* a preamble: ONE bits, then the header's start bit *)
    let start_i = !i in
    let ones = ref 0
    and j = ref !i
    and found = ref None in
    let stop = ref false in
    while not !stop do
      match bit_at !j with
      | Some (1, next, _) ->
        incr ones;
        j := next
      | Some (0, _, _) when !ones >= 4 ->
        found := Some !j;
        stop := true
      | _ -> stop := true
    done;
    match !found with
    | None -> i := Int.max (!j + 1) (start_i + 1)
    | Some hs ->
      (* bytes from edge hs *)
      let pos = ref hs
      and bytes = ref []
      and bad = ref None
      and last_edge = ref hs
      and want = ref None in
      while Option.is_none !bad && Option.value_map !want ~default:true ~f:(fun w -> List.length !bytes < w) do
        let bits = ref [] in
        for _ = 1 to 11 do
          if Option.is_none !bad
          then (
            match bit_at !pos with
            | Some (v, next, last) ->
              bits := v :: !bits;
              last_edge := last;
              pos := next
            | None -> bad := Some (sprintf "no bit at cycle %d" (if !pos < ne then edges.(!pos) else n)))
        done;
        if Option.is_none !bad
        then (
          let b = Array.of_list (List.rev !bits) in
          let data = List.foldi (Array.to_list (Array.sub b ~pos:1 ~len:8)) ~init:0 ~f:(fun k acc v -> acc lor (v lsl k)) in
          let ones = Array.count (Array.sub b ~pos:1 ~len:8) ~f:(fun v -> v = 1) in
          if b.(0) <> 0 then bad := Some (sprintf "byte %d: start bit is a ONE" (List.length !bytes))
          else if b.(9) <> Bool.to_int (ones % 2 = 0) then bad := Some (sprintf "byte %d: parity error" (List.length !bytes))
          else if b.(10) <> 1 then bad := Some (sprintf "byte %d: stop bit is a ZERO" (List.length !bytes))
          else (
            bytes := !bytes @ [ data ];
            if List.length !bytes = 1 then want := Some (message_size data + 2)))
      done;
      (match !bad with
       | Some e -> errors := sprintf "packet with its preamble at cycle %d: %s" edges.(start_i) e :: !errors
       | None ->
         let header = List.hd_exn !bytes in
         let message = List.drop_last_exn (List.tl_exn !bytes) in
         let checksum = List.last_exn !bytes in
         let c = List.fold (header :: message) ~init:0 ~f:( lxor ) in
         if c <> checksum
         then errors := sprintf "packet at cycle %d: checksum %02x, the bytes give %02x" edges.(hs) checksum c :: !errors
         else (
           for k = start_i to !last_edge - 1 do
             Hash_set.add intervals (edges.(k + 1) - edges.(k))
           done;
           packets
           := { preamble_start = edges.(start_i)
              ; start = edges.(hs)
              ; end_ = edges.(!last_edge)
              ; preamble_bits = !ones
              ; header
              ; message
              ; checksum
              }
              :: !packets));
      i := !last_edge + 1
  done;
  { packets = List.rev !packets
  ; errors = List.rev !errors
  ; intervals = List.sort (Hash_set.to_list intervals) ~compare:Int.compare
  }
;;

(* An SD card in SPI mode, written from the SD Physical Layer Simplified Specification (its SPI
   mode chapter): a high-capacity card, addressed in 512-byte blocks.

   - It powers up in SD mode and needs at least 74 clocks, with CS and MOSI high, before its
     first command. CMD0 with CS low puts it in SPI mode and in the idle state; the CRC of that
     CMD0 must be right, because the card is still in SD mode when it takes it.
   - A command is 6 bytes: 01 and the 6-bit command index, a 32-bit argument, a CRC7 and an end
     bit of 1. The card answers after one byte of 0xFF (the specification allows 1 to 8), R1
     first: bit 0 idle, bit 2 illegal command, bit 3 command CRC error.
   - In SPI mode the card checks CRCs only after CMD59 turns them on, except for CMD0 and CMD8,
     which it always checks.
   - CMD8 (the 2.7 to 3.6 V range and a check pattern) answers R7: R1 and 4 bytes that give back
     the range and the pattern. CMD55 makes the next command an application command. ACMD41
     starts initialization; R1 says idle until it is done (here at the third ACMD41). A
     high-capacity card becomes ready only if CMD8 came first and ACMD41 has HCS (bit 30) set.
     CMD58 answers R3: R1 and the OCR, whose bit 31 says power-up is done and bit 30 (CCS) that
     the card is high-capacity.
   - CMD17 reads a block: R1, then 0xFF while the card fetches it, the start token 0xFE, the 512
     bytes and their CRC16. CMD24 writes one: R1; the host sends at least one byte of 0xFF, the
     start token, 512 bytes and their CRC16; the card answers a data response, xxx00101 for
     accepted and xxx01011 for a CRC error, then holds MISO low while it is busy. CMD17 and CMD24
     before the card is ready are illegal commands.
   - The CRC7 is x^7 + x^3 + 1 and the CRC16 x^16 + x^12 + x^5 + 1, both starting from 0.

   It also notes when it became ready: until then the host may clock it at no more than the
   identification clock rate, 400 kHz. *)
open! Core

type state =
  | Sd_mode
  | Idle
  | Ready
[@@deriving equal]

type t =
  { clock : unit -> float (* the time now, ns *)
  ; blocks : (int, int array) Hashtbl.t
  ; out : int Queue.t
  ; mutable state : state
  ; mutable crc_on : bool
  ; mutable app : bool (* the next command is an application command *)
  ; mutable cmd8 : bool
  ; mutable acmd41s : int
  ; mutable cmd : int list (* the bytes of a command coming in, newest first *)
  ; mutable receiving : [ `No | `Token of int | `Data of int * int list ]
  ; mutable clocks : int (* clocks with CS high before the first command *)
  ; mutable ready_at : float option
  ; mutable seen : (bool * int * int * bool) list (* (application, index, argument, CRC right), newest first *)
  ; mutable errors : string list
  }

let create ~clock =
  { clock; blocks = Hashtbl.create (module Int); out = Queue.create (); state = Sd_mode
  ; crc_on = false; app = false; cmd8 = false; acmd41s = 0; cmd = []; receiving = `No
  ; clocks = 0; ready_at = None; seen = []; errors = [] }
;;

let error t s = t.errors <- s :: t.errors

(* bit by bit, the way the specification draws the shift registers *)
let crc7 bytes =
  List.fold bytes ~init:0 ~f:(fun crc b ->
    let c = ref crc in
    for k = 7 downto 0 do
      let top = (!c lsr 6) land 1 lxor ((b lsr k) land 1) in
      c := (!c lsl 1) land 0x7F lxor (top * 0x09)
    done;
    !c)
;;

let crc16 bytes =
  Array.fold bytes ~init:0 ~f:(fun crc b ->
    let c = ref crc in
    for k = 7 downto 0 do
      let top = (!c lsr 15) land 1 lxor ((b lsr k) land 1) in
      c := (!c lsl 1) land 0xFFFF lxor (top * 0x1021)
    done;
    !c)
;;

let block t n = Hashtbl.find t.blocks n |> Option.value ~default:(Array.create ~len:512 0)
let r1 t flags = flags lor if equal_state t.state Ready then 0 else 1

(* one byte of 0xFF, then the response *)
let respond t bytes =
  Queue.enqueue t.out 0xFF;
  List.iter bytes ~f:(Queue.enqueue t.out)
;;

let be32 v = [ (v lsr 24) land 0xFF; (v lsr 16) land 0xFF; (v lsr 8) land 0xFF; v land 0xFF ]

let execute t bytes =
  let idx = List.hd_exn bytes land 0x3F
  and arg = List.fold (List.sub bytes ~pos:1 ~len:4) ~init:0 ~f:(fun a b -> (a lsl 8) lor b)
  and crc_ok = List.last_exn bytes = (crc7 (List.take bytes 5) lsl 1) lor 1 in
  let app = t.app in
  t.app <- false;
  t.seen <- (app, idx, arg, crc_ok) :: t.seen;
  match t.state with
  | Sd_mode ->
    (* in SD mode only a good CMD0 with CS low counts; it gets no answer otherwise *)
    if idx = 0 && (not app) && crc_ok
    then (
      if t.clocks < 74 then error t (sprintf "only %d clocks before CMD0" t.clocks);
      t.state <- Idle;
      respond t [ 0x01 ])
    else error t (sprintf "command %d in SD mode" idx)
  | Idle | Ready ->
    let checked = t.crc_on || ((not app) && (idx = 0 || idx = 8)) in
    if checked && not crc_ok
    then respond t [ r1 t 0x08 ]
    else (
      match app, idx with
      | false, 0 ->
        t.state <- Idle;
        respond t [ 0x01 ]
      | false, 8 ->
        if (arg lsr 8) land 0xF <> 1 then error t "CMD8 for a voltage range other than 2.7 to 3.6 V";
        t.cmd8 <- true;
        respond t [ r1 t 0; 0x00; 0x00; 0x01; arg land 0xFF ]
      | false, 55 ->
        t.app <- true;
        respond t [ r1 t 0 ]
      | true, 41 ->
        t.acmd41s <- t.acmd41s + 1;
        if equal_state t.state Idle && t.cmd8 && (arg lsr 30) land 1 = 1 && t.acmd41s >= 3
        then (
          t.state <- Ready;
          t.ready_at <- Some (t.clock ()));
        respond t [ r1 t 0 ]
      | false, 58 ->
        let ocr = 0x00FF8000 lor if equal_state t.state Ready then 0xC0000000 else 0 in
        respond t (r1 t 0 :: be32 ocr)
      | false, 59 ->
        t.crc_on <- arg land 1 = 1;
        respond t [ r1 t 0 ]
      | false, 17 when equal_state t.state Ready ->
        let data = block t arg in
        let crc = crc16 data in
        respond t [ r1 t 0 ];
        List.iter ([ 0xFF; 0xFF; 0xFE ] @ Array.to_list data @ [ crc lsr 8; crc land 0xFF ])
          ~f:(Queue.enqueue t.out)
      | false, 24 when equal_state t.state Ready ->
        t.receiving <- `Token arg;
        respond t [ r1 t 0 ]
      | _ -> respond t [ r1 t 0x04 ])
;;

(* each byte from the host; gives the next byte to send *)
let byte t b =
  (match t.receiving with
   | `Token n ->
     if b = 0xFE then t.receiving <- `Data (n, []) else if b <> 0xFF then error t "not a start token"
   | `Data (n, acc) ->
     let acc = b :: acc in
     if List.length acc < 514
     then t.receiving <- `Data (n, acc)
     else (
       let all = List.rev acc in
       let data = Array.of_list (List.take all 512)
       and crc = (List.nth_exn all 512 lsl 8) lor List.nth_exn all 513 in
       t.receiving <- `No;
       if t.crc_on && crc16 data <> crc
       then Queue.enqueue t.out 0x0B
       else (
         Hashtbl.set t.blocks ~key:n ~data;
         (* accepted, then busy for a while *)
         List.iter [ 0x05; 0x00; 0x00; 0x00; 0x00 ] ~f:(Queue.enqueue t.out)))
   | `No ->
     if List.is_empty t.cmd
     then (
       (* 0xFF is the host clocking out an answer; a command starts with 01 *)
       if b land 0xC0 = 0x40 then t.cmd <- [ b ] else if b <> 0xFF then error t (sprintf "stray byte %02x" b))
     else (
       t.cmd <- b :: t.cmd;
       if List.length t.cmd = 6
       then (
         let bytes = List.rev t.cmd in
         t.cmd <- [];
         execute t bytes)));
  Option.value (Queue.dequeue t.out) ~default:0xFF
;;

let select (_ : t) = 0xFF

let deselect t =
  if not (List.is_empty t.cmd) then error t "CS rose in the middle of a command";
  (match t.receiving with
   | `No -> ()
   | `Token _ | `Data _ -> error t "CS rose in the middle of a block");
  Queue.clear t.out
;;

let clock_deselected t mosi =
  if equal_state t.state Sd_mode && List.is_empty t.seen
  then (
    if mosi <> 1 then error t "MOSI low during the clocks before CMD0";
    t.clocks <- t.clocks + 1)
;;

let name (app, idx, _, _) = sprintf "%sCMD%d" (if app then "A" else "") idx

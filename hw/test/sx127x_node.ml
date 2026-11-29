(* A LoRa radio, the Semtech SX1276/77/78/79, at its SPI port, written from the datasheet's SPI
   interface section and register map: mode 0, MSB first.

   - An access starts with NSS falling. Its first byte is wnr (1 to write, 0 to read) and a
     7-bit address; every byte after it is data to or from that address, which goes up by one
     after each byte (a burst). At the FIFO's address, 0x00, the address stays and each byte
     goes to or comes from the FIFO at RegFifoAddrPtr, which goes up instead.
   - In a write, the radio sends back the register's value from before the write.
   - Only the LoRa side is here, with the registers the tests use: RegFifo 0x00; RegOpMode 0x01
     (bit 7 LoRa mode, which changes only in sleep; bits 2:0 the mode: 0 sleep, 1 standby, 3
     transmit, 5 receive continuously); RegFrf 0x06 to 0x08 (0x6C8000 at reset, 434 MHz);
     RegFifoAddrPtr 0x0D; RegFifoTxBaseAddr 0x0E (0x80 at reset); RegFifoRxBaseAddr 0x0F (0x00
     at reset); RegFifoRxCurrentAddr 0x10; RegIrqFlags 0x12 (bit 6 RxDone, 4 ValidHeader, 3
     TxDone; writing a 1 clears a flag); RegRxNbBytes 0x13; RegPayloadLength 0x22 (1 at reset);
     RegVersion 0x42 (0x12). The others read and write as plain registers.

   Transmit mode sends RegPayloadLength bytes from RegFifoTxBaseAddr, sets TxDone and goes back
   to standby, all at once (the time on air is not modelled). In receive mode the test makes a
   packet arrive with [receive]: it goes into the FIFO at RegFifoRxBaseAddr, RegFifoRxCurrentAddr
   and RegRxNbBytes say where and how long, and RxDone and ValidHeader are set. *)
open! Core

type t =
  { regs : int array
  ; fifo : int array
  ; mutable addr : int option (* the address of this access, after its first byte *)
  ; mutable write : bool
  ; mutable sent : int list list (* packets transmitted, newest first *)
  ; mutable errors : string list
  }

let create () =
  let regs = Array.create ~len:128 0 in
  List.iter
    [ 0x01, 0x09; 0x06, 0x6C; 0x07, 0x80; 0x08, 0x00; 0x0E, 0x80; 0x0F, 0x00; 0x22, 0x01; 0x42, 0x12 ]
    ~f:(fun (a, v) -> regs.(a) <- v);
  { regs; fifo = Array.create ~len:256 0; addr = None; write = false; sent = []; errors = [] }
;;

let error t s = t.errors <- s :: t.errors
let lora t = t.regs.(0x01) land 0x80 <> 0
let mode t = t.regs.(0x01) land 0x07

(* what a read of [a] gives now, without its side effects *)
let peek t a = if a = 0x00 then t.fifo.(t.regs.(0x0D)) else t.regs.(a)

let write_reg t a v =
  match a with
  | 0x00 -> t.fifo.(t.regs.(0x0D)) <- v
  | 0x01 ->
    if (v lxor t.regs.(0x01)) land 0x80 <> 0 && mode t <> 0
    then error t "LoRa mode changed outside sleep";
    t.regs.(0x01) <- v;
    if lora t && mode t = 3
    then (
      let base = t.regs.(0x0E) in
      t.sent <- List.init t.regs.(0x22) ~f:(fun k -> t.fifo.((base + k) land 0xFF)) :: t.sent;
      t.regs.(0x12) <- t.regs.(0x12) lor 0x08;
      t.regs.(0x01) <- (v land 0xF8) lor 1)
  | 0x12 -> t.regs.(0x12) <- t.regs.(0x12) land lnot v
  | 0x42 -> error t "write to RegVersion"
  | _ -> t.regs.(a) <- v
;;

let select t =
  t.addr <- None;
  0x00
;;

let byte t b =
  match t.addr with
  | None ->
    t.addr <- Some (b land 0x7F);
    t.write <- b land 0x80 <> 0;
    peek t (b land 0x7F)
  | Some a ->
    if t.write then write_reg t a b;
    (* the FIFO moves its pointer on every byte, read or written; other accesses move the address *)
    let a =
      if a = 0x00
      then (
        t.regs.(0x0D) <- (t.regs.(0x0D) + 1) land 0xFF;
        a)
      else (a + 1) land 0x7F
    in
    t.addr <- Some a;
    peek t a
;;

let deselect t = t.addr <- None

let receive t payload =
  if not (lora t && mode t = 5)
  then error t "a packet arrived while not receiving"
  else (
    let base = t.regs.(0x0F) in
    List.iteri payload ~f:(fun k v -> t.fifo.((base + k) land 0xFF) <- v);
    t.regs.(0x10) <- base;
    t.regs.(0x13) <- List.length payload;
    t.regs.(0x12) <- t.regs.(0x12) lor 0x50)
;;

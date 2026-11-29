(* A 2.4 GHz radio, the Nordic nRF24L01+, at its SPI port, written from its product
   specification (the SPI command set and the register map): mode 0, MSB first in each byte.

   - Every command starts with CSN falling. The first byte in is the command; while it comes in,
     the radio sends its STATUS register.
   - Multi-byte registers and payloads go least significant byte first.
   - Commands: R_REGISTER 000a_aaaa and W_REGISTER 001a_aaaa (1 to 5 bytes), R_RX_PAYLOAD 0x61,
     W_TX_PAYLOAD 0xA0 (1 to 32 bytes), FLUSH_TX 0xE1, FLUSH_RX 0xE2, NOP 0xFF.
   - The registers start at their reset values: CONFIG 08, EN_AA 3F, EN_RXADDR 03, SETUP_AW 03,
     SETUP_RETR 03, RF_CH 02, RF_SETUP 0E, RX_ADDR_P0 E7E7E7E7E7, RX_ADDR_P1 C2C2C2C2C2,
     RX_ADDR_P2 to P5 C3 to C6, TX_ADDR E7E7E7E7E7, RX_PW_P0 to P5 00.
   - STATUS: bit 6 RX_DR, 5 TX_DS, 4 MAX_RT (writing a 1 clears each), bits 3:1 the pipe of the
     payload at the head of the RX FIFO (7 when it is empty), bit 0 TX FIFO full. FIFO_STATUS:
     bit 5 TX FIFO full, 4 TX FIFO empty, 1 RX FIFO full, 0 RX FIFO empty. Each FIFO holds 3
     payloads.
   - A payload read with R_RX_PAYLOAD leaves the RX FIFO once it has been read.

   The radio side is not modelled; the test makes a packet arrive with [receive] (it must be
   powered up as a receiver, the pipe enabled, the length the pipe's width), and W_TX_PAYLOAD
   only fills the TX FIFO. *)
open! Core

type t =
  { regs : int array array (* each register's bytes, least significant first *)
  ; mutable flags : int (* STATUS bits 6:4 *)
  ; tx_fifo : int list Queue.t
  ; rx_fifo : (int * int list) Queue.t (* (pipe, payload) *)
  ; mutable cmd : int option
  ; mutable got : int list (* the bytes after the command, newest first *)
  ; mutable errors : string list
  }

let widths = [| 1; 1; 1; 1; 1; 1; 1; 1; 1; 1; 5; 5; 1; 1; 1; 1; 5; 1; 1; 1; 1; 1; 1; 1; 0; 0; 0; 0; 1; 1 |]

let create () =
  let regs = Array.map widths ~f:(fun w -> Array.create ~len:w 0) in
  let set a v = Array.iteri regs.(a) ~f:(fun k _ -> regs.(a).(k) <- (v lsr (8 * k)) land 0xFF) in
  List.iter
    [ 0x00, 0x08; 0x01, 0x3F; 0x02, 0x03; 0x03, 0x03; 0x04, 0x03; 0x05, 0x02; 0x06, 0x0E
    ; 0x0A, 0xE7E7E7E7E7; 0x0B, 0xC2C2C2C2C2; 0x0C, 0xC3; 0x0D, 0xC4; 0x0E, 0xC5; 0x0F, 0xC6
    ; 0x10, 0xE7E7E7E7E7 ]
    ~f:(fun (a, v) -> set a v);
  { regs; flags = 0; tx_fifo = Queue.create (); rx_fifo = Queue.create (); cmd = None; got = []
  ; errors = [] }
;;

let error t s = t.errors <- s :: t.errors

let status t =
  let pipe = Option.value_map (Queue.peek t.rx_fifo) ~default:7 ~f:fst in
  t.flags lor (pipe lsl 1) lor if Queue.length t.tx_fifo = 3 then 1 else 0
;;

let fifo_status t =
  let b v k = if v then 1 lsl k else 0 in
  b (Queue.length t.tx_fifo = 3) 5
  lor b (Queue.is_empty t.tx_fifo) 4
  lor b (Queue.length t.rx_fifo = 3) 1
  lor b (Queue.is_empty t.rx_fifo) 0
;;

(* byte [k] of register [a] as read now *)
let reg_byte t a k =
  match a with
  | 0x07 -> status t
  | 0x17 -> fifo_status t
  | _ -> if a < Array.length widths && k < widths.(a) then t.regs.(a).(k) else 0
;;

(* the byte to send after [n] bytes have followed the command *)
let next t cmd n =
  if cmd land 0xE0 = 0x00
  then reg_byte t (cmd land 0x1F) n
  else if cmd = 0x61
  then (match Queue.peek t.rx_fifo with
    | Some (_, p) -> Option.value (List.nth p n) ~default:0
    | None -> 0)
  else 0
;;

let select t =
  t.cmd <- None;
  t.got <- [];
  status t
;;

let byte t b =
  match t.cmd with
  | None ->
    t.cmd <- Some b;
    next t b 0
  | Some c ->
    t.got <- b :: t.got;
    next t c (List.length t.got)
;;

let deselect t =
  let data = List.rev t.got in
  (match t.cmd with
   | None -> ()
   | Some c when c land 0xE0 = 0x20 ->
     let a = c land 0x1F in
     if a = 0x07
     then (
       (* STATUS: a 1 clears an interrupt flag *)
       match data with
       | [ v ] -> t.flags <- t.flags land lnot (v land 0x70)
       | _ -> error t "STATUS write of other than one byte")
     else if a >= Array.length widths || widths.(a) = 0 || a = 0x08 || a = 0x09 || a = 0x17
     then error t (sprintf "write to register %02x, which is read-only or absent" a)
     else if List.length data <> widths.(a)
     then error t (sprintf "write of %d bytes to register %02x" (List.length data) a)
     else List.iteri data ~f:(fun k v -> t.regs.(a).(k) <- v)
   | Some 0x61 ->
     if not (List.is_empty data) then ignore (Queue.dequeue t.rx_fifo : (int * int list) option)
   | Some 0xA0 ->
     if Queue.length t.tx_fifo = 3
     then error t "W_TX_PAYLOAD with the TX FIFO full"
     else if List.length data < 1 || List.length data > 32
     then error t "payload of other than 1 to 32 bytes"
     else Queue.enqueue t.tx_fifo data
   | Some 0xE1 -> Queue.clear t.tx_fifo
   | Some 0xE2 -> Queue.clear t.rx_fifo
   | Some c when c land 0xE0 = 0x00 || c = 0xFF -> ()
   | Some c -> error t (sprintf "command %02x is not modelled" c));
  t.cmd <- None;
  t.got <- []
;;

(* a packet arrives over the air on [pipe] *)
let receive t ~pipe payload =
  let config = t.regs.(0x00).(0) in
  if config land 0x03 <> 0x03 then error t "a packet arrived while not powered up as a receiver"
  else if (t.regs.(0x02).(0) lsr pipe) land 1 = 0 then error t "a packet arrived on a disabled pipe"
  else if List.length payload <> t.regs.(0x11 + pipe).(0) then error t "a packet of other than the pipe's width"
  else if Queue.length t.rx_fifo = 3 then error t "a packet arrived with the RX FIFO full"
  else (
    Queue.enqueue t.rx_fifo (pipe, payload);
    t.flags <- t.flags lor 0x40)
;;

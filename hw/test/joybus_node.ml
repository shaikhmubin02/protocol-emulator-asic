(* An N64 or GameCube controller on its one data line, written from public documents. Nintendo
   published no specification; the sources are a Cornell course project (2002), an adapter
   maker's page (raphnet), and community and open-source documentation (N64brew, Console
   Protocols, OpenGCC, an Arduino library, YAGCD, one blog).

   - The line: "open collector" (Console Protocols), pulled up, 3.3 V; each side only pulls it low.
     This model flags the console pulling it low while the controller is replying.
   - The console's bits: "The beginning of every bit is signified by a falling edge and is 4
     microseconds in duration. A 0 is asserted if the line is pulled low for 3 microseconds ... If,
     however, the line is only pulled low for 1 microsecond, a 1 is asserted" (Cornell); OpenGCC
     and one blog give 5 us for the console's bits. The controller reads a bit by "a sample 2uS
     later" (raphnet), "the value halfway through the theoretical bit length" (OpenGCC). No source
     gives a tolerance; this model flags a console 0 low for less than 2.5 us or a 1 low for more
     than 1.5 us (half a microsecond from the sampling point), and a bit period outside 3.75 to
     5.25 us (around the two readings, 4 and 5 us). It reports what it saw.
   - Bytes go first bit first, most significant first: the poll command is "Zero Zero Zero Zero
     Zero Zero Zero One Console Stop Bit" (Console Protocols). The console's stop bit is "3us"
     (N64brew), "low for 1 us, then high for 2.4 us" in a capture of a real N64 (Console Protocols);
     flagged here if it is low for more than 1.5 us.
   - The controller's reply: bits of 4 us, 3 us low for a 0 and 1 us low for a 1, then its stop bit,
     "low for 2 us" in that capture (the sources differ; see the spec). It begins [reply_us] after
     the console's stop bit starts: 5 us unless a test says otherwise ("About 2 microseconds after
     a request", Cornell; a console gives up after "~65us", the blog). [bit_us] slows the
     controller's bits (raphnet: a HORI pad "replies at 66% the speed").
   - Commands: "Official devices never reply to commands they do not support" (N64brew).
     N64: 0x00 and 0xFF answer the identifier 0x0500 and a status byte (2: no accessory); 0x01
     answers 4 bytes, "A B Z Start D-Up D-Down D-Left D-Right" then "unused unused L R C-Up C-Down
     C-Left C-Right" (Cornell's bit table), then the stick's X and Y in two's complement.
     GameCube: 0x00 and 0xFF answer an identifier (0x0900 in YAGCD and N64brew, 0x9000 in OpenGCC:
     [gc_id] chooses) and status 0x03; 0x41 (origin) 10 bytes; 0x40 with two argument bytes (poll
     mode, rumble) 8 bytes in mode 3: "Start Y X B A" in the low bits of the first byte with bit 5
     "Origin has been sent to console (0 = yes)", "L R Z D-Up D-Down D-Right D-Left" in the
     second, then stick X and Y, C-stick X and Y, L and R analog (the blog's table; YAGCD and
     the Arduino library place the buttons the same way). Bit 0 of the third command byte turns the rumble
     on (all sources agree on 0x00 off and 0x01 on). *)
open! Core

let us x = Float.iround_nearest_exn (x *. 50.) (* cycles *)
let to_us c = Float.of_int c /. 50.

type kind =
  | N64
  | Gamecube of int (* the identifier it answers *)

type pad =
  { mutable buttons : int (* N64: the 16 button bits as sent; GameCube: the two button bytes *)
  ; mutable sticks : int list (* N64: x, y; GameCube: x, y, cx, cy, l, r *)
  }

type t =
  { kind : kind
  ; reply_delay : int
  ; bit : int
  ; stop_low : int
  ; pad : pad
  ; mutable console_low : int
  ; mutable fall : int option (* the console's last falling edge *)
  ; mutable last_fall : int option
  ; mutable bits : int list (* this command's bits so far, newest first *)
  ; mutable want : int option (* bytes this command has, once its first byte is in *)
  ; mutable sends : (int * int) list (* the reply's low intervals still to come *)
  ; mutable reply_end : int
  ; mutable origin_sent : bool
  ; mutable rumble : bool
  ; mutable commands : int list list (* newest first *)
  ; mutable lows0 : int list
  ; mutable lows1 : int list
  ; mutable stop_lows : int list
  ; mutable periods : int list
  ; mutable quiet : int list (* from the end of a reply to the next command's first edge *)
  ; mutable errors : string list
  }

let create ?(reply_us = 5.) ?(bit_us = 4.) ?(stop_low_us = 2.) kind pad =
  { kind
  ; reply_delay = us reply_us
  ; bit = us bit_us
  ; stop_low = us (stop_low_us *. bit_us /. 4.)
  ; pad
  ; console_low = 0
  ; fall = None
  ; last_fall = None
  ; bits = []
  ; want = None
  ; sends = []
  ; reply_end = -1
  ; origin_sent = false
  ; rumble = false
  ; commands = []
  ; lows0 = []
  ; lows1 = []
  ; stop_lows = []
  ; periods = []
  ; quiet = []
  ; errors = []
  }
;;

let error t cycle fmt = ksprintf (fun s -> t.errors <- sprintf "cycle %d: %s" cycle s :: t.errors) fmt
let add l v = if List.mem l v ~equal:Int.equal then l else v :: l

let bytes_of_bits bits =
  List.chunks_of (List.rev bits) ~length:8
  |> List.map ~f:(fun b -> List.fold b ~init:0 ~f:(fun v x -> (v lsl 1) lor x))
;;

(* how many bytes a command has, from its first byte *)
let length t cmd =
  match t.kind, cmd with
  | Gamecube _, (0x40 | 0x42 | 0x43) -> 3
  | _ -> 1
;;

(* the answer to a whole command, or None: no answer *)
let reply t bytes =
  match t.kind, bytes with
  | N64, [ (0x00 | 0xFF) ] -> Some [ 0x05; 0x00; 0x02 ]
  | N64, [ 0x01 ] ->
    Some ([ t.pad.buttons lsr 8; t.pad.buttons land 0xFF ] @ List.map t.pad.sticks ~f:(fun v -> v land 0xFF))
  | Gamecube id, [ (0x00 | 0xFF) ] -> Some [ id lsr 8; id land 0xFF; 0x03 ]
  | Gamecube _, [ 0x41 ] ->
    t.origin_sent <- true;
    Some ([ (t.pad.buttons lsr 8) land 0xDF; t.pad.buttons land 0xFF ] @ t.pad.sticks @ [ 0; 0 ])
  | Gamecube _, [ 0x40; _; r ] ->
    t.rumble <- r land 1 = 1;
    let b1 = ((t.pad.buttons lsr 8) land 0xDF) lor if t.origin_sent then 0 else 0x20 in
    Some ([ b1; t.pad.buttons land 0xFF ] @ t.pad.sticks)
  | _ -> None
;;

let send_reply t at bytes =
  let bits = List.concat_map bytes ~f:(fun v -> List.init 8 ~f:(fun i -> (v lsr (7 - i)) land 1)) in
  let ivs =
    List.mapi bits ~f:(fun i b ->
      let s = at + (i * t.bit) in
      s, s + if b = 0 then t.bit * 3 / 4 else t.bit / 4)
  in
  let stop = at + (List.length bits * t.bit) in
  t.sends <- ivs @ [ stop, stop + t.stop_low ];
  t.reply_end <- stop + t.bit
;;

(* the console's stop bit has come: [stop_fall] is its falling edge *)
let finish_command t stop_fall =
  let bytes = bytes_of_bits t.bits in
  t.commands <- bytes :: t.commands;
  Option.iter (reply t bytes) ~f:(fun b -> send_reply t (stop_fall + t.reply_delay) b);
  t.bits <- [];
  t.want <- None
;;

(* [console_low]: 1 while the console pulls the line low. Returns the line: 1 high, 0 low. *)
let step t ~cycle ~console_low =
  let ctrl_low =
    match t.sends with
    | (s, e) :: rest ->
      if cycle >= e then t.sends <- rest;
      cycle >= s && cycle < e
    | [] -> false
  in
  let replying = (not (List.is_empty t.sends)) || cycle < t.reply_end in
  if console_low = 1 && replying && t.reply_end > 0
  then error t cycle "the console pulled the line low during the controller's reply";
  (match t.console_low, console_low with
   | 0, 1 when not replying ->
     if List.is_empty t.bits && t.reply_end > 0 && Option.is_none t.want
     then t.quiet <- (cycle - t.reply_end) :: t.quiet;
     Option.iter t.last_fall ~f:(fun f ->
       let p = cycle - f in
       if not (List.is_empty t.bits) then t.periods <- add t.periods p;
       if (not (List.is_empty t.bits)) && Float.(to_us p < 3.75 || to_us p > 5.25)
       then error t cycle "a console bit lasted %.2f us" (to_us p));
     t.fall <- Some cycle;
     t.last_fall <- Some cycle
   | 1, 0 when not replying ->
     (match t.fall with
      | Some f ->
        let low = cycle - f in
        let n = List.length t.bits in
        let is_stop = match t.want with Some w -> n = w * 8 | None -> false in
        if is_stop
        then (
          t.stop_lows <- add t.stop_lows low;
          if Float.(to_us low > 1.5) then error t cycle "the console's stop bit was low for %.2f us" (to_us low);
          finish_command t f)
        else (
          let b = if low > 100 then 0 else 1 in
          if b = 0
          then (
            t.lows0 <- add t.lows0 low;
            if Float.(to_us low < 2.5) then error t cycle "a console 0 low for only %.2f us" (to_us low))
          else (
            t.lows1 <- add t.lows1 low;
            if Float.(to_us low > 1.5) then error t cycle "a console 1 low for %.2f us" (to_us low));
          t.bits <- b :: t.bits;
          if List.length t.bits = 8 then t.want <- Some (length t (List.hd_exn (bytes_of_bits t.bits))))
      | None -> ())
   | _ -> ());
  (* a command cut short: nothing for 100 us in the middle of one *)
  (match t.last_fall with
   | Some f when (not (List.is_empty t.bits)) && cycle - f > us 100. && t.console_low = 0 ->
     error t cycle "a command stopped after %d bits" (List.length t.bits);
     t.bits <- [];
     t.want <- None
   | _ -> ());
  t.console_low <- console_low;
  if console_low = 1 || ctrl_low then 0 else 1
;;

let commands t = List.rev t.commands
let errors t = List.rev t.errors

(* A receiver of Sony SIRC remote control codes: the infrared receiver module and the decoder
   behind it, written from public documents (no Sony document is public): Microchip's AN1064,
   ST's AN4834 (and AN4099, AN3174), TI's SWRA323, and Vishay's "Data Formats for IR Remote
   Control" (80071), "Circuit Description of the IR Receiver Modules" (80069) and the data sheets
   of its Sony receivers TSOP32S40F/TSOP34S40F (82669) and TSOP38S40 (82723).

   It reads the LED drive pin (1 = LED on) and checks:
   - the carrier: "40 kHz" (AN1064, AN4834, SWRA323), every period within 1% ("an accuracy of
     +/- 1% for the carrier frequency should be sufficient", AN1064), and every pulse's duty
     cycle between 5% and 50% ("The duty cycle of the carrier frequency can be between 50 % and
     5 %", Vishay 80069; AN1064 asks "about 25%", SWRA323 "1/3 or 1/4");
   - the bursts, each taken as its number of carrier pulses times their period (as Vishay's test
     signals count them): the start burst 2.3 to 2.6 ms, the space after it 0.55 to 0.7 ms, and
     each bit's period (from its burst's start to the next burst's start) 1.1 to 1.3 ms for a 0 and
     1.7 to 1.9 ms for a 1: the windows of AN4834's Table 2, the only numbers any source gives
     ("the tolerances used in this application note"). A bit's value comes from its burst: 0.6 ms
     for a 0, 1.2 ms for a 1 (AN1064; 24 and 48 carrier pulses), read here as 0.5 to 0.7 and 1.1 to
     1.3 ms. The last bit of a frame has no next burst, so only its burst is checked;
   - the receiver module's "Suitable data format" (82669, 82723): "Minimum burst length: 10
     cycles/burst", and "After each burst of length 10 to 70 cycles a minimum gap time is required
     of >= 12 cycles". Its rule for bursts over 70 cycles ("a minimum gap time in the data stream
     is needed of > 9 x burst length") is reported, not checked: the sources do not say how it
     applies to the 96-cycle start burst;
   - the frame: the bits "LSB first", "a 7-bit command and a 5-bit address" (AN1064, AN4834) for
     12 bits; the 15 and 20 bit versions are only named by the sources, so their bits are reported
     as one number. A frame ends when no burst comes within 2 ms (more than three times the
     longest space);
   - the repeat: "The frame is repeated every 45 ms as long as the key remains pressed"
     (SWRA323), "45 ms" start to start in AN1064's Figure 6, within 1% ("A reasonable and
     attainable level of accuracy for timing is 1%", AN1064). "initial frame and repeat frames
     are identical" (SWRA323) is for the test to check: a frame with other bits may be another
     key. *)
open! Core

let carrier = 1250 (* cycles in 25 us at 50 MHz *)
let us c = Float.of_int c /. 50.

type burst =
  { b_start : int
  ; pulses : int
  ; len : int (* pulses times their mean period, in cycles *)
  ; b_end : int (* the cycle the last pulse's period ends *)
  }

type frame =
  { f_start : int
  ; bits : int list (* first sent first *)
  }

type t =
  { mutable led : int
  ; mutable rise : int option (* the last rising edge *)
  ; mutable cur : (int * int * int) option (* this burst: first rise, last rise, pulses *)
  ; mutable bursts : burst list (* this frame's, newest first *)
  ; mutable frames : frame list
  ; mutable periods : int list (* carrier periods seen, distinct *)
  ; mutable highs : int list (* pulse high times, distinct *)
  ; mutable burst_pulses : int list (* pulses per burst, distinct *)
  ; mutable last_frame_end : int option (* where the last frame's last burst ended *)
  ; mutable shortest_gap_between_frames : int option
  ; mutable longest_burst : int
  ; mutable errors : string list
  }

let create () =
  { led = 0
  ; rise = None
  ; cur = None
  ; bursts = []
  ; frames = []
  ; periods = []
  ; highs = []
  ; burst_pulses = []
  ; last_frame_end = None
  ; shortest_gap_between_frames = None
  ; longest_burst = 0
  ; errors = []
  }
;;

let error t cycle fmt = ksprintf (fun s -> t.errors <- sprintf "cycle %d: %s" cycle s :: t.errors) fmt
let add_distinct l v = if List.mem l v ~equal:Int.equal then l else v :: l
let within c ~lo ~hi = Float.(us c >= lo && us c <= hi)

let end_burst t (first, last, pulses) =
  let period = if pulses > 1 then Float.of_int (last - first) /. Float.of_int (pulses - 1) else Float.of_int carrier in
  let len = Float.iround_nearest_exn (period *. Float.of_int pulses) in
  t.burst_pulses <- add_distinct t.burst_pulses pulses;
  if len > t.longest_burst then t.longest_burst <- len;
  if pulses < 10 then error t first "a burst of %d carrier pulses (at least 10)" pulses;
  (match t.bursts with
   | prev :: _ when prev.pulses <= 70 && first - prev.b_end < 12 * carrier ->
     error t first "a gap of %.0f us after a burst (at least 12 carrier periods)" (us (first - prev.b_end))
   | _ -> ());
  t.bursts <- { b_start = first; pulses; len; b_end = first + len } :: t.bursts
;;

let end_frame t cycle =
  match List.rev t.bursts with
  | [] -> ()
  | start :: rest ->
    if not (within start.len ~lo:2300. ~hi:2600.)
    then error t start.b_start "a start burst of %.0f us (2300 to 2600)" (us start.len);
    (match rest with
     | b :: _ ->
       let space = b.b_start - start.b_end in
       if not (within space ~lo:550. ~hi:700.) then error t b.b_start "a space of %.0f us after the start burst (550 to 700)" (us space)
     | [] -> ());
    let bits =
      List.mapi rest ~f:(fun i b ->
        let v =
          if within b.len ~lo:500. ~hi:700.
          then 0
          else if within b.len ~lo:1100. ~hi:1300.
          then 1
          else (
            error t b.b_start "a bit's burst of %.0f us (0.5 to 0.7 or 1.1 to 1.3 ms)" (us b.len);
            -1)
        in
        (match List.nth rest (i + 1) with
         | Some n ->
           let p = n.b_start - b.b_start in
           let ok = if v = 0 then within p ~lo:1100. ~hi:1300. else within p ~lo:1700. ~hi:1900. in
           if v >= 0 && not ok then error t b.b_start "bit %d (a %d) lasts %.0f us" (i + 1) v (us p)
         | None -> ());
        v)
    in
    (match t.frames with
     | prev :: _ ->
       let gap = start.b_start - prev.f_start in
       if Float.(abs (us gap -. 45000.) > 450.) then error t start.b_start "frames %.0f us apart, start to start (45 ms)" (us gap);
     | [] -> ());
    ignore cycle;
    Option.iter t.last_frame_end ~f:(fun e ->
      let gap = start.b_start - e in
      t.shortest_gap_between_frames <- Some (Option.value_map t.shortest_gap_between_frames ~default:gap ~f:(Int.min gap)));
    t.last_frame_end <- Option.map (List.hd t.bursts) ~f:(fun b -> b.b_end);
    t.frames <- { f_start = start.b_start; bits } :: t.frames;
    t.bursts <- []
;;

(* [led]: 1 while the LED is driven on *)
let step t ~cycle ~led =
  (match t.led, led with
   | 0, 1 ->
     (match t.rise with
      | Some r when Option.is_some t.cur ->
        let p = cycle - r in
        if p < 2 * carrier
        then (
          t.periods <- add_distinct t.periods p;
          if abs (p - carrier) * 100 > carrier then error t cycle "a carrier period of %.2f us (25 +- 1%%)" (us p))
      | _ -> ());
     (match t.cur with
      | Some (first, last, n) when cycle - last < 2 * carrier -> t.cur <- Some (first, cycle, n + 1)
      | Some c ->
        end_burst t c;
        t.cur <- Some (cycle, cycle, 1)
      | None -> t.cur <- Some (cycle, cycle, 1));
     t.rise <- Some cycle
   | 1, 0 ->
     Option.iter t.rise ~f:(fun r ->
       let h = cycle - r in
       t.highs <- add_distinct t.highs h;
       if h * 100 > carrier * 50 || h * 100 < carrier * 5
       then error t cycle "a carrier pulse high for %.2f us (5 to 50%% of 25 us)" (us h));
   | _ -> ());
  t.led <- led;
  (* a burst ends two carrier periods after its last rising edge; a frame 2 ms after its last burst *)
  (match t.cur with
   | Some ((_, last, _) as c) when led = 0 && cycle - last >= 2 * carrier ->
     end_burst t c;
     t.cur <- None
   | _ -> ());
  match t.cur, t.bursts with
  | None, last :: _ when cycle - last.b_end >= 100_000 -> end_frame t cycle
  | _ -> ()
;;

let frames t = List.rev t.frames
let errors t = List.rev t.errors

(* the value of a frame's bits, LSB first; for 12 bits the command (7) and the address (5) *)
let value bits = List.foldi bits ~init:0 ~f:(fun i v b -> v lor (b lsl i))
let command_address bits = value (List.take bits 7), value (List.drop bits 7)

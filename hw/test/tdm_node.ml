(* A TDM receiver for tdm_tx.s, written from TI's TLV320ADC3140 data sheet (SBAS993B, May 2019,
   revised October 2019), section 8.3.1.2.1 and tables 7.10 and 7.11, read from the receiving side:
   that device sends TDM, and this is what a receiver of its output has to expect. Not from the
   firmware.
   - 8.3.1.2.1: "In TDM mode, also known as DSP mode, the rising edge of FSYNC starts the data
     transfer with the slot 0 data first. Immediately after the slot 0 data transmission, the
     remaining slot data are transmitted in order." FSYNC may be "a pulse with a 1-cycle-wide bit
     clock"; "FSYNC and each data bit (except the MSB of slot 0 when TX_OFFSET equals 0) is
     transmitted on the rising edge of BCLK"; the data are most significant bit first; TX_OFFSET
     = N starts the slots N BCLKs later than standard timing, where the MSB of slot 0 comes with
     FSYNC. Here N = 1: the MSB of slot 0 is in the BCLK after the one FSYNC is high in.
   - The receiver takes FSYNC and the data on the falling edge, half a BCLK after they are sent
     (my reading: the sheet gives the sending edge).
   - Table 7.11, with the transmitter making BCLK and FSYNC (master mode): BCLK high and low at
     least 14 ns, and its frequency below 18.5 MHz when the receiver latches SDOUT on the other
     edge (footnote 1), as here; FSYNC no later than 18 ns after the BCLK edge (td(FSYNC)),
     SDOUT no later than 18 ns (td(SDOUT-BCLK)).
   Here, given the cycle time: BCLK's high and low times and period are measured and checked;
   FSYNC and SDOUT may change only in the cycle in which BCLK rises (one cycle later would be more
   than 18 ns at 49.152 MHz); FSYNC is high for one BCLK in every [slots] x [bits]. Every 16-bit
   word after the first FSYNC is read, in order, slot 0 first. *)
open! Core

type t =
  { words : int list (* every word read, in order *)
  ; frames : int (* FSYNC pulses seen *)
  ; periods : int list (* cycles from one rising edge of BCLK to the next *)
  ; highs : int list
  ; lows : int list
  ; errors : string list
  }

let read ~ns_per_cycle ~slots ~bits ~bclk ~fsync ~sd =
  let n = Array.length bclk in
  let errors = ref []
  and words = ref []
  and periods = ref []
  and highs = ref []
  and lows = ref []
  and frames = ref 0 in
  let err c s = errors := sprintf "cycle %d: %s" c s :: !errors in
  let last_rise = ref None
  and last_fall = ref None in
  (* the receiver: after a falling edge with FSYNC high, the bits of the frame *)
  let started = ref false
  and since_sync = ref 0
  and word = ref 0
  and k = ref 0
  and last_fs = ref 0 in
  for c = 1 to n - 1 do
    let rise = bclk.(c - 1) = 0 && bclk.(c) = 1
    and fall = bclk.(c - 1) = 1 && bclk.(c) = 0 in
    if (fsync.(c) <> fsync.(c - 1) || sd.(c) <> sd.(c - 1)) && not rise
    then err c "FSYNC or SDOUT changed outside the cycle of a BCLK rising edge";
    if rise
    then (
      Option.iter !last_rise ~f:(fun r -> periods := (c - r) :: !periods);
      Option.iter !last_fall ~f:(fun f -> lows := (c - f) :: !lows);
      last_rise := Some c);
    if fall
    then (
      Option.iter !last_rise ~f:(fun r -> highs := (c - r) :: !highs);
      last_fall := Some c;
      let fs = fsync.(c - 1)
      and d = sd.(c - 1) in
      if !started
      then (
        word := (!word lsl 1) lor d;
        incr k;
        if !k = bits
        then (
          words := !word :: !words;
          word := 0;
          k := 0));
      if fs = 1
      then (
        if !last_fs = 1 then err c "FSYNC high for more than one BCLK";
        (* [since_sync] counts the BCLKs in between: one FSYNC to the next is one more *)
        if !started && !since_sync + 1 <> slots * bits
        then err c (sprintf "FSYNC %d BCLKs after the one before, not %d" (!since_sync + 1) (slots * bits));
        started := true;
        incr frames;
        since_sync := 0;
        word := 0;
        k := 0)
      else incr since_sync;
      last_fs := fs)
  done;
  let ns c = Float.of_int c *. ns_per_cycle in
  let mn l = Option.value (List.min_elt l ~compare:Int.compare) ~default:0 in
  if Float.(ns (mn !highs) < 14.) || Float.(ns (mn !lows) < 14.) then err 0 "BCLK high or low for less than 14 ns";
  if Float.(1000. / ns (mn !periods) >= 18.5) then err 0 "BCLK at 18.5 MHz or more";
  { words = List.rev !words
  ; frames = !frames
  ; periods = !periods
  ; highs = !highs
  ; lows = !lows
  ; errors = List.rev !errors
  }
;;

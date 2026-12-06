(* A device reading a digital caliper's clock-and-data output, written from public documents.
   There is no official specification: the sources are engineers' measurements of one or two
   calipers each (ShumaTech, Compendium Arcana, Robot Room, PCB Heaven, Ermine Engineer, CCS, and
   others), two vendors' pages, and open-source readers. They describe two
   formats; this model reads either.

   Format A, two 24-bit words a burst: "The serial data stream is 48 bits long" and "contains two
   24-bit words", "sent least significant bit (LSB) first" (ShumaTech); "The best time to sample
   the data line with respect to the clock is on the falling edge of the clock" (ShumaTech);
   "Data changes during clock high. Data seems steady when the clock is low" (Robot Room). "The
   pause before the first falling edge is about 55 usec, the pause between the two words is about
   twice that or 110 usec" (ShumaTech; Robot Room measured 58.76 and 117.2 us, PCB Heaven 30 and
   60). The bit rate: about 77 kHz measured, 90 kHz "nominal", 135 kHz on another unit. No source
   gives a tolerance, so the limits checked here are those of the one open-source receiver whose
   code states them (a Raspberry Pi decoder): a start, the clock high before the first
   falling edge, of 45 to 60 us, and a clock high of more than 20 us ending a word. Robot Room
   counts 23 bits a group, the others 24; this model wants 24.

   Format B, one 24-bit stream: "a single 24-bit stream split into six niblets of 4 bits each"
   (one engineer's measurements), least significant bit first; "The bit time is around 300us, however, every 4
   bits there is an extra half millisecond gap", "24 bits every 110ms" (CCS); the clock "remains
   HIGH" between bursts (a hobbyist's page). The sources disagree on the edge a reader uses (falling:
   a hobbyist's page, an open-source reader; rising: CCS, another), so this model reads every bit at
   both and flags a bit that differs.

   For both: a data change while the clock is low, before the burst's last bit has been read, is
   flagged (it would move a bit for one of the readers above). Bursts end when the clock has had no edge for 1 ms (A) or 5 ms
   (B); the burst period is reported (about 300 ms or 180 ms for A, about 20 ms in its fast mode;
   110 to 250 ms for B). *)
open! Core

type format =
  | A
  | B

type burst =
  { start : int (* the first falling edge *)
  ; words : int list (* A: the two 24-bit words; B: the one *)
  ; start_pause : int (* clock high before the first falling edge, cycles *)
  ; word_gaps : int list (* clock high between the words, cycles *)
  }

type t =
  { mutable format : format (* the format the reader expects; a test may change it between bursts *)
  ; mutable clk : int
  ; mutable data : int
  ; mutable last_rise : int
  ; mutable last_edge : int
  ; mutable last_fall : int option
  ; mutable fall_bit : int option (* the bit read at the last falling edge, for format B *)
  ; mutable words : int list list (* this burst's words so far, bits newest first, newest word first *)
  ; mutable start : int
  ; mutable start_pause : int
  ; mutable gaps : int list
  ; mutable bursts : burst list
  ; mutable periods : int list (* falling edge to falling edge inside a word, distinct *)
  ; mutable highs : int list (* clock high times inside a word, distinct *)
  ; mutable errors : string list
  }

let create format =
  { format
  ; clk = 0
  ; data = 0
  ; last_rise = 0
  ; last_edge = 0
  ; last_fall = None
  ; fall_bit = None
  ; words = []
  ; start = 0
  ; start_pause = 0
  ; gaps = []
  ; bursts = []
  ; periods = []
  ; highs = []
  ; errors = []
  }
;;

let is_a t = match t.format with A -> true | B -> false
let error t cycle fmt = ksprintf (fun s -> t.errors <- sprintf "cycle %d: %s" cycle s :: t.errors) fmt
let us c = Float.of_int c /. 50.
let add l v = if List.mem l v ~equal:Int.equal then l else v :: l
let value bits = List.foldi (List.rev bits) ~init:0 ~f:(fun i v b -> v lor (b lsl i))

let end_burst t =
  let words = List.rev t.words in
  let lengths = List.map words ~f:List.length in
  (match t.format, lengths with
   | A, [ 24; 24 ] | B, [ 24 ] -> ()
   | _ ->
     error t t.start "a burst of %s bits (%s)"
       (String.concat ~sep:" + " (List.map lengths ~f:Int.to_string))
       (match t.format with A -> "24 + 24" | B -> "24"));
  t.bursts <- { start = t.start; words = List.map words ~f:value; start_pause = t.start_pause; word_gaps = List.rev t.gaps } :: t.bursts;
  t.words <- [];
  t.gaps <- [];
  t.last_fall <- None
;;

let step t ~cycle ~clk ~data =
  let in_burst = not (List.is_empty t.words) in
  let read_so_far = List.sum (module Int) t.words ~f:List.length in
  let total = match t.format with A -> 48 | B -> 24 in
  if data <> t.data && t.clk = 0 && clk = 0 && in_burst && read_so_far < total
  then error t cycle "data changed while the clock was low";
  (match t.clk, clk with
   | 0, 1 ->
     t.last_rise <- cycle;
     t.last_edge <- cycle;
     (* format B: the bit again at the rising edge *)
     (match t.format, t.fall_bit with
      | B, Some b when in_burst ->
        if b <> data then error t cycle "a bit read %d at the falling edge and %d at the rising edge" b data;
        t.fall_bit <- None
      | _ -> ())
   | 1, 0 ->
     let high = cycle - t.last_rise in
     if not in_burst
     then (
       t.start <- cycle;
       t.start_pause <- high;
       if is_a t && (Float.(us high < 45.) || Float.(us high > 60.))
       then error t cycle "a start of %.1f us (45 to 60)" (us high);
       t.words <- [ [ data ] ])
     else if is_a t && Float.(us high > 20.)
     then (
       t.gaps <- high :: t.gaps;
       t.words <- [ data ] :: t.words)
     else (
       Option.iter t.last_fall ~f:(fun f -> t.periods <- add t.periods (cycle - f));
       t.highs <- add t.highs high;
       match t.words with
       | w :: rest -> t.words <- (data :: w) :: rest
       | [] -> ());
     t.fall_bit <- Some data;
     t.last_fall <- Some cycle;
     t.last_edge <- cycle
   | _ -> ());
  t.clk <- clk;
  t.data <- data;
  let idle = match t.format with A -> 50_000 | B -> 250_000 in
  if in_burst && cycle - t.last_edge > idle then end_burst t
;;

let bursts t = List.rev t.bursts
let errors t = List.rev t.errors

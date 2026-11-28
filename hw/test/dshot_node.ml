(* An ESC's DShot input, written from the DShot description (the Betaflight project's DShot
   pages): a frame is 16 bits, MSB first, an 11-bit throttle value, a telemetry request bit and a
   4-bit checksum, (v ^ v >> 4 ^ v >> 8) & 15 over the 12 bits before it. Every bit starts with a
   rising edge; it is a 1 if the line stays high for 75% of the bit and a 0 if for 37.5%. DShot150,
   300 and 600 have bit times of 6.67, 3.33 and 1.67 us. The line stays low between frames.

   The windows this decoder accepts are its own, wide enough for any real ESC's timer and narrow
   enough to tell 0 from 1: the bit time within 5% of the nominal one, and a high time within 7.5
   points of 37.5% or of 75%. *)
open! Core

let checksum v = (v lxor (v lsr 4) lxor (v lsr 8)) land 0xF

type frame =
  { throttle : int
  ; telemetry : bool
  ; checksum_ok : bool
  }

type t =
  { frames : frame list
  ; errors : string list
  ; periods : int list (* cycles from one rising edge to the next, inside frames *)
  ; high_one : float list (* high time over bit time, for 1s and for 0s *)
  ; high_zero : float list
  ; gaps : float list (* low time between frames, in bit times *)
  }

(* [line] is the pin, one value a cycle *)
let read ~ns_per_cycle ~bit_ns (line : int array) =
  let bit = Float.of_int bit_ns /. ns_per_cycle in
  let pulses = ref [] in
  let rise = ref None in
  Array.iteri line ~f:(fun c v ->
    let prev = if c = 0 then 0 else line.(c - 1) in
    if v = 1 && prev = 0 then rise := Some c;
    if v = 0 && prev = 1 then Option.iter !rise ~f:(fun r -> pulses := (r, c) :: !pulses));
  let pulses = List.rev !pulses in
  (* a frame ends where the line stays low for more than 1.5 bit times *)
  let groups =
    List.group pulses ~break:(fun (r1, _) (r2, _) -> let d = r2 - r1 in Float.(of_int d > 1.5 * bit))
  in
  let errors = ref []
  and periods = ref []
  and high_one = ref []
  and high_zero = ref []
  and gaps = ref [] in
  let err fmt = ksprintf (fun s -> errors := s :: !errors) fmt in
  let frames =
    List.filter_mapi groups ~f:(fun k g ->
      if List.length g <> 16
      then (
        err "frame %d has %d bits" k (List.length g);
        None)
      else (
        let a = Array.of_list g in
        let bits =
          Array.mapi a ~f:(fun i (r, f) ->
            let period =
              if i < 15
              then (
                let p = fst a.(i + 1) - r in
                periods := p :: !periods;
                Float.of_int p)
              else bit
            in
            if Float.(abs (period - bit) > 0.05 * bit)
            then err "frame %d bit %d: bit time %.0f cycles" k i period;
            let h = Float.of_int (f - r) /. period in
            if Float.(abs (h - 0.75) <= 0.075)
            then (
              high_one := h :: !high_one;
              1)
            else if Float.(abs (h - 0.375) <= 0.075)
            then (
              high_zero := h :: !high_zero;
              0)
            else (
              err "frame %d bit %d: high for %.1f%% of the bit" k i (100. *. h);
              0))
        in
        let word = Array.fold bits ~init:0 ~f:(fun acc b -> (acc lsl 1) lor b) in
        let v = word lsr 4 in
        Some { throttle = v lsr 1; telemetry = v land 1 = 1; checksum_ok = checksum v = word land 0xF }))
  in
  (* low time between the last fall of a frame and the first rise of the next, in bit times *)
  List.iter (List.zip_exn (List.drop_last_exn groups) (List.tl_exn groups)) ~f:(fun (g1, g2) ->
    let _, fall = List.last_exn g1
    and r, _ = List.hd_exn g2 in
    gaps := (Float.of_int (r - fall) /. bit) :: !gaps);
  { frames
  ; errors = List.rev !errors
  ; periods = !periods
  ; high_one = !high_one
  ; high_zero = !high_zero
  ; gaps = !gaps
  }
;;

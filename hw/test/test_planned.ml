(* The last protocols of the planned list in docs/post-freeze/pool.md, written after the RTL
   freeze like the others: firmware only, each run on the engine RTL in lockstep with the model
   against a model of the other end written from the protocol's description. *)
open! Core
open Pemu


(* ---------------- DShot ---------------- *)

(* dshot.s with the timing of one speed: the same program, other constants *)
let dshot_program (t0h, t0l, t1h, t1l) =
  let src = In_channel.read_all "../firmware/dshot.s" in
  let set name v s =
    let pattern = sprintf ".equ %s " name in
    let i = String.substr_index_exn s ~pattern in
    let j = String.index_from_exn s i '\n' in
    String.sub s ~pos:0 ~len:i ^ sprintf ".equ %s %d" name v ^ String.subo s ~pos:j
  in
  let src = src |> set "T0H" t0h |> set "T0L" t0l |> set "T1H" t1h |> set "T1L" t1l in
  match Asm.assemble src with
  | Ok w -> w
  | Error e -> failwith e
;;

(* (name, bit time in ns, cycle counts at 50 MHz) *)
let dshot_speeds =
  [ "DShot600", 1667, (31, 52, 62, 21); "DShot300", 3333, (63, 104, 125, 42); "DShot150", 6667, (125, 208, 250, 83) ]
;;

(* disarmed, commands with and without a telemetry request, the lowest and highest throttle *)
let dshot_values = [ 0, false; 1, true; 47, false; 48, false; 1000, false; 1046, true; 2047, false; 2047, true ]

let%expect_test "dshot.s: DShot600, 300 and 150 frames read by an ESC written from the DShot description" =
  List.iter dshot_speeds ~f:(fun (name, bit_ns, timing) ->
    let ls = Lockstep.create (dshot_program timing) in
    let pending =
      Queue.of_list (List.map dshot_values ~f:(fun (t, telem) -> (t lsl 1) lor Bool.to_int telem))
    in
    let cycles = (List.length dshot_values + 1) * 20 * (bit_ns / 20) in
    let line = Array.create ~len:cycles 0 in
    for c = 0 to cycles - 1 do
      let send = Queue.peek pending in
      let _, wrote = Lockstep.step ?send ls Model.Pads.zero in
      if wrote then ignore (Queue.dequeue_exn pending : int);
      line.(c) <- Lockstep.uo ls land 1
    done;
    let r = Dshot_node.read ~ns_per_cycle:20. ~bit_ns line in
    if not (List.is_empty r.errors) then raise_s [%message name (r.errors : string list)];
    let got = List.map r.frames ~f:(fun f -> f.throttle, f.telemetry) in
    if not ([%equal: (int * bool) list] got dshot_values)
    then raise_s [%message name (got : (int * bool) list)];
    let all_ok = List.for_all r.frames ~f:(fun f -> f.checksum_ok) in
    let pct l f = 100. *. f l in
    let lo l = List.reduce_exn l ~f:Float.min in
    let us c = Float.of_int c *. 0.02 in
    printf "%s: %d frames, checksums %s: %s\n" name (List.length r.frames)
      (if all_ok then "good" else "BAD")
      (String.concat ~sep:" "
         (List.map r.frames ~f:(fun f -> sprintf "%d%s" f.throttle (if f.telemetry then "t" else ""))));
    printf "  bit %.2f to %.2f us (standard %.2f); a 1 high %.1f%%, a 0 high %.1f%%; at least %.1f bit times low between frames\n"
      (us (List.reduce_exn r.periods ~f:Int.min))
      (us (List.reduce_exn r.periods ~f:Int.max))
      (Float.of_int bit_ns /. 1000.)
      (pct r.high_one lo) (pct r.high_zero lo) (lo r.gaps));
  [%expect {|
    DShot600: 8 frames, checksums good: 0 1t 47 48 1000 1046t 2047 2047t
      bit 1.66 to 1.66 us (standard 1.67); a 1 high 74.4%, a 0 high 37.2%; at least 2.5 bit times low between frames
    DShot300: 8 frames, checksums good: 0 1t 47 48 1000 1046t 2047 2047t
      bit 3.34 to 3.34 us (standard 3.33); a 1 high 74.9%, a 0 high 37.7%; at least 2.4 bit times low between frames
    DShot150: 8 frames, checksums good: 0 1t 47 48 1000 1046t 2047 2047t
      bit 6.66 to 6.66 us (standard 6.67); a 1 high 75.0%, a 0 high 37.5%; at least 2.3 bit times low between frames
    |}]
;;

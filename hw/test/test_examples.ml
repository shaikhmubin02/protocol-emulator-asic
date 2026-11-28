(* The example programs of docs/programming.md (hw/firmware/examples), run on the engine RTL in
   lockstep with the model, so the guide's listings are known to work. *)

open! Core
open Pemu
open Post_util

let%expect_test "examples/square.s: an edge every 25 cycles, exactly" =
  let ls = Lockstep.create (load "examples/square.s") in
  let edges = ref []
  and last = ref 0 in
  for c = 1 to 2000 do
    ignore (Lockstep.step ls Model.Pads.zero : int option * bool);
    let pin = Lockstep.uo ls land 1 in
    if pin <> !last then edges := c :: !edges;
    last := pin
  done;
  let edges = List.rev !edges in
  let gaps = List.map2_exn (List.drop_last_exn edges) (List.tl_exn edges) ~f:(fun a b -> b - a) in
  printf "%d edges; gaps between them: %s\n" (List.length edges)
    (String.concat ~sep:" " (List.map (List.dedup_and_sort gaps ~compare:Int.compare) ~f:Int.to_string));
  [%expect {| 79 edges; gaps between them: 25 |}]
;;

let%expect_test "examples/echo.s: every word comes back plus 1" =
  let ls = Lockstep.create (load "examples/echo.s") in
  let q = Queue.of_list [ 1; 2; 3; 0x1233; 0xFFFF ] in
  let got = ref [] in
  for _ = 1 to 200 do
    step ls q got Model.Pads.zero
  done;
  printf "%s\n" (String.concat ~sep:" " (List.rev_map !got ~f:(sprintf "%x")));
  [%expect {| 2 3 4 1234 0 |}]
;;

(* The square wave as the write-up animates it: the first 140 cycles as the engine RTL ran them,
   with the model checked against the RTL after every cycle. Each row is the state at the start of
   a cycle: the instruction it executes, the counter it sees, the registers and the pad. Written
   as JSON to $PEMU_TRACE_DIR/square_trace.json when that is set. *)
let%expect_test "examples/square.s: the trace the write-up animates" =
  let name = "examples/square.s" in
  let program = load name in
  let ls = Lockstep.create program in
  (* every source line that holds an instruction takes the next address *)
  let next = ref 0 in
  let lines =
    String.split_lines (In_channel.read_all ("../firmware/" ^ name))
    |> List.map ~f:(fun line ->
      let code = List.hd_exn (String.split line ~on:';') in
      let code = Option.value_map (String.lsplit2 code ~on:':') ~default:code ~f:snd |> String.strip in
      if String.is_empty code || String.is_prefix code ~prefix:"."
      then line, None
      else (
        let pc = !next in
        incr next;
        line, Some pc))
  in
  (* the addresses agree with the assembler: each line next to the word decoded at its address *)
  printf "%d words, %d instruction lines\n" (Array.length program) !next;
  List.iter lines ~f:(fun (line, pc) ->
    Option.iter pc ~f:(fun pc ->
      let word = Option.value_map (Isa.decode program.(pc)) ~default:"?" ~f:Isa.to_string in
      printf "%d  %-18s| %s\n" pc word (String.strip line)));
  (* a loop, not List.init: List.init calls its function from the last index down *)
  let rows = Queue.create () in
  for _ = 1 to 140 do
    let pc = Lockstep.get ls.o.pc
    and regs = List.map ls.o.regs ~f:Lockstep.get
    and time = ls.model.time land 0xffff
    and pad = Lockstep.uo ls land 1 in
    ignore (Lockstep.step ls Model.Pads.zero : int option * bool);
    Queue.enqueue rows (pc, time, pad, regs)
  done;
  let rows = Queue.to_list rows in
  let pads = List.map rows ~f:(fun (_, _, p, _) -> p) |> Array.of_list in
  let edges = List.filter (List.range 1 (Array.length pads)) ~f:(fun c -> pads.(c) <> pads.(c - 1)) in
  let gaps = List.map2_exn (List.drop_last_exn edges) (List.tl_exn edges) ~f:(fun a b -> b - a) in
  let per_pc = Array.create ~len:(Array.length program) 0 in
  List.iter rows ~f:(fun (pc, _, _, _) -> per_pc.(pc) <- per_pc.(pc) + 1);
  printf "pad edges in cycles %s; gaps %s\n"
    (String.concat ~sep:" " (List.map edges ~f:Int.to_string))
    (String.concat ~sep:" " (List.map gaps ~f:Int.to_string));
  printf "cycles at each address: %s\n"
    (String.concat ~sep:" " (Array.to_list (Array.mapi per_pc ~f:(sprintf "%d:%d"))));
  Option.iter (Sys.getenv "PEMU_TRACE_DIR") ~f:(fun dir ->
    let js s =
      "\"" ^ String.concat_map s ~f:(function '"' -> {|\"|} | '\\' -> {|\\|} | c -> String.of_char c) ^ "\""
    in
    let line (text, pc) =
      sprintf {|{"text":%s,"pc":%s}|} (js text) (Option.value_map pc ~default:"null" ~f:Int.to_string)
    in
    let row (pc, time, pad, regs) =
      sprintf "[%s]" (String.concat ~sep:"," (List.map (pc :: time :: pad :: regs) ~f:Int.to_string))
    in
    Out_channel.write_all (dir ^/ "square_trace.json")
      ~data:
        (sprintf
           {|{"program":%s,"columns":["pc","time","pad","r0","r1","r2","r3","r4","r5","r6","r7"],
"lines":[%s],
"cycles":[%s]}
|}
           (js name)
           (String.concat ~sep:"," (List.map lines ~f:line))
           (String.concat ~sep:",\n" (List.map rows ~f:row))));
  [%expect {|
    6 words, 6 instruction lines
    0  ldi r1, 25        | ldi  r1, HALF
    1  csrr r7, 0        | csrr r7, time_lo     ; the deadline starts from now
    2  add r7, r1        | loop: add  r7, r1          ; the next edge is exactly HALF cycles after the last one
    3  wait time r7      | wait time r7         ; wait until the counter reaches it
    4  pin p8, tgl, 0    | pin  p8, tgl         ; the pin changes in the next cycle
    5  j always, 2       | jmp  loop
    pad edges in cycles 28 53 78 103 128; gaps 25 25 25 25
    cycles at each address: 0:1 1:1 2:6 3:122 4:5 5:5
    |}]
;;

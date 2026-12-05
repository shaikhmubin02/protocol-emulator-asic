(* More protocols of docs/post-freeze/next.md (test_next.ml has the first ones): firmware and
   configuration only, on the chip as it was taped out, each run on the engine RTL in lockstep
   with the model against a model of the other end written from the protocol's specification. *)
open! Core
open Pemu

(* ---------------- Wii Nunchuk ---------------- *)

(* i2c_target.s, unchanged, as a Nunchuk at address 0x52, with the host holding the Nunchuk's
   registers: the identifier at 0xFA, the report at 0x00 and 0x08 (a new one after each read of
   it), and what the Wii Remote writes. The host gives six bytes for each read, as many as the
   Wii Remote reads. *)
let nunchuk_run ?record ~reports ops =
  let ls = Lockstep.create (Post_util.load "i2c_target.s") in
  Option.iter record ~f:(fun name -> Lockstep.record ls ~ns_per_cycle:20. name);
  let regs = Array.create ~len:256 0 in
  List.iteri [ 0x00; 0x00; 0xA4; 0x20; 0x00; 0x00 ] ~f:(fun i b -> regs.(0xFA + i) <- b);
  let reports = Queue.of_list reports in
  let next_report () =
    Option.iter (Queue.dequeue reports) ~f:(fun r ->
      List.iteri r ~f:(fun i b ->
        regs.(i) <- b;
        regs.(8 + i) <- b))
  in
  next_report ();
  let pending = Queue.of_list [ 0x52 ] in
  let pointer = ref 0
  and expect_pointer = ref false in
  let wii = Wiimote_node.create ops in
  let timing = Devices.I2c_timing.create () in
  let cycle = ref 0 in
  while not (Wiimote_node.finished wii) do
    let send = Queue.peek pending in
    let pads = { Model.Pads.zero with uio_in = wii.bus_scl lor (wii.bus_sda lsl 1) } in
    let read, wrote = Lockstep.step ?send ~receive:true ls pads in
    if wrote then ignore (Queue.dequeue_exn pending : int);
    Option.iter read ~f:(fun r ->
      match r lsr 8 with
      | 1 when r land 1 = 1 ->
        List.iter (List.init 6 ~f:(fun i -> regs.((!pointer + i) land 0xFF))) ~f:(Queue.enqueue pending);
        if !pointer land 0xF7 = 0 then next_report ();
        pointer := (!pointer + 6) land 0xFF
      | 1 -> expect_pointer := true
      | 2 when !expect_pointer ->
        pointer := r land 0xFF;
        expect_pointer := false
      | 2 ->
        regs.(!pointer) <- r land 0xFF;
        pointer := (!pointer + 1) land 0xFF
      | _ -> expect_pointer := false);
    let oe = Lockstep.uio_oe ls
    and out = Lockstep.uio_out ls in
    let line k = if (oe lsr k) land 1 = 1 then (out lsr k) land 1 else 1 in
    Wiimote_node.step wii ~cycle:!cycle ~target_scl:(line 0) ~target_sda:(line 1);
    Devices.I2c_timing.step timing ~scl:wii.bus_scl ~sda:wii.bus_sda;
    incr cycle;
    if !cycle > 2_000_000 then failwith "nunchuk: the session did not finish"
  done;
  ls, wii, timing, regs
;;

let%expect_test "i2c_target.s as a Wii Nunchuk, unchanged, the host holding its registers, read at 400 kHz by a Wii Remote written from WiiBrew and the I2C specification, within its Fast-mode timing limits" =
  (* three reports: the stick moved, the accelerometer, the buttons (0 = pressed) *)
  let reports =
    [ [ 0x80; 0x7F; 0x80; 0x81; 0xB2; 0xFB ]; [ 0x23; 0xDC; 0x7A; 0x85; 0x9C; 0x2E ]
    ; [ 0xE4; 0x1B; 0x60; 0xA0; 0x80; 0xC0 ] ]
  in
  let ops =
    Wiimote_node.
      [ Idle 20.; Write [ 0xF0; 0x55 ]; Idle 10.; Write [ 0xFB; 0x00 ]; Idle 10.; Write [ 0xFA ]
      ; Read 6; Idle 10.; Write [ 0x08 ]; Read 6; Idle 10.; Write [ 0x08 ]; Read 6; Idle 10.
      ; Write [ 0x00 ]; Read 6; Idle 10. ]
  in
  let ls, wii, timing, regs = nunchuk_run ~record:"nunchuk" ~reports ops in
  if not (List.is_empty wii.errors) then raise_s [%message (wii.errors : string list)];
  let khz = Devices.I2c_timing.check timing ~fast:true ~ns_per_cycle:20 in
  let reads = List.rev wii.reads in
  let hex l = String.concat ~sep:" " (List.map l ~f:(sprintf "%02x")) in
  printf "the Wii Remote wrote: %s\n" (String.concat ~sep:", " (List.rev_map wii.writes ~f:hex));
  printf "the Nunchuk's registers F0 = %02x, FB = %02x\n" regs.(0xF0) regs.(0xFB);
  (match reads with
   | id :: rest ->
     printf "identifier: %s\n" (hex id);
     List.iter rest ~f:(fun r ->
       match r with
       | [ sx; sy; ax; ay; az; b ] ->
         printf "report %s: stick %3d %3d, accelerometer %4d %4d %4d, C %s, Z %s\n" (hex r) sx sy
           ((ax lsl 2) lor ((b lsr 2) land 3)) ((ay lsl 2) lor ((b lsr 4) land 3))
           ((az lsl 2) lor ((b lsr 6) land 3))
           (if b land 2 = 0 then "pressed" else "up") (if b land 1 = 0 then "pressed" else "up")
       | _ -> raise_s [%message "a read of the wrong length" (r : int list)])
   | [] -> print_endline "nothing read");
  printf "each report the one the host gave: %b\n" ([%equal: int list list] (List.tl_exn reads) reports);
  printf "SCL %d kHz; the target's SDA out at most %.0f ns after SCL went low (0.9 us allowed); %s; the bus within Fast-mode timing\n"
    khz (Float.of_int wii.vd_max *. 20.)
    (if wii.stretch_max = 0 then "it never held SCL low longer than the Wii Remote did"
     else sprintf "it held SCL low up to %d cycles longer" wii.stretch_max);
  Lockstep.note ls "writes" (List.concat (List.rev wii.writes));
  Lockstep.note ls "reads" (List.concat reads);
  [%expect {|
    the Wii Remote wrote: f0 55, fb 00, fa, 08, 08, 00
    the Nunchuk's registers F0 = 55, FB = 00
    identifier: 00 00 a4 20 00 00
    report 80 7f 80 81 b2 fb: stick 128 127, accelerometer  514  519  715, C up, Z up
    report 23 dc 7a 85 9c 2e: stick  35 220, accelerometer  491  534  624, C up, Z pressed
    report e4 1b 60 a0 80 c0: stick 228  27, accelerometer  384  640  515, C pressed, Z pressed
    each report the one the host gave: true
    SCL 400 kHz; the target's SDA out at most 360 ns after SCL went low (0.9 us allowed); it never held SCL low longer than the Wii Remote did; the bus within Fast-mode timing
    |}]
;;

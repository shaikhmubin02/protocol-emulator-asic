(* More protocols of docs/post-freeze/next.md: the N64 and GameCube controller link. Firmware
   only, on the chip as it was taped out, run on the engine RTL in lockstep with the model against
   a model of the other end written from the protocol's documents. *)
open! Core
open Pemu

(* n64.s, used by a host that follows the program's host note: the data line on uio[0], open drain
   (the chip pulls it low or lets go), in wired-AND with the controller. Each step is (words,
   replies to wait for); [pads] changes the controller's state before a step. With [pad = None]
   nothing is connected and the line just floats high. *)
let joybus_run ?pad steps =
  let ls = Lockstep.create (Post_util.load "n64.s") in
  let line = ref 1
  and cycle = ref 0 in
  let out = ref [] in
  List.iter steps ~f:(fun (before, words, n) ->
    before ();
    let pending = Queue.of_list words in
    let got = Queue.create () in
    let start = !cycle in
    while ((not (Queue.is_empty pending)) || Queue.length got < n) && !cycle - start < 200_000 do
      let send = Queue.peek pending in
      let read, wrote = Lockstep.step ?send ~receive:true ls { Model.Pads.zero with uio_in = !line } in
      if wrote then ignore (Queue.dequeue_exn pending : int);
      Option.iter read ~f:(Queue.enqueue got);
      let console_low = if Lockstep.uio_oe ls land 1 = 1 && Lockstep.uio_out ls land 1 = 0 then 1 else 0 in
      (line := match pad with Some m -> Joybus_node.step m ~cycle:!cycle ~console_low | None -> 1 - console_low);
      incr cycle
    done;
    out := Queue.to_list got :: !out);
  List.rev !out
;;

let words_of_bytes b =
  let rec go = function
    | x :: y :: rest -> ((x lsl 8) lor y) :: go rest
    | [ x ] -> [ x ]
    | [] -> []
  in
  go b
;;

let hex l = String.concat ~sep:" " (List.map l ~f:(sprintf "%04x"))
let nothing () = ()

(* a transaction: the command bytes, the reply bytes expected *)
let txn ?(before = nothing) cmd nrx =
  before, ((List.length cmd lsl 8) lor nrx) :: words_of_bytes (if List.length cmd % 2 = 1 then cmd @ [ 0 ] else cmd), 1 + ((nrx + 1) / 2)
;;

let joybus_report name m replies want =
  printf "%s:\n" name;
  List.iter2_exn replies want ~f:(fun got w ->
    match got, w with
    | [], None -> ()
    | st :: _, None ->
      printf "  %s   (status: %d reply bits missing, stop bit seen %b, timed out %b)\n" (hex got) (st lsr 8)
        (st land 2 <> 0) (st land 1 <> 0)
    | _, Some w -> printf "  %s%s\n" (hex got) (if [%equal: int list] got w then "" else sprintf "   WRONG, expected %s" (hex w)));
  Option.iter m ~f:(fun m ->
    let r l = Xy2_node.range l in
    printf "  the console's bits: a 0 low %s, a 1 low %s, the stop bit low %s, periods %s cycles\n"
      (r m.Joybus_node.lows0) (r m.Joybus_node.lows1) (r m.Joybus_node.stop_lows) (r m.Joybus_node.periods);
    printf "  commands the controller saw: %s; rumble %s\n"
      (String.concat ~sep:", " (List.map (Joybus_node.commands m) ~f:(fun c -> String.concat ~sep:" " (List.map c ~f:(sprintf "%02x")))))
      (if m.Joybus_node.rumble then "on" else "off");
    match Joybus_node.errors m with
    | [] -> print_endline "  the controller saw no error"
    | e -> List.iter (List.take e 5) ~f:(printf "  controller: %s\n"))
;;

(* the expected words for a complete reply *)
let ok bytes = Some (0x0002 :: words_of_bytes bytes)

let n64_session ?reply_us ?bit_us ?(config = []) () =
  let pad = { Joybus_node.buttons = 0; sticks = [ 0; 0 ] } in
  let m = Joybus_node.create ?reply_us ?bit_us Joybus_node.N64 pad in
  let set b x y () =
    pad.buttons <- b;
    pad.sticks <- [ x; y ]
  in
  let steps =
    List.map config ~f:(fun w -> nothing, [ w ], 0)
    @ [ txn [ 0x00 ] 3
      ; txn ~before:(set 0x9022 (-50) 100) [ 0x01 ] 4 (* A, Start, L, C-Left; stick left and up *)
      ; txn ~before:(set 0x6F1D 127 (-128)) [ 0x01 ] 4 (* B, Z, the D-pad, R, C-Up, C-Down, C-Right *)
      ; txn [ 0xFF ] 3
      ; txn ~before:(set 0 0 0) [ 0x01 ] 4
      ]
  in
  let replies = joybus_run ~pad:m steps in
  let want =
    List.map config ~f:(fun _ -> None)
    @ [ ok [ 0x05; 0x00; 0x02 ]
      ; ok [ 0x90; 0x22; 0xCE; 0x64 ]
      ; ok [ 0x6F; 0x1D; 0x7F; 0x80 ]
      ; ok [ 0x05; 0x00; 0x02 ]
      ; ok [ 0; 0; 0; 0 ]
      ]
  in
  m, replies, want
;;

let%expect_test "n64.s, written from isa.md, info.md and the N64 and GameCube controller documents alone, against controllers written from them" =
  let m, r, w = n64_session () in
  joybus_report "N64 controller, its reply 5 us after the console's stop bit" (Some m) r w;
  (* a controller that answers late and slowly: 30 us after the stop bit, bits of 6 us (raphnet's
     HORI pad is 1.5 times slower) *)
  let m, r, w = n64_session ~reply_us:30. ~bit_us:6. () in
  joybus_report "N64 controller answering 30 us late with 6 us bits" (Some m) r w;
  (* the console's bits at 5 us, the other reading of the documents *)
  let m, r, w = n64_session ~config:[ 0x8000 lor 250 ] () in
  joybus_report "N64 controller, the console's bits set to 5 us" (Some m) r w;
  (* GameCube: ID, origin, polls in mode 3 with the rumble off, on and off again *)
  let pad = { Joybus_node.buttons = 0x1511; sticks = [ 0x80; 0x80; 0x70; 0x90; 0x20; 0xE0 ] } in
  let m = Joybus_node.create (Joybus_node.Gamecube 0x0900) pad in
  let steps =
    [ txn [ 0x00 ] 3
    ; txn [ 0x41 ] 10
    ; txn [ 0x40; 0x03; 0x00 ] 8
    ; txn [ 0x40; 0x03; 0x01 ] 8
    ; txn
        ~before:(fun () ->
          pad.buttons <- 0x0264;
          pad.sticks <- [ 0x10; 0xF0; 0x80; 0x80; 0xFF; 0x00 ])
        [ 0x40; 0x03; 0x01 ]
        8
    ; txn [ 0x40; 0x03; 0x00 ] 8
    ]
  in
  let r = joybus_run ~pad:m steps in
  joybus_report "GameCube controller" (Some m) r
    [ ok [ 0x09; 0x00; 0x03 ]
    ; ok [ 0x15; 0x11; 0x80; 0x80; 0x70; 0x90; 0x20; 0xE0; 0; 0 ]
    ; ok [ 0x15; 0x11; 0x80; 0x80; 0x70; 0x90; 0x20; 0xE0 ]
    ; ok [ 0x15; 0x11; 0x80; 0x80; 0x70; 0x90; 0x20; 0xE0 ]
    ; ok [ 0x02; 0x64; 0x10; 0xF0; 0x80; 0x80; 0xFF; 0x00 ]
    ; ok [ 0x02; 0x64; 0x10; 0xF0; 0x80; 0x80; 0xFF; 0x00 ]
    ];
  (* a command the controller does not know, and no controller at all *)
  let pad = { Joybus_node.buttons = 0; sticks = [ 0; 0 ] } in
  let m = Joybus_node.create Joybus_node.N64 pad in
  joybus_report "N64 controller sent an unknown command (no answer expected)" (Some m)
    (joybus_run ~pad:m [ txn [ 0x55 ] 4 ])
    [ None ];
  joybus_report "nothing connected" None (joybus_run [ txn [ 0x00 ] 3 ]) [ None ];
  [%expect {|
    N64 controller, its reply 5 us after the console's stop bit:
      0002 0500 0002
      0002 9022 ce64
      0002 6f1d 7f80
      0002 0500 0002
      0002 0000 0000
      the console's bits: a 0 low 150, a 1 low 50, the stop bit low 50, periods 200 cycles
      commands the controller saw: 00, 01, 01, ff, 01; rumble off
      the controller saw no error
    N64 controller answering 30 us late with 6 us bits:
      0002 0500 0002
      0002 9022 ce64
      0002 6f1d 7f80
      0002 0500 0002
      0002 0000 0000
      the console's bits: a 0 low 150, a 1 low 50, the stop bit low 50, periods 200 cycles
      commands the controller saw: 00, 01, 01, ff, 01; rumble off
      the controller saw no error
    N64 controller, the console's bits set to 5 us:
      0002 0500 0002
      0002 9022 ce64
      0002 6f1d 7f80
      0002 0500 0002
      0002 0000 0000
      the console's bits: a 0 low 188, a 1 low 62, the stop bit low 50, periods 250 cycles
      commands the controller saw: 00, 01, 01, ff, 01; rumble off
      the controller saw no error
    GameCube controller:
      0002 0900 0003
      0002 1511 8080 7090 20e0 0000
      0002 1511 8080 7090 20e0
      0002 1511 8080 7090 20e0
      0002 0264 10f0 8080 ff00
      0002 0264 10f0 8080 ff00
      the console's bits: a 0 low 150, a 1 low 50, the stop bit low 50, periods 200 cycles
      commands the controller saw: 00, 41, 40 03 00, 40 03 01, 40 03 01, 40 03 00; rumble off
      the controller saw no error
    N64 controller sent an unknown command (no answer expected):
      2001 5500 0000   (status: 32 reply bits missing, stop bit seen false, timed out true)
      the console's bits: a 0 low 150, a 1 low 50, the stop bit low 50, periods 200 cycles
      commands the controller saw: 55; rumble off
      the controller saw no error
    nothing connected:
      1801 0000 0000   (status: 24 reply bits missing, stop bit seen false, timed out true)
    |}]
;;

(* ---------------- MIPI RFFE ---------------- *)

(* rffe.s, used by a host that follows the program's host note: SCLK on uo[0], SDATA on uio[0],
   which the program and the device can both drive; when neither does, the pull-down holds it
   low. Each step is (words, replies); the host reads the outbox all the time, as the note asks
   for reads of more than 2 bytes. *)
let rffe_run ?delay steps =
  let ls = Lockstep.create (Post_util.load "rffe.s") in
  let m = Rffe_node.create ?delay () in
  let line = ref 0
  and cycle = ref 0 in
  let out =
    List.map steps ~f:(fun (words, n) ->
      let pending = Queue.of_list words in
      let got = Queue.create () in
      let start = !cycle in
      while ((not (Queue.is_empty pending)) || Queue.length got < n) && !cycle - start < 100_000 do
        let send = Queue.peek pending in
        let read, wrote = Lockstep.step ?send ~receive:true ls { Model.Pads.zero with uio_in = !line } in
        if wrote then ignore (Queue.dequeue_exn pending : int);
        Option.iter read ~f:(Queue.enqueue got);
        line :=
          Rffe_node.step m ~cycle:!cycle ~sclk:(Lockstep.uo ls land 1) ~oe:(Lockstep.uio_oe ls land 1)
            ~out:(Lockstep.uio_out ls land 1);
        incr cycle
      done;
      Queue.to_list got)
  in
  m, out
;;

let rffe_steps =
  let sa = 0xB in
  let hdr ty a = (ty lsl 12) lor (sa lsl 8) lor a in
  let reads bytes = List.map bytes ~f:Fn.id @ [ 0x8000 ] in
  [ [ hdr 2 0x1D ], reads [ 0x5D ] (* PRODUCT_ID *)
  ; [ hdr 2 0x1E ], reads [ 0xA5 ] (* MANUFACTURER_ID *)
  ; [ hdr 2 0x1F ], reads [ 0x1B ] (* USID *)
  ; [ hdr 1 0x05; 0x3C ], [ 0x8000 ] (* Register Write *)
  ; [ hdr 2 0x05 ], reads [ 0x3C ]
  ; [ hdr 0 0x55 ], [ 0x8000 ] (* Register 0 Write *)
  ; [ hdr 2 0x00 ], reads [ 0x55 ]
  ; [ hdr 4 0x40; 2; 0x11; 0x22; 0x33 ], [ 0x8000 ] (* Extended Register Write, 3 bytes *)
  ; [ hdr 5 0x40; 2 ], reads [ 0x11; 0x22; 0x33 ]
  ; hdr 4 0x60 :: 15 :: List.init 16 ~f:(fun i -> 0xA0 + i), [ 0x8000 ] (* 16 bytes *)
  ; [ hdr 5 0x60; 15 ], reads (List.init 16 ~f:(fun i -> 0xA0 + i))
  ; [ hdr 6 0; 1; 0x0050; 0x0A; 0x0B ], [ 0x8000 ] (* Extended Register Write Long *)
  ; [ hdr 7 0; 1; 0x0050 ], reads [ 0x0A; 0x0B ]
  ; [ 0x1000 lor 0x1C; 0x80 ], [ 0x8000 ] (* a broadcast write to PM_TRIG *)
  ; [ hdr 2 0x1C ], reads [ 0x80 ]
  ; [ 0x2300 lor 0x1D ], [ 0x0100; 0x8000 ] (* a read for a device that is not there: no response *)
  ; [ 0x3000 ], [ 0xC000 ] (* a type the note rejects *)
  ]
;;

let rffe_report ?delay () =
  let m, out = rffe_run ?delay (List.map rffe_steps ~f:(fun (w, r) -> w, List.length r)) in
  let wrong =
    List.filter_map (List.zip_exn rffe_steps out) ~f:(fun ((w, want), got) ->
      if [%equal: int list] want got then None else Some (sprintf "%s: %s, expected %s" (hex w) (hex got) (hex want)))
  in
  printf "device answering %d ns after the rising edge: %d sequences, %s\n" (Option.value delay ~default:1 * 20)
    (List.length rffe_steps)
    (if List.is_empty wrong then "every reply as the host note says" else "WRONG");
  List.iter wrong ~f:(printf "  %s\n");
  let r l = Xy2_node.range l in
  printf "  SCLK high %s, low %s, period %s cycles; the device logged %d sequences\n" (r m.Rffe_node.highs)
    (r m.Rffe_node.lows) (r m.Rffe_node.periods) (List.length (Rffe_node.log m));
  match Rffe_node.errors m with
  | [] -> print_endline "  the device saw no error"
  | e -> List.iter (List.take e 5) ~f:(printf "  device: %s\n")
;;

let%expect_test "rffe.s, written from isa.md, info.md and the RFFE documents alone, against a device written from them, the controller's timing held to the device data sheets' limits" =
  rffe_report ();
  (* a device at twice that, beyond the 22 ns BGS16MN14 allows at half speed *)
  rffe_report ~delay:2 ();
  [%expect {|
    device answering 20 ns after the rising edge: 17 sequences, every reply as the host note says
      SCLK high 5, low 5 to 137, period 10 to 142 cycles; the device logged 15 sequences
      the device saw no error
    device answering 40 ns after the rising edge: 17 sequences, every reply as the host note says
      SCLK high 5, low 5 to 137, period 10 to 142 cycles; the device logged 15 sequences
      the device saw no error
    |}]
;;

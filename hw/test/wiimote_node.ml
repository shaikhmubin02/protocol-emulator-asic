(* A Wii Remote reading a Nunchuk: the I2C controller end, for the chip playing the Nunchuk (the
   target), cycle by cycle. Written from two sources.

   WiiBrew (wiibrew.org), the pages Wiimote/Extension Controllers and .../Nunchuck:
   - "The peripheral Protocol is 400kHz "fast" I2C, with slave address 0x52."
   - "The new way to initialize the extension is by writing 0x55 to 0x(4)A400F0, then writing
     0x00 to 0x(4)A400FB. It works on all extensions, and makes the extension type bytes
     unencrypted." 0xA40000 is the extension's register 0x00.
   - "A six-byte read of register 0xa400fa will return these bytes": the identifier, 0000 A420
     0000 for a Nunchuk.
   - "The Nunchuk reports its information as 6 bytes of data, readable at 0xa40008": SX, SY,
     AX[9:2], AY[9:2], AZ[9:2], then AZ[1:0] AY[1:0] AX[1:0] BC BZ, the buttons 0 when pressed.
   - WiiBrew does not describe the I2C transactions themselves. A user's procedure for
     third-party Nunchuks on the Nunchuck page writes the register address in one transaction and
     reads 6 bytes in the next; this Wii Remote does the same. A real Wii Remote reads as many
     bytes as its data reporting mode needs; this one reads 6.

   NXP UM10204, the I2C-bus specification (Rev. 7.0, 2021), Fast-mode, Table 11:
   - Its own times: SCL low 1.4 us (1.3 at least), high 1.1 us (0.6 at least), 400 kHz; START
     hold and STOP setup 0.7 us (0.6), bus free 1.4 us (1.3), its data 200 ns after SCL falls.
     Devices.I2c_timing checks the bus as a whole against the minimum times of the same table.
   - What it checks of the target: SDA out no later than 0.9 us after SCL goes low, for data and
     for the acknowledge (tVD;DAT, tVD;ACK), which footnote 3 asks "only ... if the device does
     not stretch the LOW period" (if it does, the data must be there tSU;DAT before it lets SCL
     go, which I2c_timing checks); and no change of SDA by the target while SCL is high, which
     would be a START or a STOP.
   - 3.1.9: a target may hold SCL low "to force the controller into a wait state until the
     target is ready": this Wii Remote counts its SCL high time from when SCL is really high.
   - 3.1.10: a controller that reads sends a not-acknowledge after the last byte, then STOP. *)
open! Core

type op =
  | Write of int list (* the register address, then any bytes to write there *)
  | Read of int (* that many bytes *)
  | Idle of float (* the bus left free, in us *)

type action =
  | Scl of int (* 0 drive low, 1 let go *)
  | Sda of int
  | Wait of int (* cycles *)
  | Until_scl_high
  | Sample of (int -> unit) (* SDA as it is now *)
  | Do of (unit -> unit)

type t =
  { ns : float (* per cycle *)
  ; low : int
  ; high : int
  ; hold : int
  ; mutable ops : op list
  ; mutable now : int
  ; mutable actions : action list
  ; mutable until : int
  ; mutable scl_out : int
  ; mutable sda_out : int
  ; mutable bus_scl : int
  ; mutable bus_sda : int
  ; mutable target_sda : int
  ; mutable fall : int (* the last SCL fall *)
  ; mutable late : int option (* the target's latest SDA change in this low period, if late *)
  ; mutable stretched : bool (* the target held SCL low in this low period after it was let go *)
  ; mutable vd_max : int (* cycles from SCL low to the target's SDA change, when not stretched *)
  ; mutable stretch_max : int
  ; mutable stretch_now : int
  ; mutable reads : int list list (* newest first *)
  ; mutable writes : int list list
  ; mutable errors : string list
  }

let create ?(ns = 20.) ops =
  let cyc x = Float.iround_up_exn (x /. ns) in
  { ns
  ; low = cyc 1400.
  ; high = cyc 1100. - 1 (* SCL is seen high one cycle after it is let go *)
  ; hold = cyc 200.
  ; ops
  ; now = 0
  ; actions = []
  ; until = 0
  ; scl_out = 1
  ; sda_out = 1
  ; bus_scl = 1
  ; bus_sda = 1
  ; target_sda = 1
  ; fall = 0
  ; late = None
  ; stretched = false
  ; vd_max = 0
  ; stretch_max = 0
  ; stretch_now = 0
  ; reads = []
  ; writes = []
  ; errors = []
  }
;;

let err t s = t.errors <- sprintf "%.2f us: %s" (Float.of_int t.now *. t.ns /. 1000.) s :: t.errors

(* one bit: SCL is low on entry and on return *)
let send_bit t b = [ Wait t.hold; Sda b; Wait (t.low - t.hold); Scl 1; Until_scl_high; Wait t.high; Scl 0 ]

let read_bit t f =
  [ Wait t.hold; Sda 1; Wait (t.low - t.hold); Scl 1; Until_scl_high; Wait (t.high / 2); Sample f
  ; Wait (t.high - (t.high / 2)); Scl 0 ]
;;

let send_byte t b =
  List.concat (List.init 8 ~f:(fun i -> send_bit t ((b lsr (7 - i)) land 1)))
  @ read_bit t (fun a -> if a <> 0 then err t (sprintf "no ACK for %02x" b))
;;

let start t = [ Sda 0; Wait (t.low / 2); Scl 0 ]

let stop t =
  [ Wait t.hold; Sda 0; Wait (t.low - t.hold); Scl 1; Until_scl_high; Wait (t.low / 2); Sda 1
  ; Wait t.low ]
;;

let address = 0x52

let actions_of t = function
  | Idle us -> [ Wait (Float.iround_up_exn (us *. 1000. /. t.ns)) ]
  | Write bytes ->
    start t
    @ List.concat_map ((address lsl 1) :: bytes) ~f:(send_byte t)
    @ stop t
    @ [ Do (fun () -> t.writes <- bytes :: t.writes) ]
  | Read n ->
    let got = ref [] in
    let byte k =
      let v = ref 0 in
      List.concat (List.init 8 ~f:(fun _ -> read_bit t (fun b -> v := (!v lsl 1) lor b)))
      @ [ Do (fun () -> got := !v :: !got) ]
      @ send_bit t (if k = n - 1 then 1 else 0) (* ACK, and a NACK after the last *)
    in
    start t
    @ send_byte t ((address lsl 1) lor 1)
    @ List.concat (List.init n ~f:byte)
    @ stop t
    @ [ Do (fun () -> t.reads <- List.rev !got :: t.reads) ]
;;

let finished t = List.is_empty t.ops && List.is_empty t.actions

(* one cycle; [target_scl] and [target_sda] are what the chip does with the lines now (1 = lets
   go). Updates [bus_scl] and [bus_sda]. *)
let step t ~cycle ~target_scl ~target_sda =
  t.now <- cycle;
  (* the target's side *)
  if target_sda <> t.target_sda
  then (
    if t.bus_scl = 1
    then err t "the target changed SDA while SCL was high"
    else (
      let d = cycle - t.fall in
      if Float.(of_int d * t.ns > 900.) then t.late <- Some d else t.vd_max <- max t.vd_max d));
  t.target_sda <- target_sda;
  if t.scl_out = 1 && target_scl = 0
  then (
    t.stretched <- true;
    t.stretch_now <- t.stretch_now + 1;
    t.stretch_max <- max t.stretch_max t.stretch_now)
  else t.stretch_now <- 0;
  (* the controller's side *)
  let rec run () =
    if cycle >= t.until
    then (
      match t.actions with
      | [] ->
        (match t.ops with
         | [] -> ()
         | op :: rest ->
           t.ops <- rest;
           t.actions <- actions_of t op;
           run ())
      | a :: rest ->
        let go () =
          t.actions <- rest;
          run ()
        in
        (match a with
         | Scl v ->
           t.scl_out <- v;
           go ()
         | Sda v ->
           t.sda_out <- v;
           go ()
         | Wait n ->
           t.until <- cycle + n;
           t.actions <- rest
         | Until_scl_high -> if t.bus_scl = 1 then go ()
         | Sample f ->
           f t.bus_sda;
           go ()
         | Do f ->
           f ();
           go ()))
  in
  run ();
  let scl = t.scl_out land target_scl in
  if scl = 0 && t.bus_scl = 1
  then (
    t.fall <- cycle;
    t.late <- None;
    t.stretched <- false);
  if scl = 1 && t.bus_scl = 0
  then
    Option.iter t.late ~f:(fun d ->
      if not t.stretched
      then err t (sprintf "the target's SDA came %.0f ns after SCL went low (0.9 us at most)" (Float.of_int d *. t.ns)));
  t.bus_scl <- scl;
  t.bus_sda <- t.sda_out land target_sda
;;

(* usage: web_check.exe FIRMWARE_DIR N_RANDOM > cases.jsonl

   One JSON line per case: the program, the fabric configuration, the CRC settings, the host
   words, the inputs, the number of cycles, and the MD5 of Sim.to_text of the native run. The
   JavaScript build runs each case again and must give the same MD5 (scripts/web_check.sh).

   The cases: every firmware in FIRMWARE_DIR and FIRMWARE_DIR/examples, once with no fabric and
   uo pin 0 looped back to ui pin 3, and once with a fabric configuration of the chip's programs
   and random inputs, each with random host words; then N_RANDOM random programs (the generator
   of hw/test/random_program.ml) with random fabric configurations, random 32-bit CRC polynomials
   and start values, random inputs and random host words. *)
open! Core

let json_ints a = "[" ^ String.concat_array ~sep:"," (Array.map a ~f:Int.to_string) ^ "]"

let case ~name ~words ~fabric ~crc_poly ~crc_init ~host ~inputs ~cycles =
  let r = Sim.run ~words ~fabric ~crc_poly ~crc_init ~host ~inputs ~cycles in
  (* WEB_CHECK_DUMP=<case name>: also write that case's whole result to web_check_dump.txt *)
  if [%equal: string option] (Sys.getenv "WEB_CHECK_DUMP") (Some name)
  then (
    Out_channel.write_all "web_check_dump.txt" ~data:(Sim.to_text r);
    Out_channel.write_lines "web_check_program.txt"
      (Array.to_list
         (Array.mapi words ~f:(fun pc w ->
            sprintf "%3d %04x %s" pc w (Option.value_map (Isa.decode w) ~default:"?" ~f:Isa.to_string)))));
  let mode, value =
    match (inputs : Sim.inputs) with
    | Fixed v -> "fixed", v
    | Loopback v -> "loopback", v
    | Random v -> "random", v
  in
  printf
    "{\"name\":%S,\"words\":%s,\"fabric\":%s,\"crcPoly\":%d,\"crcInit\":%d,\"host\":%s,\"mode\":%S,\"value\":%d,\"cycles\":%d,\"md5\":%S}\n"
    name (json_ints words) (json_ints fabric) crc_poly crc_init
    (json_ints (Array.of_list host))
    mode value cycles
    (Md5.to_hex (Md5.digest_string (Sim.to_text r)))
;;

let fabrics =
  let n_le = Model.n_le in
  [| Bitstream.usb_tx ~n_le; Fabric_post.usb_rx ~n_le; Bitstream.eth_tx ~n_le; Bitstream.eth_rx ~n_le
   ; Fabric_post.can_rx ~n_le; Fabric_post.hdlc_tx ~n_le; Fabric_post.hdlc_rx ~n_le
   ; Fabric_post.bmc_tx ~n_le; Fabric_post.ir_carrier ~n_le; Fabric_post.ax25_tx ~n_le
   ; Fabric_post.ax25_rx ~n_le |]
;;

let () =
  let dir = (Sys.get_argv ()).(1)
  and n_random = Int.of_string (Sys.get_argv ()).(2) in
  let rng = Random.State.make [| 2026; 12; 5 |] in
  let host () = List.init 24 ~f:(fun _ -> Random.State.int rng 0x10000) in
  let files =
    List.map (Sys_unix.ls_dir dir) ~f:(fun f -> f, Filename.concat dir f)
    @ List.map (Sys_unix.ls_dir (Filename.concat dir "examples")) ~f:(fun f ->
      "examples/" ^ f, Filename.concat (Filename.concat dir "examples") f)
    |> List.filter ~f:(fun (f, _) -> String.is_suffix f ~suffix:".s")
    |> List.sort ~compare:[%compare: string * string]
  in
  List.iteri files ~f:(fun k (name, path) ->
    match Asm.assemble (In_channel.read_all path) with
    | Error e -> failwithf "%s: %s" name e ()
    | Ok words ->
      case ~name ~words ~fabric:[||] ~crc_poly:0 ~crc_init:0 ~host:(host ()) ~inputs:(Loopback 0xff)
        ~cycles:20_000;
      case ~name:(name ^ " (fabric, random inputs)") ~words
        ~fabric:fabrics.(k % Array.length fabrics)
        ~crc_poly:(Random.State.int rng 0x1_0000_0000) ~crc_init:(Random.State.int rng 0x1_0000_0000)
        ~host:(host ()) ~inputs:(Random (Random.State.int rng 0x1_0000_0000)) ~cycles:20_000);
  for k = 1 to n_random do
    let words = Random_program.create rng in
    let fabric = Array.init Model.n_le ~f:(fun _ -> Random.State.int rng (1 lsl Fabric_logic.cfg_bits)) in
    case ~name:(sprintf "random program %d" k) ~words ~fabric
      ~crc_poly:(Random.State.int rng 0x1_0000_0000) ~crc_init:(Random.State.int rng 0x1_0000_0000)
      ~host:(host ()) ~inputs:(Random (Random.State.int rng 0x1_0000_0000)) ~cycles:5_000
  done
;;

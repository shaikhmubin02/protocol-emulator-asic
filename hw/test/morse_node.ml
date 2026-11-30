(* A Morse code receiver, written from Recommendation ITU-R M.1677-1 (10/2009), International
   Morse code, Annex 1, Part I:
   - 1.1: the signals of the letters (1.1.1), figures (1.1.2) and punctuation marks and
     miscellaneous signs (1.1.3), as printed;
   - 2.1: a dash is equal to three dots; 2.2: the space between the signals forming the same
     letter is equal to one dot; 2.3: the space between two letters is equal to three dots;
     2.4: the space between two words is equal to seven dots.
   The Recommendation sets no speed, so the receiver is told the length of a dot (in cycles) and
   holds every mark and space to a whole number of dots, exactly.

   It reads the key line (high while the transmitter is keyed) and also checks the sidetone: a
   square wave while the key is down, low while it is up. *)
open! Core

(* 1.1.1 to 1.1.3, the signs that have a character; letters as printed, in lower case *)
let table =
  [ "a", ".-"; "b", "-..."; "c", "-.-."; "d", "-.."; "e", "."; "f", "..-."; "g", "--."
  ; "h", "...."; "i", ".."; "j", ".---"; "k", "-.-"; "l", ".-.."; "m", "--"; "n", "-."
  ; "o", "---"; "p", ".--."; "q", "--.-"; "r", ".-."; "s", "..."; "t", "-"; "u", "..-"
  ; "v", "...-"; "w", ".--"; "x", "-..-"; "y", "-.--"; "z", "--.."
  ; "1", ".----"; "2", "..---"; "3", "...--"; "4", "....-"; "5", "....."
  ; "6", "-...."; "7", "--..."; "8", "---.."; "9", "----."; "0", "-----"
  ; ".", ".-.-.-"; ",", "--..--"; ":", "---..."; "?", "..--.."; "'", ".----."
  ; "-", "-....-"; "/", "-..-."; "(", "-.--."; ")", "-.--.-"; "\"", ".-..-."
  ; "=", "-...-"; "+", ".-.-."; "@", ".--.-."
  (* signs with no character of their own *)
  ; "<accented e>", "..-.."; "<understood>", "...-."; "<error>", "........"
  ; "<wait>", ".-..."; "<end of work>", "...-.-"; "<starting signal>", "-.-.-"
  ]
;;

let by_signal = String.Map.of_alist_exn (List.map table ~f:(fun (c, s) -> s, c))

type t =
  { text : string (* what it read; a space between words *)
  ; marks : int list (* each mark's length in dots *)
  ; spaces : int list (* each space's length in dots, between the first mark and the last *)
  ; errors : string list
  ; tone_half_periods : int list (* cycles from one edge of the tone to the next, while keyed *)
  ; tone_while_up : int (* cycles with the tone high while the key is up *)
  ; tone_late : int (* times the key went down and the tone did not rise in the same cycle *)
  }

(* the runs of one level: (level, start, length) *)
let runs line =
  let n = Array.length line in
  let rec go i acc =
    if i >= n
    then List.rev acc
    else (
      let j = ref i in
      while !j < n && line.(!j) = line.(i) do
        incr j
      done;
      go !j ((line.(i), i, !j - i) :: acc))
  in
  go 0 []
;;

(* key and tone: one value a cycle *)
let read ~dot ~key ~tone =
  let errors = ref [] in
  let err s = errors := s :: !errors in
  let rs = runs key in
  (* from the first mark to the end of the last one *)
  let rs = List.drop_while rs ~f:(fun (v, _, _) -> v = 0) in
  let rs = List.rev (List.drop_while (List.rev rs) ~f:(fun (v, _, _) -> v = 0)) in
  let dots (v, at, len) =
    if len mod dot <> 0 then err (sprintf "%s at cycle %d: %d cycles, not a whole number of dots" (if v = 1 then "mark" else "space") at len);
    len / dot
  in
  let text = Buffer.create 64
  and letter = Buffer.create 8
  and marks = ref []
  and spaces = ref [] in
  let end_letter at =
    if Buffer.length letter > 0
    then (
      (match Map.find by_signal (Buffer.contents letter) with
       | Some c -> Buffer.add_string text c
       | None -> err (sprintf "no sign is %s (ending at cycle %d)" (Buffer.contents letter) at));
      Buffer.clear letter)
  in
  List.iter rs ~f:(fun ((v, at, _) as r) ->
    let d = dots r in
    if v = 1
    then (
      marks := d :: !marks;
      match d with
      | 1 -> Buffer.add_char letter '.'
      | 3 -> Buffer.add_char letter '-'
      | _ -> err (sprintf "mark of %d dots at cycle %d" d at))
    else (
      spaces := d :: !spaces;
      match d with
      | 1 -> ()
      | 3 -> end_letter at
      | 7 ->
        end_letter at;
        Buffer.add_char text ' '
      | _ -> err (sprintf "space of %d dots at cycle %d" d at)));
  end_letter (Array.length key);
  (* the tone: edges while keyed, and never high while the key is up *)
  let n = Array.length key in
  let tone_while_up = ref 0
  and halves = ref []
  and last_edge = ref None
  and at_key = ref 0 in
  for c = 0 to n - 1 do
    if key.(c) = 0 && tone.(c) = 1 then incr tone_while_up;
    if c > 0
    then (
      let key_edge = key.(c) <> key.(c - 1)
      and tone_edge = tone.(c) <> tone.(c - 1) in
      (* the tone starts with the key: it rises in the same cycle *)
      if key_edge && key.(c) = 1 && not (tone_edge && tone.(c) = 1) then incr at_key;
      if key_edge && key.(c) = 1 then last_edge := Some c
      else if tone_edge && key.(c) = 1 && key.(c - 1) = 1
      then (
        Option.iter !last_edge ~f:(fun l -> halves := (c - l) :: !halves);
        last_edge := Some c))
  done;
  { text = Buffer.contents text
  ; marks = List.rev !marks
  ; spaces = List.rev !spaces
  ; errors = List.rev !errors
  ; tone_half_periods = !halves
  ; tone_while_up = !tone_while_up
  ; tone_late = !at_key
  }
;;

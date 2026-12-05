(* fabric_post.ml opens Pemu.Bitstream, and the random programs of hw/test open Pemu for Isa, as
   they do in the library build *)
module Bitstream = Bitstream
module Isa = Isa

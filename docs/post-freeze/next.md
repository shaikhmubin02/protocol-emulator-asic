# The next protocols: predictions written before trying them

I wrote this page on 30 November 2026, after the RTL freeze and before writing any firmware for
the protocols below, so its git history shows what I expected before trying. They get the same
treatment as the planned list in [pool.md](pool.md): firmware and configuration only, on the chip
as it was taped out; a model of the other end written from the protocol's specification; a test
that runs the RTL against that model; and, where the sigrok release I use (0.7.2) has one, a
decoder written by someone else reading the pins. None of them has an ID in the blind pool. The
results go on [results.md](results.md), including any that do not fit.

Some build on firmware or a fabric configuration that already exists; the table says which, so
that the new work is easy to tell apart.

| Protocol | The chip as | Builds on | Decoder | Prediction |
|---|---|---|---|---|
| Sony SIRC infrared | remote control | - | - | fits |
| SAE J1850 VPW | a node on the bus | - | - | fits |
| XY2-100 galvo scanner link | controller | - | - | fits, tight at the 2 MHz clock |
| TDM audio, 4 slots of 16 bits | transmitter | I2S transmit | `tdm_audio` | fits; 8 slots of 32 bits do not (about 4 cycles a bit, as for AC'97 in the pool) |
| Wii Nunchuk | the accessory | the I2C target | `nunchuk` | fits, the host supplying the report |
| Morse code with a sidetone | keyer | - | `morse` | fits |
| Digital caliper output (24-bit clock and data) | the caliper | - | - | fits |
| Commodore IEC serial bus | controller | - | `iec` | fits |
| Qi wireless power, receiver-to-transmitter packets | the receiver | S/PDIF's biphase-mark fabric configuration | `qi` | fits |
| SSI absolute encoder | reader | - | - | fits |
| MIPI RFFE | controller | - | - | fits, at a slow clock only |
| AVR PDI | programmer | - | `avr_pdi` | fits |
| ARM ITM trace over SWO | trace source | the UART | `uart`, `arm_itm` | fits |
| SBUS | receiver output | the UART | `uart` | fits; packing 16 channels of 11 bits may not fit in 256 words |
| SDI-12 | data recorder | the UART | `uart` | fits |
| N64 and GameCube controller link | console | - | - | fits |
| Apple Desktop Bus | host | - | - | fits |
| KNX TP1 | a node on the bus | - | - | fits |
| STM8 SWIM | programmer | - | `swim` | uncertain: its edges must land within one or two cycles |
| Bidirectional DShot | controller | DShot | - | uncertain: decoding the reply needs a table that may not fit in 256 words |
| Dreamcast Maple bus | host | - | `maple_bus` | uncertain: about 25 cycles a bit, on two lines |
| ISO 14443-A reader-to-card frames, modified Miller coding (digital side) | reader | - | `miller` | fits |

A dash in the decoder column means the sigrok release I use has no decoder that reads it.

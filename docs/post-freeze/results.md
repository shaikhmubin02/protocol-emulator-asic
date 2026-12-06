# Protocols after the RTL freeze: results

Every protocol from the pool (`pool.md`) that I have attempted so far, with the prediction I
wrote before the freeze next to what happened, and below them the ones from `next.md`, whose
predictions I wrote after the freeze but before their firmware. The hardware is the frozen RTL (tag
`rtl-freeze-2026-11-26`); everything here is firmware in `hw/firmware` and, where noted, a LUT
fabric configuration in `hw/post`. I keep this page up to date as I go, failures included.

How each one is checked:
- the firmware runs on the engine RTL in lockstep with the reference model, cycle by cycle
  (`hw/test/test_post.ml`, `test_post2.ml`, `test_usb.ml`, `test_planned.ml`, `test_next.ml` to `test_next5.ml`), against a model of the other end that I wrote from the protocol's
  specification (`hw/test/*_node.ml`);
- where the pair makes sense, two engines run the two ends against each other;
- where a stock sigrok decoder exists, the recorded pins are decoded by it and compared with
  what the test itself sent and received (`scripts/sigrok_check.py`);
- fabric configurations are proved equal to the rule they implement with a SAT solver, for every
  state and input;
- four of them also run through the chip's pins on the signed-off gate-level netlist, loaded
  over the host port as a board would load them (`test/test.py`, the `test_post_*` tests): CAN
  receive with its fabric configuration and CRC-15 settings, the JTAG TAP read by a controller,
  DMX512 transmit with its break and mark after break, and S/PDIF transmit with the biphase-mark
  configuration. They give the same results on the netlist as on the RTL.

| Protocol | Prediction | Result | Program words | Outside decoder |
|---|---|---|---|---|
| CAN 2.0A receive with ACK | fits | works for 2.0A base frames (an extended 2.0B frame is reported but not acknowledged, so the B part of the prediction is not done): 8 frames, including 16 stuff bits in one frame, a remote frame, and a frame with a flipped bit that is not acknowledged | 99, plus a 7-element fabric configuration that removes stuff bits (proved) | agrees, after working around a decoder limit (below) |
| CAN 2.0 transmit | fits at 500 kbit/s; 1 Mbit/s is tight | works at 500 kbit/s: frames acknowledged, arbitration lost to a lower ID and retried, no acknowledgement reported; every edge exactly on the 100-cycle bit grid. 1 Mbit/s not tried yet | 172 | agrees |
| HDLC transmit and receive with FCS-16 | fits, one engine per direction | works at 250 kbit/s: zero insertion and removal in the fabric, the FCS from the CRC unit, frames with bad FCS reported | 45 and 51, plus two fabric configurations (proved) | no stock decoder; checked against RFC 1662 models both ways and engine to engine |
| DALI | fits | works: 8 transactions against IEC 62386 control gear, the 10BASE-T Manchester configuration reused unchanged for sending; receiving is in firmware (the 10BASE-T receive configuration does not fit DALI) | 69 | agrees |
| MIDI in and out | fits | works: running status both ways, real-time bytes between the data bytes of another message | 44 and 73 | agrees |
| DMX512 transmit and receive | fits; a universe of only a few slots lives on the chip, more come from the host | works: the break and the mark after break come from the bit engine's idle level, so every edge of a packet is on the 4 us bit clock (0 cycles off, measured); the receiver works as a fixture with a start address and a footprint, and reports other start codes, short packets, framing errors, and a break or MAB that is too short | 40 and 95 | agrees on the first packet of each recording (decoder limits below) |
| LIN 2.x | fits, but the bit engine drives push-pull, so the transceiver does the open drain | works: the commander sends headers and responses with both checksums and reads every byte back; the responder times the sync byte and sets its bit time to 1/256 of a cycle, and keeps up with commanders 12% fast and 12% slow | 158 and 192 | agrees, including the responder's replies read at the slow commander's own rate |
| JTAG controller, TAP target and passive monitor | fits; the target up to about 1.6 MHz TCK | works: the controller reads both IDCODEs of a two-TAP chain and finds the chain length from BYPASS; the TAP is found and used by a controller written from IEEE 1149.1 and is right up to 3.57 MHz TCK (wrong at 4.17 MHz); the monitor on a third engine reports every scan | 43, 131 and 76 | agrees on every IR and DR scan |
| SWD host | fits | works: the JTAG-to-SWD switch, DPIDR, the debug power-up handshake, the AP's IDR through a posted read and RDBUFF, memory writes and reads with auto-increment, a request with a wrong parity bit left unanswered, recovery by line reset; the two sides never drive SWDIO at once | 157 | agrees on every ACK and data word |
| S/PDIF transmit | fits at 48 kHz, not at 96 kHz | works at 48 kHz: biphase-mark, a coding none of the designed-for configurations has, in a 3-element fabric configuration (proved), with the preambles sent in its raw mode; a whole 192-frame block read by a receiver written from IEC 60958: preambles, every sample, parity, the biphase rule, the channel status bytes; 48,007.7 frames a second from a 50 MHz clock. A limit outside the program: at 48 kHz it needs two words from the host every 520 cycles through a two-word inbox, which a host that reads the status before each write cannot keep up with over the SPI port (about 700 cycles a word when it reads the status before each write: a 48-bit read and a 40-bit write at SCK = clk/8); the pin-level test runs it 5 times slower for that reason. 96 kHz not tried yet | 76, plus the fabric configuration | agrees from the second subframe on (decoder limits below) |
| NEC infrared transmit and receive | fits; receive times long pulses with counted loops | works: the fabric makes the 38 kHz carrier (proved) and the program turns it on and off at exact times; frames, extended addresses and repeat codes 108 ms apart, read by a receiver model; the receiver reads remotes running 10% slow and 20% fast and reports a frame that breaks off | 62 and 73, plus the fabric configuration | agrees on the addresses and on the commands of the standard frames (decoder limit below) |
| Wiegand 26/34 | fits | works at 20 us pulses 200 us apart: 26-bit and 34-bit cards with their parity bits, and a receiver that ignores a 0.8 us glitch and takes messages up to 48 bits long (tested with 26 and 37) | 77 and 48 | agrees |
| RC-5 infrared transmit and receive | fits, on half-bit ticks | works: the same carrier configuration at 36 kHz, Manchester bits on deadlines, the toggle bit kept across held keys, the RC-5X seventh command bit; the receiver finds each bit by the edge in its middle and reads remotes 10% slow and 10% fast, and reports a frame that breaks off | 64 and 56 | agrees, including the RC-5X command |
| PS/2 device (the chip as a keyboard) and PS/2 host | fits, on `uio` pins (open drain) | works at a 12.5 kHz clock: the keyboard sends scan codes, gives way when the computer holds the clock low and sends the cut-off byte again, clocks in the computer's commands and acknowledges them, and answers reset, read ID and echo; the host reads a keyboard model and sends it commands, checking each acknowledge | 177 and 116 | agrees on the keyboard's bytes (decoder limit below) |
| Modbus RTU server | fits with a few registers on the chip; CRC-16 in firmware | works at 115200 and 19200 bit/s as the link layer, with the registers kept by the host: frames ended by a silence of t3.5 (above 19200 bit/s the 1.750 ms the specification recommends there, up to it 3.5 characters; counted from the middle of the last stop bit, so half a bit short), each reply t3.5 or more after its request (1.818 ms at 115200 bit/s, 2.408 ms at 19200), CRC-16, parity, server address and broadcasts, exception replies, and the RS-485 driver enable on exactly from a bit before the reply until its last stop bit. As the program is written, a frame with a silence longer than t1.5 inside it is taken as one frame, where the specification says a receiver should drop it; no test sends one | 177 | agrees on every frame's server ID and CRC and on the exception code |
| HDMI-CEC | fits | works: one program follows every frame and acknowledges the ones addressed to it, and sends for the host after 7 free bit periods, with broadcasts' reversed acknowledge, and arbitration (the device stops cleanly when a lower address starts on the same cycle); low stretches on the line of 0.60, 1.50 and 3.70 ms. After losing arbitration it does not pick up the winner's frame | 186 | agrees on every byte |
| AX.25 / APRS at 1200 baud (HDLC on one engine, AFSK tones on another) | fits | works, on one chip: one engine frames APRS packets (the HDLC stuffing configuration with an NRZI element added, proved), a second makes the Bell 202 tones, and a third reads them back: it times the audio's edges, and the bit engine with a new configuration (NRZI decoding and de-stuffing in all 8 elements, proved) gives it the bits; frames checked by the FCS, and also read from the chip's audio by a model written from the AX.25 specification. Tested 100 times faster than real time | 50, 11 and 88, plus two fabric configurations | no stock decoder for the audio; checked by my AX.25 model |
| USB low speed HID keyboard (enumeration, then typing) | fits only with the host holding the descriptors | works, with a processor next to the chip holding the descriptors, as predicted: a host written from the USB 2.0 specification enumerates the chip the way Linux does (two bus resets, a 64-byte device descriptor read at address 0, SET_ADDRESS, the device, configuration, string and HID report descriptors, SET_CONFIGURATION, SET_IDLE, SET_REPORT for the keyboard LEDs) and then reads 8 key reports from endpoint 1. Engine 0 receives (NRZI and de-stuffing in a new fabric configuration, proved; the CRC-16 in the CRC unit; the address, endpoint and CRC-5 of a token checked with one 16-bit compare), engine 1 answers (the designed-for USB transmit configuration, now also proved, and the CRC unit sending the CRC-16), each answer 3.50 to 3.69 bit times after the host's packet (USB allows 2 to 6.5), every edge exactly on the bit grid, D+ and D- changing in the same cycle. NAK while the processor is still loading, ACK, STALL, DATA0/DATA1 kept, a packet whose ACK was lost sent again, a broken ACK and a SETUP with a bad CRC handled as the specification says, no answer to another address. The processor is modelled at the SPI port's real speed: it reads SETUP data straight out of engine 0's registers and loads engine 1 through its inbox. The whole chip ran in lockstep with the chip model, 613,000 cycles. The Linux kernel's own USB stack enumerates it too (through USB/IP and vhci_hcd, with the chip's RTL under Verilator, `sim/demo_usb.sh`): usbhid binds to it as a keyboard, and a program that turns its Caps Lock LED on through hidraw reads back what it types. With `ps2_host.s` on a third engine reading a PS/2 keyboard model, the chip is a PS/2-to-USB keyboard adapter: what is typed on the PS/2 side is read by the USB host (`test_usb.ml`). Not run on real hardware yet | 253 and 190 (the receiver has 3 words left), plus the new fabric configuration | agrees on every handshake and data packet, the host's and the chip's |
| DShot150/300/600 | fits | works: one program for all three speeds (only its four timing constants differ); the host gives the 11-bit throttle and the telemetry bit, the engine adds the 4-bit checksum; every frame read by an ESC model written from the DShot description, including disarm, commands, the lowest and highest throttle and telemetry requests; bits 1.66, 3.34 and 6.66 us long (1.67, 3.33 and 6.67 in the standard), high 74 to 75% of the bit for a 1 and 37 to 38% for a 0 | 42 | no stock decoder; checked by my ESC model |
| I2S transmit | fits with a fractional bit clock at 50 MHz | works: 16-bit stereo at 48 kHz from a 50 MHz clock, BCLK 1.536 MHz from 16 cycles plus 71/256 of a cycle each half bit (periods 32 and 33 cycles, high 16 or 17); the receiver written from the I2S specification gets 16-bit words with the MSB one bit after WS changes, SD and WS steady at least 13 cycles before every rising edge. The samples come from the engine (a rising ramp on the left, a falling one on the right), because at 48 kHz they come faster than the host port can bring them | 76 | agrees on 16 words in a row |
| MDIO clause 22 | fits | works: reads and writes to a PHY model written from IEEE 802.3 clause 22 (the PHY identifier, the control, status and advertisement registers), a read from an absent PHY gives FFFF, a write to a read-only register changes nothing; MDC 2.08 MHz (at most 2.5 allowed), high and low 240 ns (at least 160), MDIO steady from 80 ns before each rising edge | 85 | agrees on every read and write |
| SD card (SPI mode), nRF24L01+, LoRa SX1276 | host-driven over the existing SPI controller: no new engine firmware, labelled as such | works, with `spi_master.s` unchanged and the host running each device's protocol, against models written from the SD Physical Layer Simplified Specification, the nRF24L01+ product specification and the SX1276 datasheet. SD card: 80 clocks with CS high, CMD0, CMD8, CRC checking turned on with CMD59, CMD55 and ACMD41 until the card is ready, CMD58 (a high-capacity card), a block written with CMD24 (accepted, then busy) and read back with CMD17, every CRC7 and CRC16 right; the host runs the chip at 5 MHz until the card is ready and has sent its OCR (SCK 333 kHz, where at most 400 kHz is allowed until the card is ready), then at 50 MHz (SCK 3.33 MHz). nRF24L01+: STATUS with every command, registers read and written (the 5-byte addresses least significant byte first), a received packet read with R_RX_PAYLOAD and its flag cleared, a payload loaded and flushed, the FIFO status after each. SX1276: the version register, the frequency registers read and written in one burst (434 MHz, then 868 MHz), a packet written into the FIFO and sent, a received one read out of the FIFO. The radio side of the two radios is not modelled: the test makes packets arrive | 41 (`spi_master.s`) | agrees: the SD card decoder on every command, argument, R1 and both data blocks; the nRF24L01 decoder on every command, STATUS byte, register read, register write and payload; there is no SX1276 decoder, so the SPI decoder reads every byte both ways |

## The protocols of next.md

| Protocol | Prediction | Result | Program words | Outside decoder |
|---|---|---|---|---|
| Morse code with a sidetone | fits | works: a keyer for every character of ITU-R M.1677-1 that has an ASCII code (the 26 letters, the 10 figures and 13 punctuation marks), in upper or lower case, skipping the others; read by a receiver written from the Recommendation, every mark and space a whole number of dots, exactly (a dot, a dash of 3, 1 dot inside a letter, 3 between letters, 7 between words); the sidetone a square wave only while the key is down, starting with it. The host sets the speed with two numbers: tested at the shortest tick the program allows (32 cycles, 13 ticks a dot) and with an 800 Hz sidetone (31,250 cycles a half period). 20 words a minute (60 ms dots) is the same program with 96 ticks a dot, not simulated: a dot is 3 million cycles | 200 | agrees on all 60 letters |
| Qi wireless power, receiver to transmitter | fits, on S/PDIF's biphase-mark configuration | works: that configuration, unchanged, does Qi's differential bi-phase; the engine adds the start bit, the odd parity bit and the stop bit, works out the message size from the header (Table 25) and adds the XOR checksum. 10 packets with 1 to 20 message bytes, covering every size range of Table 25 (Signal Strength, Identification, Extended Identification, Configuration, Control Error, Received Power, Charge Status, two proprietary ones, End Power Transfer), read by a power transmitter written from the Qi v1.2.3 specification: transitions exactly 250 and 500 us apart (2.000 kHz), the line back to 0 after each packet (the modulator off) for 7.5 ms (t_silent: at least 6), the next packet starting 13.0 ms after one ends (t_start: 11.5 to 19). Tested 50 times faster, with an 11-bit preamble, and one packet at the real 2 kHz with a 25-bit preamble | 77, plus S/PDIF's fabric configuration | agrees on every byte it reads; it leaves out the checksum of the 3 packets with an even number of bytes (decoder limit below) |
| AVR PDI (the chip as the programmer) | fits | works at a 1 MHz PDI_CLK: the enable sequence; LDCS of STATUS and RESET, STCS of CTRL and RESET (the guard time set from 128 bits to 2, the device held in reset and let go); the NVM key; the device ID read with LDS and with REPEAT and LD *(ptr++); SRAM written with STS and with REPEAT and ST *(ptr++) and read back; the pointer register read; two BREAKs, after which the PDI answers again. Against an XMEGA PDI written from the XMEGA AU manual, with the ATxmega128A4U's numbers and the key's byte order from Atmel's AVR1612 driver (the manual does not give it). PDI_CLK is high and low for exactly the half period (25 cycles, and 22 in a second run), the two sides never drive PDI_DATA at once, and the session gives the same result with IDLE bits between the device's response bytes. Programming the flash itself (the NVM controller's commands) is not modelled | 126 | agrees on every instruction, operand and data item, in two recordings around the BREAKs (decoder limit below) |
| ARM ITM trace over SWO | fits, on the UART | works at 2 Mbaud: SWO in its UART (NRZ) mode, every edge on the 25-cycle bit grid; a Synchronization packet, Instrumentation packets of 1, 2 and 4 bytes (ports 0 to 3 and 31 in the test; any of the 32), and local timestamps (LTS1) from the chip's cycle counter, each read a fixed number of cycles after the packet's last byte starts on the line. A trace receiver written from the ARMv7-M Architecture Reference Manual (appendix D4) and ARM's SWO documents finds every timestamp after the first equal, to the cycle, to the time on the line since the one before; times of 2 and 3 bytes tested (one after a pause of 300,000 cycles). That holds when the host hands over a packet's words without a pause, as in the test; if the shifter is idle when the last byte comes, the time is read up to a few cycles later. A time of 2^28 cycles or more (5.4 s at 50 MHz) is sent as an Overflow packet and the time modulo 2^28, when the timestamp is due rather than at the wrap as ARM's ITM does; not tested. The chip's counter wraps after 2^32 cycles (86 s) | 96 | agrees on the text, every value and every timestamp |
| Commodore serial bus (IEC), the chip as the computer | fits | works: commands under ATN, bytes to a listening device with EOI on the last, and the turnaround to read a talking one, with each byte, the turnaround and the release in the order of line changes of Commodore's C64 KERNAL, and times from the SERIAL BUS TIMING table of the Commodore 64 Programmer's Reference Guide; against a disk drive written from that table, its Figure 6-4, the handshake as COMPUTE! described it in July 1983 and the KERNAL's command bytes: what a C64 sends for OPEN 15,8,15,"I0" (LISTEN 8, OPEN 15, the command with EOI on its last byte, UNLISTEN), the status channel read back after the turnaround ("00, OK,00,00" with EOI on the last byte), then CLOSE 15. The drive checks ten of the table's limits on the computer's side; the tightest times, at the real rate: every bit on DATA 59.9 us before CLK lets it be read (Ts, 20 at least) and readable for 60.0 us (Tv, 20 at least), Tbb 100.5 us (100 at least), Tr 20.4 us (20 at least), Ttk 20.1 us (20 to 100, as I read the figure), each byte from the drive accepted within 0.1 us (Tf, 1000 at most), the EOI answered 260.6 us after ready for data (Tye, 200 at least; the KERNAL waits 256) and held 80.1 us (Tei, 60 at least). "Device not present" both with nobody on the bus and with LISTEN to a device that is not there (found when the first data byte has no listener). Tested 10 times faster, and the whole session again at the real rate. Inside a byte the program waits for the device without a time limit | 144 | agrees on every byte, commands and data both ways, and on which carry EOI |
| SDI-12, the chip as the data recorder | fits | works at 1200 baud in negative logic (the pins carry the line's voltage, and the bit engine sends each frame inverted): a break of 12.5 ms (12 at least), 10 ms of marking after it (8.33 at least), commands with no gap between their characters (1.66 ms at most), the line let go at the end of each command's stop bit (within 7.5 ms), and the response read with time limits. Against a sensor written from SDI-12 version 1.4 that checks those times and each character's frame and parity: acknowledge active, identification, address query, a measurement with its service request and its data, and a measurement with a CRC, whose answer "0+3.14OqZ" is the standard's own example. With no sensor at the address, each of the host's tries gets "no response". Tested 100 times faster, and an acknowledge at the real 1200 baud. The host does the retries and decides when a break is needed; the sensor's checks of the 87 ms rule (a break before a command after 87 ms of marking, but a D0 within 87 ms of a service request) and of its 100 ms standby are not reached, as the host sends each command right after the last response | 119 | agrees on every character of the commands and the responses, and on the break (decoder note below) |
| TDM audio, 4 slots of 16 bits | fits; 8 slots of 32 bits do not | works at 48 kHz from a 49.152 MHz clock (1024 x 48 kHz, a usual audio master clock): BCLK 3.072 MHz, exactly 16 cycles, high 8 and low 8; FSYNC one BCLK wide every 64 BCLKs; FSYNC and the data change in the very cycle BCLK rises, as one write to a group of three pins (the TLV320ADC3140's TDM output allows 18 ns, less than a cycle), with the slot offset of one BCLK the data sheet calls TX_OFFSET = 1. A receiver written from the TLV320ADC3140 data sheet read 48 words in 12 frames, each the one sent. A new program rather than the I2S one: at 50 MHz a BCLK would be 16.28 cycles, and the fractional clock does not fit in the 7 instructions there are between two edges. 8 slots of 32 bits not tried | 51 | agrees on every word |
| Apple Desktop Bus, the chip as the host | fits | works at the real rate: Attention, Sync, commands, the answers to Talk read by the low time of each bit cell, Listen data, service requests and the global reset, against a keyboard and a mouse written from Apple's Guide to the Macintosh Family Hardware (2nd edition), chapter 8: both devices' register 3, the keyboard's two key transitions, the mouse's move with its button down, service requests from the device with data while the other is addressed, and the mouse's handler changed from 1 to 2 by a Listen to register 3 and read back. The devices check the host's times against the host column of Table 8-14: Attention 800.0 us (800, +-3%), Sync 65.1 us (65, +-3%), bit cells 99.8 to 100.2 us (100, +-3%), a 0 low 64.8 to 65.0 us and a 1 low 34.9 to 35.0 us (65 and 35, +-5%), stop bits 69.9 us (70, +-3%), the Listen data 210.3 us after the stop bit (140 to 260). Not done: a service request on the stop bit of a device's own answer (the Guide allows one on any transaction), which the program would read as a bad packet | 149 | no decoder in sigrok 0.7.2 |
| Wii Nunchuk, the chip as the accessory | fits, the host supplying the report | works at 400 kHz with `i2c_target.s` unchanged, the host holding the Nunchuk's registers: the report at 0x00 and at 0x08 (a new one after each read of it) and the identifier at 0xFA. Against a Wii Remote written from WiiBrew's pages on extension controllers and NXP's I2C-bus specification (UM10204 Rev. 7.0, Fast-mode): the initialisation that leaves the data unencrypted (0x55 to register 0xF0, then 0x00 to 0xFB), the identifier (00 00 A4 20 00 00) and three reports, each the one the host gave, each read after a write of the register address, as in a user's procedure for third-party Nunchuks on WiiBrew's Nunchuck page. The target's data and acknowledge came at most 360 ns after SCL went low (0.9 us allowed), it never changed SDA while SCL was high, and the bus kept Fast-mode's minimum times for SCL low and high, START, STOP, bus free and data set-up, at no more than 400 kHz. Limits: the program does not tell the host how many bytes the controller will read, only, with its STOP word, that the read is over, so the host gives exactly as many bytes as the Wii Remote reads: six here (a real Wii Remote reads as many as its data reporting mode needs); the older initialisation, after which the data is encrypted, is not modelled | none new (`i2c_target.s`, 99) | agrees on every byte written and read (decoder limit below) |
| SSI absolute encoder, the chip as the reader | fits | works, with two limits, from a program written in a fresh session given only `isa.md`, `info.md`, the assembler and the specification (the pilot of the blind round, [blind-round.md](blind-round.md)): the clock made in firmware on deadlines, up to 32 bits (13, 25 and 32 tried), Gray or binary, the half period set by the host. Against an encoder written from SICK's, HEIDENHAIN's, POSITAL's, Hengstler's and Balluff's SSI documents with the strictest limits they share: the position stored on the first falling edge, MSB first, each bit a set time after a rising edge. 5 reads of 13 bits with the program's defaults (1 MHz), 25 bits in Gray code at 1 MHz with the data 400 ns after each rising edge (HEIDENHAIN's t1 is 0.4 us at most), 13 bits at a 9.96 us clock period, and 32 bits against a monoflop time of 200 us (the longest in the documents): every position right, every clock period from 1 to 10 us, one clock pulse per bit, and each read started only once the data line was high again. Limits: the first clock period of each read is one cycle longer than the rest, so a half period of 250 cycles gives 10.02 us there (10 at most); at 1 MHz it reads right with the data changing up to 440 ns after the rising edge and wrong from 460 ns, where SICK allows anything under half a period (500 ns), because the program samples 4 cycles before its own falling edge | 84 | no decoder in sigrok 0.7.2 (its `ssi32` decoder is a different protocol) |
| STM8 SWIM, the chip as the programmer | uncertain: its edges must land within one or two cycles | works, from a program written in a fresh session given only `isa.md`, `info.md`, the assembler and quotes from ST's documents (see the note below the table): the entry sequence with NRST held low, the sync frame awaited, SWIM_CSR written, NRST released, ROTF and WOTF at low and high speed, a communication reset, SRST, and a byte the target NACKs sent again. Against an STM8 written from ST's UM0470, which samples the line once per SWIM clock and decodes each bit by counting low samples as UM0470 says: at 8 MHz (HSI/2), at 10 MHz (the clock of UM0470's pin table) and 5% either side of 8 MHz (a factory-trimmed HSI, DS7147), with the target's acks right after the host's low or after its bit, and its sync frame 50 us or 1 ms after the entry, every read and write right. Every bit the program sent was low for exactly 200 ns (a 1), 800 ns (a 0 at high speed) or 2.0 us (a 0 at low speed), inside UM0470's Table 3; the high-speed 1 may be 192 to 208 ns, which at 50 MHz only one cycle count meets, the edge the prediction was about. Limits: it reads the target's bits at a fixed point after each falling edge (1.06 us at low speed, 460 ns at high speed) instead of measuring the sync frame, and it uses 255 of 256 words | 255 | agrees on every command, byte count, address, byte written and byte read, at low and high speed, with the target at 10 MHz (decoder limit below) |
| SAE J1850 VPW, a node on the bus | fits | works, from a program written the same way from Motorola's, Intel's, Intersil's and Elm's public J1850 documents (SAE J1850 itself is not free): frames sent with their CRC, frames received with the CRC checked, bitwise arbitration. Against a node and bus written from the same documents, behind a transceiver with the MC33390's delays (17 us out and 0.5 us back, near its typical 17.3 us and 0.1 to 0.4 us, and its maximum, 24 and 2 us): its pulses on the bus 64.00 and 128.00 us and its SOF 199.98 us (Intel's controller allows 60 to 68, 122 to 134 and 193 to 207); frames received at nominal widths, at Intel's limits and at AN1731's widest (49 to 79 and 112 to 145 us, SOF 182 to 218), all read right; a wrong CRC reported; a new frame only after at least 583 us of passive bus (300 needed); and, with the node starting its SOF together with the chip's, arbitration lost in byte 1 (counting from 0) at its last bit, where its 1 met the node's 0: it stopped without breaking the node's frame, read that frame with its CRC, and then sent its own. Limits: no in-frame responses and no BREAK; its arbitration check, 112 us into each 1, needs a transceiver round trip under about 45 us; the host has to keep the two-word mailbox fed and read within about a byte time | 242 | no decoder in sigrok 0.7.2 |
| KNX TP1, a node on the bus | fits | works with stated limits, from a program written the same way from onsemi's, ST's, Siemens' and Elmos' transceiver data sheets and manuals and the KNX Association's seminar text (the KNX standard is not free): frames sent with the check byte and the acknowledge read, frames received, checked and acknowledged, arbitration lost cleanly. Against a node and bus written from the same documents, with 1 us or 5 us through each transceiver (10 us in all is the most allowed): a group frame and a frame for its own address acknowledged (CCh) 15.06 bit times after the last stop bit (the documents give 15 bit times, at least one character, and a time-out at 30), a frame for another node left alone, a wrong check byte answered with NACK (0Ch); its own frames read right, with an ACK, a NACK and no answer each reported; at least 62 bit times of idle bus before each of its frames (53 needed at low priority); pulses 34.58 to 34.98 us long (no source gives a tolerance; ST's STKNX evaluation kit guide warns against more than 35); and, with the node starting together with it, it stopped at the source address where its 1 met the node's 0, leaving the node's frame whole. Limits: it uses all 256 words, so there is no BUSY, no automatic repeat, no extended frame, no check of the control field, and it does not read the winning frame after losing; its end-of-frame word also marks a group frame as addressed to another node, which its host note does not say | 256 | no decoder in sigrok 0.7.2 |

SSI, SWIM, J1850 and KNX were written by the route of the blind round's pilot
([blind-round.md](blind-round.md)): a fresh session given only `isa.md`, `info.md`, the
assembler and quotes from the protocol's documents, gathered by another session; I wrote the model
of the other end from the same quotes before reading the program, and the test from the session's
host note. Each program is in `hw/firmware` exactly as it was handed in, and each passed on its
first version. For SWIM, J1850 and KNX the specification, the writing and my model and test took
about an hour each (63 and 62 minutes for SWIM and KNX, under 55 for J1850). None of the three sessions opened a file outside its folder; besides the
assembler they ran text tools on their own files, the J1850 and KNX ones also `which` and an
empty `python3` call, and the KNX one tried once to write a file outside its folder, which was
refused (its session then sat about seven hours on that refusal, not counted above). My own model
was wrong once: the SWIM model took each entry pulse to start with its low half, which UM0470 does
not say, and refused the program's pulses, which start high; I changed it to judge the halves
before the results were recorded.

## Rates

CAN, HDLC, DMX512, MIDI, JTAG, SWD, S/PDIF, Wiegand, PS/2 and Modbus run at their real rates in
the tests. DALI, NEC, RC-5 and AX.25 run 100 times faster and LIN and HDMI-CEC 10 times
faster, to keep the cycle-by-cycle runs short; their recordings are written with the real
timing, so the decoders read them at the real rates (DALI at 1200 bit/s, LIN at 19200 bit/s,
NEC with its 38 kHz carrier, RC-5 at 1.778 ms a bit, CEC at 2.4 ms a bit). LIN also has a test
at the real 19200 bit/s. A faster test is the harder one for the firmware, since its fixed instruction
counts take a larger share of each bit. The USB keyboard runs at the real 1.5 Mbit/s from a
48 MHz clock; only the waits between transfers are shorter than a real host's (a 20 us bus reset
instead of 10 ms, which the device sees after 4 us; key polls 200 us apart instead of 10 ms).
Of the protocols of `next.md`, PDI runs at its real 1 MHz clock, ITM at 2 Mbaud, TDM audio, the Wii Nunchuk
(400 kHz), SSI (100 kHz to 1 MHz), SWIM, J1850 VPW, KNX TP1 and the Apple Desktop Bus at their real rates, the Commodore serial bus 10 times faster with the whole session again at the
real rate, SDI-12 100 times faster with an acknowledge at the real 1200 baud, Qi 50 times faster with one
packet at the real 2 kHz, and Morse at the shortest tick the program allows and about the
shortest dot, with one run at a real 800 Hz sidetone.

## What I got wrong, and what the tests found

- The bit engine's TX pin is pin 0 with idle level 0 after reset, so a program that only
  receives but turns the bit engine on holds pin 0 low. That jammed the CAN bus in my first
  receive test. A receive-only program now points TX at pin 31. This is in `docs/isa.md`.
- With MSB-first sending, the bit engine picks each bit using the word length in TXCFG at that
  moment, not the length the word was loaded with. DALI changes the length between the start bit
  and the frame, so it sends LSB first with the frame reversed in firmware. Also in `docs/isa.md`.
- My first CAN transmit put the first deadline too close: every edge came out 4 cycles late.
- `BEN 1` empties the TX holding register. Two programs handed the bit engine their first word
  before `BEN 1`: the S/PDIF stream started without its first preamble, and the infrared carrier
  never started. The word now comes after `BEN 1`, and `docs/isa.md` says so.
- A uo pin reads back the engine's own output register, not another engine's: my first AX.25
  wiring had the tone engine read the framing engine's uo pin, which it cannot see. The line moved
  to a uio pad, and `docs/isa.md` now says so.
- My JTAG monitor's first output format could not be decoded: data words could have bit 15 set,
  the same bit that marks the end of a scan. Data words now carry 15 bits.
- USB: I planned the device believing that only engines 0 and 1 have a fabric and a CRC unit,
  as a comment in `hw/src/chip.ml` still says from before all four engines were made full. All
  four have them; a test now configures each one (`test_chip_lockstep.ml`, "host-written fabric
  and CRC configuration reaches every engine"). The device is two engines because one engine has
  too few registers to receive, decide and send; the belief only ruled out a third USB engine,
  which the device does not need.
- USB: the TX idle bit in BSTAT is already set right after the tick that sends the last bit,
  so my first ACK ended one bit early. Every packet now ends with a 1-bit word behind its last
  real one, which the program never shows: when the shifter takes it, the program knows the
  packet is over or that a stuffed bit still has to go out.
- USB: a handshake after a data packet went out with CRC bits instead of its PID, because the
  CRC unit's send mode was still on. Every packet now sets the CRC mode before it starts.
- USB: after a STALL, the next request's first IN still got the STALL. The processor clears it
  over the SPI port, which is slower than the host's next IN. A good SETUP now clears whatever
  endpoint 0 held, on the chip, as USB wants.
- USB, in my test models rather than the chip: my host started its next packet the cycle after
  the device's end of packet (USB wants 2 bit times of idle), and my board processor let a key
  report sit in the only transmit buffer while endpoint 0 needed it, which deadlocked.
- Morse: my first keyer looked a character up just before its first mark, and skipping a
  character with no signal made the look-up longer than a tick: the space before the next letter
  came out 33 cycles longer than its 3 dots. It now looks up the next character while the key is up between
  letters, where a late tick only writes 0 to pins that are already 0. Its first mark was also
  59 cycles short: the first deadline was too close, the same mistake as in my first CAN
  transmit.
- PDI: after a receive, the next clock edge came up to 4 cycles late (high 29 cycles and low 21,
  where the half period was 25), because the program looked at the next command before sending
  the IDLE bit that has to follow a receive. It now sends that bit at once.
- Apple Desktop Bus: my first host began the next command's Attention right after the stop bit of
  its own Listen data, so that stop bit's cell was 65 us long, not 100, and the devices could not
  tell that the packet was over. The program now leaves the line free for 200 us after every
  transaction, longer than any bit cell, so that the devices can tell that the packet is over.
- TDM, in my receiver model rather than the chip: it counted the 63 BCLKs between two FSYNC
  pulses, not the 64 from one to the next, and reported every frame as short.
- Modbus: I first counted every silence in characters, 3.5 of them between frames, at every
  rate. Above 19200 bit/s, "Modbus over serial line" V1.02 (2.5.1.1) recommends fixed times
  instead, 750 us between the characters of a frame and 1.750 ms between frames, so at 115200
  bit/s my server's reply started about 0.4 ms after the request. I found it while checking
  which tests compare timing with the specification. The host now gives the unit of silence
  (half a character, or 250 us above 19200 bit/s; 7 units make t3.5 and 3 make t1.5), and the
  tests fail if a reply comes sooner than t3.5 after its request or has a gap longer than t1.5,
  at 115200 and at 19200 bit/s.

## Decoder limits found on the way

Each of these showed up because my model of the other end and the chip agreed and the decoder
did not; the specification settled it each time. The check works around each one and says so in
`scripts/sigrok_check.py`.

- CAN: the decoder takes the data length from the DLC even in a remote frame, which has no data
  field, and loses its place for the frames after it.
- DMX512: the decoder only looks for a new break after channel 512, so after a shorter packet it
  reads the next break as a slot; it takes the line's polarity from the first long run; and with
  slots back to back (allowed by the standard) it takes the next start bit for the mark between
  slots. The recorded DMX tests put a 4 us mark between slots; back to back is checked against
  my E1.11 model.
- NEC: the decoder checks the address byte against its inverse, so a frame with an extended
  (16-bit) address, which the format allows, comes out as an address error and its command is
  not decoded. The check compares that frame's address only.
- S/PDIF: the decoder learns the clock from the first three pulse widths it sees, and counts
  the idle line before the stream's first edge as one of them; a real capture starts in the
  middle of a stream, so the check starts the recording at its first edge. Learning the clock
  uses up the first preamble, so its first sample is the second subframe's.
- PS/2: the decoder ends a frame only at the next falling edge of the clock, so in a burst of
  bytes it takes the next byte's start bit for the end of the last one and reads one bit late
  from then on. In the recorded test the computer holds the clock low briefly after each byte,
  as hosts may, which gives the decoder that edge. It also takes every falling edge as a bit, so
  it cannot follow bytes from the host to the device; those are checked by my models.
- Modbus: the decoder does not decode function 0x2b, so it gives no CRC verdict for that
  request; the check leaves that one out.
- SDI-12: the UART decoder reads the break both as a break and as a byte 00 with a frame error.
  The check leaves out bytes with a frame error and counts the breaks.
- Wii Nunchuk: after each byte it takes for register 5, the decoder's register count goes to 1
  instead of 0, and a STOP does not set it back, so from the second read on it names the bytes
  after the wrong registers and sums up only the first read. The check takes the bytes in order
  from its lines for each register. It also warns on the initialisation that leaves the data
  unencrypted (it knows only 0x40 0x00) and on every write of just a register address, but
  decodes on.
- SD card: the decoder keeps its state from the first data block (which command it was, that
  the start token came, and the bytes of a block it read), so it follows one data block per
  capture. The SD test makes two captures of one run: the start-up and the write, then the read.
- Qi: the decoder takes a ONE bit only at the edge that starts the next bit, so it sees a
  packet's last stop bit only if the line changes after it. Each packet starts with the line at
  0, the preamble has an even number of transitions and each byte an odd number, so after a
  packet with an odd number of bytes the line is high and falls when the modulator turns off;
  after an even number it is already low, no edge comes, and the decoder drops the checksum
  byte. The specification ends a packet at the second edge of that stop bit (5.1.3), so nothing
  is missing on the line; the check leaves those 3 checksums out, and my transmitter model reads
  them.
- AVR PDI: the decoder (libsigrokdecode 0.5.3, installed with sigrok-cli 0.7.2) stops with a
  TypeError at a BREAK: at line 484 of its `pd.py` it compares the bit with the string `'0'`,
  which is never equal, so at line 487 it passes no end sample. The test
  records the session in two parts, up to the last reply before the BREAKs and from the moment
  the device has seen the second one; my device model checks the BREAKs.
- STM8 SWIM: the decoder (also from libsigrokdecode 0.5.3) reads the sample rate when it starts,
  before sigrok-cli has given it one from a VCD file, and stops with an AttributeError, so the
  check first converts the recording to a sigrok session file. It also measures every bit
  against the last start bit it saw and ignores a bit more than two samples longer, so the
  host's bits and the target's must be the same length to within two samples. The program's
  bits are those of a 10 MHz SWIM clock, and UM0470 leaves calibrating to the target's clock to
  "an advanced debug host". With the target at 8 MHz, where its bits are a quarter longer, the
  decoder read the target's bytes at low speed right but at high speed wrong, so the recorded
  run is the one at 10 MHz. My target model decodes the host's bits by counting low samples, as
  UM0470 describes, and the test passes at both clocks.

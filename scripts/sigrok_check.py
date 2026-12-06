#!/usr/bin/env python3
"""Decode the RTL's simulated pads with the stock sigrok protocol decoders and compare what they
read with what each test sent and received.

The lockstep tests (hw/test/test_lockstep.ml) write <name>.vcd (every pad, one sample per clock)
and <name>.expect (the bytes the test itself sent and saw) when PEMU_VCD_DIR is set. This runs
sigrok-cli on each VCD and checks the decoded bytes against the .expect file.

    scripts/sigrok_check.py <vcd dir> [--md table.md]
"""
import argparse
import math
import pathlib
import re
import subprocess
import sys

USB_PIDS = {"DATA0": 0xC3, "DATA1": 0x4B, "ACK": 0xD2, "NAK": 0x5A, "STALL": 0x1E,
            "SETUP": 0x2D, "IN": 0x69, "OUT": 0xE1, "SOF": 0xA5}


def without_frame_errors(lines):
    # the bytes of "uart=...-data:...-warnings" lines, but not one followed by "Frame error"
    out = []
    for line in lines:
        if line.startswith("Frame error"):
            if out:
                out.pop()
        else:
            out += last_hex(line)
    return out


without_frame_errors.whole = True


def nunchuk_bytes(lines):
    # Every byte read, from the decoder's lines for each register. After each byte it takes for
    # register 5 its register count goes to 1, not 0 (handle_reg_0x05 sets 0, then decode() adds
    # 1), and a STOP does not set it back, so it names the bytes of every later read after the
    # wrong registers, and sums up only the first read. Only the order of its lines and their
    # values are used here, not their names.
    out, b5 = [], {}
    for line in lines:
        m = re.match(r"(Analog stick [XY] position|Accelerometer [XYZ] value bits\[9:2\]): 0x([0-9A-F]+)$", line)
        if m:
            v = int(m.group(2), 16)
            out.append(v >> 2 if m.group(1).startswith("Acc") else v)
            continue
        m = re.match(r"([ZC]): (not )?pressed$", line)
        if m:
            b5["b" + m.group(1)] = 1 if m.group(2) else 0
            continue
        m = re.match(r"Accelerometer ([XYZ]) value bits\[1:0\]: 0x([0-3])$", line)
        if m:
            b5["a" + m.group(1)] = int(m.group(2))
            if m.group(1) == "Z":
                out.append(b5["aZ"] << 6 | b5["aY"] << 4 | b5["aX"] << 2 | b5["bC"] << 1 | b5["bZ"])
                b5 = {}
    return out


nunchuk_bytes.whole = True


def last_hex(line):
    # "55" (uart, spi) or "Data write: 5A" (i2c); other lines (i2c's bare "Write") carry no byte
    m = re.search(r"(?:^|: )([0-9A-Fa-f]{2})$", line)
    return [int(m.group(1), 16)] if m else []


def usb_packet(line, key):
    # "DATA0 [ 80 06 ]", and "DATA1 [ ]" for an empty one
    m = re.match(r"(\w+)(?: \[ ?([0-9A-F ]*?) ?\])?$", line)
    if not m or m.group(1) not in USB_PIDS:
        return []
    if key == "pids":
        return [USB_PIDS[m.group(1)]]
    return [int(b, 16) for b in (m.group(2) or "").split()]


def rgb_to_grb(line):
    v = line.strip().lstrip("#")
    r, g, b = int(v[0:2], 16), int(v[2:4], 16), int(v[4:6], 16)
    return [g, r, b]


def onewire(line, key):
    if key == "write" and line.startswith("ROM command:"):
        return [int(line.split()[2], 16)]
    if key == "read" and line.startswith("ROM:"):
        rom = int(line.split()[1], 16)
        return [(rom >> (8 * k)) & 0xFF for k in range(8)]
    return []


def can_id(line):
    # "Identifier: 291 (0x123)"
    m = re.search(r"\(0x([0-9A-Fa-f]+)\)$", line)
    return [int(m.group(1), 16)] if m and line.startswith("Identifier") else []


def can_data():
    """Data bytes, skipping what the decoder reports inside a remote frame. A CAN 2.0 remote
    frame has a DLC but no data field; the stock decoder (can/pd.py) takes the data length from
    the DLC alone and reads DLC bytes of whatever follows. Those are not data."""
    remote = [False]

    def parse(line):
        if line.startswith("Start of frame"):
            remote[0] = False
        elif line.startswith("Remote transmission request"):
            remote[0] = "remote frame" in line
        elif line.startswith("Data byte") and not remote[0]:
            return [int(line.rsplit("0x", 1)[1], 16)]
        return []
    return parse


def dali(line, key):
    # "Arc Power Level: 128", "Command: 160 (Query Level)", "Reply: 128"
    m = re.match(r"(Arc Power Level|Command|Reply): (\d+)", line)
    if not m:
        return []
    if key == "data" and m.group(1) != "Reply":
        return [int(m.group(2))]
    if key == "reply" and m.group(1) == "Reply":
        return [int(m.group(2))]
    return []


def dmx_first_packet():
    """The slots of the first packet in a recording, start code first. Two limits of the stock
    decoder (dmx512/pd.py) shape this. It only looks for a new break after channel 512: the break
    after a shorter packet is read as one more slot with its stop bits low, and from there it has
    lost its place. So the slots are read up to that first error, and the tests note the first
    packet's slots. And it takes the level at the very end of the second stop bit as the mark
    between slots: with slots back to back (E1.11 allows a mark of 0) that sample is already the
    next start bit, so the recorded tests put a 4 us mark between slots. Back to back is checked
    against the E1.11 model in the other DMX tests."""
    done = [False]

    def parse(line):
        if done[0]:
            return []
        if line.startswith("Invalid"):
            done[0] = True
            return []
        m = re.match(r"(\d+) / 0x", line)
        return [int(m.group(1))] if m else []
    return parse


def lin():
    """IDs with good parity, the response bytes, and the IDs whose checksum the decoder calls
    invalid. The decoder reports a frame at the next break or when the UART decoder reports the
    line idle, so the last header of a recording is reported too."""
    last = [None]

    def parse(line, key):
        m = re.match(r"ID: ([0-9A-F]{2}) Parity: \d \((ok|bad)\)", line)
        if m:
            last[0] = int(m.group(1), 16)
            return [last[0]] if key == "ids" and m.group(2) == "ok" else []
        m = re.match(r"Data: 0x([0-9A-F]{2})$", line)
        if m and key == "data":
            return [int(m.group(1), 16)]
        if line == "Checksum invalid" and key == "invalid":
            return [last[0]]
        return []
    return parse


def jtag(line, key):
    # "DR TDO: 0001...1 (0x1c0ffee1), 32 bits": the hex value has the first bit in bit 0
    m = re.match(r"(DR|IR) (TDI|TDO): [01]* \(0x([0-9a-f]+)\), \d+ bits$", line)
    if m and f"{m.group(1)}_{m.group(2)}".lower() == key:
        return [int(m.group(3), 16)]
    return []


def swd(line, key):
    # ACKs as 1 OK, 2 WAIT, 4 FAULT, 7 no reply; data as "0x2ba01477"
    if key == "acks":
        return {"OK": [1], "WAIT": [2], "FAULT": [4], "NOREPLY": [7]}.get(line, [])
    m = re.match(r"0x([0-9a-f]{8})$", line)
    return [int(m.group(1), 16)] if m and key == "data" else []


def nec(line, key):
    """Addresses and commands. The stock decoder checks the address byte against its inverse,
    so a frame with an extended (16-bit) address comes out as "Address# error: 0x1234" and its
    command is not decoded; the address is read from that line."""
    m = re.match(r"(Address#|Address# error|Command): 0x([0-9A-F]+)$", line)
    if not m:
        return []
    if key == "commands" and m.group(1) == "Command":
        return [int(m.group(2), 16)]
    if key == "addresses" and m.group(1) == "Address#":
        return [int(m.group(2), 16) ^ 0xFF]  # the inverse byte, checked
    if key == "addresses" and m.group(1) == "Address# error":
        return [int(m.group(2), 16)]
    return []


def i2s_words(n):
    """Channel words ("Left channel: 00000123"), in the order they were sent. The decoder also
    reports the slot that was under way when the recording started, which no receiver takes as a
    word, so that first one is left out; then the next n."""
    seen = [0]

    def parse(line):
        m = re.match(r"(?:Left|Right) channel: ([0-9a-f]+)$", line)
        if not m:
            return []
        seen[0] += 1
        return [int(m.group(1), 16)] if 1 < seen[0] <= n + 1 else []
    return parse


def mdio(line, key):
    # "READ:  0007 PHYAD: 01 REGAD: 02" and "WRITE: 1200 PHYAD: 01 REGAD: 00"
    m = re.match(r"(READ|WRITE): +([0-9A-F]{4}) ", line)
    return [int(m.group(2), 16)] if m and m.group(1).lower() + "s" == key else []


def first_audio(n):
    """The first n subframes' 24-bit samples ("Audio 0x123456"), left and right in turn."""
    seen = [0]

    def parse(line):
        m = re.match(r"Audio 0x([0-9a-f]+)$", line)
        if not m or seen[0] >= n:
            return []
        seen[0] += 1
        return [int(m.group(1), 16)]
    return parse


def morse_letter(line):
    # a letter as the decoder prints it; it prints the apostrophe and the inverted commas
    # typographically
    return [ord(c) for c in {"\u2019": "'", "\u201c \u201d": '"'}.get(line, line)]


def qi_checksum(line):
    # one per packet: "Checksum OK" or "Checksum error"
    return [1] if line == "Checksum OK" else [0] if line == "Checksum error" else []


PDI_PTR = ["*(ptr)", "*(ptr++)", "ptr", "ptr++ (rsv)"]
PDI_CS = {"status": 0, "reset": 1, "ctrl": 2}


def pdi_insn(line):
    # the decoder's mnemonic, back to the instruction byte (XMEGA AU manual, Figure 32-14)
    m = re.match(r"Insn: (LDS|STS) a(\d), [mi](\d)$", line)
    if m:
        return [(0x00 if m.group(1) == "LDS" else 0x40) | (int(m.group(2)) - 1) << 2 | (int(m.group(3)) - 1)]
    m = re.match(r"Insn: (LD|ST) (.+) [mi](\d)$", line)
    if m:
        return [(0x20 if m.group(1) == "LD" else 0x60) | PDI_PTR.index(m.group(2)) << 2 | (int(m.group(3)) - 1)]
    m = re.match(r"Insn: (LDCS|STCS) (\w+), [mi]1$", line)
    if m:
        reg = PDI_CS.get(m.group(2)) if m.group(2) in PDI_CS else int(m.group(2)[1:])
        return [(0x80 if m.group(1) == "LDCS" else 0xC0) | reg]
    m = re.match(r"Insn: REPEAT i(\d)$", line)
    if m:
        return [0xA0 | (int(m.group(1)) - 1)]
    return [0xE0] if line == "Insn: KEY i8" else []


def pdi_data(line):
    # a data item, multi-byte ones already put together: "Data: 0x01000090"
    m = re.match(r"Data: 0x([0-9a-f]+)$", line)
    return [int(m.group(1), 16)] if m else []


def itm(line, key):
    # arm_itm joins printable 1-byte packets into text ('0: "hi chip"'), shows other values as
    # '1: 0x1234', and adds the local timestamps up ('Timestamp: 7525 (exact)')
    m = re.match(r'\d+: "(.*)"$', line)
    if m:
        return [ord(c) for c in m.group(1)] if key == "text" else []
    m = re.match(r"(\d+): 0x([0-9a-f]+)$", line)
    if m:
        return [int(m.group(1)), int(m.group(2), 16)] if key == "values" else []
    m = re.match(r"Timestamp: (\d+) ", line)
    return [int(m.group(1))] if m and key == "timestamps" else []



SWIM_COMMANDS = {"system reset": 0, "read on-the-fly": 1, "write on-the-fly": 2}


def swim(line, key):
    # the commands by name, "byte count 0x04", "address 0x000100", and each data byte as "0x11"
    if key == "commands":
        return [SWIM_COMMANDS[line]] if line in SWIM_COMMANDS else []
    m = re.match(r"(?:byte count |address )?0x([0-9a-f]+)$", line)
    if not m:
        return []
    v = int(m.group(1), 16)
    return [v >> 16, (v >> 8) & 0xFF, v & 0xFF] if key == "addresses" else [v]


def miller_bits(line):
    # one frame a line, "0011 0010 0" for REQA: the start of communication as a 0, the frame's
    # bits, and the end of communication's 0
    s = line.replace(" ", "")
    return [int(c) for c in s[1:-1]]


def wiegand_bits(line):
    # "26 bits 10011...": the bits of a message, first sent first
    m = re.match(r"\d+ bits ([01]+)$", line)
    return [int(c) for c in m.group(1)] if m else []


def rc5(line):
    # "Address: 5 (...)", "Command: 53 (...)": address and command in turn
    m = re.match(r"(?:Address|Command): (\d+)", line)
    return [int(m.group(1))] if m else []


def ps2_data(line):
    # "Data: 1c". The stock decoder ends a frame only at the next falling edge of CLK, so in a
    # burst it takes the next byte's start bit for that; the recording's host holds CLK low
    # after each byte, as hosts may, which gives it that edge (hw/test/test_post2.ml).
    m = re.match(r"Data: ([0-9a-f]{2})$", line)
    return [int(m.group(1), 16)] if m else []


def modbus(line, key):
    """Every frame's server ID (0 for a broadcast), every frame's CRC verdict (1 right, 0 wrong),
    and the exception codes of replies."""
    if key == "ids":
        m = re.match(r"Slave ID: (\d+)$", line)
        return [int(m.group(1))] if m else [0] if line == "Broadcast message" else []
    if key == "crc":
        return [1] if line == "CRC correct" else [0] if line.startswith("CRC should be") else []
    m = re.match(r"Error (\d+): ", line)
    return [int(m.group(1))] if m and key == "exceptions" else []


def cec_byte(line):
    m = re.match(r"0x([0-9a-f]{2})$", line)
    return [int(m.group(1), 16)] if m else []


def sdcard(line, key):
    # the decoder's bit annotations ("Command: ACMD41 (SD_SEND_OP_COND)", "Argument: 0x1aa"), its
    # replies ("R1: 0x01") and the data block ("Block data: [66, 108, ...]")
    m = {"commands": r"Command: A?CMD(\d+) ", "args": r"Argument: 0x([0-9a-f]+)$",
         "r1": r"R1: 0x([0-9a-f]{2})$"}.get(key)
    if m:
        g = re.match(m, line)
        return [int(g.group(1), 10 if key == "commands" else 16)] if g else []
    if key == "block" and line.startswith("Block data: ["):
        return [int(x) for x in re.findall(r"\d+", line)]
    return []


NRF_REGS = {"CONFIG": 0x00, "EN_AA": 0x01, "EN_RXADDR": 0x02, "SETUP_AW": 0x03, "SETUP_RETR": 0x04,
            "RF_CH": 0x05, "RF_SETUP": 0x06, "STATUS": 0x07, "OBSERVE_TX": 0x08, "RPD": 0x09,
            "RX_ADDR_P0": 0x0A, "RX_ADDR_P1": 0x0B, "RX_ADDR_P2": 0x0C, "RX_ADDR_P3": 0x0D,
            "RX_ADDR_P4": 0x0E, "RX_ADDR_P5": 0x0F, "TX_ADDR": 0x10, "RX_PW_P0": 0x11,
            "RX_PW_P1": 0x12, "RX_PW_P2": 0x13, "RX_PW_P3": 0x14, "RX_PW_P4": 0x15,
            "RX_PW_P5": 0x16, "FIFO_STATUS": 0x17, "DYNPD": 0x1C, "FEATURE": 0x1D}
NRF_CMDS = {"NOP": 0xFF, "R_RX_PAYLOAD": 0x61, "W_TX_PAYLOAD": 0xA0, "FLUSH_TX": 0xE1,
            "FLUSH_RX": 0xE2}


def nrf24(line, key):
    # 'Cmd R_REGISTER "CONFIG"', 'Cmd W_REGISTER: RF_CH = "4C"', 'Cmd NOP', 'Reg STATUS = "0E"',
    # 'Reg RX_ADDR_P0 = "A1B2C3D4E5"' (most significant byte first), 'RX payload = "ping"'
    quoted = line[line.find('"') + 1:line.rfind('"')]
    if key == "commands":
        m = re.match(r'Cmd (R|W)_REGISTER(?: "|: )(\w+)', line)
        if m:
            return [(0x20 if m.group(1) == "W" else 0) | NRF_REGS[m.group(2)]]
        m = re.match(r"Cmd (\w+)$", line)
        return [NRF_CMDS[m.group(1)]] if m else []
    if key == "status":
        return [int(quoted, 16)] if line.startswith("Reg STATUS = ") else []
    if key == "registers":
        return list(bytes.fromhex(quoted)) if line.startswith("Reg ") and not line.startswith("Reg STATUS ") else []
    if key == "writes":
        return list(bytes.fromhex(quoted)) if line.startswith("Cmd W_REGISTER: ") else []
    if key == "payloads" and line.startswith(("RX payload = ", "TX payload = ")):
        return [int(t[2:], 16) if t.startswith("\\x") else ord(t)
                for t in re.findall(r"\\x[0-9A-F]{2}|.", quoted)]
    return []


def spi(clk, mosi, cs, miso, mode):
    return [f"spi:clk={clk}:mosi={mosi}:cs={cs}:miso={miso}:cpol={mode >> 1}:cpha={mode & 1}"]


# name: (decoder stack, [(key in .expect, annotation selector, line -> values)])
I2C = [("addr_w", "i2c=address-write", last_hex), ("data_w", "i2c=data-write", last_hex),
       ("addr_r", "i2c=address-read", last_hex), ("data_r", "i2c=data-read", last_hex)]
USB = ["usb_signalling:dp=uio4:dm=uio5:signalling=low-speed", "usb_packet"]
CASES = {
    "uart_loopback": (["uart:rx=uo0:baudrate=5000000"], [("tx", "uart=rx-data", last_hex)]),
    **{f"spi_master_mode{m}": (spi("uo1", "uo2", "uo3", "ui4", m),
                               [("mosi", "spi=mosi-data", last_hex),
                                ("miso", "spi=miso-data", last_hex)]) for m in range(4)},
    "spi_target": (spi("ui5", "ui6", "ui7", "uio0", 3),
                   [("mosi", "spi=mosi-data", last_hex), ("miso", "spi=miso-data", last_hex)]),
    "i2c_master": (["i2c:scl=uio0:sda=uio1"], I2C),
    "i2c_target": (["i2c:scl=uio0:sda=uio1"], I2C),
    "onewire": (["onewire_link:owr=uio2", "onewire_network"],
                [(k, "onewire_network", lambda l, k=k: onewire(l, k)) for k in ("write", "read")]),
    "ws2812": (["rgb_led_ws281x:din=uo0"], [("grb", "rgb_led_ws281x=rgb", rgb_to_grb)]),
    "usb_tx": (USB, [(k, "usb_packet=packet", lambda l, k=k: usb_packet(l, k))
                     for k in ("pids", "data")]),
    "usb_rx": (USB, [(k, "usb_packet=packet", lambda l, k=k: usb_packet(l, k))
                     for k in ("pids", "data")]),
    # after the RTL freeze
    # the whole enumeration of the USB keyboard: the host's packets and the chip's answers
    "usb_dev": (USB, [(k, "usb_packet=packet", lambda l, k=k: usb_packet(l, k))
                      for k in ("pids", "data")]),
    "can_rx": (["can:can_rx=ui3:nominal_bitrate=500000"],
               [("id", "can=id", can_id), ("data", "can=sof:rtr:data", can_data())]),
    "can_tx": (["can:can_rx=ui3:nominal_bitrate=500000"],
               [("id", "can=id", can_id), ("data", "can=sof:rtr:data", can_data())]),
    "midi_out": (["uart:rx=uo0:baudrate=31250"], [("bytes", "uart=rx-data", last_hex)]),
    "midi_in": (["uart:rx=ui3:baudrate=31250"], [("bytes", "uart=rx-data", last_hex)]),
    "dmx_tx": (["dmx512:dmx=uo0"], [("slots", "dmx512=data:error", dmx_first_packet())]),
    "dmx_rx": (["dmx512:dmx=ui3"], [("slots", "dmx512=data:error", dmx_first_packet())]),
    "lin_commander": (["uart:rx=ui3:baudrate=19200", "lin"],
                      [(k, "lin", lambda l, k=k, f=lin(): f(l, k)) for k in ("ids", "data", "invalid")]),
    # the commander here runs 12% slow: 19200 / 1.12 bit/s, and the responder follows it
    "lin_responder": (["uart:rx=ui3:baudrate=17143", "lin"],
                      [(k, "lin", lambda l, k=k, f=lin(): f(l, k)) for k in ("ids", "data", "invalid")]),
    "jtag": (["jtag:tdi=ui6:tdo=ui7:tck=ui4:tms=ui5"],
             [(k, "jtag=bitstring-tdi:bitstring-tdo", lambda l, k=k: jtag(l, k))
              for k in ("ir_tdi", "ir_tdo", "dr_tdi", "dr_tdo")]),
    "swd": (["swd:swclk=uo0:swdio=uio0"],
            [(k, "swd=ack:data", lambda l, k=k: swd(l, k)) for k in ("acks", "data")]),
    # the LED pin itself, 38 kHz carrier and all: the decoder demodulates it
    "nec_tx": (["ir_nec:ir=uo0:cd_freq=38000:polarity=active-high"],
               [(k, "ir_nec=addr-inv:cmd:warnings", lambda l, k=k: nec(l, k))
                for k in ("addresses", "commands")]),
    "spdif": (["spdif:data=uo0"], [("audio", "spdif=samples", first_audio(8))]),
    "wiegand": (["wiegand:d0=uio0:d1=uio1:bitwidth_ms=1"], [("bits", "wiegand=state", wiegand_bits)]),
    "rc5": (["ir_rc5:ir=ui3:polarity=active-low:protocol=extended"],
            [("frames", "ir_rc5=address:command", rc5)]),
    "ps2_dev": (["ps2:clk=uio0:data=uio1"], [("bytes", "ps2=word", ps2_data)]),
    # requests come in on RX (ui3), replies go out on TX (uo0)
    "modbus": (["uart:rx=ui3:tx=uo0:baudrate=115200:parity=even", "modbus:scchannel=TX:cschannel=RX"],
               [(k, "modbus", lambda l, k=k: modbus(l, k)) for k in ("ids", "crc", "exceptions")]),
    "cec": (["cec:cec=uio0"], [("frames", "cec=bytes", cec_byte)]),
    # the rest of the planned list
    "i2s_tx": (["i2s:sck=uo0:ws=uo1:sd=uo2"], [("words", "i2s=left:right", i2s_words(16))]),
    "mdio": (["mdio:mdc=uo0:mdio=uio0"], [(k, "mdio=decode", lambda l, k=k: mdio(l, k)) for k in ("reads", "writes")]),
    # host-driven over spi_master.s; the SD card in two captures, as the decoder reads one data
    # block per capture
    **{name: (spi("uo1", "uo2", "uo3", "ui4", 0) + ["sdcard_spi"],
              [(k, "sdcard_spi", lambda l, k=k: sdcard(l, k)) for k in ("commands", "args", "r1", "block")])
       for name in ("sdcard", "sdcard_read")},
    "nrf24l01": (spi("uo1", "uo2", "uo3", "ui4", 0) + ["nrf24l01"],
                 [("commands", "nrf24l01=cmd", lambda l: nrf24(l, "commands")),
                  ("status", "nrf24l01=register", lambda l: nrf24(l, "status")),
                  ("registers", "nrf24l01=register", lambda l: nrf24(l, "registers")),
                  ("writes", "nrf24l01=cmd", lambda l: nrf24(l, "writes")),
                  ("payloads", "nrf24l01=rx-data:tx-data", lambda l: nrf24(l, "payloads"))]),
    # no decoder for the SX127x: every byte both ways, read by the SPI decoder
    "sx127x": (spi("uo1", "uo2", "uo3", "ui4", 0),
               [("mosi", "spi=mosi-data", last_hex), ("miso", "spi=miso-data", last_hex)]),
    "dali": (["dali:dali=ui3"],
             [(k, "dali=address:command:reply", lambda l, k=k: dali(l, k)) for k in ("data", "reply")]),
    # the protocols of docs/post-freeze/next.md
    # a dot of 416 cycles at 50 MHz is 8.32 us
    "morse": (["morse:data=uo0:timeunit=0.00000832"], [("letters", "morse=letter", morse_letter)]),
    # recorded at the real 2 kHz (the test runs 50 times faster), which the decoder assumes. It
    # reads the checksum byte only of packets after which the line falls (see test_next.ml)
    "qi": (["qi:qi=uo0"], [("bytes", "qi=bytes-data", last_hex),
                           ("checksums", "qi=packets-checksum-ok", qi_checksum)]),
    # in two recordings, before and after the BREAKs: the decoder stops at a BREAK (a TypeError
    # at line 487 of its pd.py in libsigrokdecode 0.5.3)
    **{name: (["avr_pdi:reset=uo0:data=uio0"],
              [("insns", "avr_pdi=opcode", pdi_insn), ("prog", "avr_pdi=data-prog", pdi_data),
               ("dev", "avr_pdi=data-dev", pdi_data)])
       for name in ("pdi", "pdi_after")},
    # the Commodore serial bus: every byte, commands and data both ways, and which carry EOI
    "iec": (["iec:data=uio0:clk=uio1:atn=uio2"],
            [("bytes", "iec=items", lambda l: [int(l, 16)]),
             ("eoi", "iec=eoi", lambda l: [1 if l.strip() == "EOI" else 0])]),
    # SDI-12: 1200 baud 7E1 in negative logic; the recorder's commands on its TX, the sensor's
    # responses on its RX. The decoder reads a break both as a break and as a byte 00 with a frame
    # error: the commands leave out bytes with a frame error, and the breaks are counted
    "sdi12": (["uart:tx=uo0:rx=ui3:baudrate=1200:data_bits=7:parity=even:invert_tx=yes:invert_rx=yes"],
              [("commands", "uart=tx-data:tx-warnings", without_frame_errors),
               ("responses", "uart=rx-data", last_hex),
               ("breaks", "uart=tx-break", lambda l: [1] if l.startswith("Break") else [])]),
    # TDM: 4 slots of 16 bits, taken on the falling edge of the bit clock
    "tdm_tx": (["tdm_audio:clock=uo0:frame=uo1:data=uo2:bps=16:channels=4:edge=falling"],
               [("words", "tdm_audio", lambda l: [int(m.group(1), 16)] if (m := re.match(r"Channel \d+: ([0-9a-f]{4})$", l)) else [])]),
    # the Wii Nunchuk, on the I2C decoder: what the Wii Remote writes, and every byte it reads
    # (see nunchuk_bytes). The decoder knows only the old initialisation (0x40 0x00): it warns on
    # the new one and on every write of just a register address, but reads on all the same
    "nunchuk": (["i2c:scl=uio0:sda=uio1", "nunchuk"],
                [("writes", "nunchuk=nunchuk-write",
                  lambda l: [int(m.group(1), 16)] if (m := re.match(r"Nunchuk write: 0x([0-9A-F]{2})$", l)) else []),
                 ("reads", "nunchuk=reg-0x00:reg-0x01:reg-0x02:reg-0x03:reg-0x04:bit-bz:bit-bc:bit-ax:bit-ay:bit-az",
                  nunchuk_bytes)]),
    # SWO at 2 Mbaud: the UART decoder, and the ITM decoder on top of it
    "itm": (["uart:rx=uo0:baudrate=2000000", "arm_itm"],
            [(k, "arm_itm=software:timestamp", lambda l, k=k: itm(l, k)) for k in ("text", "values", "timestamps")]),
    # after the next.md protocols: STM8 SWIM, the chip as the host (test_next3.ml), at low and
    # high speed. The decoder reads the line itself, the host's bits and the target's together,
    # and passes on only bytes that were acknowledged. It measures every bit against the last
    # start bit it saw and ignores a bit more than two samples longer, so the host's bits and the
    # target's must be the same length to within two samples. The program's bits are those of a
    # 10 MHz SWIM clock, and UM0470 leaves matching the target's clock to "an advanced debug
    # host". So the recording is of the target at 10 MHz; at 8 MHz, where its bits are a quarter
    # longer, the decoder read the target's bytes at low speed right but at high speed wrong (my
    # target model reads the host's bits by counting low samples, as UM0470 describes, and the
    # test passes at both clocks)
    "swim": (["swim:swim=uio0"],
             [(k, sel, lambda l, k=k: swim(l, k))
              for k, sel in (("commands", "swim=cmd"), ("counts", "swim=bytes"), ("addresses", "swim=address"),
                             ("writes", "swim=data-write"), ("reads", "swim=data-read"))]),
    # SBUS from the chip as a receiver's output (test_next6.ml): there is no SBUS decoder in this
    # release, but the UART decoder reads its bytes: 100000 baud, even parity, inverted. Its
    # stop-bit option goes up to 1.5, so it checks the first of the two stop bits only
    "sbus": (["uart:rx=uo0:baudrate=100000:parity=even:invert_rx=yes"], [("bytes", "uart=rx-data", last_hex)]),
    # the Dreamcast Maple bus (test_next10.ml): every byte of every frame, the chip's as the host and
    # the controller model's, read from the two lines by the maple_bus decoder
    "maple": (["maple_bus:sdcka=uio0:sdckb=uio1"],
              [("bytes", "maple_bus=size:source:dest:command:data:checksum", last_hex)]),
    # ISO 14443-A reader-to-card frames (test_next11.ml): the modified Miller decoder at fc/128
    # (105937.5 bit/s) reads every bit of every frame from the envelope
    "miller": (["miller:data=uo0:baudrate=105938"], [("bits", "miller=bitstring", miller_bits)]),
}


def downsample(vcd):
    """The VCDs have a 1 ns timescale, so sigrok would make 20 or more samples per simulated
    cycle. Take the largest factor that still puts every edge exactly on a sample (a divisor of
    every timestamp), keeping the sample period at 200 ns or less."""
    g = 0
    for line in vcd.read_text().splitlines():
        if line.startswith("#"):
            g = math.gcd(g, int(line[1:]))
            if g == 1:
                return 1
    return max((k for k in range(1, 201) if g % k == 0), default=1)


# The stock S/PDIF decoder learns the clock from the first three pulse widths it sees, and
# counts the idle time before the stream's first edge as one of them. A real capture starts in
# the middle of a stream, so its recording is read from the data line's first edge on. Learning
# the clock uses up the first preamble, so its first sample is the second subframe's.
START_AT_FIRST_EDGE = {"spdif": "uo0"}


# The stock SWIM decoder reads the sample rate in its start(), before sigrok-cli has given it one
# from a VCD file (an AttributeError in libsigrokdecode 0.5.3). A sigrok session file carries the
# rate from the start, so its recording is converted to one first.
VIA_SR = {"swim"}


def first_edge(vcd, channel):
    ident, t, seen_start = None, 0, False
    for line in vcd.read_text().splitlines():
        f = line.split()
        if line.startswith("$var") and f[4] == channel:
            ident = f[3]
        elif line.startswith("#"):
            t = int(line[1:])
            seen_start = seen_start or t > 0
        elif ident and seen_start and line[1:] == ident:
            return t
    return 0


def decode(vcd, stack, selector, name=None):
    opts = f"vcd:downsample={downsample(vcd)}"
    if name in START_AT_FIRST_EDGE:
        opts += f":skip={first_edge(vcd, START_AT_FIRST_EDGE[name])}"
    cmd = ["sigrok-cli", "-I", opts, "-i", str(vcd), "-P", ",".join(stack), "-A", selector]
    if name in VIA_SR:
        sr = vcd.with_suffix(".sr")
        subprocess.run(["sigrok-cli", "-I", opts, "-i", str(vcd), "-o", str(sr)], capture_output=True, check=True)
        cmd = ["sigrok-cli", "-i", str(sr), "-P", ",".join(stack), "-A", selector]
    out = subprocess.run(cmd, capture_output=True, text=True, check=True).stdout
    return [l.split(": ", 1)[1] for l in out.splitlines() if ": " in l]


def hexes(vs):
    return " ".join(f"{v:02x}" for v in vs)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("dir", type=pathlib.Path)
    ap.add_argument("--md", type=pathlib.Path)
    ap.add_argument("--skip-missing", action="store_true",
                    help="leave out cases with no recording (a run of one test file)")
    a = ap.parse_args()
    rows, bad = [], 0
    for name, (stack, checks) in CASES.items():
        vcd, exp = a.dir / f"{name}.vcd", a.dir / f"{name}.expect"
        if not vcd.exists():
            if a.skip_missing:
                continue
            rows.append((name, "-", "-", "-", "NO VCD"))
            bad += 1
            continue
        want = dict((l.split()[0], [int(x, 16) for x in l.split()[1:]])
                    for l in exp.read_text().splitlines() if l.strip())
        for key, selector, parse in checks:
            lines = decode(vcd, stack, selector, name)
            got = parse(lines) if getattr(parse, "whole", False) else [v for line in lines for v in parse(line)]
            ok = got == want.get(key)
            bad += not ok
            rows.append((name, stack[-1].split(":")[0], key, hexes(want.get(key, [])),
                         "agree" if ok else f"DIFFERS: sigrok read {hexes(got)}"))
    table = ["| test | decoder | field | the test's own data | sigrok |",
             "|---|---|---|---|---|"] + [f"| {' | '.join(r)} |" for r in rows]
    print("\n".join(table))
    if a.md:
        a.md.write_text("\n".join(table) + "\n")
    print(f"\n{len(rows) - bad} of {len(rows)} fields agree")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

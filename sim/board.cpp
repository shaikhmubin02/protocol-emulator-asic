// SPDX-FileCopyrightText: © 2026 Mubin
// SPDX-License-Identifier: Apache-2.0
//
// pemu_sim board [port]: the chip's pins as the demo board's processor sees them, as a TCP
// server (default port 3336) for board/sim_board.py. The processor drives ui_in, may drive any
// uio pin, reads uo_out and the uio pads, and holds rst_n; the chip's clock runs all the time,
// as the board's clock output does, so every command takes simulated time: per_op cycles (50, one
// microsecond at 50 MHz, about what a MicroPython pin access takes), or n cycles for "w n".
//
// One command a line, one reply a line:
//   u HH        drive ui_in = HH (the pins the processor drives, see U)
//   U HH        which ui_in pins the processor drives (1 = drives; a jumper can drive the rest)
//   b HH MM     drive uio = HH on the pins in mask MM; the others are left to the chip
//   r 0|1       rst_n low (0) or high (1)
//   w N         let N cycles pass
//   j SRC DST   a jumper wire from a chip output (uoN, uioN) to an input (uiN, uioN); "j -" removes all
//   k N         cycles per command (at least 1)
//   f PIN 0|1   a fault: the pin stuck at that level, as the board and the chip both see it
//               (uiN, uoN, uioN); "f -" removes all
//   s           nothing, just the state
//   q           quit
// Each reply is the state after the command, in hex unless noted:
//   uo_out uio_out uio_oe uio_pads ui_pads cycle(decimal) contention(decimal)
// contention counts the cycles in which the chip and the processor (or a jumper) both drove a uio
// pad. A uio pad nobody drives reads 1 (a pull-up); a ui pin nobody drives reads 0.

#include "board.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "chip.h"

namespace board {
namespace {

// pins as one number: ui 0-7, uo 8-15, uio 16-23
int pin_id(const std::string& s) {
  int base = -1;
  size_t k = 0;
  if (s.rfind("uio", 0) == 0) base = 16, k = 3;
  else if (s.rfind("uo", 0) == 0) base = 8, k = 2;
  else if (s.rfind("ui", 0) == 0) base = 0, k = 2;
  if (base < 0 || k >= s.size()) return -1;
  int n = std::atoi(s.c_str() + k);
  return n >= 0 && n < 8 ? base + n : -1;
}

struct Wire {
  int src, dst;
};

struct Board {
  Chip chip;
  uint8_t rp_ui = 0b010, rp_ui_oe = 0xFF;  // CSn high until the processor says otherwise
  uint8_t rp_uio = 0, rp_uio_oe = 0;
  std::vector<Wire> wires;
  uint8_t uio_pads = 0xFF, ui_pads = 0b010;
  // stuck pins: mask and level, ui / uo / uio
  uint8_t stuck_mask[3] = {0, 0, 0}, stuck_level[3] = {0, 0, 0};
  uint64_t contention = 0;
  int per_op = 50;

  Board() {
    chip.board = [this](Chip& c) { settle(c); };
  }

  void settle(Chip& c) {
    uint8_t oe = c.uio_oe(), out = c.uio_out();
    uint8_t pads = 0xFF;
    for (int k = 0; k < 8; k++) {
      int m = 1 << k;
      if (oe & m) pads = (pads & ~m) | (out & m);
      else if (rp_uio_oe & m) pads = (pads & ~m) | (rp_uio & m);
    }
    bool clash = (oe & rp_uio_oe) != 0;
    pads = force(2, pads);
    uint8_t ui = rp_ui & rp_ui_oe;
    for (const Wire& w : wires) {
      int level = w.src < 16 ? (uo_seen() >> (w.src - 8)) & 1 : (pads >> (w.src - 16)) & 1;
      if (w.dst < 8) {
        int m = 1 << w.dst;
        if (rp_ui_oe & m) clash = true;
        ui = (ui & ~m) | (level ? m : 0);
      } else {
        int m = 1 << (w.dst - 16);
        if ((oe | rp_uio_oe) & m) clash = true;
        else pads = (pads & ~m) | (level ? m : 0);
      }
    }
    if (clash) contention++;
    ui = force(0, ui);
    pads = force(2, pads);
    uio_pads = pads;
    ui_pads = ui;
    c.ui_proto = ui & 0xF8;
    c.host_pins(ui & 7);
    c.uio_in = pads;
  }

  uint8_t force(int k, uint8_t v) const { return (v & ~stuck_mask[k]) | (stuck_level[k] & stuck_mask[k]); }
  uint8_t uo_seen() { return force(1, chip.uo()); }

  std::string state() {
    char t[128];
    std::snprintf(t, sizeof t, "%02x %02x %02x %02x %02x %llu %llu\n", uo_seen(), chip.uio_out(),
                  chip.uio_oe(), uio_pads, ui_pads, (unsigned long long)chip.cycle(),
                  (unsigned long long)contention);
    return t;
  }

  // one command; false to quit
  bool command(const std::string& line, std::string& reply) {
    char op = line.empty() ? 's' : line[0];
    const char* a = line.size() > 1 ? line.c_str() + 1 : "";
    uint64_t cycles = per_op;
    switch (op) {
      case 'u': rp_ui = uint8_t(std::strtoul(a, nullptr, 16)); break;
      case 'U': rp_ui_oe = uint8_t(std::strtoul(a, nullptr, 16)); break;
      case 'b': {
        char* end;
        rp_uio = uint8_t(std::strtoul(a, &end, 16));
        rp_uio_oe = uint8_t(std::strtoul(end, nullptr, 16));
        break;
      }
      case 'r': chip.reset(std::atoi(a) == 0); break;
      case 'w': cycles = std::strtoull(a, nullptr, 10); break;
      case 'j': {
        char s[16] = "", d[16] = "";
        std::sscanf(a, "%15s %15s", s, d);
        if (std::string(s) == "-") {
          wires.clear();
        } else {
          int src = pin_id(s), dst = pin_id(d);
          if (src < 8 || dst < 0 || (dst >= 8 && dst < 16)) {
            reply = "error: a jumper goes from uoN or uioN to uiN or uioN\n";
            return true;
          }
          wires.push_back({src, dst});
        }
        break;
      }
      case 'k': per_op = std::max(1, std::atoi(a)); cycles = 0; break;
      case 'f': {
        char s[16] = "";
        int level = 0;
        std::sscanf(a, "%15s %d", s, &level);
        if (std::string(s) == "-") {
          for (int k = 0; k < 3; k++) stuck_mask[k] = stuck_level[k] = 0;
        } else {
          int pin = pin_id(s);
          if (pin < 0) {
            reply = "error: f uiN|uoN|uioN 0|1\n";
            return true;
          }
          int k = pin / 8, m = 1 << (pin % 8);
          stuck_mask[k] |= m;
          stuck_level[k] = level ? (stuck_level[k] | m) : (stuck_level[k] & ~m);
        }
        cycles = 0;
        break;
      }
      case 's': break;
      case 'q': return false;
      default: reply = "error: unknown command\n"; return true;
    }
    chip.ticks(cycles);
    reply = state();
    return true;
  }
};

}  // namespace

int serve(int port) {
  Board b;
  int s = socket(AF_INET, SOCK_STREAM, 0);
  int one = 1;
  setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  sockaddr_in a{};
  a.sin_family = AF_INET;
  a.sin_port = htons(port);
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (bind(s, (sockaddr*)&a, sizeof a) < 0 || listen(s, 1) < 0) {
    std::perror("bind");
    return 1;
  }
  std::printf("the chip's pins on 127.0.0.1:%d (board/sim_board.py)\n", port);
  std::fflush(stdout);
  int c = accept(s, nullptr, nullptr);
  setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  std::string pending, reply;
  char buf[4096];
  uint64_t commands = 0;
  bool open = true;
  while (open) {
    ssize_t n = recv(c, buf, sizeof buf, 0);
    if (n <= 0) break;
    pending.append(buf, size_t(n));
    std::string out;
    size_t nl;
    while (open && (nl = pending.find('\n')) != std::string::npos) {
      std::string line = pending.substr(0, nl);
      pending.erase(0, nl + 1);
      if (!line.empty() && line.back() == '\r') line.pop_back();
      open = b.command(line, reply);
      if (open) out += reply;
      commands++;
    }
    if (!out.empty()) send(c, out.data(), out.size(), 0);
  }
  std::printf("%llu commands, %llu cycles, contention %llu\n", (unsigned long long)commands,
              (unsigned long long)b.chip.cycle(), (unsigned long long)b.contention);
  close(c);
  close(s);
  return 0;
}

}  // namespace board

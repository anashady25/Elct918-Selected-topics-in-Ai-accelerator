# ELCT918 — Lab 8: Programmable Control Unit (Commands over UART, Data over Ethernet)

**Course:** Selected Topics in AI Accelerators Hardware Design  
**Target Board:** Nexys 4 DDR — `xc7a100tcsg324-1`  
**System Clock:** 50 MHz (Ethernet MMCM output, same as Tutorial 6)  
**UART:** 115 200 baud, 8O1 (odd parity, 1 stop bit) — pins C4 (RX) / D4 (TX)  
**Ethernet:** UDP port 5005, 100 Mb/s — PC IP: `192.168.10.1 / 255.255.255.0`

---

## Repository Layout

```
Lab8_assignment/
├── README.md                    ← this file: ISA table + Vivado & board instructions
├── docs/
│   └── task1_isa.md             ← full Task 1 report (ISA, status reg, Q&A)
├── rtl/                         ← all synthesisable Verilog
│   ├── uart_rx.v                ← Tutorial 5 UART receiver (unchanged)
│   ├── uart_tx.v                ← Task 2: UART transmitter (new)
│   ├── control_unit.v           ← Task 2: main FSM (new)
│   ├── bram.v                   ← Lab 7 parameterised block RAM (unchanged)
│   ├── eth_rx_path.v            ← Task 3: Ethernet → BRAM write path (new)
│   ├── RMII.v                   ← Tutorial 6 (unchanged)
│   ├── crc32_eth.v              ← Tutorial 6 (unchanged)
│   ├── udp_rx.v                 ← Tutorial 6 (unchanged)
│   ├── sevenseg8.v              ← Tutorial 6 (unchanged)
│   └── lab8_top.v               ← top-level wrapper (new)
├── sim/                         ← testbenches and frame generators
│   ├── tb_uart.v                ← Task 2: UART TX/RX loopback testbench
│   ├── tb_control_unit.v        ← Task 2: full instruction sequence testbench
│   ├── tb_lab8.v                ← Task 3: Ethernet multi-packet testbench
│   └── gen_frames_lab8.py       ← Task 3: Python frame generator (run before sim)
├── python/                      ← PC-side scripts
│   ├── board.py                 ← Task 2+3: Board class (pyserial + socket)
│   └── run_tests.py             ← Task 2: PING / FILL / READ / STATUS test script
└── constraints/
    └── lab8.xdc                 ← pin constraints for lab8_top
```

---

## Task 1 — Instruction Set Architecture

> **Full report (ISA table, status register, design Q&A):** see [`docs/task1_isa.md`](docs/task1_isa.md)

### ISA Quick Reference

| Instruction | Opcode | Operands (bytes) | Response | Notes |
|-------------|--------|-----------------|----------|-------|
| NOP | `0x00` | none | none | No-operation |
| PING | `0x01` | none | `0x55` | Link check; `0x55` = `01010101` (max UART transitions) |
| RESET | `0x02` | none | `0x06` ACK | Clears status register, cancels pending LOAD |
| STATUS | `0x03` | none | 1 byte (status) | Returns live status register |
| LOAD | `0x10` | `buf, addr_hi, addr_lo, len_hi, len_lo` | `0x06` ACK or `0x15` ERR | Arms Ethernet channel; ERR if `addr+len > 4096` |
| READ | `0x11` | `buf, addr_hi, addr_lo` | 1 byte (data) or `0x15` ERR | Returns one byte from BRAM |
| FILL | `0x12` | `buf, value` | `0x06` ACK when done | Writes `value` to all 4096 addresses |
| RUN | `0x20` | none | `0x15` ERR | Reserved (future PE) |
| RESULT | `0x21` | none | `0x15` ERR | Reserved (future PE) |

**Conventions:** `buf` = `0x00` weights / `0x01` activations · `addr` and `len` = 16 bits MSB first · ACK = `0x06` · ERR = `0x15`

### Status Register (returned by STATUS)

| Bit | Name | Meaning |
|-----|------|---------|
| 0 | `busy` | Live: FILL running, or LOAD armed and not complete |
| 1 | `load_done` | Last LOAD received all bytes |
| 2 | `pkt_received` | ≥1 good Ethernet packet since RESET |
| 3 | `crc_error` | A packet had a wrong CRC |
| 4 | `pkt_lost` | A packet in a transfer was missing |
| 5 | `illegal_instr` | Unknown/reserved opcode received |
| 6 | `parity_error` | UART byte had a parity error |
| 7 | `unexpected_pkt` | Ethernet data arrived with no LOAD armed |

---

## Task 2 — Vivado Project & Board Instructions

> **Full design notes & state diagram:** see [`docs/task2_design.md`](docs/task2_design.md)

### 2a — UART Loopback Simulation (tb_uart)

**Goal:** Verify `uart_tx.v` and `uart_rx.v` work together in 8O1 mode.

#### Files to add as Design Sources:
| File | Type |
|------|------|
| `rtl/uart_rx.v` | Verilog source |
| `rtl/uart_tx.v` | Verilog source |

#### Files to add as Simulation Sources:
| File | Set as top |
|------|-----------|
| `sim/tb_uart.v` | ✅ yes |

#### Steps:
1. **File → Project → New** → RTL Project (do not add sources yet), part `xc7a100tcsg324-1`.
2. **Add Sources → Add or create design sources** → add `rtl/uart_rx.v`, `rtl/uart_tx.v`.
3. **Add Sources → Add or create simulation sources** → add `sim/tb_uart.v`.
4. In *Sources* panel: right-click `tb_uart` → **Set as Top**.
5. **Flow Navigator → Run Simulation → Run Behavioral Simulation**.
6. Tcl console shows:
   ```
   PASS: no timeout
   PASS: data = 0xA5
   PASS: no parity error
   … (all PASS)
   ALL TESTS PASSED
   ```

---

### 2b — Full Instruction Sequence Simulation (tb_control_unit)

**Goal:** Self-checking test of every instruction, error case, and parity error.

#### Files to add as Design Sources (same project or new):
| File | Type |
|------|------|
| `rtl/uart_rx.v` | Verilog source |
| `rtl/uart_tx.v` | Verilog source |
| `rtl/control_unit.v` | Verilog source |
| `rtl/bram.v` | Verilog source |
| `rtl/sevenseg8.v` | Verilog source |

#### Files to add as Simulation Sources:
| File | Set as top |
|------|-----------|
| `sim/tb_control_unit.v` | ✅ yes |

#### Steps:
1. Add all Design Sources above and `sim/tb_control_unit.v`.
2. Right-click `tb_control_unit` → **Set as Top**.
3. **Run Simulation → Run Behavioral Simulation**.
4. Tcl console should end with:
   ```
   Results: 30 PASS, 0 FAIL
   ALL TESTS PASSED
   ```
5. **Waveform:** add `state`, `opcode_r`, `bram_we_w`, `bram_addr_w`,
   `tx_data`, `tx_start` to the waveform window to see one complete
   FILL instruction (see `docs/task2_design.md` §4 for expected timing).

---

### 2c — Board Synthesis & Implementation (requires Nexys 4 DDR)

#### All design sources required (new Vivado project):
| File | Notes |
|------|-------|
| `rtl/uart_rx.v` | |
| `rtl/uart_tx.v` | |
| `rtl/control_unit.v` | |
| `rtl/bram.v` | Lab 7 parameterised BRAM |
| `rtl/sevenseg8.v` | Lab 6 7-segment driver |
| `rtl/lab8_top.v` | **Set as top module** |
| `constraints/lab8.xdc` | Add as a constraint file |

#### Steps:
1. Create a new RTL project, part `xc7a100tcsg324-1`.
2. Add all RTL files above as design sources; add `lab8_top.v` **set as top**.
3. Add `constraints/lab8.xdc` as a constraint source.
4. **Flow Navigator → Generate Bitstream** (runs synthesis + implementation).
5. **Open Hardware Manager → Program Device** → select the `.bit` file.
6. Press **BTNC** (centre button) on the board once to reset.
7. The 7-segment display shows `00` (NOP / no opcode yet).
8. Run the Python test: `python python/run_tests.py --port COMx`
9. Expected console output:
   ```
   PING response = 0x55         PASS
   FILL weights ACK             PASS
   READ weights[0] = 0xAB       PASS
   READ weights[4095] = 0xAB    PASS
   STATUS = 0x00                PASS
   FILL activations ACK         PASS
   RESET ACK                    PASS
   ALL TESTS PASSED
   ```
10. The 7-segment display shows the opcode of the last received instruction
    (e.g. `12` for FILL, `11` for READ, `02` for RESET).
11. `LED[7:0]` = live status register; `LED[15:14]` = clock locked.

---

## Task 3 — Ethernet Receive Path

The full design is now complete.  
See [`docs/task3_design.md`](docs/task3_design.md) for a detailed explanation of:
- 4-byte UDP packet header format
- CRC rollback mechanism
- Lost-packet detection
- BRAM write mux design

---

### 3a — Simulation (no board needed)

**Goal:** Verify the full Ethernet → BRAM path:
multi-packet transfers, CRC errors, lost packets, unarmed packets.

#### Prerequisite — generate test frames

Open a terminal, `cd` into `sim/`, then run:

```
cd sim
python gen_frames_lab8.py
```

This creates three files inside `sim/`:
| File | Purpose |
|------|---------|
| `frames_lab8.hex`    | Raw Ethernet frame bytes, one per line (hex) |
| `frame_len_lab8.hex` | Frame lengths, one per line (hex) |
| `expected_lab8.vh`   | Verilog `` `include `` with length/offset constants |

#### Create a Vivado simulation project

1. **New Project → RTL Project**, part `xc7a100tcsg324-1`.
2. Add the following as **Design Sources**:

| File | Notes |
|------|-------|
| `rtl/RMII.v` | |
| `rtl/crc32_eth.v` | |
| `rtl/udp_rx.v` | |
| `rtl/eth_rx_path.v` | |
| `rtl/bram.v` | |

3. Add the following as **Simulation Sources** (and set `tb_lab8` as top):

| File | Notes |
|------|-------|
| `sim/tb_lab8.v` | **Simulation top** |
| `sim/frames_lab8.hex` | Frame data |
| `sim/frame_len_lab8.hex` | Frame lengths |
| `sim/expected_lab8.vh` | Constants for testbench |

4. **Flow Navigator → Run Simulation → Run Behavioral Simulation**.
5. The testbench prints PASS/FAIL for each of the four scenarios:

```
=== tb_lab8: Ethernet receive path test ===

[Test 1] Multi-packet transfer (100B + 50B = 150B into weights)
  PASS : T1: no pkt_lost
  PASS : T1: no crc_error
  PASS : T1: weights[0] = 0xAA
  PASS : T1: weights[99] = 0xAA
  PASS : T1: weights[100] = 0xBB
  PASS : T1: weights[149] = 0xBB

[Test 2] CRC error packet
  PASS : T2: no eth_load_done on bad CRC
  PASS : T2: no eth_pkt_lost on bad CRC
  PASS : T2: weights[0] still 0xAA (rollback)

[Test 3] Missing packet (seq=0 OK, seq=2 arrives → pkt_lost)
  PASS : T3: no eth_load_done after lost packet
  PASS : T3: weights[0] = 0xDD (seq=0 committed)
  PASS : T3: weights[99] = 0xDD

[Test 4] Unarmed packet (no LOAD armed)
  PASS : T4: no eth_load_done when unarmed
  PASS : T4: no crc_error on unarmed
  PASS : T4: no pkt_lost on unarmed

=====================================================
Results: 15 PASS, 0 FAIL
ALL TESTS PASSED
=====================================================
```

---

### 3b — Full Design Synthesis + Board Test

This uses the same Vivado project as **Task 2c** but with the full set of RTL sources added.

#### Update the existing Task 2c project

Add these additional sources to the Task 2c project:

| File | Notes |
|------|-------|
| `rtl/RMII.v` | Add as design source |
| `rtl/crc32_eth.v` | Add as design source |
| `rtl/udp_rx.v` | Add as design source |
| `rtl/eth_rx_path.v` | Add as design source |

Then **replace** `rtl/lab8_top.v` with the new version (or just re-add it — it is the
updated file that includes `eth_rx_path` instantiation and BRAM write mux).

The constraint file `constraints/lab8.xdc` already includes all Ethernet pin assignments.

#### Synthesise & program

1. **Flow Navigator → Generate Bitstream**.
2. **Open Hardware Manager → Program Device** → select `.bit`.
3. Connect the Ethernet cable: PC ↔ Nexys 4 DDR (use the RJ-45 port on the board).
4. Set the PC Ethernet adapter to **static IP `192.168.10.1 / 255.255.255.0`**, no gateway.
5. Press **BTNC** on the board to reset.

#### Run the board test script

```
python python/run_tests.py --port COMx
```

The script now also calls `load()`, which:
1. Sends a `LOAD` instruction over UART.
2. Sends data as UDP packets (4-byte header: seq + len).
3. Polls STATUS until `load_done=1`.
4. Spot-checks first and last byte with `READ`.

Expected console output:
```
PING response = 0x55         PASS
FILL weights 0xAB            PASS
READ weights[0]    = 0xAB    PASS
READ weights[4095] = 0xAB    PASS
STATUS = 0x00                PASS
FILL activations 0x00        PASS
LOAD weights (256 bytes)...  PASS
READ weights[0]    = 0x00    PASS    (overwritten by LOAD)
READ weights[255]  = 0xFF    PASS
RESET                        PASS
ALL TESTS PASSED
```

**LED status during LOAD:**
- `LED[0]` = busy (high while Ethernet is running)
- `LED[1]` = load_done (latches after transfer)
- `LED[2]` = pkt_received (at least one good packet arrived)

If `LED[3]` (crc_error) or `LED[4]` (pkt_lost) lights up, check the Ethernet cable
and make sure no other device is on the `192.168.10.x` subnet.

---

## Clock Note

All RTL runs on the **50 MHz** clock produced by the MMCM in `lab8_top.v` (same as
Tutorial 6 `eth_demo_top.v`). Instantiate `uart_rx` with `CLKS_PER_BIT = 434`
(50 000 000 / 115 200 ≈ 434).

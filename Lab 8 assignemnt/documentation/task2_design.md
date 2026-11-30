# Task 2 — Control Unit Design

## 1. UART Transmitter (uart_tx.v)

An 8O1 UART transmitter with the same state structure as `uart_rx.v`:

| State | Action |
|-------|--------|
| IDLE | Line high; latch `data_in` and compute parity bit on `tx_start` |
| START | Drive line low for one bit period |
| DATA | Output bits D0–D7 LSB-first, one per bit period |
| PARITY | Output odd-parity bit = `~(^data)` |
| STOP | Drive line high for one bit period; deassert `tx_busy` |

**Odd parity:** `par_bit = ~(D7^D6^D5^D4^D3^D2^D1^D0)` → total 1s in {data, par} is always odd.

**Key parameter:** `CLKS_PER_BIT = 434` → 50 MHz / 115 200 baud = 434.03 ≈ 434 cycles/bit.

---

## 2. Control Unit FSM — State Diagram

```
                          ┌──────────────────────────────────────────────────────┐
                          │             [every state]                             │
                          │   eth_load_done  → clr busy, set load_done, disarm   │
                          │   eth_pkt_*      → set sticky status bits             │
                          └──────────────────────────────────────────────────────┘

                          rx_valid & parity_err
                    ┌────────────────────────────────────────► S_RESPOND (ERR)
                    │                                               ▲
                    │   rx_valid & unknown opcode                   │
                    ├────────────────────────────────────────► S_RESPOND (ERR)
                    │                                               │
                    │   rx_valid & busy & opcode≠RESET & ops=0     │
                    ├────────────────────────────────────────► S_RESPOND (ERR)
                    │                                               │
       ─────► S_FETCH ──rx_valid & busy & opcode≠RESET & ops>0──► S_RECV_OP ───(last op, busy_rej)──► S_RESPOND (ERR)
          ▲      │                                                    │                                       │
          │      │  rx_valid & known & ops>0                         │ rx_valid & !parity_err                │
          │      └────────────────────────────────────────► S_RECV_OP│   (last op, !busy_rej)                │
          │      │                                                    └──────────────────────► S_EXECUTE      │
          │      │  rx_valid & known & ops=0                                                      │          │
          │      └──────────────────────────────────────────────────────────────────► S_EXECUTE   │          │
          │                                                                               │        │          │
          │                      NOP ────────────────────────────────────────────────────┘        │          │
          │                      PING, RESET, STATUS, LOAD(err) ──────────────────────────────────┼──► S_RESPOND
          │                      LOAD(ok) ──────────────────────────────────── arm+busy ──────────┘
          │                      READ(err) ──────────────────────────────────────────────────────► S_RESPOND
          │                      READ(ok) ───────────────────────────────────────────────────► S_READ_LAT
          │                      FILL(err) ─────────────────────────────────────────────────────► S_RESPOND
          │                      FILL(ok) ──────────────────────────────── set busy ────────► S_FILL_RUN
          │                      RUN/RESULT ───────────────────────── set illegal_instr ─────────► S_RESPOND
          │                      busy_rej ────────────────────────────────────────────────────► S_RESPOND
          │
          │   S_READ_LAT ──(2 cycles: lat_cnt 0→1)──► S_RESPOND (with bram_dout)
          │
          │   S_FILL_RUN ──(cnt 0→4095, one write/cycle)──► S_RESPOND (ACK), clr busy
          │
          │   S_RESPOND ──(assert tx_start 1 cycle)──► S_TX_WAIT
          │
          └── S_TX_WAIT ──(wait: tx_busy goes 1 then 0)──────────────────────────────────────┘
```

### State Summary Table

| State | Description | Transitions |
|-------|-------------|-------------|
| `S_FETCH` | Idle — wait for opcode from UART | On `rx_valid`: decode opcode |
| `S_RECV_OP` | Receive 1–5 operand bytes; 100 ms timeout | Last byte → `S_EXECUTE` or `S_RESPOND` (error) |
| `S_EXECUTE` | 1-cycle decode and execution setup | To `S_FILL_RUN`, `S_READ_LAT`, `S_RESPOND`, or back to `S_FETCH` (NOP) |
| `S_READ_LAT` | 2-cycle BRAM read latency (`read_lat_cnt_r` 0→1) | After 2nd cycle → `S_RESPOND` with data |
| `S_FILL_RUN` | Write `fill_val` to BRAM addr 0–4095 | `fill_cnt` 4095 → `S_RESPOND` with ACK |
| `S_RESPOND` | Assert `tx_start` for 1 cycle | → `S_TX_WAIT` |
| `S_TX_WAIT` | Wait for `tx_busy` to rise then fall | `tx_busy=0` after seen high → `S_FETCH` |

---

## 3. Key Design Decisions

### BRAM Read Latency (2 cycles)
`bram_addr_w` and `bram_addr_a` are **registered outputs** of `control_unit`.
Setting `bram_addr` via NBA in `S_EXECUTE` (clock edge N) only affects the
BRAM's `addr` input starting at edge N+1.  The BRAM's registered `dout` then
updates on edge N+2.  Therefore `S_READ_LAT` spends 2 cycles before reading:

```
Edge N   (S_EXECUTE) : bram_addr ← new_addr  (NBA)
Edge N+1 (READ_LAT, cnt=0): BRAM samples new_addr; dout will be mem[new_addr]
Edge N+2 (READ_LAT, cnt=1): bram_dout = mem[new_addr]  ✓ → capture it
```

### FILL Write Timing
The default `bram_we=0` at the top of the always block is overridden to 1
inside `S_FILL_RUN`.  On the last cycle (fill_cnt=4095), the write to
addr 4095 happens via the override.  On the next cycle (`S_RESPOND`), the
default `bram_we=0` applies — no extra writes.

### TX Guard (`tx_busy_seen_r`)
`uart_tx` takes 1 clock to assert `tx_busy` after seeing `tx_start`.
Without the guard, `S_TX_WAIT` would exit on the first cycle (when
`tx_busy` is still 0).  `tx_busy_seen_r` holds the FSM until `tx_busy`
has gone high and then low.

### 100 ms Operand Timeout
A 23-bit counter in `S_RECV_OP` measures time between bytes.  At 50 MHz,
5 000 000 cycles = 100 ms.  On timeout the FSM aborts to `S_RESPOND` with ERR,
so the PC's recovery procedure (wait > 150 ms, then send RESET) always works.

---

## 4. Simulation Waveform Description

A complete FILL instruction at CLKS_PER_BIT = 20:

```
Time        Signal           Value/Event
─────────────────────────────────────────────────
0–220  ns   uart_rx_line     Start + 0x12 + P + Stop  (FILL opcode)
220–440 ns  uart_rx_line     Start + 0x00 + P + Stop  (buf = weights)
440–660 ns  uart_rx_line     Start + 0xAB + P + Stop  (value)
~670  ns    rx_valid         1-cycle pulse; opcode, buf, value latched
~672  ns    state            S_FETCH → S_RECV_OP → S_EXECUTE → S_FILL_RUN
~672 ns–    bram_we_w        HIGH each cycle; bram_addr_w increments 0→4095
~754 µs     state            S_FILL_RUN → S_RESPOND → S_TX_WAIT
~754–849 µs uart_tx_line     Start + 0x06 + P + Stop  (ACK)
~849  µs    state            S_TX_WAIT → S_FETCH
```

(Times are approximate for CLKS_PER_BIT = 20, 50 MHz clock)

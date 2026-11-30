# Task 1 — The Instruction Set Architecture (ISA)

## 1. Complete ISA Table

The encoding follows the suggested opcodes from the assignment. All multi-byte fields are
sent **most-significant byte first** (big-endian). The control unit knows from the opcode
alone how many operand bytes follow; no framing or length prefix is needed.

| Instruction | Opcode | Operand Bytes | Operand Format | Response | Effect |
|-------------|--------|--------------|----------------|----------|--------|
| NOP | `0x00` | 0 | — | none | Does nothing |
| PING | `0x01` | 0 | — | `0x55` (fixed) | Verifies UART link in both directions |
| RESET | `0x02` | 0 | — | `0x06` (ACK) | Clears the status register; cancels a pending LOAD; buffer contents are kept |
| STATUS | `0x03` | 0 | — | 1 byte (status reg) | Returns the 8-bit status register |
| LOAD | `0x10` | 5 | `buf`, `addr[15:8]`, `addr[7:0]`, `len[15:8]`, `len[7:0]` | `0x06` (ACK) or `0x15` (error) | Arms the Ethernet channel: the next `len` payload bytes are stored in buffer `buf` starting at `addr`. Error if `addr + len > 4096` or `buf > 1` |
| READ | `0x11` | 3 | `buf`, `addr[15:8]`, `addr[7:0]` | 1 byte (data) or `0x15` (error) | Returns the byte stored at `addr` in buffer `buf`. Error if `addr > 4095` or `buf > 1` |
| FILL | `0x12` | 2 | `buf`, `value` | `0x06` (ACK) when done | Writes `value` to every address (0–4095) of buffer `buf` |
| RUN | `0x20` | 0 | — | `0x15` (error) | Reserved for future PE use |
| RESULT | `0x21` | 0 | — | `0x15` (error) | Reserved for future PE use |

### Response Byte Conventions

| Symbol | Value | Meaning |
|--------|-------|---------|
| ACK | `0x06` | Instruction accepted and completed (or armed) |
| ERR | `0x15` | Instruction rejected (error details in STATUS register) |
| PING reply | `0x55` | Fixed test pattern (`01010101`), chosen for maximum UART signal transitions |

### Buffer Map

| `buf` value | Buffer |
|-------------|--------|
| `0x00` | Weights buffer (4096 × 8 bit BRAM) |
| `0x01` | Activations buffer (4096 × 8 bit BRAM) |
| `> 0x01` | Invalid → ERR |

---

## 2. Status Register Layout

The status register is an 8-bit register returned by the STATUS instruction.
Bits are **sticky** (set on event, cleared only by RESET), except bit 0 (busy)
which reflects the live hardware state.

| Bit | Name | Meaning |
|-----|------|---------|
| 0 | `busy` | **Live:** 1 while a FILL is running, or while a LOAD is armed and not yet complete |
| 1 | `load_done` | Sticky: the last LOAD received all `len` bytes successfully |
| 2 | `pkt_received` | Sticky: at least one good Ethernet packet has arrived since RESET |
| 3 | `crc_error` | Sticky: a packet addressed to us had a wrong CRC |
| 4 | `pkt_lost` | Sticky: a packet of a multi-packet transfer was missing (sequence gap detected) |
| 5 | `illegal_instr` | Sticky: an unknown or reserved opcode was received |
| 6 | `parity_error` | Sticky: a UART byte was received with a parity error |
| 7 | `unexpected_pkt` | Sticky: Ethernet data arrived while no LOAD was armed |

---

## 3. Error Behaviour (Requirement 2)

### Unknown or reserved opcode
When the FSM is in the **FETCH** state and receives a byte that is not a known opcode
(anything other than `0x00`–`0x03`, `0x10`–`0x12`, `0x20`, `0x21`):
- Respond immediately with `0x15` (ERR).
- Set status bit 5 (`illegal_instr`).
- Discard no extra bytes (the control unit already knows unknown opcodes have zero
  operands in this FSM design — see Requirement 4).
- Return to FETCH state on the next byte.

For reserved opcodes (`0x20`, `0x21`): same behaviour — ERR + `illegal_instr` bit.

### UART parity error mid-instruction
When a byte with an odd-parity violation arrives during any state (FETCH or any
RECEIVE_OPn state):
- Set status bit 6 (`parity_error`).
- Respond with `0x15` (ERR).
- Abort the current instruction and return immediately to the **FETCH** state.

This is safe because the parity-corrupted byte is discarded; the FSM does not act on it.

### Instruction received while busy
"Busy" means a FILL is running or a LOAD is armed (bit 0 of status is 1).
- If a new opcode arrives while busy:
  - Respond with `0x15` (ERR).
  - **Still consume** the correct number of operand bytes for that instruction
    (the FSM uses the opcode to know how many bytes to skip).
  - Set no special status bit (the busy condition is already visible in STATUS).
  - Do **not** execute the instruction; return to FETCH after consuming operands.

---

## 4. Byte Sequence: LOAD 300 Bytes into Activations at Address 256 (Requirement 3)

```
Parameters:
  buf  = 0x01   (activations)
  addr = 256  = 0x0100   (sent MSB first: 0x01, 0x00)
  len  = 300  = 0x012C   (sent MSB first: 0x01, 0x2C)

PC sends (hex):   10  01  01  00  01  2C
                  │   │   └───┴── addr = 0x0100 = 256
                  │   └────────── buf  = 0x01 (activations)
                  └────────────── opcode LOAD

Range check:  addr + len = 256 + 300 = 556 ≤ 4096  → OK

FPGA responds:    06
                  └── ACK: Ethernet channel is now armed
```

---

## 5. Why an Operand Byte Equal to an Opcode Is Not Executed (Requirement 4)

In Tutorial 5 the receiver had a single state: it waited in IDLE watching every incoming
byte for the magic value `0x0C`. Because there was only one state, **every** incoming byte
was tested against the opcode — including bytes that were intended as data/operands. Any
data byte that happened to equal `0x0C` would spuriously trigger execution.

In this ISA the control unit is a **multi-state FSM**:

```
FETCH → RECV_OP1 → RECV_OP2 → … → EXECUTE → FETCH
```

After the FSM leaves the **FETCH** state it transitions to one of the **RECV_OPn** states,
where it simply stores each incoming byte as an operand. The decoder is **only active in
FETCH**. A byte arriving in any RECV_OPn state is consumed as a data value, regardless of
its numerical value. It is impossible for it to be decoded as an opcode because the opcode
decoder is not active.

---

## 6. Lost Operand Byte — Failure Mode and Recovery (Requirement 5)

### What happens
If the PC sends LOAD (`0x10`) but one of its five operand bytes is lost in transit,
the FSM will stay in a RECV_OPn state indefinitely, waiting for the missing byte. Every
subsequent byte the PC sends (including future instructions) will be silently consumed as
operands, completely corrupting the transaction.

### Recovery mechanism: 100 ms inactivity timeout
The control unit implements a **timeout counter** on the UART RX line. If no byte is
received for more than **100 ms** (5 000 000 clock cycles at 50 MHz) while the FSM is in
any RECV_OPn state, the FSM automatically resets to the **FETCH** state and asserts ERR.

**PC-side recovery procedure:**
1. PC detects the problem (e.g. no ACK/ERR within its own timeout).
2. PC waits at least **150 ms** (longer than the FPGA's 100 ms timeout) to guarantee
   the FPGA has returned to FETCH.
3. PC sends `RESET` (`0x02`) and waits for ACK (`0x06`).
4. If ACK is received, the link is clean and the PC can retry its transaction.
5. If no ACK is received after another 150 ms, the PC can try sending a few NOP (`0x00`)
   bytes first (since NOP has zero operands, it is harmless in FETCH state) before RESET.

This design is safe because the operand bytes are only committed to the buffer or used
as addresses after the **entire instruction** (all operands) has been received; a partial
instruction leaves the hardware state unchanged.

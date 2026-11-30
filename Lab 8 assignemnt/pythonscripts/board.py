"""
board.py — Python class for communicating with the Lab 8 FPGA over UART.

Protocol (8O1, 115 200 baud):
  NOP    0x00  → no response
  PING   0x01  → 0x55
  RESET  0x02  → 0x06  (ACK)
  STATUS 0x03  → 1 byte (status register)
  LOAD   0x10  buf addr_hi addr_lo len_hi len_lo → 0x06 / 0x15
  READ   0x11  buf addr_hi addr_lo               → data byte / 0x15
  FILL   0x12  buf value                         → 0x06 / 0x15

Status register bits (returned by STATUS):
  bit 0  busy           FILL running or LOAD armed
  bit 1  load_done      last LOAD received all bytes
  bit 2  pkt_received   ≥1 good Ethernet packet since RESET
  bit 3  crc_error      bad-CRC packet detected
  bit 4  pkt_lost       sequence gap detected
  bit 5  illegal_instr  unknown/reserved opcode received
  bit 6  parity_error   UART parity error detected
  bit 7  unexpected_pkt Ethernet data arrived with no LOAD armed

Requirements:
  pip install pyserial
"""

import serial
import socket
import struct
import time


# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------
ACK  = 0x06
ERR  = 0x15
PING_RESP = 0x55

BUF_WEIGHTS     = 0x00
BUF_ACTIVATIONS = 0x01

OP_NOP    = 0x00
OP_PING   = 0x01
OP_RESET  = 0x02
OP_STATUS = 0x03
OP_LOAD   = 0x10
OP_READ   = 0x11
OP_FILL   = 0x12

# Ethernet parameters (must match FPGA settings)
FPGA_IP   = "192.168.10.2"   # destination IP of FPGA (edit if needed)
FPGA_PORT = 5005
PC_IP     = "192.168.10.1"
MAX_UDP_PAYLOAD = 1472        # bytes per UDP packet (max for Ethernet MTU 1500)


# ---------------------------------------------------------------------------
# Status register helper
# ---------------------------------------------------------------------------
STATUS_BITS = {
    0: "busy",
    1: "load_done",
    2: "pkt_received",
    3: "crc_error",
    4: "pkt_lost",
    5: "illegal_instr",
    6: "parity_error",
    7: "unexpected_pkt",
}


def decode_status(byte: int) -> dict:
    """Return a dict of {bit_name: bool} from a STATUS response byte."""
    return {name: bool(byte & (1 << bit)) for bit, name in STATUS_BITS.items()}


# ---------------------------------------------------------------------------
# Board class
# ---------------------------------------------------------------------------
class Board:
    """Encapsulates communication with the Lab 8 FPGA.

    Parameters
    ----------
    port : str
        Serial port of the FPGA USB-UART bridge, e.g. "COM3" or "/dev/ttyUSB0".
    baud : int
        Must match the FPGA design: 115 200 baud.
    timeout : float
        Read timeout in seconds for UART responses.
    """

    def __init__(self, port: str, baud: int = 115200, timeout: float = 2.0):
        self._ser = serial.Serial(
            port     = port,
            baudrate = baud,
            bytesize = serial.EIGHTBITS,
            parity   = serial.PARITY_ODD,
            stopbits = serial.STOPBITS_ONE,
            timeout  = timeout,
        )
        time.sleep(0.05)          # let the UART settle
        self._ser.reset_input_buffer()

    def close(self):
        """Close the serial port."""
        self._ser.close()

    # ------------------------------------------------------------------
    # Low-level helpers
    # ------------------------------------------------------------------

    def _send(self, data: list):
        """Send a list of byte values over UART."""
        self._ser.write(bytes(data))

    def _recv(self, n: int) -> list:
        """Receive n bytes; returns a list (may be shorter on timeout)."""
        return list(self._ser.read(n))

    def _recv1(self) -> int:
        """Receive exactly one byte; raises TimeoutError on timeout."""
        b = self._ser.read(1)
        if not b:
            raise TimeoutError("No response from FPGA (UART timeout)")
        return b[0]

    # ------------------------------------------------------------------
    # ISA instruction methods
    # ------------------------------------------------------------------

    def nop(self):
        """Send NOP — no response."""
        self._send([OP_NOP])

    def ping(self) -> bool:
        """Send PING, verify the response is 0x55.

        Returns
        -------
        bool  True if the FPGA responded with 0x55.
        """
        self._send([OP_PING])
        resp = self._recv1()
        return resp == PING_RESP

    def reset(self) -> bool:
        """Send RESET, verify ACK.

        Clears the status register and cancels a pending LOAD.
        Buffer contents are preserved.

        Returns
        -------
        bool  True if the FPGA responded with ACK (0x06).
        """
        self._send([OP_RESET])
        resp = self._recv1()
        return resp == ACK

    def status(self) -> int:
        """Read the status register.

        Returns
        -------
        int  Raw 8-bit status byte.  Use decode_status() for a dict.
        """
        self._send([OP_STATUS])
        return self._recv1()

    def fill(self, buf: int, value: int) -> bool:
        """Write *value* to every address (0–4095) of *buf*.

        Parameters
        ----------
        buf   : int  0 = weights, 1 = activations
        value : int  0x00–0xFF

        Returns
        -------
        bool  True if the FPGA responded with ACK.

        Note: FILL takes ~82 µs on the FPGA.  The UART timeout must be long
        enough to cover the fill time (default 2 s is more than sufficient).
        """
        self._send([OP_FILL, buf & 0xFF, value & 0xFF])
        resp = self._recv1()
        return resp == ACK

    def read(self, buf: int, addr: int) -> int:
        """Read a single byte from *buf* at *addr*.

        Parameters
        ----------
        buf  : int  0 = weights, 1 = activations
        addr : int  0–4095

        Returns
        -------
        int  The byte value, or raises ValueError if the FPGA returned ERR.
        """
        self._send([
            OP_READ,
            buf & 0xFF,
            (addr >> 8) & 0xFF,
            addr & 0xFF,
        ])
        resp = self._recv1()
        if resp == ERR:
            raise ValueError(f"READ ERR: buf={buf} addr={addr:#06x}")
        return resp

    def load(self, buf: int, addr: int, data: bytes) -> bool:
        """Transfer *data* into *buf* starting at *addr* using LOAD + Ethernet.

        Steps:
          1. Send LOAD instruction over UART (arms the Ethernet receiver).
          2. Send the data as one or more UDP packets over Ethernet.
             Each packet payload: [seq_hi, seq_lo, data_bytes...]
             where seq is the 0-based packet sequence number (see Task 3).
          3. Verify the transfer with STATUS and spot-check with READ.

        Parameters
        ----------
        buf  : int    0 = weights, 1 = activations
        addr : int    start address (0–4095)
        data : bytes  payload to write

        Returns
        -------
        bool  True if transfer succeeded and verification passed.

        Raises
        ------
        ValueError  if LOAD is rejected (bad range, already busy).
        TimeoutError if no UART response or Ethernet transfer does not complete.

        Note: This method is complete for Task 3.  The Ethernet packet format
        (sequence number header) is defined in eth_rx_path.v / gen_frames.py.
        """
        length = len(data)
        if length == 0 or addr + length > 4096:
            raise ValueError(f"LOAD: invalid range addr={addr} len={length}")

        # 1. Send LOAD instruction over UART
        self._send([
            OP_LOAD,
            buf & 0xFF,
            (addr >> 8) & 0xFF,
            addr & 0xFF,
            (length >> 8) & 0xFF,
            length & 0xFF,
        ])
        resp = self._recv1()
        if resp != ACK:
            raise ValueError(f"LOAD rejected by FPGA (resp={resp:#04x})")

        # 2. Send data over Ethernet in UDP packets
        # Each UDP payload: 2-byte sequence number (MSB first) + up to 1470 data bytes
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind((PC_IP, 0))
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)

        # Lab 8 packet header: [seq_hi, seq_lo, len_hi, len_lo] (4 bytes)
        max_data_per_pkt = MAX_UDP_PAYLOAD - 4   # 4-byte header per packet
        offset = 0
        seq = 0
        while offset < length:
            chunk = data[offset: offset + max_data_per_pkt]
            # Header: 16-bit sequence number + 16-bit data length (both MSB first)
            payload = struct.pack(">HH", seq, len(chunk)) + chunk
            sock.sendto(payload, (FPGA_IP, FPGA_PORT))
            offset += len(chunk)
            seq += 1
            time.sleep(0.001)   # 1 ms inter-packet gap (adjust if needed)
        sock.close()

        # 3. Wait for load_done bit in STATUS (poll with timeout)
        deadline = time.time() + 5.0    # 5-second timeout
        while time.time() < deadline:
            st = self.status()
            if st & 0x01:               # still busy
                time.sleep(0.01)
                continue
            if st & 0x02:               # load_done
                break
        else:
            raise TimeoutError("LOAD: transfer did not complete within 5 s")

        # Check for error bits
        st = self.status()
        if st & 0x08:   # crc_error
            print("  WARNING: CRC error detected during LOAD")
            return False
        if st & 0x10:   # pkt_lost
            print("  WARNING: packet lost during LOAD")
            return False

        # 4. Spot-check: read back the first and last bytes
        first_byte = self.read(buf, addr)
        last_byte  = self.read(buf, addr + length - 1)
        if first_byte != data[0] or last_byte != data[-1]:
            print(f"  WARNING: readback mismatch  "
                  f"first exp={data[0]:#04x} got={first_byte:#04x}  "
                  f"last exp={data[-1]:#04x} got={last_byte:#04x}")
            return False

        return True

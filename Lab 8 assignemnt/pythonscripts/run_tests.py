"""
run_tests.py — Lab 8 full board test script (Tasks 2 + 3).

Runs PING, FILL, READ, STATUS, LOAD (Ethernet), and RESET on the Nexys 4 DDR
board and prints PASS or FAIL for each.

Usage:
    python run_tests.py --port COMx          (Windows)
    python run_tests.py --port /dev/ttyUSBx  (Linux/macOS)

Requirements:
    pip install pyserial
    The board must be programmed with the Lab 8 bitfile and BTNC pressed once
    to reset before running this script.
    For the LOAD test: connect an Ethernet cable between the PC and the board,
    and set the PC Ethernet adapter to static IP 192.168.10.1 / 255.255.255.0.
"""

import argparse
import sys
from board import Board, decode_status, BUF_WEIGHTS, BUF_ACTIVATIONS


def run_tests(port: str):
    print(f"Connecting to board on {port} ...")
    b = Board(port, timeout=5.0)

    results = {}

    # -------------------------------------------------------------------------
    # Helper
    # -------------------------------------------------------------------------
    def report(name: str, passed: bool):
        results[name] = passed
        status = "PASS" if passed else "FAIL"
        print(f"  {name:<30} {status}")

    # -------------------------------------------------------------------------
    # TEST 1: PING
    # -------------------------------------------------------------------------
    print("\n--- PING ---")
    try:
        ok = b.ping()
        report("PING response = 0x55", ok)
    except Exception as e:
        report("PING response = 0x55", False)
        print(f"    Exception: {e}")

    # -------------------------------------------------------------------------
    # TEST 2: FILL weights buffer with 0xAB, then READ back
    # -------------------------------------------------------------------------
    print("\n--- FILL weights ← 0xAB ---")
    try:
        ok = b.fill(BUF_WEIGHTS, 0xAB)
        report("FILL weights ACK", ok)
    except Exception as e:
        report("FILL weights ACK", False)
        print(f"    Exception: {e}")

    print("\n--- READ weights[0] = 0xAB ---")
    try:
        val = b.read(BUF_WEIGHTS, 0)
        report(f"READ weights[0] = 0xAB (got {val:#04x})", val == 0xAB)
    except Exception as e:
        report("READ weights[0] = 0xAB", False)
        print(f"    Exception: {e}")

    print("\n--- READ weights[4095] = 0xAB ---")
    try:
        val = b.read(BUF_WEIGHTS, 4095)
        report(f"READ weights[4095] = 0xAB (got {val:#04x})", val == 0xAB)
    except Exception as e:
        report("READ weights[4095] = 0xAB", False)
        print(f"    Exception: {e}")

    # -------------------------------------------------------------------------
    # TEST 3: STATUS — no error bits should be set
    # -------------------------------------------------------------------------
    print("\n--- STATUS ---")
    try:
        st = b.status()
        st_dict = decode_status(st)
        ok = (st == 0x00)
        report(f"STATUS = 0x00 (got {st:#04x})", ok)
        if not ok:
            for bit_name, bit_val in st_dict.items():
                if bit_val:
                    print(f"    bit set: {bit_name}")
    except Exception as e:
        report("STATUS = 0x00", False)
        print(f"    Exception: {e}")

    # -------------------------------------------------------------------------
    # TEST 4: FILL activations with 0x00, READ back, RESET
    # -------------------------------------------------------------------------
    print("\n--- FILL activations ← 0x00 (clean-up) ---")
    try:
        ok = b.fill(BUF_ACTIVATIONS, 0x00)
        report("FILL activations ACK", ok)
    except Exception as e:
        report("FILL activations ACK", False)
        print(f"    Exception: {e}")

    # -------------------------------------------------------------------------
    # TEST 5 (Task 3): LOAD 256 bytes of known pattern into weights over Ethernet
    # -------------------------------------------------------------------------
    print("\n--- LOAD weights over Ethernet (256 bytes) ---")
    try:
        # Pattern: bytes 0x00..0xFF (256 bytes)
        load_data = bytes(range(256))
        ok = b.load(BUF_WEIGHTS, 0, load_data)
        report("LOAD weights (256 bytes)", ok)

        if ok:
            # Spot-check first byte (expected 0x00) and last byte (expected 0xFF)
            v0 = b.read(BUF_WEIGHTS, 0)
            v255 = b.read(BUF_WEIGHTS, 255)
            report(f"READ weights[0]   = 0x00 (got {v0:#04x})",   v0   == 0x00)
            report(f"READ weights[255] = 0xFF (got {v255:#04x})", v255 == 0xFF)
    except Exception as e:
        report("LOAD weights (256 bytes)", False)
        print(f"    Exception: {e}")
        print("    (Is the Ethernet cable connected and PC IP set to 192.168.10.1?)")

    print("\n--- RESET ---")
    try:
        ok = b.reset()
        report("RESET ACK", ok)
    except Exception as e:
        report("RESET ACK", False)
        print(f"    Exception: {e}")

    # -------------------------------------------------------------------------
    # Summary
    # -------------------------------------------------------------------------
    total  = len(results)
    passed = sum(1 for v in results.values() if v)
    failed = total - passed

    print("\n" + "=" * 45)
    print(f"Results: {passed}/{total} PASS,  {failed}/{total} FAIL")
    if failed == 0:
        print("ALL TESTS PASSED")
    else:
        print("*** SOME TESTS FAILED — see output above ***")
    print("=" * 45)

    b.close()
    return failed == 0


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Lab 8 Task 2 board test")
    parser.add_argument("--port", required=True,
                        help="Serial port, e.g. COM3 or /dev/ttyUSB0")
    args = parser.parse_args()

    ok = run_tests(args.port)
    sys.exit(0 if ok else 1)

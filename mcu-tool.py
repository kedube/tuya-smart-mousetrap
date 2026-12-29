#!/usr/bin/env python3
"""Talk to the trap's controller (U4) over P3, in place of the Wi-Fi chip.

  ./mcu-tool.py info /dev/cu.usbserial-XXXX   ask for the product ID and firmware version
  ./mcu-tool.py plan firmware.bin             show what an update would send; never opens a port

There is no command to read the controller's firmware: neither Tuya's protocol nor the 1.0.8
firmware has one. This tool can't write firmware either. The only thing it ever sends is the
"product info?" question (0x01), which the Wi-Fi chip asks on every wake.

Wiring for "info" (batteries out, adapter at 3.3 V). TX and RX are the other way round from
flashing, because the adapter stands in for the Wi-Fi chip:
  adapter TX -> P3 TXD (3)    adapter 3.3 V -> P3 3V3 (8)
  adapter RX -> P3 RXD (2)    adapter GND   -> P3 GND (9) and P3 CEN (1)
CEN to GND keeps the Wi-Fi chip in reset, so it doesn't talk over the adapter.

Needs Python 3 on macOS or Linux, nothing else.
"""
import argparse
import hashlib
import json
import os
import re
import select
import sys
import termios
import time

BLOCK = 256


def frame(cmd, data=b""):
    f = b"\x55\xaa\x00" + bytes([cmd]) + len(data).to_bytes(2, "big") + data
    return f + bytes([sum(f) & 0xFF])


def take_frame(buf):
    """Remove the first valid frame from buf and return (cmd, data), or None if there isn't one."""
    while True:
        i = buf.find(b"\x55\xaa\x00")
        if i < 0:
            del buf[:-2]
            return None
        del buf[:i]
        if len(buf) < 7:
            return None
        end = 6 + int.from_bytes(buf[4:6], "big")
        if end > 1024:
            del buf[0]
            continue
        if len(buf) <= end:
            return None
        if sum(buf[:end]) & 0xFF == buf[end]:
            got = buf[3], bytes(buf[6:end])
            del buf[:end + 1]
            return got
        del buf[0]


def open_port(path):
    fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    a = termios.tcgetattr(fd)
    a[0] = a[1] = a[3] = 0
    a[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
    a[4] = a[5] = termios.B9600
    termios.tcsetattr(fd, termios.TCSANOW, a)
    termios.tcflush(fd, termios.TCIOFLUSH)
    return fd


def info(args):
    fd, buf, heard = open_port(args.port), bytearray(), 0
    try:
        for _ in range(args.tries):
            os.write(fd, frame(0x01))
            until = time.monotonic() + 1
            while (left := until - time.monotonic()) > 0:
                if not select.select([fd], [], [], left)[0]:
                    break
                chunk = os.read(fd, 256)
                heard += len(chunk)
                buf += chunk
                while (got := take_frame(buf)):
                    # An empty 0x01 is our own question echoed back, not an answer.
                    if got[0] == 0x01 and got[1]:
                        text = got[1].decode("ascii", "replace")
                        try:
                            d = json.loads(text)
                            print(f"Product ID: {d['p']}\nFirmware:   {d['v']}")
                        except (ValueError, KeyError, TypeError):
                            print("Answer:", text)
                        return 0
    finally:
        os.close(fd)
    print(f"No answer after {args.tries} tries ({heard} bytes heard). Check that TX goes to TXD and RX to\n"
          "RXD, that CEN is on GND, and that GND is on the 9th row.", file=sys.stderr)
    return 1


def plan(args):
    with open(args.file, "rb") as f:
        fw = f.read()
    print(f"File:   {args.file}, {len(fw)} bytes\nSHA256: {hashlib.sha256(fw).hexdigest()}")
    words = [int.from_bytes(fw[i:i + 2], "little") for i in range(0, len(fw), 2)]
    if len(fw) != 20480 or max(words) > 0x3FFF:
        print("This isn't a controller image: expected 20480 bytes of 14-bit words.", file=sys.stderr)
        return 1
    # Text is stored one character per word, as RETLW instructions (0x04xx)
    text = "".join(chr(w & 0xFF) if w >> 8 == 0x04 else "\n" for w in words)
    ids = re.findall(r"(?<![a-z0-9])[a-z0-9]{16}(?![a-z0-9])", text)
    print("Product ID in the image:", ", ".join(ids) or "not found")
    blocks = [frame(0x0E, i.to_bytes(4, "big") + fw[i:i + BLOCK]) for i in range(0, len(fw), BLOCK)]
    print("\nDry run, nothing is sent:")
    print("  0x0C update starts:", frame(0x0C, b"\x02").hex(" "))
    print("  0x0D file size:    ", frame(0x0D, len(fw).to_bytes(4, "big")).hex(" "))
    print(f"  0x0E data:          {len(blocks)} blocks of {BLOCK} bytes, first {blocks[0][:14].hex(' ')} ...")
    print("  0x0E end:          ", frame(0x0E, len(fw).to_bytes(4, "big")).hex(" "))
    print(f"At 9600 baud the blocks alone take at least {sum(map(len, blocks)) * 10 / 9600:.0f} s.")
    return 0


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("info", help="ask the controller for its product ID and version")
    a.add_argument("port")
    a.add_argument("--tries", type=int, default=10)
    a.set_defaults(run=info)
    a = sub.add_parser("plan", help="show what an update would send, without sending it")
    a.add_argument("file")
    a.set_defaults(run=plan)
    args = p.parse_args()
    try:
        return args.run(args)
    except OSError as e:
        print(e, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

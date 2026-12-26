#!/usr/bin/env python3
"""Host checks of what gen_table.py lets a kext route. No driver is read."""
import os, sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import gen_table as g

START = bytes.fromhex("554889e5")  # push rbp; mov rbp, rsp
fails = 0


def check(what, code, want):
    global fails
    lines = g.disassemble([code])[0]
    code, holes = g.form(code, lines, 0x1000)
    ok = g.movable(code, lines, holes) == want
    fails += not ok
    print("%s %s" % ("ok  " if ok else "FAIL", what))


nops = b"\x90" * 8
check("plain code is moved", START + nops + b"\x89\xf8" + b"\x5d\xc3", True)
check("a function that is too short is not", START + b"\x5d\xc3", False)
check("nor a call in the first bytes",
      START + b"\xe8\0\1\0\0" + nops + b"\x5d\xc3", False)
check("nor an address in the first bytes",
      START + b"\x48\x8b\x05\0\1\0\0" + nops + b"\x5d\xc3", False)
# dec edi at 4; ... ; jne back to it
check("nor a short jump back into the first bytes",
      START + b"\xff\xcf" + nops + b"\x89\xf8" + b"\x75\xf2" + b"\x5d\xc3", False)
check("nor a long one",
      START + b"\xff\xcf" + nops + b"\x89\xf8" + b"\x0f\x85\xee\xff\xff\xff" + b"\x5d\xc3",
      False)
check("a loop after them is fine",
      START + b"\xff\xcf" + nops + b"\x89\xf8" + b"\xff\xcf\x75\xfc" + b"\x5d\xc3", True)
print("ALL PASSED" if fails == 0 else "FAILED")
sys.exit(fails != 0)

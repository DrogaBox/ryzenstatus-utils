#!/usr/bin/env python3
"""Prints the motherboard's sensors as AMDRyzenCPUPowerManagement reads them.

First the board and the Super I/O's temperatures (selectors 16 and 107), then,
every two seconds, the sensors of the board's embedded controller (selector
108): the AIO pump, CPU current, VRM, chipset, T_Sensor and the water loop.
Reads only, no root needed. Compare it with the BIOS screen, or with the pump
running at another speed.

Usage: Tools/board-sensors.py [seconds, 10 by default]
"""
import ctypes
import ctypes.util
import struct
import sys
import time

iokit = ctypes.CDLL(ctypes.util.find_library("IOKit"))
libc = ctypes.CDLL(None)
iokit.IOServiceMatching.restype = ctypes.c_void_p
iokit.IOServiceGetMatchingService.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
iokit.IOServiceOpen.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint32)]
iokit.IOConnectCallMethod.argtypes = [
    ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_size_t,
    ctypes.POINTER(ctypes.c_uint64), ctypes.POINTER(ctypes.c_uint32), ctypes.c_void_p, ctypes.POINTER(ctypes.c_size_t)]
iokit.IOConnectCallMethod.restype = ctypes.c_uint32

STATES = {2: "switched off by -amdnoec", 3: "this BIOS does not have the methods the driver checks for",
          4: "the controller stopped answering"}
UNITS = {1: "C", 2: "rpm", 3: "A", 4: "(flow, unit not known)"}
NO_DEVICE = 0xE00002C0


def call(connection, selector, size):
    """(IOReturn, scalars, bytes) of one read-only selector."""
    scalars, count = (ctypes.c_uint64 * 16)(), ctypes.c_uint32(16)
    out, length = ctypes.create_string_buffer(size), ctypes.c_size_t(size)
    result = iokit.IOConnectCallMethod(connection, selector, None, 0, None, 0, scalars, ctypes.byref(count), out,
                                       ctypes.byref(length))
    return result, list(scalars[:count.value]), out.raw[:length.value]


def text(raw):
    return raw.split(b"\0")[0].decode("utf-8", "replace")


def main():
    seconds = float(sys.argv[1]) if len(sys.argv) > 1 else 10
    service = iokit.IOServiceGetMatchingService(0, iokit.IOServiceMatching(b"AMDRyzenCPUPowerManagement"))
    connection = ctypes.c_uint32(0)
    if not service or iokit.IOServiceOpen(service, ctypes.c_uint32.in_dll(libc, "mach_task_self_").value, 0,
                                          ctypes.byref(connection)):
        sys.exit("AMDRyzenCPUPowerManagement is not loaded")

    _, _, board = call(connection, 16, 128)
    print("Board: %s, %s" % (text(board[64:]), text(board[:64])))
    result, _, raw = call(connection, 107, 32 * 24)
    if result == 0:
        for at in range(0, len(raw), 24):
            name, celsius, _ = struct.unpack_from("<16sII", raw, at)
            print("  Super I/O %-12s %s" % (text(name), "%d C" % celsius if celsius else "no reading"))

    end = time.time() + seconds
    call(connection, 108, 1024)     # the first call only starts the reading
    time.sleep(1)
    while True:
        result, scalars, raw = call(connection, 108, 1024)
        if result == NO_DEVICE:
            sys.exit("Embedded controller: this board is not in the driver's list")
        if result != 0:
            sys.exit("Embedded controller: selector 108 answered 0x%X, it needs the 3.48.0 kext" % result)
        if scalars and scalars[0] in STATES:
            sys.exit("Embedded controller: " + STATES[scalars[0]])
        print(time.strftime("%H:%M:%S"))
        for at in range(0, len(raw), 32):
            name, value, unit, status, age = struct.unpack_from("<16siIII", raw, at)
            reading = {1: "%d %s" % (value, UNITS.get(unit, "")), 2: "0, has not turned since boot"}.get(status, "no reading")
            print("  %-12s %-30s %s" % (text(name), reading, "" if age == 0xFFFFFFFF else "%.1f s ago" % (age / 1000)))
        if time.time() + 2 > end:
            break
        time.sleep(2)


main()

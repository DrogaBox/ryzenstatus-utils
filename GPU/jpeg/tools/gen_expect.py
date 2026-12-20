#!/usr/bin/env python3
"""gen_expect.py <out hwlibs_expect.hpp> --build <name> <source> [--build <name> <source> ...]

Writes the tables the kext checks at load: for every function it needs, the symbol, its
offset from the image header and its first 16 bytes, for each studied macOS build. Run by
hand when a build is added; its output is committed as jpeg/kext/hwlibs_expect.hpp.

<name> is the macOS version and build, "26.7.3 (25G342)". <source> is either
  kdk=<KDK AMDRadeonX6000HWLibs>,<KDK AMDRadeonX6000>   the two binaries of that build's KDK
  kc=<SystemKernelExtensions.kc>                        that build's kernel collection (from
                                                        the installer, see docs/macos-updates.md)
  kcoff=<SystemKernelExtensions.kc>,<offsets file>       a collection whose HWLibs has no local
                                                        symbols: the file gives every HWLibs
                                                        function's offset from the image header
Both give the same values: the collection keeps each kext's symbols and image layout.

Builds that share one AMDRadeonX6000HWLibs binary (the same LC_UUID) share its table;
AMDRadeonX6000 has one table per build. GPU/tests/run.sh compares the first bytes with this
Mac's kernel collection when it runs a build of the table."""
import struct, subprocess, sys, uuid

# (enum name, symbol)
FUNCS = [
    ("kStartMM", "__ZN14AmdTtlServices19startMMEngineQueuesEv"),
    ("kCreateEngine", "__ZN14AmdTtlServices12createEngineE19AMD_SWIP_QUEUE_TYPEjP21_TtlCreateEngineInput"),
    ("kNotifyEngine", "__ZN14AmdTtlServices12notifyEngineE19AMD_SWIP_QUEUE_TYPEj20AMD_TTL_ENGINE_EVENT"),
    ("kQueryState", "__ZN14AmdTtlServices21queryEngineQueueStateE19AMD_SWIP_QUEUE_TYPEjP21AMD_SWIP_ENGINE_STATE"),
    ("kStopMM", "__ZN14AmdTtlServices18stopMMEngineQueuesEv"),
    ("kStopEngineQueue", "__ZN14AmdTtlServices15stopEngineQueueE19AMD_SWIP_QUEUE_TYPEj"),
    ("kTtlGetIpi", "_ttlGetIpi"),
    ("kIpiGetJpegContext", "_IpiGetJpegContext"),
    ("kJpegReadRegister", "_jpeg_internal_cgs_read_register"),
    ("kJpegCreateQueue", "_jpeg_create_queue"),
    ("kJpegStartQueue", "_jpeg_start_queue"),
    ("kJpegStopQueue", "_jpeg_stop_queue"),
    ("kJpegQueryQueueStatus", "_jpeg_query_queue_status"),
]
# The decode job (kext/kern_start.cpp: decodeRun, poolTake).
DECODE_FUNCS = [
    ("kSubmitFrame", "__ZN14AmdTtlServices11submitFrameE19AMD_SWIP_QUEUE_TYPEjPv"),
    ("kJpegAllocMemory", "_jpeg_internal_cgs_alloc_memory"),
    ("kJpegReleaseMemory", "_jpeg_internal_cgs_release_memory"),
    ("kQueueSubmitFrame", "_queue_jpeg_decode_2_0_submit_frame"),
    ("kJpegSubmitFrame", "_jpeg_submit_frame"),
]
# The power request (kext/kern_start.cpp: powerAsk); these are in AMDRadeonX6000, not in HWLibs.
POWER_FUNCS = [
    ("kSendPMCommand", "__ZN37AMDRadeonX6000_AMDGraphicsAccelerator13sendPMCommandEPv"),
]
# The door for apps (kext/kern_start.cpp: wrapVideoPM); also in AMDRadeonX6000.
APPS_FUNCS = [
    ("kVideoSendPM", "__ZN35AMDRadeonX6000_AMDAccelVideoContext13sendPMCommandEPvS0_yPy"),
]
HEAD = 16
HWLIBS_ID = "com.apple.kext.AMDRadeonX6000HWLibs"
X6000_ID = "com.apple.kext.AMDRadeonX6000"


class Image:
    """One kext image: its LC_UUID, __TEXT address, segments and defined symbols."""

    def __init__(self, data, at, symbols=None):
        self.d = data
        magic, _, _, _, ncmds, _, _, _ = struct.unpack_from("<IiiIIIII", data, at)
        assert magic == 0xFEEDFACF, "not a 64-bit Mach-O"
        p, self.uuid, self.segs, self.text, symtab = at + 32, None, [], None, None
        for _ in range(ncmds):
            cmd, size = struct.unpack_from("<II", data, p)
            if cmd == 0x1B:
                self.uuid = data[p + 8:p + 24]
            elif cmd == 0x19:
                name = data[p + 8:p + 24].split(b"\0")[0].decode()
                vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", data, p + 24)
                self.segs.append((vmaddr, min(vmsize, filesize), fileoff))
                if name == "__TEXT":
                    self.text = vmaddr
            elif cmd == 0x2:
                symtab = struct.unpack_from("<4I", data, p + 8)
            p += size
        self.syms = symbols if symbols is not None else self._symtab(symtab)

    def _symtab(self, symtab):
        symoff, nsyms, stroff, strsize = symtab
        out = {}
        for i in range(nsyms):
            strx, ntype, sect, _, value = struct.unpack_from("<IBBHQ", self.d, symoff + 16 * i)
            if ntype & 0xE0 or sect == 0 or strx >= strsize:
                continue
            start = stroff + strx
            out[self.d[start:self.d.index(b"\0", start)].decode("latin1")] = value
        return out

    def read(self, addr, n):
        for vmaddr, size, fileoff in self.segs:
            if vmaddr <= addr < vmaddr + size:
                return self.d[fileoff + addr - vmaddr:fileoff + addr - vmaddr + n]
        raise SystemExit("address 0x%x is in no segment" % addr)

    def rows(self, funcs, where):
        rows = []
        for enum, sym in funcs:
            if sym not in self.syms:
                raise SystemExit("symbol missing in %s: %s" % (where, sym))
            rows.append((enum, sym, self.syms[sym] - self.text, self.read(self.syms[sym], HEAD)))
        return rows


def kdk_image(path):
    """A thin x86_64 KDK binary; its symbols come from nm."""
    syms = {}
    for line in subprocess.run(["nm", path], capture_output=True, text=True).stdout.splitlines():
        parts = line.split()
        if len(parts) == 3 and parts[1] in "tTsSdD":
            syms[parts[2]] = int(parts[0], 16)
    return Image(open(path, "rb").read(), 0, syms)


def kc_image(path, bundle):
    """One kext of a kernel collection (MH_FILESET), found by its LC_FILESET_ENTRY."""
    d = open(path, "rb").read()
    _, _, _, filetype, ncmds, _, _, _ = struct.unpack_from("<IiiIIIII", d, 0)
    assert filetype == 0xC, "%s is not a kernel collection" % path
    p = 32
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", d, p)
        if cmd == 0x80000035:
            _, fileoff, name_off, _ = struct.unpack_from("<2Q2I", d, p + 8)
            if d[p + name_off:p + size].split(b"\0", 1)[0].decode() == bundle:
                return Image(d, fileoff)
        p += size
    raise SystemExit("no %s in %s" % (bundle, path))


def stripped_image(path, offsets):
    """HWLibs of a collection whose local symbols are stripped: images from the
    collection, function addresses from the offsets file (from the image header)."""
    hw = kc_image(path, HWLIBS_ID)
    syms = {}
    for line in open(offsets):
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        sym, off = line.split()
        syms[sym] = hw.text + int(off, 16)
    hw.syms = syms
    return hw


def images(source):
    kind, _, rest = source.partition("=")
    if kind == "kdk":
        hw, x6 = rest.split(",")
        return kdk_image(hw), kdk_image(x6), False
    if kind == "kc":
        return kc_image(rest, HWLIBS_ID), kc_image(rest, X6000_ID), False
    if kind == "kcoff":
        kc, offsets = rest.split(",")
        return stripped_image(kc, offsets), kc_image(kc, X6000_ID), True
    raise SystemExit("source must be kdk=<hwlibs>,<x6000>, kc=<collection> or kcoff=<collection>,<offsets>: " + source)


def u(b):
    return str(uuid.UUID(bytes=b)).upper()


def bytes_c(b):
    return ", ".join("0x%02x" % x for x in b)


def functions_c(rows, indent):
    return "\n".join('%s{"%s",\n%s 0x%x,\n%s {%s}},' % (indent, sym, indent, off, indent, bytes_c(head))
                     for _, sym, off, head in rows)


def enum_c(name, rows, count):
    return "enum %s : size_t {\n%s\n  %s\n};\n" % (name, "\n".join("  %s," % r[0] for r in rows), count)


def main(argv):
    if len(argv) < 5 or (len(argv) - 2) % 3 or any(argv[i] != "--build" for i in range(2, len(argv), 3)):
        print(__doc__, file=sys.stderr)
        return 1
    out = argv[1]
    builds = [(argv[i + 1], argv[i + 2]) for i in range(2, len(argv), 3)]
    hwlibs = []  # ([names], uuid, rows, decode rows, stripped)
    x6000 = []   # (name, uuid, hwlibs index, power rows, apps rows)
    for name, source in builds:
        hw, x6, stripped = images(source)
        rows, drows = hw.rows(FUNCS, name), hw.rows(DECODE_FUNCS, name)
        prows, arows = x6.rows(POWER_FUNCS, name), x6.rows(APPS_FUNCS, name)
        for index, h in enumerate(hwlibs):
            if h[1] == hw.uuid:
                if (h[2], h[3], h[4]) != (rows, drows, stripped):
                    raise SystemExit("one HWLibs UUID, two different tables: " + name)
                h[0].append(name)
                break
        else:
            hwlibs.append(([name], hw.uuid, rows, drows, stripped))
            index = len(hwlibs) - 1
        x6000.append((name, x6.uuid, index, prows, arows))
    rows, drows = hwlibs[0][2], hwlibs[0][3]
    prows, arows = x6000[0][3], x6000[0][4]
    o = ["// Generated by tools/gen_expect.py for %s. Do not edit." % ", ".join(n for n, _ in builds),
         "#pragma once\n#include <stddef.h>\n#include <stdint.h>\n\nnamespace hwx {\n",
         enum_c("Index", rows, "kCount"),
         "// the decode job",
         enum_c("DecodeIndex", drows, "kDecodeCount"),
         "// the power request: in AMDRadeonX6000",
         enum_c("PowerIndex", prows, "kPowerCount"),
         "// the door for apps: also in AMDRadeonX6000",
         enum_c("AppsIndex", arows, "kAppsCount"),
         "struct Function {\n  const char* symbol;\n  size_t offset;     // from the image header\n"
         "  uint8_t head[%d];  // the function's first bytes\n};\n" % HEAD,
         "// AMDRadeonX6000HWLibs, one entry per binary (LC_UUID), named by the builds that ship it.",
         "struct HWLibsBuild {\n  const char* builds;\n  uint8_t uuid[16];\n"
         "  bool stripped;  // no local symbols: hook by address, not by symbol\n"
         "  Function functions[kCount];\n"
         "  Function decodeFunctions[kDecodeCount];\n};",
         "constexpr HWLibsBuild kHWLibsBuilds[]{"]
    for names, uid, r, dr, stripped in hwlibs:
        o.append("    // == hwlibs %s %s" % (u(uid), ", ".join(names)))
        o.append('    {"%s",\n     {%s},\n     %s,\n     {\n%s\n     },\n     {\n%s\n     }},' % (
            ", ".join(names), bytes_c(uid), "true" if stripped else "false",
            functions_c(r, "      "), functions_c(dr, "      ")))
    o.append("};\n")
    o.append("// AMDRadeonX6000 of each macOS build, with the index of that build's HWLibs entry.")
    o.append("struct X6000Build {\n  const char* build;\n  uint8_t uuid[16];\n  size_t hwlibs;  // in kHWLibsBuilds\n"
             "  Function powerFunctions[kPowerCount];\n  Function appsFunctions[kAppsCount];\n};")
    o.append("constexpr X6000Build kX6000Builds[]{")
    for name, uid, index, pr, ar in x6000:
        o.append("    // == x6000 %s %s hwlibs %d" % (u(uid), name, index))
        o.append('    {"%s",\n     {%s},\n     %d,\n     {\n%s\n     },\n     {\n%s\n     }},' % (
            name, bytes_c(uid), index, functions_c(pr, "      "), functions_c(ar, "      ")))
    o.append("};\n")
    o.append("constexpr size_t kHWLibsBuildCount = sizeof(kHWLibsBuilds) / sizeof(kHWLibsBuilds[0]);")
    o.append("constexpr size_t kX6000BuildCount = sizeof(kX6000Builds) / sizeof(kX6000Builds[0]);\n")
    o.append("}  // namespace hwx")
    open(out, "w").write("\n".join(o) + "\n")
    for name, uid, index, _, _ in x6000:
        print("%s: AMDRadeonX6000 %s, AMDRadeonX6000HWLibs %s" % (name, u(uid), u(hwlibs[index][1])))
    print("wrote %s: %d HWLibs binaries, %d builds" % (out, len(hwlibs), len(x6000)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

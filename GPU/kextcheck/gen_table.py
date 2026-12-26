#!/usr/bin/env python3
"""gen_table.py <spec> <out.hpp> --build <name> <SystemKernelExtensions.kc> [--build ...]

Writes the table a kext checks the driver with at load (code_check.hpp): for every function
named in <spec>, the hash of its code in each macOS build that was read, without the
addresses the linker filled in. No byte of the driver goes into the table. Run by hand after
the functions of a new build were read, or when the kext uses one more; the result is
committed. check_build tells whether a build needs that at all.

<name> is the macOS version and build, "26.7.3 (25G342)". The kernel collection is the one
the installer of that build carries (docs/macos-updates.md). Name the builds with symbols
first: in macOS 14 the driver's own symbols are stripped, and its functions are found by the
code of the others.

The spec has one line per item:
  namespace <name>
  image <Prefix> <bundle identifier>        what follows is in this kext
  image <Prefix> <bundle identifier> like <Prefix>    the same functions in another kext
  fn <enum name> <symbol>
  fn <enum name> <symbol> routed            one that the kext routes itself; refused when
                                            Lilu cannot move its first instructions
  data <function enum> <symbol> <bytes>     constants that this function reads

Needs the Command Line Tools (clang and objdump). A function's code goes from its symbol to
its last instruction before the next symbol. One that does not start with push rbp;
mov rbp, rsp, or that is there twice, has to be called by another of the list, which is how
the kext finds it in a library without symbols."""
import re, struct, subprocess, sys, tempfile, uuid

START = bytes.fromhex("554889e5")
PREFIX = 16
JUMPS = (5, 6, 14)  # kJumps of code_check.hpp
ELSEWHERE = 255
MASK = (1 << 64) - 1


def fnv(data):
    h = 0xCBF29CE484222325
    for b in data:
        h = ((h ^ b) * 0x100000001B3) & MASK
    return h


class Image:
    """One kext of a kernel collection: LC_UUID, __text, sections and its own symbols."""

    def __init__(self, path, bundle):
        self.d = open(path, "rb").read()
        magic, _, _, filetype, ncmds, _, _, _ = struct.unpack_from("<IiiIIIII", self.d, 0)
        if magic != 0xFEEDFACF or filetype != 0xC:
            raise SystemExit("%s is not a kernel collection" % path)
        at = None
        for cmd, p, size in self.commands(0):
            if cmd == 0x80000035:  # LC_FILESET_ENTRY
                _, fileoff, name, _ = struct.unpack_from("<2Q2I", self.d, p + 8)
                if self.d[p + name:p + size].split(b"\0", 1)[0].decode() == bundle:
                    at = fileoff
        if at is None:
            raise SystemExit("no %s in %s" % (bundle, path))
        self.sections, self.syms, symtab = [], {}, None
        for cmd, p, size in self.commands(at):
            if cmd == 0x1B:
                self.uuid = str(uuid.UUID(bytes=self.d[p + 8:p + 24])).upper()
            elif cmd == 0x19:
                seg = self.d[p + 8:p + 24].split(b"\0")[0].decode()
                if seg == "__TEXT":
                    self.base = struct.unpack_from("<Q", self.d, p + 24)[0]
                for i in range(struct.unpack_from("<I", self.d, p + 64)[0]):
                    q = p + 72 + 80 * i
                    name = self.d[q:q + 16].split(b"\0")[0].decode()
                    addr, n, off = struct.unpack_from("<QQI", self.d, q + 32)
                    self.sections.append((seg, name, addr, n, off))
            elif cmd == 0x2:
                symtab = struct.unpack_from("<4I", self.d, p + 8)
        text = [s for s in self.sections if s[1] == "__text"][0]
        self.text = (text[2], text[2] + text[3], text[4])
        symoff, nsyms, stroff, _ = symtab
        for i in range(nsyms):
            strx, ntype, sect, _, value = struct.unpack_from("<IBBHQ", self.d, symoff + 16 * i)
            if ntype & 0xE0 or ntype & 0x0E != 0x0E:
                continue
            start = stroff + strx
            self.syms[self.d[start:self.d.index(b"\0", start)].decode("latin1")] = value
        self.starts = sorted({v for v in self.syms.values() if self.text[0] <= v < self.text[1]})

    def commands(self, at):
        n = struct.unpack_from("<I", self.d, at + 16)[0]
        p = at + 32
        for _ in range(n):
            cmd, size = struct.unpack_from("<II", self.d, p)
            yield cmd, p, size
            p += size

    def read(self, addr, n):
        for _, _, start, size, off in self.sections:
            if off and start <= addr and addr + n <= start + size:
                return self.d[off + addr - start:off + addr - start + n]
        raise SystemExit("address 0x%x is in no section" % addr)

    def room(self, addr):
        """Bytes from `addr` to the next symbol."""
        lo, hi = 0, len(self.starts)
        while lo < hi:
            mid = (lo + hi) // 2
            lo, hi = (mid + 1, hi) if self.starts[mid] <= addr else (lo, mid)
        return (self.starts[lo] if lo < len(self.starts) else self.text[1]) - addr


def disassemble(blocks):
    """[[(offset, length, text)]] of each block of bytes, by the system's own disassembler."""
    with tempfile.TemporaryDirectory() as tmp:
        with open(tmp + "/a.s", "w") as f:
            for i, b in enumerate(blocks):
                f.write(".globl _f%d\n_f%d:\n.byte %s\n" % (i, i, ",".join(map(str, b))))
        subprocess.run(["xcrun", "clang", "-target", "x86_64-apple-macos12", "-c", tmp + "/a.s",
                        "-o", tmp + "/a.o"], check=True)
        out = subprocess.run(["xcrun", "objdump", "-d", "--no-show-raw-insn", tmp + "/a.o"],
                             check=True, capture_output=True, text=True).stdout
    base, starts = 0, []
    for b in blocks:
        starts.append(base)
        base += len(b)
    lines = [(int(m.group(1), 16), m.group(2).strip())
             for m in re.finditer(r"^\s*([0-9a-f]+):\s+(.*)$", out, re.M)]
    ends = [a for a, _ in lines[1:]] + [base]
    result = [[] for _ in blocks]
    block = 0
    for (addr, text), end in zip(lines, ends):
        while block + 1 < len(blocks) and addr >= starts[block + 1]:
            block += 1
        result[block].append((addr - starts[block], end - addr, text))
    return result


def form(code, lines, addr):
    """(code up to the last instruction, [(offset, address it leads to, ends the instruction)])"""
    while lines and re.match(r"(nop|int3|data16|cs nop)", lines[-1][2]):
        lines = lines[:-1]
    n = lines[-1][0] + lines[-1][1]
    code, holes = code[:n], []
    for off, size, text in lines:
        ins = code[off:off + size]
        m = re.search(r"(-?0x[0-9a-f]+|-?\d+)?\(%rip\)", text)
        if m:
            disp = struct.pack("<i", int(m.group(1) or "0", 0))
            at = [i for i in range(1, size - 3) if ins[i:i + 4] == disp]
            if not at:
                raise SystemExit("cannot place the address of: " + text)
            at = at[0]
        elif re.match(r"(call|jmp|j[a-z]+)q?\s+(0x|\.|_)", text) and size >= 5:
            at = size - 4
            target = off + size + struct.unpack("<i", ins[at:])[0]
            if 0 <= target < n:
                continue  # inside the function: part of its code
        else:
            continue
        lead = addr + off + at + 4 + struct.unpack("<i", ins[at:at + 4])[0] + size - at - 4
        holes.append((off + at, lead, at + 4 == size))
    return code, holes


def movable(code, lines, holes):
    """Whether Lilu can route a function: it runs a copy, somewhere else, of the whole
    instructions that its longest jump covers, so none of them may hold a relative address,
    and nothing after them may jump back into them."""
    end = next((off + size for off, size, _ in lines if off + size >= max(JUMPS)), None)
    if end is None or any(at < end for at, _, _ in holes):
        return False
    for off, size, text in lines:
        if not re.match(r"(call|jmp|j[a-z]+|loop)", text):
            continue
        if off < end:
            return False
        width = 1 if size < 5 else 4
        to = off + size + int.from_bytes(code[off + size - width:off + size], "little", signed=True)
        if "*" not in text and 0 < to < end:
            return False
    return True


def blank(code, holes):
    b = bytearray(code)
    for at, _, _ in holes:
        b[at:at + 4] = b"\0\0\0\0"
    return bytes(b)


def pattern(code, holes):
    skip = {i for at, _, _ in holes for i in range(at, at + 4)}
    return re.compile(b"".join(b"." if i in skip else re.escape(code[i:i + 1])
                               for i in range(len(code))), re.S)


def startsnormal(code):
    return code.startswith(START)


def calls(forms, found):
    """(caller, function, offset) for each function not found yet that a found one calls."""
    more = True
    while more:
        more = False
        for i, fs in enumerate(forms):
            for _, holes, links in fs:
                for at, k in zip(holes, links):
                    if found[i] is not None and k != ELSEWHERE and found[k] is None:
                        yield i, k, at
                        more = True


def read_spec(path):
    space, images = None, []
    for line in open(path):
        words = line.split("#", 1)[0].split()
        if not words:
            continue
        if words[0] == "namespace":
            space = words[1]
        elif words[0] == "image":
            images.append(dict(prefix=words[1], bundle=words[2], fns=[], data=[], routes=[], like=None))
            if len(words) > 3:
                like = [i for i in images if i["prefix"] == words[4]][0]
                images[-1].update(like=like["prefix"], fns=like["fns"], data=like["data"],
                                  routes=like["routes"])
        elif words[0] == "fn":
            images[-1]["fns"].append((words[1], words[2]))
            if words[3:] == ["routed"]:
                images[-1]["routes"].append(words[1])
            elif words[3:]:
                raise SystemExit("not understood in %s: %s" % (path, line))
        elif words[0] == "data":
            images[-1]["data"].append((words[1], words[2], int(words[3])))
        else:
            raise SystemExit("not understood in %s: %s" % (path, line))
    return space, images


def build_image(spec, builds):
    fns = spec["fns"]
    order = {sym: i for i, (_, sym) in enumerate(fns)}
    forms = [[] for _ in fns]  # [(masked code, holes, links)]
    known = [[] for _ in fns]  # patterns, for a library without symbols
    data = {}
    lines_out = []
    for name, path in builds:
        img = Image(path, spec["bundle"])
        lines_out.append("// == %s %s %s" % (spec["prefix"], name, img.uuid))
        stripped = fns[0][1] not in img.syms
        addrs = []
        if stripped:
            text = img.read(img.text[0], img.text[1] - img.text[0])
            addrs = [None] * len(fns)
            for i in range(len(fns)):
                hits = {m.start() for p in known[i] for m in p.finditer(text)}
                if len(hits) == 1 and startsnormal(forms[i][0][0]):
                    addrs[i] = img.text[0] + hits.pop()
            for i, k, at in calls(forms, addrs):
                hole = addrs[i] + at
                addrs[k] = hole + 4 + struct.unpack("<i", img.read(hole, 4))[0]
            if None in addrs:
                raise SystemExit("%s, no symbols: %s not found" % (name, fns[addrs.index(None)][1]))
        else:
            for _, sym in fns:
                if sym not in img.syms:
                    raise SystemExit("%s: no symbol %s" % (name, sym))
                addrs.append(img.syms[sym])
        rooms = [max(len(f[0]) for f in forms[i]) if stripped else img.room(a)
                 for i, a in enumerate(addrs)]
        codes = [img.read(a, n) for a, n in zip(addrs, rooms)]
        for i, lines in enumerate(disassemble(codes)):
            code, holes = form(codes[i], lines, addrs[i])
            if fns[i][0] in spec["routes"] and not movable(code, lines, holes):
                raise SystemExit("%s: Lilu cannot route %s" % (name, fns[i][1]))
            where = {a: k for k, a in enumerate(addrs)}
            links = [where.get(to, ELSEWHERE) if last else ELSEWHERE for _, to, last in holes]
            new = (blank(code, holes), [at for at, _, _ in holes], links)
            if new not in forms[i]:
                if stripped:
                    raise SystemExit("%s: %s has another form" % (name, fns[i][1]))
                forms[i].append(new)
                known[i].append(pattern(code, holes))
            for fn, sym, size in spec["data"]:
                if fn != fns[i][0]:
                    continue
                if stripped:
                    at = data[sym][2]
                else:
                    at = [at for at, to, last in holes if last and to == img.syms.get(sym)]
                    if not at:
                        raise SystemExit("%s: %s does not read %s" % (name, fn, sym))
                    at = at[0]
                to = [to for a, to, _ in holes if a == at][0]
                got = (i, fnv(img.read(to, size)), at, size)
                if data.setdefault(sym, got) != got:
                    raise SystemExit("%s: %s holds other values" % (name, sym))
    # what the kext's search cannot find by the code alone has to be called by another
    text = img.read(img.text[0], img.text[1] - img.text[0])
    alone = [True if startsnormal(f[0][0]) and
             sum(1 for p in known[i] for _ in p.finditer(text)) == 1 else None
             for i, f in enumerate(forms)]
    for _, k, _ in calls(forms, alone):
        alone[k] = True
    if None in alone:
        raise SystemExit("%s: nothing in the list calls it, and its code is not enough to find it"
                         % fns[alone.index(None)][1])
    p = spec["prefix"]
    o = ["// %s: read in" % spec["bundle"]] + lines_out
    names = spec["like"] or p
    if not spec["like"]:
        o.append("enum %sFunction : size_t {" % p)
        o += ["  %s," % n for n, _ in fns] + ["  k%sCount" % p, "};"]
    holes_c, forms_c, fns_c = [], [], []
    for i, (_, sym) in enumerate(fns):
        fns_c.append('    {"%s", %d, %d},' % (sym, len(forms_c), len(forms[i])))
        for code, holes, links in forms[i]:
            n = min([PREFIX, len(code)] + holes)
            h = fnv(code[:n])
            after = ["0x%016xull" % (fnv(code[:j]) if j <= len(code) else 0) for j in JUMPS]
            forms_c.append("    {0x%016xull, 0x%08x, %d, %d, %d, %d,\n     {%s}}," % (
                fnv(code), (h ^ (h >> 32)) & 0xFFFFFFFF, len(code), n, len(holes_c), len(holes),
                ", ".join(after)))
            holes_c += ["{%d, %d}" % (at, to) for at, to in zip(holes, links)]
    o.append("constexpr codecheck::Function k%sFunctions[]{" % p)
    o += fns_c + ["};"]
    o.append("constexpr codecheck::Form k%sForms[]{" % p)
    o += forms_c + ["};"]
    o.append("constexpr codecheck::Hole k%sHoles[]{" % p)
    o += ["    " + ", ".join(holes_c[i:i + 8]) + "," for i in range(0, len(holes_c), 8)] + ["};"]
    if data:
        o.append("constexpr codecheck::Data k%sData[]{" % p)
        for sym, (i, h, at, size) in data.items():
            o.append('    {"%s", 0x%016xull, %d, %d, %d},' % (sym, h, size, at, i))
        o.append("};")
    if spec["routes"]:
        o.append("constexpr uint8_t k%sRoutes[]{%s};" % (p, ", ".join(spec["routes"])))
    o.append("constexpr codecheck::Table k%s{\n    \"%s\", k%sFunctions, k%sCount, k%sForms, k%sHoles, %s, %d,\n    %s, %d};"
             % (p, spec["bundle"].split(".")[-1], p, names, p, p, "k%sData" % p if data else "nullptr", len(data),
                "k%sRoutes" % p if spec["routes"] else "nullptr", len(spec["routes"])))
    print("%s: %d functions, %d bytes of code, %d forms, %d addresses left out" % (
        spec["bundle"], len(fns), sum(len(f[0]) for i in forms for f in i), len(forms_c), len(holes_c)))
    return o


def main(argv):
    if len(argv) < 6 or (len(argv) - 3) % 3 or any(argv[i] != "--build" for i in range(3, len(argv), 3)):
        print(__doc__, file=sys.stderr)
        return 1
    space, images = read_spec(argv[1])
    builds = [(argv[i + 1], argv[i + 2]) for i in range(3, len(argv), 3)]
    o = ["// Generated by kextcheck/gen_table.py from %s. Do not edit." % argv[1].split("/")[-1],
         "#pragma once", '#include "code_check.hpp"', "", "namespace %s {" % space, ""]
    for spec in images:
        o += build_image(spec, builds) + [""]
    o.append("}  // namespace %s" % space)
    open(argv[2], "w").write("\n".join(o) + "\n")
    print("wrote " + argv[2])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

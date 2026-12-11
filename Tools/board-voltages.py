#!/usr/bin/env python3
"""Builds Sources/RyzenStatus/Services/AMD/BoardVoltageTable.swift.

The table says, per motherboard, which Super I/O analog input carries which
rail and through which resistor divider. Its data comes from two public
sources; only facts are taken (input numbers, names, divider values), no code:

- LibreHardwareMonitor (MPL-2.0), LibreHardwareMonitorLib/Hardware/Motherboard:
  SuperIOHardware.cs (GetIteConfigurationsB and GetNuvotonConfigurationD, the
  configurations of every chip this app's kext reads) and Identification.cs
  (the SMBIOS board names of each model). A rail reads
  V = v + (v - Vf) * Ri / Rf, with v = code x the chip's flat ADC step.
- lm-sensors (GPL-2.0) configs/, for three boards LibreHardwareMonitor lacks,
  copied by hand below (HAND_BOARDS). A rail reads V = factor x the Linux
  driver's value, which includes the chip's internal /2 dividers.

Only AMD boards are kept (the app runs on AMD only), only rails
LibreHardwareMonitor shows (not hidden, unless a NAMES entry names one; see
below), and not boards whose comment names a chip the kext does not read.

Usage:
    Tools/board-voltages.py <dir with SuperIOHardware.cs and Identification.cs> <LHM commit>
Writes the Swift file to stdout.
"""
import re
import sys

AMD_MODEL = re.compile(
    r"(^|_)(A320|A520|A620|AB350|AX370|B350|B450|B550|B650|B840|B850|X370|X399|X470|X570|X670|X870|TRX40|TRX50|WRX80|WRX90)",
    re.I)
UNSUPPORTED_CHIPS = ("IT8696", "IT8625", "IT8792", "NCT6683", "NCT6686", "NCT6687")
FAMILY = {"GetIteConfigurationsB": "ite", "GetNuvotonConfigurationD": "nuvoton"}

# Corrections to a source case, by (manufacturer, LHM model name): the input
# index and the (ri, rf) to record for it. They stay here, not in the Swift
# text, so the table stays generated. LibreHardwareMonitor's X670E HERO/GENE
# and STRIX X670E A/E/F cases carry "// This is wrong" comments on the Vcore
# and CPU Termination entries: the 2/2 divider belongs to input 9 (VTT, an
# input the chip halves inside on the NCT6799D, Linux scale_in_6798 = 1600) and
# sits in LHM on input 0 (Vcore, unhalved, 800). A 50-sample HWiNFO comparison
# on the HERO confirms it: IN0 reads ~1.0 V flat, IN9 ~1.664 V flat = 3.328 V
# at VTT.
FIXES = {
    ("ASUS", "ROG_CROSSHAIR_X670E_HERO"): {0: (0.0, 1.0), 9: (2.0, 2.0)},
    ("ASUS", "ROG_CROSSHAIR_X670E_GENE"): {0: (0.0, 1.0), 9: (2.0, 2.0)},
    ("ASUS", "ROG_STRIX_X670E_A_GAMING_WIFI"): {0: (0.0, 1.0), 9: (2.0, 2.0)},
    ("ASUS", "ROG_STRIX_X670E_E_GAMING_WIFI"): {0: (0.0, 1.0), 9: (2.0, 2.0)},
    ("ASUS", "ROG_STRIX_X670E_F_GAMING_WIFI"): {0: (0.0, 1.0), 9: (2.0, 2.0)},
}

# Hidden rails a board names by new evidence, by (manufacturer, LHM model
# name): the input index and the (name, ri, rf) to show for it. They stay
# here, not in the Swift text, like FIXES. LibreHardwareMonitor hides
# "Voltage #6" (input 5) and "Voltage #7" (input 6) on the X670E HERO/GENE
# case and the script drops hidden rails, but a 50-sample HWiNFO comparison
# on the HERO (issue #212) shows IN5 = VMISC 1.101 V and IN6 = CPU SOC
# 1.279 V. Read raw they came out at 0.90x of that on 3.46.0 (0.992 and
# 1.152 V), the 1 + 9/82 = 1.110 divider LibreHardwareMonitor gives VMISC
# and CPU SOC on inputs 5 and 6 of the ROG CROSSHAIR X870E APEX (same ASUS
# NCT6799D layout): 0.992 x 1.110 = 1.101 V, 1.152 x 1.110 = 1.278 V. So
# they get 9/82 on the Hero only.
# The GENEs share the HERO's LHM case and volts dicts, and there is no
# evidence for the Gene, so it stays as it is.
NAMES = {
    ("ASUS", "ROG_CROSSHAIR_X670E_HERO"): {5: ("VMISC", 9.0, 82.0), 6: ("CPU SOC", 9.0, 82.0)},
}

# "This is wrong" markers left exactly as LibreHardwareMonitor has them, by
# (manufacturer, LHM model name): the input index and the one-line reason. A
# marker with neither a FIXES entry nor a KNOWN entry is printed as a warning
# and recorded in the table with no account, so it can never be dropped
# silently: the test fails until it is accounted for.
KNOWN = {
    ("ASUS", "PROART_X670E_CREATOR_WIFI"): {
        0: "Vcore has no divider in LibreHardwareMonitor and no evidence either way; left as is",
        9: "LibreHardwareMonitor comments the CPU Termination rail out; left out",
    },
}

# lm-sensors boards: (vendor, display model, SMBIOS names, family, chip,
# source file, [(input, name, factor)]). A name is matched whole, or as
# ("prefix", name). Each factor is the config's compute line read by hand; an
# input without one is x1.
#
# The MSI boards' NCT6687D runs on Linux's nct6683 driver (their configs say
# so), which numbers the inputs in the order firmware assigned them through
# MON_CFG, as the kext does.
HAND_BOARDS = [
    ("ASRock", "B550 Steel Legend", ["B550 Steel Legend"], "nuvoton", "NCT6798D",
     "lm-sensors configs/ASRock/B550-Steel-Legend.conf",
     [(0, "CPU Vcore", 1.0), (1, "+5V", 3.0), (3, "+3.3V", 1.0), (4, "+12V", 6.6),
      (5, "CPU VDDCR", 1.0), (6, "DRAM", 1.0), (11, "VPPM", 4.0),
      (13, "1.05V PROM S5", 1.0), (14, "CPU VDD 1.8V", 2.0)]),
    ("ASUS", "TUF GAMING X570-PLUS", ["TUF GAMING X570-PLUS"], "nuvoton", "NCT6798D",
     "lm-sensors configs/Asus/TUF-GAMING-X570-PLUS.conf",
     [(0, "Vcore", 1.0), (2, "AVSB", 1.0), (3, "3VCC", 1.0), (4, "+12V", 12.0),
      (6, "+5V", 5.0), (7, "3.3V", 1.0), (8, "Vbat", 1.0)]),
    ("Gigabyte", "X470 AORUS ULTRA GAMING", ["X470 AORUS ULTRA GAMING"], "ite", "IT8686E",
     "lm-sensors configs/Gigabyte/X470-AORUS-ULTRA-GAMING.conf",
     [(0, "CPU Vcore", 1.0), (1, "+3.3V", 1.65), (2, "+12V", 6.0), (3, "+5V", 2.5),
      (4, "CPU Vcore SOC", 1.0), (5, "CPU Vddp", 1.0), (6, "DRAM A/B", 1.0)]),
    ("MSI", "MAG B550 TOMAHAWK", [("prefix", "MAG B550 TOMAHAWK")], "nct668x", "NCT6687D",
     "lm-sensors configs/MSI/MS-7C91-B550-TOMAHAWK.conf",
     [(0, "+12V", 12.0), (1, "+5V", 5.0), (2, "CPU NB/SoC", 1.0), (3, "DRAM", 2.0),
      (4, "CPU Vcore", 1.0), (5, "Chipset", 1.0), (7, "CPU VDDP", 1.0), (8, "+3.3V", 1.0),
      (9, "CPU 1.8V", 1.0)]),
    ("MSI", "B550-A PRO",
     [("prefix", "B550-A PRO"), "PRO B550-VC (MS-7C56)", "MPG B550 GAMING PLUS (MS-7C56)"],
     "nct668x", "NCT6687D",
     "lm-sensors configs/MSI/MS-7C56-B550-A-Pro.conf",
     [(0, "+12V", 12.0), (1, "+5V", 5.0), (2, "CPU NB/SoC", 1.0), (3, "DRAM", 2.0),
      (4, "CPU Vcore", 1.0), (5, "Chipset", 1.0), (7, "CPU VDDP", 1.0), (8, "+3.3V", 1.0),
      (9, "CPU 1.8V", 1.0)]),
]


def model_names(ident):
    names, pending = {}, []
    for line in ident:
        m = re.search(r'name\.(Equals|StartsWith|Contains)\("([^"]+)"', line)
        if m:
            pending.append(("equals" if m.group(1) == "Equals" else
                            "prefix" if m.group(1) == "StartsWith" else "contains", m.group(2)))
            continue
        m = re.search(r"return Model\.(\w+);", line)
        if m and pending:
            for p in pending:
                if p not in names.setdefault(m.group(1), []):
                    names[m.group(1)].append(p)
        if "return " in line:
            pending = []
    return names


def parse_voltage(args):
    m = re.match(r'\s*"([^"]*)"\s*,\s*(\d+)\s*(.*)$', args)
    if not m:
        raise ValueError(args)
    name, idx, rest = m.group(1), int(m.group(2)), m.group(3)
    hidden, nums, named = False, [], {}
    for p in [p.strip() for p in rest.split(",") if p.strip()]:
        nm = re.match(r"(\w+)\s*:\s*(.+)$", p)
        if nm:
            if nm.group(1) == "hidden":
                hidden = nm.group(2) == "true"
            else:
                named[nm.group(1)] = float(nm.group(2).rstrip("fF"))
        elif p in ("true", "false"):
            hidden = p == "true"
        else:
            nums.append(float(p.rstrip("fF")))
    if len(nums) == 1:
        raise ValueError(args)
    ri, rf, vf = (nums + [0.0, 1.0, 0.0][len(nums):])[:3] if nums else (0.0, 1.0, 0.0)
    return dict(name=name, index=idx, ri=named.get("ri", ri), rf=named.get("rf", rf),
                vf=named.get("vf", vf), hidden=hidden)


def boards(hw, func):
    start = next(i for i, l in enumerate(hw) if f"private static void {func}(" in l)
    end = next(i for i in range(start + 1, len(hw)) if re.match(r"    private static void ", hw[i]))
    out, manuf, labels, volts, wrong, open_block = [], None, [], [], [], False
    for i in range(start, end):
        line = hw[i]
        m = re.match(r"\s*case Manufacturer\.(\w+)\s*:", line)
        if m:
            manuf, labels, volts, wrong, open_block = m.group(1), [], [], [], False
            continue
        m = re.match(r"\s*case Model\.(\w+)\s*:(.*)$", line)
        if m:
            if volts:
                raise ValueError(f"line {i + 1}: case label after statements")
            open_block = True
            labels.append((m.group(1), m.group(2).split("//", 1)[1].strip() if "//" in m.group(2) else "", i + 1))
            continue
        if re.match(r"\s*default\s*:", line):
            labels, volts, wrong, open_block = [], [], [], False
            continue
        if line.strip().startswith("//"):
            # a rail LibreHardwareMonitor marks wrong and comments out: it stays
            # out of the table, but the marker is accounted for in main()
            if open_block and "This is wrong" in line and "new Voltage(" in line:
                wrong.append((parse_voltage(line.split("new Voltage(", 1)[1].rsplit("));", 1)[0])["index"], i + 1))
            continue
        if "v.Add(new Voltage(" in line and open_block:
            context = " ".join(hw[max(start, i - 4):i])
            if "index != 0" in context or "second SIO" in context:
                continue
            v = parse_voltage(line.split("new Voltage(", 1)[1].rsplit("));", 1)[0])
            volts.append(v)
            if "This is wrong" in line:
                wrong.append((v["index"], i + 1))
            continue
        if re.match(r"\s*break;", line) and open_block:
            for model, comment, line_no in labels:
                # Models can share one case block and its volts dicts (the
                # X670E HERO and GENE do): fix and name each model's copy,
                # so one model's change never leaks into the other's.
                vols = [dict(v) for v in volts]
                fix = FIXES.get((manuf, model))
                if fix:
                    missing = [i for i in fix if not any(v["index"] == i for v in vols)]
                    if missing:
                        raise ValueError(f"line {line_no}: FIXES for {manuf}/{model} do not apply: inputs {missing}")
                    for v in vols:
                        if v["index"] in fix:
                            v["ri"], v["rf"] = fix[v["index"]]
                named = NAMES.get((manuf, model))
                if named:
                    missing = [i for i in named if not any(v["index"] == i for v in vols)]
                    if missing:
                        raise ValueError(f"line {line_no}: NAMES for {manuf}/{model} do not apply: inputs {missing}")
                    for v in vols:
                        if v["index"] in named:
                            name, ri, rf = named[v["index"]]
                            v["name"], v["ri"], v["rf"] = name, ri, rf
                            v["hidden"] = False
                out.append(dict(manufacturer=manuf, model=model, comment=comment,
                                volts=[v for v in vols if not v["hidden"]], wrong=wrong,
                                line=line_no))
            labels, volts, wrong, open_block = [], [], [], False
    return out


def swift_string(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def num(x):
    return repr(float(x)).rstrip("0").rstrip(".") if float(x) != int(x) else str(int(x))


def chip_of(comment):
    m = re.search(r"(IT8\d{3}E?|NCT\d{4}[A-Z]*(-[A-Z])?)", comment.upper())
    return m.group(1) if m else ""


def main():
    src, commit = sys.argv[1], sys.argv[2]
    hw = open(f"{src}/SuperIOHardware.cs", encoding="utf-8").read().splitlines()
    ident = open(f"{src}/Identification.cs", encoding="utf-8").read().splitlines()
    names = model_names(ident)
    rows = []
    for func, family in FAMILY.items():
        for b in boards(hw, func):
            chip = chip_of(b["comment"])
            if not AMD_MODEL.search(b["model"]) or not b["volts"]:
                continue
            if any(chip.startswith(u) for u in UNSUPPORTED_CHIPS):
                continue
            smbios = names.get(b["model"])
            if not smbios:
                raise SystemExit(f"no SMBIOS name for Model.{b['model']}")
            rows.append((b["manufacturer"], smbios, family, chip, b, func))
    rows.sort(key=lambda r: (r[0].lower(), r[1][0][1].lower()))

    # every "This is wrong" marker in the table, and how it is accounted for:
    # a FIXES entry overrode the divider, a KNOWN entry leaves the rail as
    # LibreHardwareMonitor has it, neither is printed as a warning and recorded
    # with no account, so the test fails until someone accounts for it
    wrong_rows = []
    for manuf, smbios, family, chip, b, func in rows:
        fix = FIXES.get((b["manufacturer"], b["model"]))
        known = KNOWN.get((b["manufacturer"], b["model"]))
        for idx, line_no in b["wrong"]:
            if fix and idx in fix:
                account = "fixed"
            elif known and idx in known:
                account = f"known: {known[idx]}"
            else:
                account = ""
                print(f"warning: line {line_no}: {b['manufacturer']}/{b['model']} input {idx} carries a "
                      f"'This is wrong' marker with no FIXES or KNOWN entry", file=sys.stderr)
            wrong_rows.append((f"{b['manufacturer']}/{b['model']}", idx, account))
    wrong_rows.sort()

    print("// SPDX-License-Identifier: GPL-3.0-or-later")
    print("// Copyright (C) 2026 RyzenStatus")
    print("//")
    print("// Generated by Tools/board-voltages.py. Do not edit by hand: change the")
    print("// script and run it again.")
    print("//")
    print("// Data only, no code, from:")
    print(f"// - LibreHardwareMonitor (MPL-2.0) at commit {commit},")
    print("//   LibreHardwareMonitorLib/Hardware/Motherboard/SuperIOHardware.cs and")
    print("//   Identification.cs;")
    print("// - lm-sensors (GPL-2.0) configs/, for the boards marked so.")
    print("")
    print("extension BoardVoltageProfile {")
    print(f"    static let lhmCommit = {swift_string(commit)}")
    print("")
    print("    static let table: [BoardVoltageProfile] = [")
    seen = set()
    for manuf, smbios, family, chip, b, func in rows:
        pid = f"{manuf}/{b['model']}"
        if pid in seen:
            continue
        seen.add(pid)
        name_list = ", ".join(f".{k}({swift_string(v)})" for k, v in smbios)
        print(f"        BoardVoltageProfile(")
        print(f"            id: {swift_string(pid)}, vendor: {swift_string(manuf)}, model: {swift_string(smbios[0][1])},")
        print(f"            names: [{name_list}],")
        print(f"            family: .{family}, chip: {swift_string(chip)},")
        print(f"            source: {swift_string(f'LibreHardwareMonitor SuperIOHardware.cs {func}, case Model.{b['model']} (line {b['line']})')},")
        print("            rails: [")
        for v in b["volts"]:
            extra = ""
            if v["ri"] != 0 or v["rf"] != 1:
                extra += f", ri: {num(v['ri'])}, rf: {num(v['rf'])}"
            if v["vf"] != 0:
                extra += f", vf: {num(v['vf'])}"
            print(f"                .lhm({swift_string(v['name'])}, input: {v['index']}{extra}),")
        print("            ]),")
    for manuf, model, smbios, family, chip, source, rails in HAND_BOARDS:
        pid = f"{manuf}/{model}"
        name_list = ", ".join(f".{n[0]}({swift_string(n[1])})" if isinstance(n, tuple)
                              else f".equals({swift_string(n)})" for n in smbios)
        print(f"        BoardVoltageProfile(")
        print(f"            id: {swift_string(pid)}, vendor: {swift_string(manuf)}, model: {swift_string(model)},")
        print(f"            names: [{name_list}],")
        print(f"            family: .{family}, chip: {swift_string(chip)},")
        print(f"            source: {swift_string(source)},")
        print("            rails: [")
        for idx, name, factor in rails:
            print(f"                .linux({swift_string(name)}, input: {idx}, factor: {num(factor)}),")
        print("            ]),")
    print("    ]")
    print("")
    print("    /// Every \"// This is wrong\" marker LibreHardwareMonitor leaves on a rail, by")
    print("    /// board and input, and how the script accounts for it: fixed (a FIXES entry")
    print("    /// overrode the divider) or known (a KNOWN entry leaves the rail as")
    print("    /// LibreHardwareMonitor has it, reason attached). An empty account fails the test.")
    print("    static let thisIsWrong: [(board: String, input: Int, account: String)] = [")
    for board_id, idx, account in wrong_rows:
        print(f"        ({swift_string(board_id)}, {idx}, {swift_string(account)}),")
    print("    ]")
    print("}")
    print(f"{len(seen) + len(HAND_BOARDS)} boards", file=sys.stderr)


if __name__ == "__main__":
    main()

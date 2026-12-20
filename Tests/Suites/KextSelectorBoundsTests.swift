// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The user client range-checks scalar inputs before narrowing them. A
/// truncating cast would turn an out-of-range value into a valid one: fan
/// 2^32 into fan 0, duty 256 into 0 (a stopped fan), core 256 into core 0,
/// offset 200 into -56. The kext cannot run here, so these check its source.
enum KextSelectorBoundsTests {
    static func run(_ suite: TestSuite) {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let path = root.appendingPathComponent(
            "SMCAMDProcessor_Source/AMDRyzenCPUPowerManagement/AMDRyzenCPUPMUserClient.cpp")
        guard let uc = try? String(contentsOf: path, encoding: .utf8) else {
            suite.expect(false, "user client source readable")
            return
        }

        func body(of selector: Int) -> String {
            guard let start = uc.range(of: "        case \(selector): {") else { return "" }
            let rest = uc[start.upperBound...]
            let end = rest.range(of: "\n        case ")?.lowerBound ?? rest.endIndex
            return String(rest[..<end])
        }
        func before(_ check: String, _ cast: String, in text: String) -> Bool {
            guard let c = text.range(of: check), let n = text.range(of: cast) else { return false }
            return c.lowerBound < n.lowerBound
        }

        let fan = body(of: 95)
        suite.expect(before("arguments->scalarInput[0] >= AMDRyzenCPUPowerManagement::kMAX_FANS || arguments->scalarInput[1] > 0xFF",
                            "uint8_t pwm = (uint8_t)arguments->scalarInput[1];", in: fan),
                     "selector 95 rejects a fan past kMAX_FANS and a duty above 255 before narrowing")

        let autoFan = body(of: 96)
        suite.expect(before("arguments->scalarInput[0] >= AMDRyzenCPUPowerManagement::kMAX_FANS",
                            "int fanSel = (int)arguments->scalarInput[0];", in: autoFan),
                     "selector 96 rejects a fan past kMAX_FANS before narrowing")

        let co = body(of: 111)
        suite.expect(co.contains("const int64_t offsetIn = (int64_t)arguments->scalarInput[1];")
                         && co.contains("offsetIn < -30 || offsetIn > 30")
                         && co.contains("arguments->scalarInput[0] >= provider->totalNumberOfPhysicalCores")
                         && before("return kIOReturnBadArgument;", "uint8_t core = (uint8_t)arguments->scalarInput[0];", in: co),
                     "selector 111 rejects a core past the core count and an offset outside -30..+30 before narrowing")

        let load = body(of: 6)
        suite.expect(load.contains("if (numPhyCores > CPUInfo::MaxCpus) numPhyCores = CPUInfo::MaxCpus;")
                         && !load.contains("provider->totalNumberOfPhysicalCores) * sizeof(float)"),
                     "selector 6 caps the core count at MaxCpus like selectors 2 and 4")
    }
}

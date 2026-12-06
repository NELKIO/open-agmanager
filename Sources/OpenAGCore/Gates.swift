import Foundation

public struct BinaryPatchOp: Sendable {
    public let offset: Int
    public let bytes: [UInt8]
    public let gateName: String

    public init(offset: Int, bytes: [UInt8], gateName: String) {
        self.offset = offset
        self.bytes = bytes
        self.gateName = gateName
    }
}

public enum BinaryGateMatchKind: Equatable, Sendable {
    case patched([Int])
    case unpatched([Int])
}

public struct BinaryGateResult: Equatable, Sendable {
    public let gateName: String
    public let kind: BinaryGateMatchKind
    public let fixBytes: [UInt8]

    public init(gateName: String, kind: BinaryGateMatchKind, fixBytes: [UInt8]) {
        self.gateName = gateName
        self.kind = kind
        self.fixBytes = fixBytes
    }
}

public struct BinaryGate: Sendable {
    public let name: String
    public let patchOffset: Int
    public let fixBytes: [UInt8]
    public let requireUnique: Bool
    public let findUnpatched: @Sendable (Data) -> [Int]
    public let findPatched: @Sendable (Data) -> [Int]

    public func evaluate(in data: Data) -> BinaryGateResult? {
        // Check unpatched sites first so partially patched multi-site/universal binaries are not misreported as fully patched.
        let unpatchedStarts = findUnpatched(data)
        if !unpatchedStarts.isEmpty {
            if requireUnique && unpatchedStarts.count > 1 {
                return nil
            }
            return BinaryGateResult(
                gateName: name,
                kind: .unpatched(unpatchedStarts.map { $0 + patchOffset }),
                fixBytes: fixBytes
            )
        }
        let patchedStarts = findPatched(data)
        if !patchedStarts.isEmpty {
            return BinaryGateResult(
                gateName: name,
                kind: .patched(patchedStarts.map { $0 + patchOffset }),
                fixBytes: fixBytes
            )
        }
        return nil
    }
}

public enum Gates {
    // MARK: - CLI (agy) Gates

    public static let cliX64 = BinaryGate(
        name: "eligibility screen off (x64)",
        patchOffset: 9,
        fixBytes: [0x48, 0x85, 0xC0, 0x90],
        requireUnique: false,
        findUnpatched: { data in
            BinaryScanner.findMatches(in: data, anchor: [0x80, 0x78, 0x08, 0x00], anchorOffset: 9, patternLength: 19) { b, s in
                b[s] == 0x48 && b[s+1] == 0x85 && b[s+2] == 0xC0 &&
                b[s+3] == 0x0F && b[s+4] == 0x84 &&
                b[s+13] == 0x0F && b[s+14] == 0x85
            }
        },
        findPatched: { data in
            BinaryScanner.findMatches(in: data, anchor: [0x48, 0x85, 0xC0, 0x90], anchorOffset: 9, patternLength: 19) { b, s in
                b[s] == 0x48 && b[s+1] == 0x85 && b[s+2] == 0xC0 &&
                b[s+3] == 0x0F && b[s+4] == 0x84 &&
                b[s+13] == 0x0F && b[s+14] == 0x85
            }
        }
    )

    private static func matchArm64W1Tail(_ b: UnsafeBufferPointer<UInt8>, at s: Int) -> Bool {
        if s + 32 <= b.count &&
            b[s+20] == 0xE0 && b[s+21] == 0x4B && b[s+22] == 0x00 && b[s+23] == 0xF9 &&
            b[s+24] == 0xE1 && b[s+25] == 0x33 && b[s+26] == 0x00 && b[s+27] == 0xF9 &&
            b[s+28] == 0xE2 && b[s+29] == 0x43 && b[s+30] == 0x00 && b[s+31] == 0xF9 {
            return true
        }
        if s + 36 <= b.count &&
            b[s+20] == 0xE0 && b[s+21] == 0x4F && b[s+22] == 0x00 && b[s+23] == 0xF9 &&
            b[s+24] == 0xE1 && b[s+25] == 0x33 && b[s+26] == 0x00 && b[s+27] == 0xF9 &&
            b[s+28] == 0xE2 && b[s+29] == 0x47 && b[s+30] == 0x00 && b[s+31] == 0xF9 &&
            b[s+32] == 0xE3 && b[s+33] == 0x2F && b[s+34] == 0x00 && b[s+35] == 0xF9 {
            return true
        }
        return false
    }

    public static let cliArm64W1 = BinaryGate(
        name: "eligibility screen off (arm64, w1)",
        patchOffset: 8,
        fixBytes: [0x21, 0x00, 0x80, 0x52],
        requireUnique: false,
        findUnpatched: { data in
            BinaryScanner.findMatches(in: data, anchor: [0x01, 0x20, 0x40, 0x39], anchorOffset: 8, patternLength: 32) { b, s in
                b[s+3] == 0xB5 &&
                b[s+7] == 0xB4 &&
                (b[s+12] & 0x1F) == 0x01 && b[s+14] <= 0x07 && b[s+15] == 0x37 &&
                (0x94...0x97).contains(b[s+19]) &&
                matchArm64W1Tail(b, at: s)
            }
        },
        findPatched: { data in
            BinaryScanner.findMatches(in: data, anchor: [0x21, 0x00, 0x80, 0x52], anchorOffset: 8, patternLength: 32) { b, s in
                b[s+3] == 0xB5 &&
                b[s+7] == 0xB4 &&
                (b[s+12] & 0x1F) == 0x01 && b[s+14] <= 0x07 && b[s+15] == 0x37 &&
                (0x94...0x97).contains(b[s+19]) &&
                matchArm64W1Tail(b, at: s)
            }
        }
    )

    public static let cliArm64W2 = BinaryGate(
        name: "eligibility screen off (arm64, w2)",
        patchOffset: 8,
        fixBytes: [0x22, 0x00, 0x80, 0x52],
        requireUnique: false,
        findUnpatched: { data in
            BinaryScanner.findMatches(in: data, anchor: [0x02, 0x20, 0x40, 0x39], anchorOffset: 8, patternLength: 20) { b, s in
                (b[s] & 0x1F) == 0x01 && b[s+3] == 0xB5 &&
                (b[s+4] & 0x1F) == 0x00 && b[s+7] == 0xB4 &&
                (b[s+12] & 0x1F) == 0x02 && b[s+14] <= 0x07 && b[s+15] == 0x37 &&
                (0x94...0x97).contains(b[s+19])
            }
        },
        findPatched: { data in
            BinaryScanner.findMatches(in: data, anchor: [0x22, 0x00, 0x80, 0x52], anchorOffset: 8, patternLength: 20) { b, s in
                (b[s] & 0x1F) == 0x01 && b[s+3] == 0xB5 &&
                (b[s+4] & 0x1F) == 0x00 && b[s+7] == 0xB4 &&
                (b[s+12] & 0x1F) == 0x02 && b[s+14] <= 0x07 && b[s+15] == 0x37 &&
                (0x94...0x97).contains(b[s+19])
            }
        }
    )

    public static let cliArm64W4 = BinaryGate(
        name: "eligibility screen off (arm64, w4)",
        patchOffset: 4,
        fixBytes: [0x24, 0x00, 0x80, 0x52],
        requireUnique: false,
        findUnpatched: { data in
            BinaryScanner.findMatches(in: data, anchor: [0x04, 0x94, 0x44, 0xA9], anchorOffset: 12, patternLength: 16) { b, s in
                (b[s] & 0x1F) == 0x00 && b[s+3] == 0xB4 &&
                b[s+4] == 0x04 && b[s+5] == 0x20 && b[s+6] == 0x40 && b[s+7] == 0x39 &&
                (b[s+8] & 0x1F) == 0x04 && b[s+10] <= 0x07 && b[s+11] == 0x37
            }
        },
        findPatched: { data in
            BinaryScanner.findMatches(in: data, anchor: [0x04, 0x94, 0x44, 0xA9], anchorOffset: 12, patternLength: 16) { b, s in
                (b[s] & 0x1F) == 0x00 && b[s+3] == 0xB4 &&
                b[s+4] == 0x24 && b[s+5] == 0x00 && b[s+6] == 0x80 && b[s+7] == 0x52 &&
                (b[s+8] & 0x1F) == 0x04 && b[s+10] <= 0x07 && b[s+11] == 0x37
            }
        }
    )

    public static let cliGates: [BinaryGate] = [cliArm64W2, cliArm64W4, cliArm64W1, cliX64]

    // MARK: - Manager (language_server) Gates

    public static let managerX64 = BinaryGate(
        name: "hasValidAuth=true (x64)",
        patchOffset: 0,
        fixBytes: [0xC6, 0x40, 0x08, 0x01, 0x90, 0x90],
        requireUnique: true,
        findUnpatched: { data in
            BinaryScanner.findMatches(in: data, anchor: [0x80, 0x78, 0x08, 0x00], anchorOffset: 0, patternLength: 15) { b, s in
                b[s+4] == 0x74 &&
                b[s+6] == 0x48 && b[s+7] == 0x8B && b[s+9] == 0x24 &&
                b[s+11] == 0x48 && b[s+12] == 0x89 && b[s+14] == 0x60
            }
        },
        findPatched: { data in
            BinaryScanner.findMatches(in: data, anchor: [0xC6, 0x40, 0x08, 0x01], anchorOffset: 0, patternLength: 15) { b, s in
                b[s+4] == 0x90 && b[s+5] == 0x90 &&
                b[s+6] == 0x48 && b[s+7] == 0x8B && b[s+9] == 0x24 &&
                b[s+11] == 0x48 && b[s+12] == 0x89 && b[s+14] == 0x60
            }
        }
    )

    public static let managerArm64 = BinaryGate(
        name: "hasValidAuth=true (arm64)",
        patchOffset: 0,
        fixBytes: [0x23, 0x00, 0x80, 0x52, 0x03, 0x20, 0x00, 0x39],
        requireUnique: true,
        findUnpatched: { data in
            var hits: [Int] = []
            let m1 = BinaryScanner.findMatches(in: data, anchor: [0x03, 0x10, 0x06, 0xA9], anchorOffset: 12, patternLength: 16) { b, s in
                b[s] == 0x03 && b[s+1] == 0x20 && b[s+2] == 0x40 && b[s+3] == 0x39 &&
                (b[s+4] & 0x1F) == 0x03 && b[s+7] == 0x36
            }
            let m2 = BinaryScanner.findMatches(in: data, anchor: [0x03, 0x10, 0x06, 0xA9], anchorOffset: 16, patternLength: 20) { b, s in
                b[s] == 0x03 && b[s+1] == 0x20 && b[s+2] == 0x40 && b[s+3] == 0x39 &&
                (b[s+4] & 0x1F) == 0x03 && b[s+7] == 0x36
            }
            hits.append(contentsOf: m1)
            for off in m2 where !hits.contains(off) { hits.append(off) }
            return hits
        },
        findPatched: { data in
            var hits: [Int] = []
            let m1 = BinaryScanner.findMatches(in: data, anchor: [0x03, 0x10, 0x06, 0xA9], anchorOffset: 12, patternLength: 16) { b, s in
                b[s] == 0x23 && b[s+1] == 0x00 && b[s+2] == 0x80 && b[s+3] == 0x52 &&
                b[s+4] == 0x03 && b[s+5] == 0x20 && b[s+6] == 0x00 && b[s+7] == 0x39
            }
            let m2 = BinaryScanner.findMatches(in: data, anchor: [0x03, 0x10, 0x06, 0xA9], anchorOffset: 16, patternLength: 20) { b, s in
                b[s] == 0x23 && b[s+1] == 0x00 && b[s+2] == 0x80 && b[s+3] == 0x52 &&
                b[s+4] == 0x03 && b[s+5] == 0x20 && b[s+6] == 0x00 && b[s+7] == 0x39
            }
            hits.append(contentsOf: m1)
            for off in m2 where !hits.contains(off) { hits.append(off) }
            return hits
        }
    )

    public static let managerGates: [BinaryGate] = [managerArm64, managerX64]

    // MARK: - IDE (main.js) Regex

    public static let idePattern = #"(resetIsTierGCPTos\(\),)this\.[A-Za-z_$0-9]+\.isGoogleInternal"#
    public static let ideDone = "resetIsTierGCPTos(),true"
}

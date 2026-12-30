import Foundation
import Darwin

/// Fast SIMD-backed binary pattern scanner using Darwin `memmem` on fixed anchor bytes.
public enum BinaryScanner {
    /// Finds all offsets where `anchor` occurs in `data` and `verify(buffer, matchStart)` returns true.
    public static func findMatches(
        in data: Data,
        anchor: [UInt8],
        anchorOffset: Int,
        patternLength: Int,
        verify: (UnsafeBufferPointer<UInt8>, Int) -> Bool
    ) -> [Int] {
        guard !anchor.isEmpty,
              anchorOffset >= 0,
              patternLength >= anchor.count,
              anchorOffset <= patternLength - anchor.count,
              data.count >= patternLength else {
            return []
        }
        var results: [Int] = []

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            let total = rawBuf.count
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            var searchPos = anchorOffset

            anchor.withUnsafeBytes { anchorRaw in
                guard let anchorPtr = anchorRaw.baseAddress else { return }
                let anchorLen = anchorRaw.count

                while searchPos <= total - anchorLen {
                    let remaining = total - searchPos
                    guard let found = memmem(base.advanced(by: searchPos), remaining, anchorPtr, anchorLen) else {
                        break
                    }
                    let foundOffset = base.distance(to: found)
                    let start = foundOffset - anchorOffset
                    if start >= 0 && start <= total - patternLength {
                        if verify(bytes, start) {
                            results.append(start)
                        }
                    }
                    searchPos = foundOffset + 1
                }
            }
        }
        return results
    }
}

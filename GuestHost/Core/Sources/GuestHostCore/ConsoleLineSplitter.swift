// SPDX-License-Identifier: GPL-2.0-or-later

/// Frames console chunks for the caller's own marker parser. A line ends
/// at either CR or LF. Overlong lines are discarded through the next delimiter.
public struct ConsoleLineSplitter: Sendable {
    public static let maximumLineBytes = 4096

    private var pending: [UInt8] = []
    private var discarding = false

    public init() {}

    /// CR and LF are single UTF-8 bytes that cannot occur inside any other
    /// scalar. Keep only a line spanning chunks in the bounded scratch buffer.
    public mutating func feed(_ text: String, onLine: (String) -> Void) {
        var chunk = text
        chunk.withUTF8 { bytes in
            var start = 0
            for index in bytes.indices where bytes[index] == 0x0a || bytes[index] == 0x0d {
                if !discarding, index - start <= Self.maximumLineBytes - pending.count {
                    if pending.isEmpty {
                        onLine(String(decoding: bytes[start..<index], as: UTF8.self))
                    } else {
                        pending.append(contentsOf: bytes[start..<index])
                        onLine(String(decoding: pending, as: UTF8.self))
                    }
                }
                reset()
                start = index + 1
            }
            guard !discarding, start < bytes.count else { return }
            if bytes.count - start <= Self.maximumLineBytes - pending.count {
                pending.append(contentsOf: bytes[start...])
            } else {
                pending.removeAll(keepingCapacity: true)
                discarding = true
            }
        }
    }

    /// Drops an unfinished line at a guest restart.
    public mutating func reset() {
        pending.removeAll(keepingCapacity: true)
        discarding = false
    }
}

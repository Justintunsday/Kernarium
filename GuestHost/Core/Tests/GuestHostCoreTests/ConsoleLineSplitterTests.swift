// SPDX-License-Identifier: GPL-2.0-or-later

import GuestHostCore
import Testing

struct ConsoleLineSplitterTests {
    @Test func chunksAndBothDelimitersKeepTheLinesInOrder() {
        var lines = ConsoleLineSplitter()
        var found: [String] = []
        lines.feed("gam") { found.append($0) }
        #expect(found.isEmpty)
        lines.feed("e disk ready\r\nSteam") { found.append($0) }
        #expect(found == ["game disk ready", ""])
        lines.feed(" ready\n") { found.append($0) }
        #expect(found == ["game disk ready", "", "Steam ready"])
    }

    @Test func anOverlongLineIsDroppedWithoutLosingTheNext() {
        var lines = ConsoleLineSplitter()
        let whole = String(repeating: "é", count: ConsoleLineSplitter.maximumLineBytes / 2)
        var found: [String] = []
        lines.feed(whole + "\n") { found.append($0) }
        #expect(found == [whole])
        lines.feed(whole + "x\nSteam ready\n") { found.append($0) }
        #expect(found == [whole, "Steam ready"])
    }

    @Test func aSplitMultibyteLineMayFillTheLastByteButNotExceedIt() {
        var lines = ConsoleLineSplitter()
        let head = String(repeating: "A", count: ConsoleLineSplitter.maximumLineBytes - 4)
        var found: [String] = []
        for chunk in [head, "🙂\r", "\n", head, "🙂", "a", "lost\rOK", "\n"] {
            lines.feed(chunk) { found.append($0) }
        }
        #expect(found == [head + "🙂", "", "OK"])
        lines.feed(head + "🙂x") { found.append($0) }
        lines.reset()
        lines.feed("ready\n") { found.append($0) }
        #expect(found.last == "ready")
    }

    @Test func aRestartDropsTheUnfinishedLine() {
        var lines = ConsoleLineSplitter()
        var found: [String] = []
        lines.feed("old") { found.append($0) }
        lines.reset()
        lines.feed("new\n") { found.append($0) }
        #expect(found == ["new"])
    }
}

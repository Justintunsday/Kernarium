// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

/// The clipboard wire against the golden frames in
/// `tests/unit/andarium/fixtures/clipboard-golden-frames.txt`, which the
/// guest's builder reads too: what every frame means, that it encodes back to
/// the same bytes, every way a frame can break the format, the limits, and the
/// reader that turns a byte stream into frames.
struct ClipboardProtocolTests {
    private typealias Kind = ClipboardFrame.Kind

    private static let kindNames: [String: Kind] = [
        "HELLO_H": .helloH, "SET": .set, "MARK": .mark, "HELLO_G": .helloG, "STATE": .state, "CLIP": .clip,
        "NOTICE": .notice, "ACK": .ack, "MARK_ECHO": .markEcho,
    ]

    private static let flagNames: [String: ClipboardFrame.Flags] = [
        "sensitive": .sensitive, "has-html": .hasHTML, "applied": .applied, "reconcile": .reconcile,
        "based": .based, "deferred": .deferred, "release": .release,
    ]

    /// The frame an `expect` line describes.
    private func expectedFrame(_ frame: ClipboardFixture.Frame) throws -> ClipboardFrame {
        let fields = frame.expected
        let kind = try #require(Self.kindNames[frame.kindName])
        var flags: ClipboardFrame.Flags = []
        if fields["flags"] != "-" {
            for name in try #require(fields["flags"]).split(separator: ",") {
                flags.insert(try #require(Self.flagNames[String(name)]))
            }
        }
        func number(_ key: String) throws -> UInt64 {
            let text = try #require(fields[key])
            return try #require(UInt64(text))
        }
        func text(_ hex: String) throws -> String {
            try #require(String(validating: ClipboardFixture.hex(hex), as: UTF8.self))
        }
        var body: ClipboardFrame.Body?
        if kind.hasBody {
            body = ClipboardFrame.Body(
                plain: try text(try #require(fields["plain"])),
                html: fields["html"] == "-" ? nil : try text(try #require(fields["html"])))
        }
        let reasonValue = UInt8(try number("reason"))
        let elig = try #require(ClipboardFrame.Eligibility(rawValue: UInt8(try number("elig"))))
        let clip = try #require(ClipboardFrame.ClipState(rawValue: UInt8(try number("clip"))))
        let reason = ClipboardFrame.Reason(rawValue: reasonValue)
        #expect(reason != nil || reasonValue == 0)
        return ClipboardFrame(
            kind: kind, flags: flags, epoch: try number("epoch"), session: try number("session"),
            id: try number("id"), ref: try number("ref"), elig: elig, clip: clip, reason: reason, body: body)
    }

    // MARK: The fixture's numbers

    @Test func theFixturesConstantsAreTheCodecs() throws {
        let file = try ClipboardFixture.read()
        #expect(file.constants["port"] == Int(ClipboardProtocol.port))
        #expect(file.constants["version"] == Int(ClipboardProtocol.version))
        #expect(file.constants["header-bytes"] == ClipboardProtocol.headerSize)
        #expect(file.constants["min-length"] == ClipboardProtocol.minimumLength)
        #expect(file.constants["max-length"] == ClipboardProtocol.maximumLength)
        #expect(file.constants["max-body-bytes"] == ClipboardProtocol.maximumBodyBytes)
        #expect(file.constants["max-utf16"] == ClipboardProtocol.maximumUTF16)
        // 131,072 code units of 3 bytes each, the length field's 4 bytes, the header and the plain-text length.
        #expect(ClipboardProtocol.maximumBodyBytes == 3 * ClipboardProtocol.maximumUTF16)
        #expect(ClipboardProtocol.maximumLength == 40 + 4 + 393_216)
        #expect(ClipboardProtocol.port == 5562)
    }

    @Test func theFixturesKindsAreTheCodecs() throws {
        let file = try ClipboardFixture.read()
        #expect(file.kinds.count == Kind.allCases.count)
        for line in file.kinds {
            let kind = try #require(Self.kindNames[line.name], "kind \(line.name)")
            #expect(Int(kind.rawValue) == line.code, "kind \(line.name)")
            #expect(line.direction == (kind.direction == .toGuest ? "host-to-guest" : "guest-to-host"), "kind \(line.name)")
            #expect(line.hasBody == kind.hasBody, "kind \(line.name)")
            let flags = Set(Self.flagNames.filter { kind.validFlags.contains($0.value) }.keys)
            #expect(line.flags == flags, "kind \(line.name)")
        }
    }

    // MARK: Golden frames

    @Test func everyGoldenFrameIsReadAsItsExpectLine() throws {
        let file = try ClipboardFixture.read()
        #expect(file.frames.count >= 20)
        for frame in file.frames {
            let expected = try expectedFrame(frame)
            let decoded = try ClipboardProtocol.decode(frame.bytes, direction: expected.kind.direction)
            #expect(decoded == expected, "frame \(frame.name)")
        }
    }

    @Test func everyGoldenFrameEncodesBackToItsBytes() throws {
        for frame in try ClipboardFixture.read().frames {
            #expect(try expectedFrame(frame).encoded() == frame.bytes, "frame \(frame.name)")
        }
    }

    @Test func everyKindHasAGoldenFrame() throws {
        let kinds = Set(try ClipboardFixture.read().frames.map { try expectedFrame($0).kind })
        #expect(kinds == Set(Kind.allCases))
    }

    @Test func everyRejectedFrameIsRefusedForItsReason() throws {
        let file = try ClipboardFixture.read()
        #expect(file.rejects.count >= 40)
        for reject in file.rejects {
            let direction: ClipboardProtocol.Direction = reject.by == "host" ? .toHost : .toGuest
            do {
                _ = try ClipboardProtocol.decode(reject.bytes, direction: direction)
                Issue.record("\(reject.name) was accepted")
            } catch {
                #expect(error.fixtureName == reject.reason, "reject \(reject.name): \(error)")
            }
        }
    }

    @Test func everyReasonOfTheFixtureIsExercised() throws {
        let reasons = Set(try ClipboardFixture.read().rejects.map(\.reason))
        #expect(reasons == [
            "length", "version", "kind", "flags", "reserved", "elig", "clip", "reason", "identity", "body", "utf8",
            "html-without-text",
        ])
    }

    @Test func aFrameIsNotReadInTheOtherDirection() throws {
        for frame in try ClipboardFixture.read().frames {
            let kind = try expectedFrame(frame).kind
            let other: ClipboardProtocol.Direction = kind.direction == .toGuest ? .toHost : .toGuest
            #expect(throws: ClipboardProtocol.Failure.kind, "frame \(frame.name)") {
                try ClipboardProtocol.decode(frame.bytes, direction: other)
            }
        }
    }

    // MARK: The header, byte by byte

    @Test func theHeaderIsFortyFourBytesAtTheFixedOffsets() throws {
        let bytes = try ClipboardFrame.ack(
            epoch: 0x0807_0605_0403_0201, session: 0x1817_1615_1413_1211, seq: 0x2827_2625_2423_2221,
            answering: 0x3837_3635_3433_3231, reason: .newer, clip: .other
        ).encoded()
        #expect(bytes == [
            0x28, 0x00, 0x00, 0x00, 0x01, 0x15, 0x00, 0x00,
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18,
            0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28,
            0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38,
            0x00, 0x02, 0x09, 0x00,
        ])
        #expect(bytes.count == ClipboardProtocol.headerSize)
    }

    @Test func theFlagsAreTheBitsTheDesignNames() {
        #expect(ClipboardFrame.Flags.sensitive.rawValue == 1)
        #expect(ClipboardFrame.Flags.hasHTML.rawValue == 2)
        #expect(ClipboardFrame.Flags.applied.rawValue == 4)
        #expect(ClipboardFrame.Flags.reconcile.rawValue == 8)
        #expect(ClipboardFrame.Flags.based.rawValue == 16)
        #expect(ClipboardFrame.Flags.deferred.rawValue == 32)
        #expect(ClipboardFrame.Flags.release.rawValue == 64)
    }

    @Test func aBodyIsTheLengthThePlainTextAndTheHTMLToTheEnd() throws {
        let bytes = try ClipboardFrame.set(
            epoch: 1, session: 2, id: 3, body: .init(plain: "ab", html: "<i>")).encoded()
        #expect(Array(bytes[44...]) == [2, 0, 0, 0, 0x61, 0x62, 0x3c, 0x69, 0x3e])
        #expect(Array(bytes[0..<4]) == [UInt8(40 + 9), 0, 0, 0])
    }

    // MARK: Encoding refuses what no end may send

    @Test func aFrameNoEndMaySendIsNotEncoded() {
        func refused(_ frame: ClipboardFrame, _ failure: ClipboardProtocol.Failure, _ comment: Comment) {
            #expect(throws: failure, comment) { try frame.encoded() }
        }
        let body = ClipboardFrame.Body(plain: "x")
        refused(ClipboardFrame(kind: .mark, flags: .sensitive, epoch: 1, session: 1, id: 1), .flags, "a flag the kind lacks")
        refused(ClipboardFrame(kind: .mark, epoch: 0, session: 1, id: 1), .identity, "epoch 0")
        refused(ClipboardFrame(kind: .mark, epoch: 1, session: 0, id: 1), .identity, "session 0")
        refused(ClipboardFrame(kind: .mark, epoch: 1, session: 1, id: 1, elig: .locked), .elig, "a host frame's elig")
        refused(ClipboardFrame(kind: .mark, epoch: 1, session: 1, id: 1, clip: .text), .clip, "a host frame's clip")
        refused(ClipboardFrame(kind: .mark, epoch: 1, session: 1, id: 1, reason: .cleared), .reason, "a reason on a MARK")
        refused(ClipboardFrame(kind: .notice, epoch: 1, session: 1, id: 1), .reason, "a NOTICE without a reason")
        refused(ClipboardFrame(kind: .notice, epoch: 1, session: 1, id: 1, reason: .newer), .reason, "a NOTICE that is newer")
        refused(ClipboardFrame(kind: .ack, epoch: 1, session: 1, id: 1, ref: 1), .reason, "a refused ACK without a reason")
        refused(ClipboardFrame(kind: .ack, flags: .applied, epoch: 1, session: 1, id: 1, ref: 1, reason: .locked), .reason, "an applied ACK with a reason")
        refused(ClipboardFrame(kind: .set, epoch: 1, session: 1, id: 1), .body, "a SET without a body")
        refused(ClipboardFrame(kind: .mark, epoch: 1, session: 1, id: 1, body: body), .body, "a body on a MARK")
        refused(ClipboardFrame(kind: .set, flags: .hasHTML, epoch: 1, session: 1, id: 1, body: body), .flags, "has-HTML with no HTML")
        refused(ClipboardFrame(kind: .set, epoch: 1, session: 1, id: 1, body: .init(plain: "x", html: "h")), .flags, "HTML without has-HTML")
        refused(.set(epoch: 1, session: 1, id: 1, body: .init(plain: "", html: "<b>")), .htmlWithoutText, "HTML with no plain text")
    }

    // MARK: Round trips

    private struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 11
        }
        mutating func pick<T>(_ values: [T]) -> T { values[Int(next() % UInt64(values.count))] }
        mutating func nonZero() -> UInt64 { next() % 3 == 0 ? UInt64.max - next() % 4 : max(1, next()) }
        mutating func text() -> String {
            let alphabet: [String] = ["a", "Z", " ", "\n", "é", "€", "日", "🙂", "<b>", "\u{0}", "\u{10FFFF}", "\u{FFFD}"]
            return (0..<Int(next() % 12)).map { _ in pick(alphabet) }.joined()
        }
    }

    private func randomFrame(_ random: inout Generator) -> ClipboardFrame {
        let epoch = random.nonZero()
        let session = random.nonZero()
        let id = random.next() % 5 == 0 ? UInt64.max : random.next()
        let ref = random.next() % 5 == 0 ? UInt64.max : random.next()
        let elig = random.pick([ClipboardFrame.Eligibility.eligible, .locked, .setup, .switching, .ineligible])
        let clip = random.pick([ClipboardFrame.ClipState.empty, .text, .other])
        func body() -> ClipboardFrame.Body {
            let plain = random.text()
            return .init(plain: plain, html: plain.isEmpty || random.next() % 2 == 0 ? nil : random.text())
        }
        switch random.pick(Kind.allCases) {
        case .helloH: return .helloH(epoch: epoch, session: session)
        case .set:
            return .set(epoch: epoch, session: session, id: id, body: body(), basedOn: random.next() % 2 == 0 ? ref : nil)
        case .mark: return .mark(epoch: epoch, session: session, n: id)
        case .helloG: return .helloG(epoch: epoch, session: session, seq: id, eligGen: ref, elig: elig, clip: clip)
        case .state: return .state(epoch: epoch, session: session, seq: id, eligGen: ref, elig: elig, clip: clip)
        case .clip:
            var flags: ClipboardFrame.Flags = []
            for flag in [ClipboardFrame.Flags.sensitive, .reconcile, .release] where random.next() % 2 == 0 { flags.insert(flag) }
            return .clip(epoch: epoch, session: session, seq: id, body: body(), flags: flags)
        case .notice:
            var flags: ClipboardFrame.Flags = []
            for flag in [ClipboardFrame.Flags.reconcile, .deferred] where random.next() % 2 == 0 { flags.insert(flag) }
            let reason = random.pick([ClipboardFrame.Reason.cleared, .notText, .tooLarge, .locked, .setup, .switching, .ineligible, .bridge])
            return .notice(epoch: epoch, session: session, seq: id, reason: reason, clip: clip, flags: flags)
        case .ack:
            let reason = random.pick([nil, .cleared, .tooLarge, .locked, .setup, .switching, .ineligible, .newer] as [ClipboardFrame.Reason?])
            return .ack(epoch: epoch, session: session, seq: id, answering: ref, reason: reason, clip: clip)
        case .markEcho: return .markEcho(epoch: epoch, session: session, seq: id, n: ref)
        }
    }

    @Test func anyFrameDecodesToItselfAndEncodesToTheSameBytes() throws {
        var random = Generator(state: 0x0c11_b0a4_d5eb)
        var kinds = Set<Kind>()
        for index in 0..<4000 {
            let frame = randomFrame(&random)
            kinds.insert(frame.kind)
            let bytes = try frame.encoded()
            #expect(Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16 | Int(bytes[3]) << 24 == bytes.count - 4)
            let decoded = try ClipboardProtocol.decode(bytes, direction: frame.kind.direction)
            #expect(decoded == frame, "frame \(index)")
            #expect(try decoded.encoded() == bytes, "frame \(index)")
        }
        #expect(kinds == Set(Kind.allCases))
    }

    @Test func aByteChangedAnywhereInAFrameIsReadOrRefusedNeverMisread() throws {
        for frame in try ClipboardFixture.read().frames {
            let kind = try expectedFrame(frame).kind
            for offset in 0..<frame.bytes.count {
                for value in [0x00, 0x01, 0x7f, 0x80, 0xc0, 0xed, 0xff] as [UInt8] where frame.bytes[offset] != value {
                    var bytes = frame.bytes
                    bytes[offset] = value
                    // Either a frame whose own bytes it re-encodes to (the change was a legal one) or a refusal.
                    if let decoded = try? ClipboardProtocol.decode(bytes, direction: kind.direction) {
                        #expect(try decoded.encoded() == bytes, "frame \(frame.name) byte \(offset) = \(value)")
                    }
                }
            }
        }
    }

    @Test func aFrameCutShortOrLengthenedIsRefused() throws {
        for frame in try ClipboardFixture.read().frames {
            let kind = try expectedFrame(frame).kind
            for count in 0..<frame.bytes.count {
                #expect(throws: ClipboardProtocol.Failure.length, "frame \(frame.name) cut at \(count)") {
                    try ClipboardProtocol.decode(frame.bytes.prefix(count), direction: kind.direction)
                }
            }
            #expect(throws: ClipboardProtocol.Failure.length, "frame \(frame.name) with a byte more") {
                try ClipboardProtocol.decode(frame.bytes + [0], direction: kind.direction)
            }
        }
    }

    // MARK: Limits

    private func sentence(_ character: String, units: Int) -> String {
        String(repeating: character, count: units)
    }

    @Test func theLargestFrameIsAcceptedAndOneByteMoreIsNot() throws {
        let plain = sentence("€", units: ClipboardProtocol.maximumUTF16)
        #expect(plain.utf8.count == ClipboardProtocol.maximumBodyBytes)
        let bytes = try ClipboardFrame.set(epoch: 1, session: 2, id: 3, body: .init(plain: plain)).encoded()
        #expect(bytes.count == 4 + ClipboardProtocol.maximumLength)
        let decoded = try ClipboardProtocol.decode(bytes, direction: .toGuest)
        #expect(decoded.body?.plain == plain && decoded.body?.withinCap == true)
        // The same size, as a CLIP the host reads.
        let clip = try ClipboardFrame.clip(epoch: 1, session: 2, seq: 3, body: .init(plain: plain)).encoded()
        #expect(try ClipboardProtocol.decode(clip, direction: .toHost).body?.plain == plain)
        // One byte more is refused by its length alone, whatever follows.
        var over = bytes
        over[0..<4] = [UInt8((ClipboardProtocol.maximumLength + 1) & 0xff), UInt8(((ClipboardProtocol.maximumLength + 1) >> 8) & 0xff),
                       UInt8(((ClipboardProtocol.maximumLength + 1) >> 16) & 0xff), 0]
        #expect(throws: ClipboardProtocol.Failure.length) { try ClipboardProtocol.decode(over, direction: .toGuest) }
        #expect(throws: ClipboardProtocol.Failure.length) { try ClipboardProtocol.parseLength(over.prefix(4)) }
        #expect(try ClipboardProtocol.parseLength(bytes.prefix(4)) == ClipboardProtocol.maximumLength)
        #expect(throws: ClipboardProtocol.Failure.length) {
            try ClipboardFrame.set(epoch: 1, session: 2, id: 3, body: .init(plain: plain + "a")).encoded()
        }
    }

    @Test func theCapCountsUTF16UnitsAcrossBothRepresentations() throws {
        // An ASCII text at the cap is accepted; one unit more is a legal SET (the guest refuses it) and an illegal CLIP.
        let atCap = ClipboardFrame.Body(plain: sentence("a", units: ClipboardProtocol.maximumUTF16))
        let over = ClipboardFrame.Body(plain: sentence("a", units: ClipboardProtocol.maximumUTF16 + 1))
        #expect(atCap.withinCap && !over.withinCap)
        let set = try ClipboardFrame.set(epoch: 1, session: 2, id: 1, body: over).encoded()
        let decodedSet = try ClipboardProtocol.decode(set, direction: .toGuest)
        #expect(decodedSet.body?.withinCap == false)
        let clip = try ClipboardFrame.clip(epoch: 1, session: 2, seq: 1, body: over).encoded()
        #expect(throws: ClipboardProtocol.Failure.cap) { try ClipboardProtocol.decode(clip, direction: .toHost) }
        let clipAtCap = try ClipboardFrame.clip(epoch: 1, session: 2, seq: 1, body: atCap).encoded()
        #expect(try ClipboardProtocol.decode(clipAtCap, direction: .toHost).body == atCap)
        // Both representations count: half and half is at the cap, one more is over.
        let half = ClipboardProtocol.maximumUTF16 / 2
        let split = ClipboardFrame.Body(plain: sentence("a", units: half), html: sentence("b", units: half))
        let splitOver = ClipboardFrame.Body(plain: sentence("a", units: half), html: sentence("b", units: half + 1))
        #expect(split.withinCap && !splitOver.withinCap)
        let splitClip = try ClipboardFrame.clip(epoch: 1, session: 2, seq: 1, body: splitOver).encoded()
        #expect(throws: ClipboardProtocol.Failure.cap) { try ClipboardProtocol.decode(splitClip, direction: .toHost) }
        // A surrogate pair is two units.
        let pairs = ClipboardFrame.Body(plain: sentence("🙂", units: ClipboardProtocol.maximumUTF16 / 2 + 1))
        #expect(pairs.utf16Count == ClipboardProtocol.maximumUTF16 + 2 && !pairs.withinCap)
    }

    // MARK: The reader

    private func goldenStream() throws -> (bytes: [UInt8], frames: [ClipboardFrame]) {
        var bytes: [UInt8] = []
        var frames: [ClipboardFrame] = []
        for frame in try ClipboardFixture.read().frames {
            let expected = try expectedFrame(frame)
            guard expected.kind.direction == .toHost else { continue }
            bytes += frame.bytes
            frames.append(expected)
        }
        return (bytes, frames)
    }

    @Test func theReaderGivesFramesWhateverThePiecesAre() throws {
        let (bytes, frames) = try goldenStream()
        #expect(frames.count >= 10)
        var random = Generator(state: 99)
        for round in 0..<40 {
            var reader = ClipboardFrameReader(direction: .toHost)
            var got: [ClipboardFrame] = []
            var offset = 0
            while offset < bytes.count {
                let piece = round == 0 ? 1 : 1 + Int(random.next() % 70)
                let end = min(bytes.count, offset + piece)
                let output = reader.feed(bytes[offset..<end])
                #expect(output.failure == nil)
                got += output.frames
                offset = end
            }
            #expect(got == frames, "round \(round)")
            #expect(reader.pendingByteCount == 0)
        }
    }

    @Test func theReaderKeepsTheFramesThatCameBeforeABadOne() throws {
        let good = try ClipboardFixture.bytes("notice-cleared")
        let bad = try #require(ClipboardFixture.read().rejects.first { $0.name == "reserved-set" }).bytes
        var reader = ClipboardFrameReader(direction: .toHost)
        let output = reader.feed(good + good + bad + good)
        #expect(output.frames.count == 2)
        #expect(output.failure == .reserved)
        #expect(reader.pendingByteCount == 0)
    }

    @Test func theReaderRefusesALengthFromItsFirstFourBytes() {
        var reader = ClipboardFrameReader(direction: .toHost)
        let output = reader.feed([0x2d, 0x00, 0x06, 0x00])
        #expect(output.failure == .length)
        #expect(reader.pendingByteCount == 0)
        var short = ClipboardFrameReader(direction: .toGuest)
        #expect(short.feed([0x27, 0x00, 0x00, 0x00]).failure == .length)
        // Three bytes of a length field are not enough to say anything.
        var pending = ClipboardFrameReader(direction: .toGuest)
        let waiting = pending.feed([0xff, 0xff, 0xff])
        #expect(waiting.failure == nil && waiting.frames.isEmpty && pending.pendingByteCount == 3)
    }

    @Test func theReaderHoldsAFrameThatHasNotAllArrived() throws {
        let bytes = try ClipboardFixture.bytes("clip-plain")
        var reader = ClipboardFrameReader(direction: .toHost)
        let first = reader.feed(bytes.dropLast())
        #expect(first.frames.isEmpty && first.failure == nil && reader.pendingByteCount == bytes.count - 1)
        let second = reader.feed(bytes.suffix(1))
        #expect(second.frames.count == 1 && reader.pendingByteCount == 0)
        reader.reset()
        #expect(reader.pendingByteCount == 0)
    }
}

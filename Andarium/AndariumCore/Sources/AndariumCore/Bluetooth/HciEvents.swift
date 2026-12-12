// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// An LE device address as the HCI carries it: the type (0 public, 1 random) and
/// six bytes, the least significant first (the order on the wire).
public struct HciAddress: Hashable, Sendable {
    public var type: UInt8
    public var bytes: [UInt8]

    public init(type: UInt8, bytes: [UInt8]) {
        self.type = type
        self.bytes = bytes.count == 6 ? bytes : Array((bytes + [UInt8](repeating: 0, count: 6)).prefix(6))
    }

    /// An address of the usual text form, "AA:BB:CC:DD:EE:FF" (the most
    /// significant byte first), or nil when it is not six hexadecimal bytes.
    public init?(type: UInt8, text: String) {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard part.count == 2, let value = UInt8(part, radix: 16) else { return nil }
            bytes.append(value)
        }
        self.init(type: type, bytes: bytes.reversed())
    }

    /// A random locally administered unicast public-type address that is never
    /// all zero, for a run whose identity does not state one.
    public static func randomLocal(using random: (Int) -> [UInt8]) -> HciAddress {
        var bytes = random(6)
        while bytes.count < 6 { bytes.append(0x5a) }
        bytes[5] = (bytes[5] & 0xfc) | 0x02
        return HciAddress(type: 0, bytes: bytes)
    }
}

/// An HCI event before it is framed.
public struct HciEvent: Equatable, Sendable {
    public var code: UInt8
    public var parameters: [UInt8]

    public init(code: UInt8, parameters: [UInt8]) {
        self.code = code
        self.parameters = parameters
    }
}

/// The event codes the controller sends.
public enum HciEventCode {
    public static let inquiryComplete: UInt8 = 0x01
    public static let connectionComplete: UInt8 = 0x03
    public static let disconnectionComplete: UInt8 = 0x05
    public static let remoteNameRequestComplete: UInt8 = 0x07
    public static let readRemoteVersionComplete: UInt8 = 0x0c
    public static let commandComplete: UInt8 = 0x0e
    public static let commandStatus: UInt8 = 0x0f
    public static let numberOfCompletedPackets: UInt8 = 0x13
    public static let leMeta: UInt8 = 0x3e

    /// The subevent codes of `leMeta`.
    public enum LE {
        public static let connectionComplete: UInt8 = 0x01
        public static let advertisingReport: UInt8 = 0x02
        public static let connectionUpdateComplete: UInt8 = 0x03
        public static let readRemoteFeaturesComplete: UInt8 = 0x04
    }
}

/// The three event masks the guest sets. A maskable event goes only while its
/// bit is set: bit n of the first mask is the event with code n + 1, and the
/// LE subevents have their own mask (bit n for subevent n + 1) behind the first
/// mask's bit 61 for the LE Meta event. Command Complete, Command Status and
/// Number Of Completed Packets are not maskable.
public struct HciEventMask: Equatable, Sendable {
    public static let defaultPrimary: UInt64 = 0x0000_1fff_ffff_ffff
    public static let defaultLE: UInt64 = 0x1f

    public var primary = HciEventMask.defaultPrimary
    public var page2: UInt64 = 0
    public var le = HciEventMask.defaultLE

    public init() {}

    public func allows(_ code: UInt8) -> Bool {
        switch code {
        case HciEventCode.commandComplete, HciEventCode.commandStatus, HciEventCode.numberOfCompletedPackets: true
        default: code >= 1 && code <= 64 && primary & (1 << UInt64(code - 1)) != 0
        }
    }

    public func allows(leSubevent code: UInt8) -> Bool {
        allows(HciEventCode.leMeta) && code >= 1 && code <= 64 && le & (1 << UInt64(code - 1)) != 0
    }
}

/// Builders of the events the controller sends. The values follow the Core
/// Specification, Volume 4 Part E, section 7.7.
public enum HciEvents {
    // MARK: Little endian fields

    static func le16(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xff), UInt8(value >> 8)] }
    static func le64(_ value: UInt64) -> [UInt8] { (0..<8).map { UInt8((value >> UInt64(8 * $0)) & 0xff) } }

    // MARK: Command results

    /// Command Complete: one command may be sent, and the opcode's return
    /// parameters (the status first).
    public static func commandComplete(opcode: UInt16, returnParameters: [UInt8]) -> HciEvent {
        HciEvent(code: HciEventCode.commandComplete, parameters: [1] + le16(opcode) + returnParameters)
    }

    public static func commandStatus(opcode: UInt16, status: UInt8) -> HciEvent {
        HciEvent(code: HciEventCode.commandStatus, parameters: [status, 1] + le16(opcode))
    }

    // MARK: Connections

    public static func disconnectionComplete(handle: UInt16, reason: UInt8) -> HciEvent {
        HciEvent(code: HciEventCode.disconnectionComplete, parameters: [0] + le16(handle) + [reason])
    }

    /// The BR/EDR connection that never happens: the page times out.
    public static func connectionComplete(status: UInt8, address: [UInt8]) -> HciEvent {
        HciEvent(code: HciEventCode.connectionComplete, parameters: [status] + le16(0) + address + [1, 0])
    }

    public static func inquiryComplete(status: UInt8) -> HciEvent {
        HciEvent(code: HciEventCode.inquiryComplete, parameters: [status])
    }

    public static func remoteNameRequestComplete(status: UInt8, address: [UInt8]) -> HciEvent {
        HciEvent(
            code: HciEventCode.remoteNameRequestComplete,
            parameters: [status] + address + [UInt8](repeating: 0, count: 248))
    }

    /// The remote version of every link: HCI 5.0, the controller's own company
    /// and subversion.
    public static func readRemoteVersionComplete(handle: UInt16) -> HciEvent {
        HciEvent(
            code: HciEventCode.readRemoteVersionComplete,
            parameters: [0] + le16(handle) + [HciController.version] + le16(HciController.company) + le16(0))
    }

    /// Number Of Completed Packets: the host reads records, so each handle is
    /// immediately followed by its count.
    public static func numberOfCompletedPackets(_ credits: [(handle: UInt16, count: Int)]) -> HciEvent {
        var parameters = [UInt8(credits.count)]
        for credit in credits { parameters += le16(credit.handle) + le16(UInt16(credit.count)) }
        return HciEvent(code: HciEventCode.numberOfCompletedPackets, parameters: parameters)
    }

    // MARK: LE meta events

    static func le(_ subevent: UInt8, _ parameters: [UInt8]) -> HciEvent {
        HciEvent(code: HciEventCode.leMeta, parameters: [subevent] + parameters)
    }

    /// LE Connection Complete: always as the central, and with the interval,
    /// latency and supervision timeout the guest asked for.
    public static func leConnectionComplete(
        status: UInt8, handle: UInt16, peer: HciAddress, interval: UInt16, latency: UInt16, timeout: UInt16
    ) -> HciEvent {
        var parameters: [UInt8] = [status]
        parameters += le16(handle)
        parameters += [0, peer.type]
        parameters += peer.bytes
        parameters += le16(interval)
        parameters += le16(latency)
        parameters += le16(timeout)
        parameters.append(0)
        return le(HciEventCode.LE.connectionComplete, parameters)
    }

    public static func leConnectionUpdateComplete(
        status: UInt8, handle: UInt16, interval: UInt16, latency: UInt16, timeout: UInt16
    ) -> HciEvent {
        var parameters: [UInt8] = [status]
        parameters += le16(handle)
        parameters += le16(interval)
        parameters += le16(latency)
        parameters += le16(timeout)
        return le(HciEventCode.LE.connectionUpdateComplete, parameters)
    }

    public static func leReadRemoteFeaturesComplete(handle: UInt16, features: UInt64) -> HciEvent {
        le(HciEventCode.LE.readRemoteFeaturesComplete, [0] + le16(handle) + le64(features))
    }

    /// One report of an LE Advertising Report event.
    public struct AdvertisingEntry: Sendable {
        public var type: UInt8
        public var address: HciAddress
        public var data: [UInt8]
        public var rssi: Int8

        public init(type: UInt8, address: HciAddress, data: [UInt8], rssi: Int8) {
            self.type = type
            self.address = address
            self.data = Array(data.prefix(31))
            self.rssi = rssi
        }
    }

    /// LE Advertising Report with the given reports, each a record of its own: the
    /// event type (0 connectable, 2 scannable, 3 non-connectable, 4 scan response),
    /// the address, the data (at most 31 bytes) and the signal strength.
    public static func leAdvertisingReports(_ entries: [AdvertisingEntry]) -> HciEvent {
        var parameters = [UInt8(entries.count)]
        for entry in entries {
            parameters += [entry.type, entry.address.type] + entry.address.bytes + [UInt8(entry.data.count)] + entry.data
                + [UInt8(bitPattern: entry.rssi)]
        }
        return le(HciEventCode.LE.advertisingReport, parameters)
    }

    /// LE Advertising Report with one report.
    public static func leAdvertisingReport(type: UInt8, address: HciAddress, data: [UInt8], rssi: Int8) -> HciEvent {
        leAdvertisingReports([AdvertisingEntry(type: type, address: address, data: data, rssi: rssi)])
    }
}

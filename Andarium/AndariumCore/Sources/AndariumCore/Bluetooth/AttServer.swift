// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What the bridge counted in a run, as numbers only: never an address, a
/// name, a key, a UUID or a value (the bug report prints these).
public struct BluetoothBridgeCounters: Equatable, Sendable {
    public var advertisementsHeard = 0
    /// AD structures the advertising data and the scan response had no room for.
    public var advertisingFieldsDropped = 0
    public var peerCollisions = 0
    public var peerEvictions = 0
    public var l2capDrops = 0
    public var signalingAnswered = 0
    public var pairingRefused = 0
    public var pairingRefusalsSuppressed = 0
    public var attRequests = 0
    public var attErrors = 0
    /// Requests dropped because the link had one in service and four queued.
    public var attRequestsDropped = 0
    public var attMalformed = 0
    /// Links ended because the guest asked for more answers than a link holds while its output was full.
    public var controlQueueOverflows = 0
    public var tableEntriesOmitted = 0
    public var valuesCut = 0
    public var notificationsSent = 0
    public var notificationsDropped = 0
    public var indicationsSent = 0
    public var indicationsDropped = 0
    /// Values of a peer for a characteristic the guest did not subscribe to.
    public var valuesUnsubscribed = 0
    public var writesWithoutResponseDropped = 0
    public var preparedWritesRefused = 0
    public var discoveryFailures = 0
    public var linksEndedByViolation = 0
    public var linksEndedByRadio = 0
    /// What the radio said that is not about anything live: an operation that is not the live one of its
    /// kind for the peer or was never issued, and an attribute of no link or of an old discovery.
    public var radioStale = 0
    /// Advertisements and values the bridge did not admit: more than it holds of such events for the call it is
    /// inside or for the posted work that has not run. State is never among them.
    public var radioEventsDropped = 0

    public init() {}
}

/// The counters, shared by the bridge and its links.
final class BridgeCounterBox {
    var value = BluetoothBridgeCounters()
}

/// The times of recent events, to tell a limit reached in a window: `note`
/// says whether `limit` events have happened within `window` of this one.
struct DropWindow {
    let limit: Int
    let window: UInt64
    private var times: [UInt64] = []

    init(limit: Int, window: UInt64) {
        self.limit = limit
        self.window = window
    }

    mutating func note(_ now: UInt64) -> Bool {
        times.append(now)
        if times.count > limit { times.removeFirst(times.count - limit) }
        return times.count == limit && now >= times[0] && now - times[0] < window
    }
}

/// What a PDU toward the guest is, for the link's queue: how it is bounded and
/// what accepting it means.
enum AttOutKind: Equatable {
    /// The response to the request in service: it ends that request when taken.
    case response
    /// A signaling or pairing answer, or a confirmation of the guest's indication.
    case control
    case notification
    /// An indication: its confirmation is waited for once it is taken.
    case indication
}

/// What an ATT server needs of the link it serves: the radio, the guest's
/// queue and the link's life.
protocol AttServerHost: AnyObject {
    func attRead(_ id: AttributeID)
    func attWrite(_ id: AttributeID, _ value: [UInt8], withResponse: Bool)
    func attSetNotify(_ id: AttributeID, _ on: Bool)
    /// Asks the radio to discover the peer; the operation it was asked under.
    func attDiscover() -> RadioOperation
    /// The discovery is over, answered or given up: what the radio says of it later is stale.
    func attDiscoveryOver()
    var attCanWriteWithoutResponse: Bool { get }
    func attMaximumWriteLength(withResponse: Bool) -> Int
    /// Queues an ATT PDU toward the guest.
    func attSend(_ pdu: [UInt8], kind: AttOutKind)
    /// The credit of a write command that waited is free.
    func attReleaseCredit()
    /// The guest broke a bound or did not answer in time: the link ends (HCI reason 0x08).
    func attDisconnect()
    /// The radio's link failed: the link ends with that error's reason.
    func attLinkEnds(_ error: RadioError)
}

/// The ATT server of one link: the guest is the client, and the server is the
/// bridge, which answers from its table and asks the radio for a value only
/// when the guest reads or writes one.
///
/// The guest's requests are served one at a time (the response must be taken
/// by the controller before the next request starts); four more wait, and the
/// ones beyond are dropped (`attQueueDropsBeforeDisconnect` in a window end the
/// link). Commands (write without response, a signed write, a notification of
/// the guest's own server) are served at once. Nothing the guest or the radio
/// sends is trusted: a PDU of the wrong length is answered "invalid PDU", a
/// value of the peer is cut to `attributeValue` and to the MTU, and a radio
/// that does not answer within `attTransaction` ends the link.
final class AttServer {
    private enum ReadPurpose: Equatable {
        case read
        case blob(offset: Int)
        case byType
    }

    private enum Step {
        case waitingForTable
        case reading(id: AttributeID, handle: UInt16, purpose: ReadPurpose)
        case writing(id: AttributeID, handle: UInt16)
        case subscribing(characteristic: AttributeID, cccd: UInt16, mode: UInt16)
        case executing(writes: [(handle: UInt16, id: AttributeID, value: [UInt8])], index: Int)
        /// The response is queued toward the guest.
        case responding
    }

    private struct Current {
        var request: [UInt8]
        var step: Step
        var deadline: UInt64?
    }

    private struct Prepared {
        var handle: UInt16
        var offset: Int
        var value: [UInt8]
    }

    private struct Indication {
        var pdu: [UInt8]
        /// When its confirmation is due, once the controller took it.
        var deadline: UInt64?
    }

    /// A Read By Type response gives the length of each item in one byte: the handle and the value must fit it.
    static let largestListedValue = 253

    private unowned let host: AttServerHost
    private let stats: BridgeCounterBox
    private let clock: () -> UInt64

    private(set) var mtu = BluetoothLimits.attMinimumMTU
    private var mtuExchanged = false
    private(set) var table: AttTable?
    /// When the radio's discovery, if one is open, is given up.
    private var discoveryDeadline: UInt64?
    /// The operation of the open discovery: an answer under any other is stale.
    private var discoveryOperation: RadioOperation?
    private var discoveryFailures = 0
    /// The peer's services changed under a table the guest has seen, and the Service Changed indication that says so
    /// has not been given yet: it is kept through a rediscovery that fails and the one that follows.
    private var announcePending = false
    /// What the radio is reading changed under it: it is read again, within the same deadline.
    private var discoverAgain = false
    private var cccd: [UInt16: UInt16] = [:]
    /// The radio subscriptions that are on, with the characteristic each is for.
    private var notifying: [AttributeID: CharacteristicKey] = [:]
    /// What the guest enabled on the characteristics of a table that was dropped, for the table that replaces it.
    private var carried: [CharacteristicKey: UInt16] = [:]

    /// A subscription the bridge itself asks of the radio after a database change: one it makes again, or one it ends,
    /// or the guest's own that a database change found under way. It holds one of the link's radio operations until the
    /// radio answers it, whatever has happened to the table since.
    private struct NotifyOperation {
        var id: AttributeID
        var on: Bool
        /// The characteristic of the table that stands, for a subscription made again.
        var key: CharacteristicKey?
        /// The configuration the guest wrote, for a subscription made again.
        var handle: UInt16
        /// A subscription the table that stands asked for: it counts on its own answer. Any other only holds its
        /// place until it answers.
        var live: Bool
    }

    private var notifyQueue: [NotifyOperation] = []
    private var notifyOut: [AttributeID: NotifyOperation] = [:]
    /// The attributes of a guest read, write or Execute Write that a rebuild retired: the radio still has the
    /// operation, and it holds its place among the link's radio operations until the radio answers under that id.
    private var retiredOut: Set<AttributeID> = []
    /// The rediscovery waits for a place at the radio; it is asked when one is free (its deadline runs meanwhile).
    private var discoveryDeferred = false
    private var current: Current?
    /// The requests that wait for the one in service, with the time each was received: its 30 seconds run from there.
    private var queue: [(pdu: [UInt8], received: UInt64)] = []
    private var queueDrops = DropWindow(
        limit: BluetoothLimits.attQueueDropsBeforeDisconnect, window: BluetoothLimits.attQueueDropWindow)
    private var cache = ReadCache()
    private var prepared: [Prepared] = []
    private var preparedBytes = 0
    /// The handle of the first prepared write that a rebuild retired, until the guest's next Execute Write is answered.
    private var preparedLost: UInt16?
    /// Writes without response that wait for the radio, with the time each began to wait.
    private var writes: [(id: AttributeID, value: [UInt8], since: UInt64)] = []
    private var writeBytes = 0
    private var outstandingIndication: Indication?
    private var queuedIndications: [[UInt8]] = []

    init(host: AttServerHost, stats: BridgeCounterBox, clock: @escaping () -> UInt64) {
        self.host = host
        self.stats = stats
        self.clock = clock
    }

    // MARK: Accounting and time

    /// What the server holds, by its own count.
    var memoryUse: Int {
        var total = (table?.memoryUse ?? 0) + cache.bytes
        total += preparedBytes + prepared.count * 48
        total += writeBytes + writes.count * 48
        total += queue.reduce(0) { $0 + $1.pdu.count + 32 }
        total += queuedIndications.reduce(0) { $0 + $1.count + 24 }
        total += cccd.count * 48 + notifying.count * 96 + carried.count * 96
        total += (notifyQueue.count + notifyOut.count + retiredOut.count) * 96
        total += (current?.request.count ?? 0) + 512
        return total
    }

    /// The oldest write without response waits for the radio at most as long as a radio transaction.
    private var heldWriteDeadline: UInt64? { writes.first.map { $0.since &+ BluetoothLimits.attTransaction } }

    /// When the oldest request that waits for the one in service is due: its 30 seconds run from its receipt.
    private var queuedDeadline: UInt64? { queue.first.map { $0.received &+ BluetoothLimits.attTransaction } }

    var nextDeadline: UInt64? {
        [discoveryDeadline, current?.deadline, queuedDeadline, outstandingIndication?.deadline, heldWriteDeadline]
            .compactMap { $0 }.min()
    }

    func tick() { expire() }

    /// Looks at every deadline: a guest request that is over its 30 seconds (from its receipt, whether it waited or was
    /// served, however many radio operations served it), an indication that was not confirmed in 30 and a write without
    /// response that waited 30 for the radio end the link, which returns the credits it held; a discovery that is over
    /// its 20 seconds fails. The deadlines that end the link are judged first: no other expiry answers or clears a
    /// request that is over its own. It runs at `tick` and whenever an answer or a confirmation is about to be accepted,
    /// so a late one is a timeout. True when it ended the link.
    @discardableResult
    private func expire() -> Bool {
        let now = clock()
        // ATT's transaction timeout, which ends the bearer: the radio never answered the guest's request in time.
        let due = [current?.deadline, queuedDeadline, outstandingIndication?.deadline, heldWriteDeadline]
        if due.contains(where: { $0.map { now >= $0 } ?? false }) {
            host.attDisconnect()
            return true
        }
        if let deadline = discoveryDeadline, now >= deadline {
            discoveryDeadline = nil
            endDiscovery()
            discoveryFailed(.other)
        }
        return false
    }

    // MARK: Guest PDUs

    /// What the controller is told of the credit of the guest's packet.
    enum Receipt { case consumed, held }

    /// One ATT PDU of the guest.
    func receive(_ pdu: [UInt8]) -> Receipt {
        guard let opcode = pdu.first else { return .consumed }
        switch opcode {
        case 0x52:
            return writeCommand(pdu)
        case 0x1e:
            // A confirmation is the opcode alone: one with more after it is no confirmation of anything.
            if pdu.count == 1 { confirmation() } else { stats.value.attMalformed += 1 }
        case 0x1d:
            // The guest's own server indicates to the peer: absorbed, and confirmed.
            if pdu.count >= 3 { host.attSend([0x1e], kind: .control) }
        case 0xd2, 0x1b:
            break  // a signed write, a notification of the guest's own server: absorbed
        default:
            // A request has no command, signature or response flag and an even opcode; every other opcode is ignored.
            guard opcode & 0xc1 == 0 else { break }
            request(pdu)
        }
        return .consumed
    }

    private func request(_ pdu: [UInt8]) {
        stats.value.attRequests += 1
        let received = clock()
        guard current != nil else { return begin(pdu, received: received) }
        guard queue.count < BluetoothLimits.queuedAttRequests else {
            stats.value.attRequestsDropped += 1
            if queueDrops.note(received) { host.attDisconnect() }
            return
        }
        queue.append((pdu, received))
    }

    /// The response was taken by the controller: the next request starts.
    func responseTaken() {
        guard let step = current?.step, case .responding = step else { return }
        current = nil
        // What waited past its 30 seconds ends the link instead of starting.
        if expire() { return }
        // The request held a place among the link's radio operations until it answered: a rediscovery that waited
        // for one is asked again now.
        askForDiscovery()
        while current == nil, !queue.isEmpty {
            let next = queue.removeFirst()
            begin(next.pdu, received: next.received)
        }
    }

    // MARK: Requests

    private func begin(_ pdu: [UInt8], received: UInt64) {
        let opcode = pdu[0]
        // One deadline for the whole request, 30 seconds from its receipt: no step restarts it, and waiting does not stop it.
        current = Current(request: pdu, step: .responding, deadline: received &+ BluetoothLimits.attTransaction)
        guard pdu.count <= mtu || opcode == 0x02 else { return fail(opcode, 0, 0x04) }
        if opcode != 0x02, table == nil || discoveryDeadline != nil || !notifyIdle { return waitForTable() }
        dispatch(pdu)
    }

    private func dispatch(_ pdu: [UInt8]) {
        switch pdu[0] {
        case 0x02: exchangeMTU(pdu)
        case 0x04: findInformation(pdu)
        case 0x06: findByTypeValue(pdu)
        case 0x08: readByType(pdu)
        case 0x0a, 0x0c: read(pdu)
        case 0x10: readByGroupType(pdu)
        case 0x12: writeRequest(pdu)
        case 0x16: prepareWrite(pdu)
        case 0x18: executeWrite(pdu)
        default: fail(pdu[0], 0, 0x06)  // read multiple, and every request there is no name for
        }
    }

    private func u16(_ pdu: [UInt8], _ offset: Int) -> UInt16 { UInt16(pdu[offset]) | UInt16(pdu[offset + 1]) << 8 }

    private func le(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xff), UInt8(value >> 8)] }

    private func respond(_ pdu: [UInt8]) {
        current?.step = .responding
        current?.deadline = nil
        host.attSend(pdu, kind: .response)
        // The request has left the radio steps (a read, a write or a subscription that answered or failed): the place
        // it held is free for a rediscovery that waited for one.
        askForDiscovery()
    }

    private func fail(_ opcode: UInt8, _ handle: UInt16, _ code: UInt8) {
        stats.value.attErrors += 1
        respond([0x01, opcode] + le(handle) + [code])
    }

    /// An error of the radio, as the guest's request gets it: an ATT error as
    /// itself, a failed link ends the link (no response), anything else 0x0e.
    private func fail(_ opcode: UInt8, _ handle: UInt16, radio error: RadioError) {
        if error.endsLink { return host.attLinkEnds(error) }
        if case .att(let code) = error, code != 0 { return fail(opcode, handle, code) }
        fail(opcode, handle, 0x0e)
    }

    /// The range of a request's start and end handles, or the error it is answered with.
    private func range(_ pdu: [UInt8], _ opcode: UInt8) -> (start: UInt16, end: UInt16)? {
        let start = u16(pdu, 1), end = u16(pdu, 3)
        guard start != 0, start <= end else {
            fail(opcode, start, 0x01)
            return nil
        }
        return (start, end)
    }

    private func exchangeMTU(_ pdu: [UInt8]) {
        guard pdu.count == 3 else { return fail(0x02, 0, 0x04) }
        // A second exchange is not allowed on a link.
        guard !mtuExchanged else { return fail(0x02, 0, 0x06) }
        mtuExchanged = true
        // The radio's own number is clamped before the header is added to it: it is not trusted to be small.
        let radioWrite = min(max(host.attMaximumWriteLength(withResponse: false), 0), BluetoothLimits.attMaximumMTU)
        let server = min(max(radioWrite + 3, BluetoothLimits.attMinimumMTU), BluetoothLimits.attMaximumMTU)
        let client = max(Int(u16(pdu, 1)), BluetoothLimits.attMinimumMTU)
        mtu = min(server, client)
        respond([0x03] + le(UInt16(server)))
    }

    private func findInformation(_ pdu: [UInt8]) {
        guard pdu.count == 5 else { return fail(0x04, 0, 0x04) }
        guard let (start, end) = range(pdu, 0x04), let table else { return }
        guard start <= table.lastHandle else { return fail(0x04, start, 0x0a) }
        let entries = table.entries[(Int(start) - 1)..<Int(min(end, table.lastHandle))]
        let short = entries[entries.startIndex].type.short != nil
        var out: [UInt8] = [0x05, short ? 1 : 2]
        for (offset, entry) in entries.enumerated() {
            guard (entry.type.short != nil) == short else { break }
            let item = le(start + UInt16(offset)) + entry.type.attBytes
            guard out.count + item.count <= mtu else { break }
            out += item
        }
        respond(out)
    }

    private func findByTypeValue(_ pdu: [UInt8]) {
        guard pdu.count >= 7 else { return fail(0x06, 0, 0x04) }
        guard let (start, end) = range(pdu, 0x06), let table else { return }
        let type = u16(pdu, 5)
        guard type == 0x2800 || type == 0x2801 else { return fail(0x06, start, 0x0a) }
        // The UUIDs are compared as UUIDs: the full 128 bit spelling of a 16 bit service finds it.
        guard let wanted = BluetoothUUID(att: pdu[7...]) else { return fail(0x06, start, 0x0a) }
        var out: [UInt8] = [0x07]
        for handle in start...min(end, max(table.lastHandle, start)) where handle <= table.lastHandle {
            guard let entry = table.entry(handle), case .service(let primary) = entry.kind, primary == (type == 0x2800),
                let value = entry.value, BluetoothUUID(att: value) == wanted
            else { continue }
            guard out.count + 4 <= mtu else { break }
            out += le(handle) + le(entry.endGroup)
        }
        out.count > 1 ? respond(out) : fail(0x06, start, 0x0a)
    }

    /// The value of an attribute the table or the guest holds, or nil when
    /// the radio has it.
    private func localValue(_ handle: UInt16, _ entry: AttEntry) -> [UInt8]? {
        switch entry.special {
        case .cccd, .serviceChangedCCCD: return le(cccd[handle] ?? 0)
        case nil: return entry.value
        }
    }

    private func readByType(_ pdu: [UInt8]) {
        guard pdu.count == 7 || pdu.count == 21 else { return fail(0x08, 0, 0x04) }
        guard let (start, end) = range(pdu, 0x08), let table else { return }
        guard let type = BluetoothUUID(att: pdu[5...]) else { return fail(0x08, 0, 0x04) }
        // A declaration type lists declarations (selected by what the attribute is, never by a peripheral value that
        // carries a declaration's UUID); any other type gives one pair, the first match (the value of a CCCD is the
        // guest's own, one to a characteristic, and a value of the radio is read for one pair).
        let listed = AttTable.isDeclarationType(type)
        var matches: [(handle: UInt16, entry: AttEntry)] = []
        if start <= table.lastHandle {
            for handle in start...min(end, table.lastHandle) {
                guard let entry = table.entry(handle), entry.matches(type) else { continue }
                matches.append((handle, entry))
                if matches.count == (listed ? 64 : 1) { break }
            }
        }
        guard let first = matches.first else { return fail(0x08, start, 0x0a) }
        guard first.entry.readable else { return fail(0x08, first.handle, 0x02) }
        guard let firstValue = localValue(first.handle, first.entry) else {
            guard let id = first.entry.radio else { return fail(0x08, first.handle, 0x02) }
            return startRead(id: id, handle: first.handle, purpose: .byType)
        }
        // The values the table holds, as many as have one length and fit.
        let length = min(firstValue.count, mtu - 4, AttServer.largestListedValue)
        var out: [UInt8] = [0x09, UInt8(2 + length)]
        for (index, match) in matches.enumerated() {
            guard let value = localValue(match.handle, match.entry), match.entry.readable else { break }
            if index > 0 { guard value.count == length else { break } }
            let item = le(match.handle) + value.prefix(length)
            guard out.count + item.count <= mtu else { break }
            out += item
        }
        respond(out)
    }

    private func readByGroupType(_ pdu: [UInt8]) {
        guard pdu.count == 7 || pdu.count == 21 else { return fail(0x10, 0, 0x04) }
        guard let (start, end) = range(pdu, 0x10), let table else { return }
        guard let type = BluetoothUUID(att: pdu[5...]) else { return fail(0x10, 0, 0x04) }
        guard type == AttTable.primaryService || type == AttTable.secondaryService else { return fail(0x10, start, 0x10) }
        var itemLength = 0
        var out: [UInt8] = [0x11, 0]
        if start <= table.lastHandle {
            for handle in start...min(end, table.lastHandle) {
                guard let entry = table.entry(handle), case .service(let primary) = entry.kind,
                    primary == (type == AttTable.primaryService), let value = entry.value
                else { continue }
                if itemLength == 0 { itemLength = 4 + value.count }
                guard 4 + value.count == itemLength, out.count + itemLength <= mtu else { break }
                out += le(handle) + le(entry.endGroup) + value
            }
        }
        guard itemLength > 0 else { return fail(0x10, start, 0x0a) }
        out[1] = UInt8(itemLength)
        respond(out)
    }

    private func read(_ pdu: [UInt8]) {
        let opcode = pdu[0]
        let blob = opcode == 0x0c
        guard pdu.count == (blob ? 5 : 3) else { return fail(opcode, 0, 0x04) }
        let handle = u16(pdu, 1)
        guard let table, let entry = table.entry(handle) else { return fail(opcode, handle, 0x01) }
        guard entry.readable else { return fail(opcode, handle, 0x02) }
        let offset = blob ? Int(u16(pdu, 3)) : 0
        if let value = localValue(handle, entry) { return respondValue(value, to: opcode, handle: handle, offset: offset) }
        guard let id = entry.radio else { return fail(opcode, handle, 0x02) }
        // A blob read past the start slices what the last read of the handle returned.
        if blob, offset > 0, let value = cache.value(handle) {
            return respondValue(value, to: opcode, handle: handle, offset: offset)
        }
        startRead(id: id, handle: handle, purpose: blob ? .blob(offset: offset) : .read)
    }

    private func respondValue(_ value: [UInt8], to opcode: UInt8, handle: UInt16, offset: Int) {
        guard offset <= value.count else { return fail(opcode, handle, 0x07) }
        respond([opcode + 1] + value[offset...].prefix(mtu - 1))
    }

    private func startRead(id: AttributeID, handle: UInt16, purpose: ReadPurpose) {
        current?.step = .reading(id: id, handle: handle, purpose: purpose)
        host.attRead(id)
    }

    // MARK: Writes

    private func writeRequest(_ pdu: [UInt8]) {
        guard pdu.count >= 3 else { return fail(0x12, 0, 0x04) }
        let handle = u16(pdu, 1)
        let value = Array(pdu[3...])
        guard let table, let entry = table.entry(handle) else { return fail(0x12, handle, 0x01) }
        guard entry.writable else { return fail(0x12, handle, 0x03) }
        if case .some(let special) = entry.special { return writeCCCD(special, handle: handle, value: value) }
        guard let id = entry.radio else { return fail(0x12, handle, 0x03) }
        guard value.count <= BluetoothLimits.attributeValue, fits(value, withResponse: true) else { return fail(0x12, handle, 0x0d) }
        current?.step = .writing(id: id, handle: handle)
        cache.remove(handle)
        host.attWrite(id, value, withResponse: true)
    }

    /// Whether the radio takes a value of this length (it says 0 or less when it does not know).
    private func fits(_ value: [UInt8], withResponse: Bool) -> Bool {
        let limit = host.attMaximumWriteLength(withResponse: withResponse)
        return limit <= 0 || value.count <= limit
    }

    private func writeCCCD(_ special: AttEntry.Special, handle: UInt16, value: [UInt8]) {
        guard value.count == 2 else { return fail(0x12, handle, 0x0d) }
        let mode = UInt16(value[0]) | UInt16(value[1]) << 8
        switch special {
        case .serviceChangedCCCD:
            // Service Changed only indicates.
            guard mode == 0 || mode == 2 else { return fail(0x12, handle, 0x13) }
            cccd[handle] = mode
            respond([0x13])
        case .cccd(let characteristic):
            // Any of the three modes enables and the guest's own is kept; what is delivered is what the characteristic does.
            guard mode <= 3, let id = table?.entry(characteristic)?.radio else { return fail(0x12, handle, 0x13) }
            let wanted = mode != 0
            if wanted == (notifying[id] != nil) {
                cccd[handle] = mode
                return respond([0x13])
            }
            current?.step = .subscribing(characteristic: id, cccd: handle, mode: mode)
            host.attSetNotify(id, wanted)
        }
    }

    private func prepareWrite(_ pdu: [UInt8]) {
        guard pdu.count >= 5 else { return fail(0x16, 0, 0x04) }
        let handle = u16(pdu, 1), offset = Int(u16(pdu, 3)), value = Array(pdu[5...])
        guard let table, let entry = table.entry(handle) else { return fail(0x16, handle, 0x01) }
        guard entry.writable, entry.special == nil, entry.radio != nil else { return fail(0x16, handle, 0x03) }
        guard offset <= BluetoothLimits.attributeValue else { return fail(0x16, handle, 0x07) }
        guard offset + value.count <= BluetoothLimits.attributeValue else { return fail(0x16, handle, 0x0d) }
        guard prepared.count < BluetoothLimits.prepareQueueEntries, preparedBytes + value.count <= BluetoothLimits.prepareQueueBytes
        else {
            stats.value.preparedWritesRefused += 1
            return fail(0x16, handle, 0x09)
        }
        prepared.append(Prepared(handle: handle, offset: offset, value: value))
        preparedBytes += value.count
        respond([0x17] + pdu[1...])
    }

    private func executeWrite(_ pdu: [UInt8]) {
        guard pdu.count == 2, pdu[1] <= 1 else { return fail(0x18, 0, 0x04) }
        let queued = prepared
        prepared.removeAll()
        preparedBytes = 0
        // What the guest prepared against a table that was replaced is gone: executing it is an error, told once.
        let lost = preparedLost
        preparedLost = nil
        if pdu[1] == 1, let lost { return fail(0x18, lost, 0x0e) }
        guard pdu[1] == 1, !queued.isEmpty, let table else { return respond([0x19]) }
        // Each attribute's fragments, in the order the attributes first appeared, must continue from offset 0.
        var order: [UInt16] = []
        var assembled: [UInt16: [UInt8]] = [:]
        for fragment in queued {
            if assembled[fragment.handle] == nil { order.append(fragment.handle) }
            let soFar = assembled[fragment.handle] ?? []
            guard fragment.offset == soFar.count else { return fail(0x18, fragment.handle, 0x07) }
            assembled[fragment.handle] = soFar + fragment.value
        }
        var list: [(handle: UInt16, id: AttributeID, value: [UInt8])] = []
        for handle in order {
            guard let id = table.entry(handle)?.radio, let value = assembled[handle] else { return fail(0x18, handle, 0x01) }
            guard fits(value, withResponse: true) else { return fail(0x18, handle, 0x0d) }
            list.append((handle, id, value))
        }
        startExecuting(list, index: 0)
    }

    private func startExecuting(_ writes: [(handle: UInt16, id: AttributeID, value: [UInt8])], index: Int) {
        current?.step = .executing(writes: writes, index: index)
        cache.remove(writes[index].handle)
        host.attWrite(writes[index].id, writes[index].value, withResponse: true)
    }

    /// A write command: to the radio at once when it can take one, else kept
    /// and the guest's credit held (the guest stops sending at its credits).
    private func writeCommand(_ pdu: [UInt8]) -> Receipt {
        // A command is held to the MTU as every other PDU is. One before the table exists names a handle that no
        // table gave the guest: dropped, and counted, as one for an attribute that takes none.
        guard pdu.count >= 3, pdu.count <= mtu, let table, let entry = table.entry(u16(pdu, 1)), entry.writableWithoutResponse,
            entry.special == nil, let id = entry.radio
        else {
            stats.value.writesWithoutResponseDropped += 1
            return .consumed
        }
        let value = Array(pdu[3...])
        guard value.count <= BluetoothLimits.attributeValue, fits(value, withResponse: false) else {
            stats.value.writesWithoutResponseDropped += 1
            return .consumed
        }
        if writes.isEmpty, host.attCanWriteWithoutResponse {
            host.attWrite(id, value, withResponse: false)
            return .consumed
        }
        guard writes.count < BluetoothLimits.writeWithoutResponseEntries,
            writeBytes + value.count <= BluetoothLimits.writeWithoutResponseBytes
        else {
            stats.value.writesWithoutResponseDropped += 1
            return .consumed
        }
        writes.append((id, value, clock()))
        writeBytes += value.count
        return .held
    }

    /// The radio can take a write without response again.
    func radioReady() {
        if expire() { return }
        while let first = writes.first, host.attCanWriteWithoutResponse {
            writes.removeFirst()
            writeBytes -= first.value.count
            // The radio's limit may have fallen while the command waited.
            if fits(first.value, withResponse: false) {
                host.attWrite(first.id, first.value, withResponse: false)
            } else {
                stats.value.writesWithoutResponseDropped += 1
            }
            host.attReleaseCredit()
        }
    }

    // MARK: What the radio says

    /// A value of the peer: the answer of the read in service, else a notification.
    func radioValue(_ id: AttributeID, _ result: Result<[UInt8], RadioError>) {
        if expire() { return }
        if let step = current?.step, case .reading(let reading, let handle, let purpose) = step, reading == id {
            let opcode = current?.request.first ?? 0
            switch result {
            case .failure(let error):
                fail(opcode, handle, radio: error)
            case .success(var value):
                if value.count > BluetoothLimits.attributeValue {
                    stats.value.valuesCut += 1
                    value = Array(value.prefix(BluetoothLimits.attributeValue))
                }
                cache.put(handle, value)
                switch purpose {
                case .read: respondValue(value, to: 0x0a, handle: handle, offset: 0)
                case .blob(let offset): respondValue(value, to: 0x0c, handle: handle, offset: offset)
                case .byType:
                    let length = min(value.count, mtu - 4, AttServer.largestListedValue)
                    respond([0x09, UInt8(2 + length)] + le(handle) + value.prefix(length))
                }
            }
            return
        }
        if releaseRetired(id) { return }
        guard case .success(let value) = result, let table, let valueHandle = table.valueHandle(of: id) else {
            // A value of no characteristic of this table.
            stats.value.radioStale += 1
            return
        }
        let mode = table.cccdHandle(ofValue: valueHandle).flatMap { cccd[$0] } ?? 0
        // The radio's subscription counts when the radio has answered it: a value before that is not the guest's yet.
        guard mode & 0x03 != 0, notifying[id] != nil else {
            stats.value.valuesUnsubscribed += 1
            return
        }
        let limit = min(BluetoothLimits.attributeValue, mtu - 3)
        if value.count > limit { stats.value.valuesCut += 1 }
        // What the characteristic does: a notification, an indication, or by the guest's mode when it does both. The
        // properties are in its declaration, just before its value.
        let properties = table.entry(valueHandle - 1)?.value?.first ?? 0
        let notifies = properties & 0x10 != 0, indicates = properties & 0x20 != 0
        let asNotification = notifies != indicates ? notifies : mode & 1 != 0
        let pdu = [asNotification ? 0x1b : 0x1d] + le(valueHandle) + value.prefix(limit)
        if asNotification {
            host.attSend(pdu, kind: .notification)
        } else {
            indicate(pdu)
        }
    }

    /// Whether the radio's answer to a write of this attribute is waited for: the write in service is for it.
    func awaitsWrite(_ id: AttributeID) -> Bool {
        if retiredOut.contains(id) { return true }
        guard let step = current?.step else { return false }
        switch step {
        case .writing(let writing, _): return writing == id
        case .executing(let writes, let index): return index < writes.count && writes[index].id == id
        default: return false
        }
    }

    /// Whether the radio's answer to a change of the subscription of this characteristic is waited for: the bridge has
    /// one out, or the guest's own is in service.
    func awaitsNotifyState(_ id: AttributeID) -> Bool {
        if notifyOut[id] != nil { return true }
        if let step = current?.step, case .subscribing(let characteristic, _, _) = step { return characteristic == id }
        return false
    }

    func radioWrote(_ id: AttributeID, _ error: RadioError?) {
        if expire() { return }
        guard let step = current?.step else {
            if !releaseRetired(id) { stats.value.radioStale += 1 }
            return
        }
        switch step {
        case .writing(let writing, let handle) where writing == id:
            if let error { fail(0x12, handle, radio: error) } else { respond([0x13]) }
        case .executing(let writes, let index) where writes[index].id == id:
            if let error { return fail(0x18, writes[index].handle, radio: error) }
            if index + 1 < writes.count { startExecuting(writes, index: index + 1) } else { respond([0x19]) }
        default:
            if !releaseRetired(id) { stats.value.radioStale += 1 }
        }
    }

    /// The radio answered an operation of a request that a rebuild retired: the answer is stale, and its place is free.
    /// True when `id` was one of those.
    private func releaseRetired(_ id: AttributeID) -> Bool {
        guard retiredOut.remove(id) != nil else { return false }
        stats.value.radioStale += 1
        placeFreed()
        return true
    }

    func radioNotifyState(_ id: AttributeID, _ error: RadioError?) {
        if expire() { return }
        if let operation = notifyOut.removeValue(forKey: id) {
            // A subscription the bridge made again or ended after a database change: a restore of the table that
            // stands counts on its own answer, any other (a restore that was retired, an end) only frees its place and
            // is no news of the link: whatever it was ending is queued as an end already.
            if operation.live {
                if let error, error.endsLink { return host.attLinkEnds(error) }
                if error == nil { notifying[id] = operation.key } else { cccd[operation.handle] = 0 }
            }
            placeFreed()
            releaseWaiting()
            return
        }
        guard let step = current?.step, case .subscribing(let characteristic, let handle, let mode) = step, characteristic == id else {
            stats.value.radioStale += 1
            return
        }
        if let error { return fail(0x12, handle, radio: error) }
        cccd[handle] = mode
        notifying[id] = mode != 0 ? table?.key(of: id) : nil
        respond([0x13])
    }

    // MARK: Indications

    private func isServiceChanged(_ pdu: [UInt8]) -> Bool {
        pdu.count >= 3 && u16(pdu, 1) == AttTable.serviceChangedValueHandle
    }

    private func indicate(_ pdu: [UInt8]) {
        guard outstandingIndication == nil else {
            if isServiceChanged(pdu), queuedIndications.contains(pdu) { return }  // the one waiting says it already
            if queuedIndications.count >= BluetoothLimits.queuedIndications {
                // The newest is dropped, unless it is the Service Changed: that is never lost, and the oldest value that
                // waits makes room for it.
                guard isServiceChanged(pdu), let oldest = queuedIndications.firstIndex(where: { !isServiceChanged($0) }) else {
                    stats.value.indicationsDropped += 1
                    return
                }
                queuedIndications.remove(at: oldest)
                stats.value.indicationsDropped += 1
            }
            queuedIndications.append(pdu)
            return
        }
        outstandingIndication = Indication(pdu: pdu, deadline: nil)
        host.attSend(pdu, kind: .indication)
    }

    /// The controller took the indication: its confirmation is due in 30 seconds.
    func indicationTaken() {
        guard outstandingIndication?.deadline == nil else { return }
        outstandingIndication?.deadline = clock() &+ BluetoothLimits.indicationConfirmation
        stats.value.indicationsSent += 1
    }

    private func confirmation() {
        if expire() { return }
        // Only an indication the controller has taken can be confirmed.
        guard outstandingIndication?.deadline != nil else { return }
        outstandingIndication = nil
        if !queuedIndications.isEmpty {
            let next = queuedIndications.removeFirst()
            outstandingIndication = Indication(pdu: next, deadline: nil)
            host.attSend(next, kind: .indication)
        }
    }

    // MARK: Discovery

    /// The open discovery is over: its operation is no longer waited for, here or at the link.
    private func endDiscovery() {
        discoveryOperation = nil
        discoveryDeferred = false
        discoverAgain = false
        host.attDiscoveryOver()
    }

    private func waitForTable() {
        current?.step = .waitingForTable
        if table == nil, discoveryDeadline == nil { startDiscovery() }
    }

    private func startDiscovery() {
        discoveryDeadline = clock() &+ BluetoothLimits.discoveryTimeout
        discoveryDeferred = true
        askForDiscovery()
    }

    /// Asks the radio for the discovery that is due once the link has a place for it among its radio operations: the
    /// guest's request in service with the radio holds one, and so does everything `placesTaken` counts.
    private func askForDiscovery() {
        guard discoveryDeferred, discoveryDeadline != nil else { return }
        var inService = 0
        if let step = current?.step {
            switch step {
            case .reading, .writing, .executing, .subscribing: inService = 1
            case .waitingForTable, .responding: break
            }
        }
        guard placesTaken + inService < BluetoothLimits.radioOperationsPerLink else { return }
        discoveryDeferred = false
        discoveryOperation = host.attDiscover()
    }

    /// Whether the bridge has no subscription of its own out at the radio or waiting to go.
    private var notifyIdle: Bool { notifyQueue.isEmpty && notifyOut.isEmpty }

    /// A request that waited for the table, the discovery or the subscriptions made again goes on when all are done.
    private func releaseWaiting() {
        guard table != nil, discoveryDeadline == nil, notifyIdle, let step = current?.step, case .waitingForTable = step,
            let request = current?.request
        else { return }
        current?.step = .responding
        dispatch(request)
    }

    /// The peer's services changed: the table is built again, and requests wait for it. A discovery that is open (the
    /// first one, or a rediscovery) is read again when it answers, since what it saw may be what was there before.
    func servicesChanged() {
        // The guest holds a table that is now stale, and it is owed the Service Changed indication if it asked for it.
        if table != nil, (cccd[AttTable.serviceChangedCCCDHandle] ?? 0) & 2 != 0 { announcePending = true }
        if discoveryDeadline != nil {
            discoverAgain = true
        } else if table != nil {
            startDiscovery()
        }
        // else nothing was built and nothing is asked: the discovery the next request starts sees the new database
    }

    func discovered(_ operation: RadioOperation, _ result: Result<AttTable, RadioError>) {
        // An answer under another operation is for a discovery that was given up or replaced: it builds nothing,
        // and the live one waits until it completes or its own deadline passes.
        if expire() { return }
        guard discoveryDeadline != nil, operation == discoveryOperation else {
            stats.value.radioStale += 1
            return
        }
        switch result {
        case .failure(let error):
            discoveryDeadline = nil
            endDiscovery()
            if error.endsLink { return host.attLinkEnds(error) }
            discoveryFailed(error)
        case .success(let built):
            if discoverAgain {
                // What changed again while this ran: it is read again, within the same deadline.
                discoverAgain = false
                discoveryOperation = nil
                discoveryDeferred = true
                askForDiscovery()
                return
            }
            discoveryDeadline = nil
            endDiscovery()
            discoveryFailures = 0
            let announce = announcePending
            announcePending = false
            rebuild(built, announce: announce)
            releaseWaiting()
        }
    }

    private func discoveryFailed(_ error: RadioError) {
        stats.value.discoveryFailures += 1
        discoveryFailures += 1
        // Nothing built from a discovery that failed is trusted: the next request tries again. What the guest enabled
        // is kept for the table that follows.
        bank()
        table = nil
        guard discoveryFailures < BluetoothLimits.discoveryFailuresBeforeDisconnect else { return host.attDisconnect() }
        if let step = current?.step, case .waitingForTable = step, let request = current?.request {
            fail(request[0], 0, 0x0e)
        }
        // A guest that holds a subscription, or is owed the Service Changed, may send nothing that would ask again: the
        // table is read again at once (the failures are bounded, and the last ends the link).
        if announcePending || !carried.isEmpty { startDiscovery() }
    }

    /// What the guest enabled on each characteristic of the table, kept by characteristic for the next table.
    private func bank() {
        guard let table else { return }
        for slot in table.peerCCCDs {
            if let mode = cccd[slot.handle], mode != 0 { carried[slot.key] = mode } else { carried[slot.key] = nil }
        }
    }

    /// Everything begun against the table that is replaced is over, and the radio's answers to it are stale (Amendment
    /// 5.1): the guest's request in service with the radio is answered "unlikely error", the commands that waited for
    /// the radio are dropped with their credits, and the cache, the prepared writes and the subscriptions the bridge
    /// itself had out are forgotten.
    private func retireWork() {
        if let step = current?.step {
            let opcode = current?.request.first ?? 0
            switch step {
            case .reading(let id, let handle, _), .writing(let id, let handle):
                fail(opcode, handle, 0x0e)
                // The radio has the operation under way: it holds its place until it answers.
                retiredOut.insert(id)
            case .subscribing(let id, let handle, let mode):
                fail(opcode, handle, 0x0e)
                // The radio has the guest's subscription under way: it holds its place until it answers.
                if notifyOut[id] == nil { notifyOut[id] = NotifyOperation(id: id, on: mode != 0, key: nil, handle: 0, live: false) }
            case .executing(let writes, let index):
                fail(opcode, writes[index].handle, 0x0e)
                retiredOut.insert(writes[index].id)
            case .waitingForTable, .responding:
                break
            }
        }
        stats.value.writesWithoutResponseDropped += writes.count
        for _ in writes { host.attReleaseCredit() }
        writes.removeAll()
        writeBytes = 0
        cache.removeAll()
        if preparedLost == nil { preparedLost = prepared.first?.handle }
        prepared.removeAll()
        preparedBytes = 0
        // What the bridge had still to restore is for a table that is gone; what it had to end it still has to. What
        // is out at the radio holds its place until the radio answers: no more than `notifyOperationsPerLink` at any time.
        notifyQueue.removeAll { $0.on }
        for id in Array(notifyOut.keys) { notifyOut[id]?.live = false }
    }

    /// The radio operations of the link that the bridge counts: its own subscription changes, and the requests of the
    /// guest that a rebuild retired. Each holds its place until the radio answers.
    private var placesTaken: Int { notifyOut.count + retiredOut.count }

    /// A place is free: the subscription changes that wait go on, and so does a rediscovery that waited for one.
    private func placeFreed() {
        issueNotifyOperations()
        askForDiscovery()
    }

    /// At most `notifyOperationsPerLink` of the bridge's own subscription operations, with the places the retired
    /// requests hold, are out at once: the place that is left of the link's `radioOperationsPerLink` is the discovery's.
    private func issueNotifyOperations() {
        var index = 0
        while placesTaken < BluetoothLimits.notifyOperationsPerLink, index < notifyQueue.count {
            // One operation at a time for a characteristic: a later one waits for the answer to the earlier.
            guard notifyOut[notifyQueue[index].id] == nil else {
                index += 1
                continue
            }
            let operation = notifyQueue.remove(at: index)
            notifyOut[operation.id] = operation
            host.attSetNotify(operation.id, operation.on)
        }
    }

    private func rebuild(_ built: AttTable, announce: Bool) {
        bank()
        stats.value.tableEntriesOmitted += built.omitted
        // The radio subscriptions of the old table, and the ones it has under way (the bridge's own restores, the
        // guest's own subscribe): each is ended at the radio unless the new table restores it for the guest.
        var ending: [(id: AttributeID, key: CharacteristicKey?)] = notifying.map { ($0.key, $0.value) }
        // An enable that is out is ended whether or not it still counts for a table: it may succeed at the radio, and
        // nothing else knows it is there.
        for operation in notifyOut.values where operation.on { ending.append((operation.id, operation.key)) }
        if let step = current?.step, case .subscribing(let id, _, let mode) = step, mode != 0 { ending.append((id, table?.key(of: id))) }
        retireWork()
        let serviceChangedMode = cccd[AttTable.serviceChangedCCCDHandle] ?? 0
        table = built
        cccd = serviceChangedMode != 0 ? [AttTable.serviceChangedCCCDHandle: serviceChangedMode] : [:]
        notifying.removeAll()
        // What the guest enabled stays on the characteristic it was enabled on, and nowhere else; the radio's own state
        // is new, so each is subscribed again, a few at a time, and counts when the radio says it is.
        var restored: Set<CharacteristicKey> = []
        var operations: [NotifyOperation] = []
        for slot in built.peerCCCDs {
            guard let mode = carried[slot.key] else { continue }
            // The guest's mode is kept as it wrote it: delivery uses what the characteristic does.
            guard slot.properties & 0x30 != 0 else { continue }
            cccd[slot.handle] = mode
            restored.insert(slot.key)
            operations.append(NotifyOperation(id: slot.characteristic, on: true, key: slot.key, handle: slot.handle, live: true))
        }
        carried.removeAll()
        // The ends that wait from an earlier change stay, and the ones this change adds follow them.
        var waiting = Set(notifyQueue.map(\.id))
        let ended = ending.filter { $0.key.map { !restored.contains($0) } ?? true }.sorted { $0.id.raw < $1.id.raw }
        for entry in ended where waiting.insert(entry.id).inserted {
            notifyQueue.append(NotifyOperation(id: entry.id, on: false, key: nil, handle: 0, live: false))
        }
        notifyQueue += operations
        issueNotifyOperations()
        if announce, serviceChangedMode & 2 != 0 {
            let value: [UInt8] = le(AttTable.firstPeerHandle) + [0xff, 0xff]
            indicate([0x1d] + le(AttTable.serviceChangedValueHandle) + value)
        }
    }
}

/// The values of a link's last reads, kept for blob reads: at most
/// `readCacheBytes`, the least recently read forgotten first.
struct ReadCache {
    private var values: [UInt16: (value: [UInt8], sequence: UInt64)] = [:]
    private var sequence: UInt64 = 0
    private(set) var bytes = 0

    mutating func put(_ handle: UInt16, _ value: [UInt8]) {
        remove(handle)
        guard value.count <= BluetoothLimits.readCacheBytes else { return }
        sequence &+= 1
        values[handle] = (value, sequence)
        bytes += value.count
        while bytes > BluetoothLimits.readCacheBytes, let oldest = values.min(by: { $0.value.sequence < $1.value.sequence }) {
            remove(oldest.key)
        }
    }

    mutating func value(_ handle: UInt16) -> [UInt8]? {
        guard let entry = values[handle] else { return nil }
        sequence &+= 1
        values[handle] = (entry.value, sequence)
        return entry.value
    }

    mutating func remove(_ handle: UInt16) {
        if let removed = values.removeValue(forKey: handle) { bytes -= removed.value.count }
    }

    mutating func removeAll() {
        values.removeAll()
        bytes = 0
    }
}

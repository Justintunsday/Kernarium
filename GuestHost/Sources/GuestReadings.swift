// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GuestHostCore

/// A session's runtime readings share one serial queue. The memory request
/// waits for the guest off the main thread and off the cooperative pool.
struct GuestReadings {
    let queue: DispatchQueue

    init(queueLabel: String) {
        queue = DispatchQueue(label: queueLabel, qos: .utility)
    }

    func readStatistics() async -> StatsSample? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: Self.statisticsReading()) }
        }
    }

    func readGraphicsRefusals() async -> UInt64? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: Self.graphicsRefusalsReading()) }
        }
    }

    func readGraphicsMemory(minimumIdle: Duration, minimumBytes: UInt64) async -> GraphicsMemoryReading? {
        let (seconds, attoseconds) = minimumIdle.components
        let idle = UInt32(clamping: max(seconds, 0) * 1000 + max(attoseconds, 0) / 1_000_000_000_000_000)
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(
                    returning: Self.graphicsMemoryReading(minimumIdleMilliseconds: idle, minimumBytes: minimumBytes))
            }
        }
    }

    func readGuestMemory() async -> GuestMemorySample? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: Self.guestMemoryReading()) }
        }
    }

    private nonisolated static func graphicsMemoryReading(
        minimumIdleMilliseconds: UInt32, minimumBytes: UInt64
    ) -> GraphicsMemoryReading? {
        var reading = kernarium_runtime_graphics_memory()
        reading.struct_size = UInt32(MemoryLayout<kernarium_runtime_graphics_memory>.size)
        reading.minimum_idle_ms = minimumIdleMilliseconds
        reading.minimum_holder_bytes = minimumBytes
        guard kernarium_runtime_loader_read_graphics_memory(&reading) == 0 else { return nil }
        let count = Int(min(reading.holder_count, UInt32(KERNARIUM_RUNTIME_GRAPHICS_HOLDERS)))
        let holders = withUnsafeBytes(of: &reading.holders) { raw -> [GraphicsHolder] in
            let table = raw.bindMemory(to: kernarium_runtime_graphics_holder.self)
            return (0..<count).map { index in
                var entry = table[index]
                let name = withUnsafeBytes(of: &entry.name) { bytes in
                    String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                }
                return GraphicsHolder(
                    pid: entry.pid, contexts: entry.context_count, bytes: entry.bytes,
                    idle: .milliseconds(entry.idle_ms), name: name)
            }
        }
        return GraphicsMemoryReading(
            budgetBytes: reading.budget_bytes, usageBytes: reading.usage_bytes, contextBytes: reading.context_bytes,
            refusals: reading.memory_refusals, guestReclaims: reading.guest_reclaims != 0, holders: holders)
    }

    private nonisolated static func graphicsRefusalsReading() -> UInt64? {
        // Read memory_refusals directly from the GPU ledger without triggering
        // a full process-wide task_threads/thread_info walk in read_statistics.
        var memory = kernarium_runtime_graphics_memory()
        memory.struct_size = UInt32(MemoryLayout<kernarium_runtime_graphics_memory>.size)
        memory.minimum_idle_ms = 0
        memory.minimum_holder_bytes = UInt64.max
        if kernarium_runtime_loader_read_graphics_memory(&memory) == 0 {
            return memory.memory_refusals
        }
        var reading = kernarium_runtime_statistics()
        reading.struct_size = UInt32(MemoryLayout<kernarium_runtime_statistics>.size)
        guard kernarium_runtime_loader_read_statistics(&reading) == 0 else { return nil }
        return reading.gpu_memory_refusals
    }

    private nonisolated static func statisticsReading() -> StatsSample? {
        var reading = kernarium_runtime_statistics()
        reading.struct_size = UInt32(MemoryLayout<kernarium_runtime_statistics>.size)
        guard kernarium_runtime_loader_read_statistics(&reading) == 0 else { return nil }
        return StatsSample(
            bootIndex: reading.boot_index, processorCount: reading.processor_count,
            timestampNanoseconds: reading.timestamp_ns, processorTimeNanoseconds: reading.processor_time_ns,
            presentedFrames: reading.presented_frames, ramBytes: reading.memory_bytes,
            ramHeldBytes: reading.memory_held_bytes, gpuMemoryBudgetBytes: reading.gpu_memory_budget_bytes,
            gpuMemoryUsedBytes: reading.gpu_memory_used_bytes
        )
    }

    private nonisolated static func guestMemoryReading() -> GuestMemorySample? {
        var reading = kernarium_runtime_guest_memory()
        reading.struct_size = UInt32(MemoryLayout<kernarium_runtime_guest_memory>.size)
        guard kernarium_runtime_loader_read_guest_memory(&reading) == 0 else { return nil }
        return GuestMemorySample(totalBytes: reading.total_bytes, availableBytes: reading.available_bytes)
    }
}

extension GuestReadings {
    /// Polls while the caller wants notices. The caller owns the run's
    /// eligibility, notice state, and any work between polls.
    @MainActor
    static func pollGraphicsRefusals(
        wanted: () -> Bool,
        read: () async -> UInt64?,
        receive: (UInt64) -> Void,
        afterReading: () async -> Void = {},
        sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) async {
        while !Task.isCancelled, wanted() {
            if let refusals = await read(), !Task.isCancelled {
                receive(refusals)
            }
            guard !Task.isCancelled else { return }
            await afterReading()
            guard !Task.isCancelled else { return }
            await sleep(GraphicsNotice.pollInterval)
        }
    }
}

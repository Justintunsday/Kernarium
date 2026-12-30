// SPDX-License-Identifier: GPL-2.0-or-later

import AVFoundation
import Foundation
import Synchronization

/// One callback stream's conversion state. The callback lock owns this object.
nonisolated final class SpeechPCM {
    enum Failure: Error { case format, conversion }

    let source: AVAudioFormat
    private let converter: AVAudioConverter
    private let buffer: AVAudioPCMBuffer
    private let stretch: SpeechTimePitch?

    init(source: AVAudioFormat, rate: Double) throws {
        let common: AVAudioCommonFormat = rate == 1 ? .pcmFormatInt16 : .pcmFormatFloat32
        guard let format = AVAudioFormat(commonFormat: common, sampleRate: 22_050, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: format),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)
        else { throw Failure.format }
        self.source = source
        self.converter = converter
        self.buffer = buffer
        stretch = rate == 1 ? nil : try SpeechTimePitch(format: format, rate: rate)
    }

    func convert(_ input: AVAudioPCMBuffer, limit: Int) throws -> (bytes: Data, nonSilent: Bool, truncated: Bool) {
        let ended = input.frameLength == 0
        guard ended || input.format == source else { throw Failure.format }
        let provided = ConverterInput(input, ended: ended)
        var result = Data()
        var nonSilent = false
        while true {
            var error: NSError?
            let status = converter.convert(to: buffer, error: &error) { _, state in
                provided.next(state)
            }
            guard status != .error, error == nil else { throw Failure.conversion }
            let terminal = status == .endOfStream || (ended && status == .inputRanDry)
            if let stretch {
                try stretch.feed(buffer)
                try stretch.drain(ended: terminal, output: &result, limit: limit, nonSilent: &nonSilent)
            } else if let samples = buffer.int16ChannelData?[0] {
                let count = min(Int(buffer.frameLength), (limit - result.count) / 2)
                let data = UnsafeBufferPointer(start: samples, count: count)
                nonSilent = nonSilent || data.contains { $0.magnitude > 32 }
                result.append(contentsOf: UnsafeRawBufferPointer(data))
            }
            if result.count >= limit { return (result, nonSilent, true) }
            if status != .haveData || buffer.frameLength == 0 { return (result, nonSilent, false) }
        }
    }
}

// AVAudioConverter calls the block synchronously. The borrowed buffer stays
// owned by the speech callback until conversion and every input read return.
private nonisolated final class ConverterInput: @unchecked Sendable {
    private let buffer: AVAudioPCMBuffer
    private let ended: Bool
    private let yielded = Mutex(false)

    init(_ buffer: AVAudioPCMBuffer, ended: Bool) {
        self.buffer = buffer
        self.ended = ended
    }

    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        yielded.withLock {
            if !ended, !$0 {
                $0 = true
                status.pointee = .haveData
                return buffer
            }
            status.pointee = ended ? .endOfStream : .noDataNow
            return nil
        }
    }
}

/// The graph has no hardware I/O. Keeping a lookahead while input arrives
/// prevents the offline player from inserting silence at callback boundaries.
private nonisolated final class SpeechTimePitch {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let buffer: AVAudioPCMBuffer
    private let rate: Double
    private let latency: Int
    private let lookahead: Int
    private var inputFrames = 0
    private var outputFrames = 0

    init(format: AVAudioFormat, rate: Double) throws {
        self.rate = rate
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)
        else { throw SpeechPCM.Failure.format }
        self.buffer = buffer
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: buffer.frameCapacity)
        let unit = AVAudioUnitTimePitch()
        unit.rate = Float(rate)
        engine.attach(player)
        engine.attach(unit)
        #if compiler(>=6.4)
        if #available(iOS 27, macOS 27, *) {
            try engine.connectNode(player, to: unit, format: format)
            try engine.connectNode(unit, to: engine.mainMixerNode, format: format)
            try engine.start()
            try player.playAudio()
        } else {
            engine.connect(player, to: unit, format: format)
            engine.connect(unit, to: engine.mainMixerNode, format: format)
            try engine.start()
            player.play()
        }
        #else
            engine.connect(player, to: unit, format: format)
            engine.connect(unit, to: engine.mainMixerNode, format: format)
            try engine.start()
            player.play()
        #endif
        latency = Int((unit.latency * format.sampleRate).rounded())
        lookahead = max(2048, Int(Double(latency) * rate) + 1024)
    }

    func feed(_ input: AVAudioPCMBuffer) throws {
        guard input.frameLength > 0 else { return }
        // The converter will reuse its output as soon as it returns.
        guard let copy = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: input.frameLength),
              let source = input.floatChannelData?[0], let destination = copy.floatChannelData?[0]
        else { throw SpeechPCM.Failure.format }
        copy.frameLength = input.frameLength
        destination.update(from: source, count: Int(input.frameLength))
        player.scheduleBuffer(copy)
        inputFrames += Int(input.frameLength)
    }

    func drain(ended: Bool, output: inout Data, limit: Int, nonSilent: inout Bool) throws {
        let usableInput = ended ? inputFrames : max(0, inputFrames - lookahead)
        let target = Int((Double(usableInput) / rate).rounded(.down)) + (ended ? latency : 0)
        while outputFrames < target, output.count < limit {
            let count = min(target - outputFrames, (limit - output.count) / 2, Int(buffer.frameCapacity))
            let status = try engine.renderOffline(AVAudioFrameCount(count), to: buffer)
            guard status == .success, buffer.frameLength > 0, let samples = buffer.floatChannelData?[0]
            else { throw SpeechPCM.Failure.conversion }
            let skip = min(Int(buffer.frameLength), max(0, latency - outputFrames))
            let pcm: [Int16] = (skip..<Int(buffer.frameLength)).map { index in
                let sample = samples[index]
                let value = sample.isFinite ? Int16(max(-32_768, min(32_767, sample * 32_768))) : 0
                nonSilent = nonSilent || value.magnitude > 32
                return value.littleEndian
            }
            pcm.withUnsafeBytes { output.append(contentsOf: $0) }
            outputFrames += Int(buffer.frameLength)
        }
    }
}

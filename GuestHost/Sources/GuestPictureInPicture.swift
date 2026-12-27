// SPDX-License-Identifier: GPL-2.0-or-later

#if !NO_BACKGROUND_MODES

import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import SwiftUI
import UIKit

/// Hands the newest frame from the runtime's thread to the main thread and
/// drops the ones it replaced, so a busy main thread never queues frames or
/// holds the runtime's buffer pool.
final class FrameRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var scheduled = false
    private let hop: (@escaping @Sendable () -> Void) -> Void
    /// Set on the main thread before the relay is given to the runtime.
    nonisolated(unsafe) var handler: (@MainActor (CVPixelBuffer) -> Void)?

    /// The window let go of the relay. A delivery the runtime made before it
    /// did may still be waiting on the main queue, and that block holds the
    /// relay whatever the window does with it, so the relay itself forgets
    /// where frames go and what it kept: the block then finds nothing to show.
    /// Called on the main thread, which is where the block runs.
    func close() {
        lock.lock()
        latest = nil
        lock.unlock()
        handler = nil
    }

    init(
        hop: @escaping (@escaping @Sendable () -> Void) -> Void = {
            DispatchQueue.main.async(execute: $0)
        }
    ) {
        self.hop = hop
    }

    /// Called on the runtime's thread; the buffer is borrowed, so this keeps
    /// its own reference.
    func receive(_ buffer: CVPixelBuffer) {
        lock.lock()
        latest = buffer
        let needsHop = !scheduled
        scheduled = true
        lock.unlock()
        guard needsHop else { return }
        hop { [self] in
            lock.lock()
            let frame = latest
            latest = nil
            scheduled = false
            lock.unlock()
            guard let frame else { return }
            MainActor.assumeIsolated { handler?(frame) }
        }
    }
}

/// The format description the window's samples share. CoreMedia refuses a
/// sample whose buffer does not match its description, and the description
/// carries the buffer's colour attachments: the primaries, the transfer
/// function and the colour space. A buffer the runtime tagged as Display P3
/// has them and an untagged one has none, so the description is made again
/// when the size or any of those values differs from the buffer it was made
/// from, not only when a buffer gains or loses a tag. An sRGB picture is never
/// tagged: it costs three attachment lookups, and the description stays.
struct PictureInPictureSampleFormat {
    /// The values of the attachments a description is made from.
    private struct Tagging: Equatable {
        let primaries: String?
        let transfer: String?
        let space: String?

        init(_ buffer: CVPixelBuffer) {
            primaries = CVBufferCopyAttachment(
                buffer, kCVImageBufferColorPrimariesKey, nil) as? String
            transfer = CVBufferCopyAttachment(
                buffer, kCVImageBufferTransferFunctionKey, nil) as? String
            if let value = CVBufferCopyAttachment(buffer, kCVImageBufferCGColorSpaceKey, nil),
                CFGetTypeID(value) == CGColorSpace.typeID
            {
                space = unsafeDowncast(value, to: CGColorSpace.self).name as String?
            } else {
                space = nil
            }
        }
    }

    private var format: CMVideoFormatDescription?
    private var size = CMVideoDimensions(width: 0, height: 0)
    private var tagging: Tagging?

    /// The description for this buffer, or nil when CoreMedia refuses one.
    mutating func description(for pixelBuffer: CVPixelBuffer) -> CMVideoFormatDescription? {
        let bufferSize = CMVideoDimensions(
            width: Int32(CVPixelBufferGetWidth(pixelBuffer)),
            height: Int32(CVPixelBufferGetHeight(pixelBuffer))
        )
        let bufferTagging = Tagging(pixelBuffer)
        if format == nil || bufferSize.width != size.width ||
            bufferSize.height != size.height || bufferTagging != tagging {
            var created: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &created
            ) == noErr, let created else { return nil }
            format = created
            size = bufferSize
            tagging = bufferTagging
        }
        return format
    }

    mutating func reset() { format = nil }
}

/// How frames reach the Picture in Picture layer.
@MainActor
private protocol PictureInPictureFeed: AnyObject {
    /// Called whenever the window is prepared, before it is created.
    func prepare()
    func enqueue(_ sample: CMSampleBuffer)
    /// Removes the displayed image as the window is disarmed.
    func flushRemovingDisplayedImage()
}

/// iOS 26 and earlier: the frames go to the layer's renderer, each marked to
/// show as it arrives, and a renderer that iOS failed is flushed before it
/// takes the next frame.
@MainActor
private final class RendererFeed: PictureInPictureFeed {
    private let layer: AVSampleBufferDisplayLayer

    init(layer: AVSampleBufferDisplayLayer) {
        self.layer = layer
    }

    func prepare() {}

    // The renderer's enqueue, flush and status are deprecated in iOS 27,
    // which feeds the layer through ReceiverFeed and never reaches this.
    func enqueue(_ sample: CMSampleBuffer) {
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sample, createIfNecessary: true
        ), CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(
                CFArrayGetValueAtIndex(attachments, 0),
                to: CFMutableDictionary.self
            )
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(
                    kCMSampleAttachmentKey_DisplayImmediately
                ).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        let renderer = layer.sampleBufferRenderer
        // iOS interrupts the layer as the app changes state (-11847); it
        // takes a flush to accept frames again.
        if renderer.status == .failed {
            renderer.flush()
        }
        renderer.enqueue(sample)
    }

    func flushRemovingDisplayedImage() {
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true)
    }
}

#if compiler(>=6.4)
/// iOS 27: the frames go through the receiver of a render synchronizer that
/// runs on the host clock, so a frame stamped with the time it is made is due
/// as it arrives, and each enqueue reports its outcome.
@available(iOS 27.0, *)
@MainActor
private final class ReceiverFeed: PictureInPictureFeed {
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let receiver: AVSampleBufferVideoRenderer.Receiver
    private let logPrefix: String

    init(layer: AVSampleBufferDisplayLayer, logPrefix: String) {
        self.logPrefix = logPrefix
        receiver = synchronizer.sampleBufferReceiver(
            adding: layer.sampleBufferRenderer
        )
    }

    func prepare() {
        // The timeline is the host clock: no wait for media before it runs.
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        synchronizer.setRate(1, time: now, atHostTime: now)
    }

    func enqueue(_ sample: CMSampleBuffer) {
        let ready = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(
            unsafeBuffer: sample
        )
        switch receiver.enqueueImmediately(ready) {
        case let .cancelledDueToFlushRequiredToResume(error),
             let .cancelledDueToError(error):
            // iOS interrupts the layer as the app changes state (-11847); it
            // takes a flush to accept frames again.
            print("\(logPrefix)picture in picture layer flushed: \(error)")
            receiver.flush()
            _ = receiver.enqueueImmediately(ready)
        default:
            break
        }
    }

    func flushRemovingDisplayedImage() {
        let receiver = receiver
        Task { await receiver.flush(removingDisplayedImage: true) }
    }
}
#endif

private let runtimeFrameSink: kernarium_runtime_frame_sink = { context, buffer in
    guard let context, let buffer else { return }
    let relay = Unmanaged<FrameRelay>.fromOpaque(context).takeUnretainedValue()
    relay.receive(Unmanaged<CVPixelBuffer>.fromOpaque(buffer).takeUnretainedValue())
}

/// The runtime's frame sink while the window is armed, and the relay it
/// delivers through. `register` is how the sink reaches the runtime; a test
/// replaces it to deliver frames as the runtime does.
@MainActor
final class FrameMirror {
    typealias Register = (
        kernarium_runtime_frame_sink?, UnsafeMutableRawPointer?, UInt32, UInt32
    ) -> Int32

    private let register: Register
    private let deliver: @MainActor (CVPixelBuffer) -> Void
    private var relay: FrameRelay?
    private(set) var armedRate: UInt32?

    init(
        deliver: @escaping @MainActor (CVPixelBuffer) -> Void,
        register: @escaping Register = { kernarium_runtime_loader_set_frame_sink($0, $1, $2, $3) }
    ) {
        self.deliver = deliver
        self.register = register
    }

    /// Whether the runtime is delivering to the mirror, or a relay is left to let go.
    var isHolding: Bool { armedRate != nil || relay != nil }

    /// Asks the runtime for frames of at most `width` pixels at `framesPerSecond`;
    /// the runtime's answer, 0 when it agreed.
    func arm(width: UInt32, framesPerSecond: UInt32) -> Int32 {
        if armedRate == framesPerSecond { return 0 }
        let owner: FrameRelay
        if let relay {
            owner = relay
        } else {
            owner = FrameRelay()
            owner.handler = deliver
            relay = owner
        }
        let result = register(
            runtimeFrameSink, Unmanaged.passUnretained(owner).toOpaque(), width, framesPerSecond
        )
        if result == 0 { armedRate = framesPerSecond }
        return result
    }

    func disarm() {
        if armedRate != nil {
            // Returns only once no delivery is running, so the relay can go.
            _ = register(nil, nil, 0, 0)
            armedRate = nil
        }
        // A delivery still waiting on the main queue holds the relay: it shows
        // nothing once the relay is closed.
        relay?.close()
        relay = nil
    }
}

/// What the window tells the policy that depends on it: the window is on
/// screen, iOS would not show it, or the user closed it.
@MainActor
protocol PictureInPictureEvents: AnyObject {
    /// The window is on screen. Returns whether the policy takes it: false
    /// when the stay it was for has ended (iOS showed it after the policy gave
    /// up waiting), and the window is closed.
    @discardableResult
    func pictureInPictureDidStart() -> Bool
    func pictureInPictureDidFailToStart()
    func pictureInPictureDidStop()
}

/// The window that keeps the guest alive in the background, as the policy
/// sees it. The window reports its own edges to `events`.
@MainActor
protocol PictureInPictureWindow: AnyObject {
    var events: (any PictureInPictureEvents)? { get set }
    /// Whether iOS will show the window as the app leaves.
    var canStart: Bool { get }
    var isActive: Bool { get }
    func stop()
}

/// The window that keeps the guest running in the background: iOS shows the
/// guest's display in a floating Picture in Picture window and keeps the
/// process scheduled for as long as the user leaves it open.
///
/// It owns a sample-buffer layer fed from the runtime's copy of the guest's
/// display, through the receiver of a render synchronizer that runs on the host
/// clock where iOS offers one (27), so a frame stamped with the time it is made
/// is due as it arrives. While the guest's background mode asks for the window,
/// a slow trickle of frames keeps the layer holding a current picture, which iOS
/// needs before it starts the window on its own as the app leaves; the rate
/// rises once the window is up.
@MainActor
final class GuestPictureInPicture: NSObject, PictureInPictureWindow {
    /// What the application decides about its window.
    nonisolated struct Configuration: Sendable {
        /// Starts each line the window prints.
        let logPrefix: String
        /// Whether the window's playback audio session mixes with other
        /// audio. Only a session that does not can make the application the
        /// Now Playing app.
        let mixesWithOthers: Bool
    }

    /// The mirror's size and rate while the app is in front, and in the window.
    /// The window is small, and the picture is for glancing at.
    private static let standby = (width: UInt32(480), framesPerSecond: UInt32(2))
    private static let showing = (width: UInt32(800), framesPerSecond: UInt32(15))

    nonisolated let configuration: Configuration
    weak var events: (any PictureInPictureEvents)?
    /// Whether the running guest chose the window; the policy that reads it
    /// is installed with the observers.
    var wanted: () -> Bool = { false }

    let layer = AVSampleBufferDisplayLayer()
    private var feed: (any PictureInPictureFeed)?
    private var pictureInPicture: AVPictureInPictureController?
    private let registerSink: FrameMirror.Register?
    private lazy var mirror: FrameMirror = {
        let deliver: @MainActor (CVPixelBuffer) -> Void = { [weak self] buffer in self?.show(buffer) }
        if let registerSink { return FrameMirror(deliver: deliver, register: registerSink) }
        return FrameMirror(deliver: deliver)
    }()
    /// What the system says of the window; a test says another.
    var supported: () -> Bool
    private let closeWindow: (AVPictureInPictureController) -> Void
    private var guestRunning = false
    private var starting = false
    private var sampleFormat = PictureInPictureSampleFormat()
    private var resignObserver: NSObjectProtocol?
    private var framesShown = 0
    /// Whose callbacks are heard. A callback of the controller reaches the main
    /// actor after the work that made it: the guest may have ended, and a
    /// controller may have been made for the next. The run counts each change
    /// of the guest's running, and the controller's number is the one in use;
    /// a callback carries both from the delegate made for its controller
    /// (`ControllerCallbacks`), and what belongs to another run is dropped.
    private(set) var run = 0
    private var controllerNumber = 0
    private(set) var currentController: Int?
    private var callbacks: ControllerCallbacks?

    /// The unit tests give the window a system and a runtime of their own.
    init(
        configuration: Configuration,
        supported: @escaping () -> Bool = { AVPictureInPictureController.isPictureInPictureSupported() },
        register: FrameMirror.Register? = nil,
        closeWindow: @escaping (AVPictureInPictureController) -> Void = { $0.stopPictureInPicture() }
    ) {
        self.configuration = configuration
        self.supported = supported
        self.closeWindow = closeWindow
        registerSink = register
        super.init()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
    }

    static var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    // MARK: PictureInPictureWindow

    var canStart: Bool {
        guard let pictureInPicture else { return false }
        return starting || pictureInPicture.isPictureInPicturePossible
    }

    var isActive: Bool { pictureInPicture?.isPictureInPictureActive ?? false }

    func stop() {
        pictureInPicture?.stopPictureInPicture()
    }

    // MARK: arming

    /// The guest started or ended. The mirror exists only for a run.
    func guestRunningChanged(_ running: Bool) {
        guestRunning = running
        run += 1
        refresh()
    }

    /// Re-evaluates whether the window is wanted: the guest's choice can change
    /// while it runs, and so can what the runtime is able to do.
    func refresh() {
        if guestRunning, wanted(), supported() {
            prepareController()
            arm(rate: isActive ? Self.showing : Self.standby)
        } else {
            disarm()
        }
    }

    private func prepareController() {
        guard pictureInPicture == nil else { return }
        configureAudioSession()
        if feed == nil {
            #if compiler(>=6.4)
            if #available(iOS 27.0, *) {
                feed = ReceiverFeed(
                    layer: layer,
                    logPrefix: configuration.logPrefix
                )
            } else {
                feed = RendererFeed(layer: layer)
            }
            #else
            feed = RendererFeed(layer: layer)
            #endif
        }
        feed?.prepare()
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let created = AVPictureInPictureController(contentSource: source)
        created.canStartPictureInPictureAutomaticallyFromInline = true
        created.requiresLinearPlayback = true
        controllerNumber += 1
        currentController = controllerNumber
        let heard = ControllerCallbacks(window: self, run: run, controller: controllerNumber)
        callbacks = heard
        created.delegate = heard
        pictureInPicture = created
        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Guest audio claims and drops the shared session on its own
            // terms; the window needs it to be ours as the app leaves.
            MainActor.assumeIsolated {
                self?.configureAudioSession()
            }
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category == .playAndRecord {
                // The guest's microphone is being captured, which needs the
                // record category, and the movie mode is valid only with
                // playback. The window plays in either.
                try session.setCategory(
                    .playAndRecord,
                    mode: .default,
                    options: [
                        .mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP,
                    ]
                )
            } else {
                try session.setCategory(
                    .playback,
                    mode: .moviePlayback,
                    options: configuration.mixesWithOthers ? [.mixWithOthers] : []
                )
            }
            try session.setActive(true)
        } catch {
            print("\(configuration.logPrefix)picture in picture audio session failed: \(error)")
        }
    }

    private func arm(rate: (width: UInt32, framesPerSecond: UInt32)) {
        if mirror.armedRate == rate.framesPerSecond { return }
        let result = mirror.arm(width: rate.width, framesPerSecond: rate.framesPerSecond)
        if result == 0 {
            print(
                "\(configuration.logPrefix)picture in picture mirror " +
                    "\(rate.width) px, \(rate.framesPerSecond) fps"
            )
        } else {
            print("\(configuration.logPrefix)picture in picture frame sink refused (\(result))")
        }
    }

    private func disarm() {
        guard mirror.isHolding || pictureInPicture != nil else {
            return
        }
        mirror.disarm()
        feed?.flushRemovingDisplayedImage()
        sampleFormat.reset()
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        if isActive { stop() }
        pictureInPicture = nil
        currentController = nil
        starting = false
    }

    // MARK: frames

    private func show(_ pixelBuffer: CVPixelBuffer) {
        let size = CMVideoDimensions(
            width: Int32(CVPixelBufferGetWidth(pixelBuffer)),
            height: Int32(CVPixelBufferGetHeight(pixelBuffer))
        )
        guard let format = sampleFormat.description(for: pixelBuffer) else { return }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr, let sample else { return }
        guard let feed else { return }
        feed.enqueue(sample)
        framesShown += 1
        if framesShown % 150 == 1 {
            print(
                "\(configuration.logPrefix)picture in picture frames " +
                    "\(framesShown) (\(size.width)x\(size.height), " +
                    "active \(isActive))"
            )
        }
    }
}

extension GuestPictureInPicture:
    AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        // The window shows a live display: there is nothing to pause.
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping @Sendable () -> Void
    ) {
        completionHandler()
    }
}

/// What one controller's delegate tells the window. It is made with the
/// controller and carries the run and the controller it was made for, so that
/// work that reaches the main actor after the controller was let go of, or
/// after the guest it was made for ended, is told apart from the window that
/// stands.
private final class ControllerCallbacks: NSObject, AVPictureInPictureControllerDelegate {
    private weak var window: GuestPictureInPicture?
    private let run: Int
    private let controller: Int
    private let logPrefix: String

    @MainActor
    init(window: GuestPictureInPicture, run: Int, controller: Int) {
        self.window = window
        self.run = run
        self.controller = controller
        logPrefix = window.configuration.logPrefix
    }

    func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        print("\(logPrefix)picture in picture will start")
        Task { @MainActor [window, run, controller] in
            window?.willStart(run: run, controller: controller)
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        print("\(logPrefix)picture in picture started")
        nonisolated(unsafe) let started = pictureInPictureController
        Task { @MainActor [window, run, controller] in
            window?.didStart(started, run: run, controller: controller)
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        print("\(logPrefix)picture in picture failed to start: \(error)")
        Task { @MainActor [window, run, controller] in
            window?.didFailToStart(run: run, controller: controller)
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        print("\(logPrefix)picture in picture stopped")
        Task { @MainActor [window, run, controller] in
            window?.didStop(run: run, controller: controller)
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
            completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        // Tapping the window brings the app forward, which is all there is
        // to restore.
        completionHandler(true)
    }
}

/// What a controller's callbacks do, once they are on the main actor. A
/// callback of an earlier run is dropped whole: the guest it was for is gone,
/// and the window of the guest that runs now is none of its business. A
/// callback of a controller this run let go of changes nothing of the window
/// that stands, and a start is closed; a stop is still the policy's to hear
/// while no later controller has been made (the window it kept was closed
/// under it), and is not once another controller has replaced it.
extension GuestPictureInPicture {
    func willStart(run: Int, controller: Int) {
        guard run == self.run, controller == currentController else { return }
        starting = true
    }

    func didStart(_ shown: AVPictureInPictureController, run: Int, controller: Int) {
        // A window of a guest that is gone, or of a controller that was let go
        // of, shows nothing that runs.
        guard run == self.run, controller == currentController else {
            closeWindow(shown)
            return
        }
        starting = false
        // iOS showed the window after the policy gave up waiting for it: the
        // guest is paused, and the window would show a frozen picture.
        guard events?.pictureInPictureDidStart() ?? true else {
            closeWindow(shown)
            return
        }
        arm(rate: Self.showing)
    }

    func didFailToStart(run: Int, controller: Int) {
        guard run == self.run, controller == currentController else { return }
        starting = false
        events?.pictureInPictureDidFailToStart()
    }

    func didStop(run: Int, controller: Int) {
        guard run == self.run else { return }
        // A stop of a controller that another has replaced is the end of a
        // window the policy is no longer waiting on: the policy's window is the
        // newest controller's, and that one has yet to start or stop.
        guard controller == controllerNumber else { return }
        if controller == currentController {
            starting = false
            // The mirror goes back to the slow trickle only for a guest that
            // still runs and still wants the window: after the run's end the
            // sink is not registered again.
            if guestRunning, wanted() { arm(rate: Self.standby) }
        }
        events?.pictureInPictureDidStop()
    }
}

/// Holds the window's layer in the view hierarchy, behind the guest's display:
/// iOS starts the window on its own only for a layer that is on screen.
struct GuestPictureInPictureAnchor: UIViewRepresentable {
    let window: GuestPictureInPicture

    func makeUIView(context: Context) -> GuestPictureInPictureAnchorView {
        GuestPictureInPictureAnchorView(layer: window.layer)
    }

    func updateUIView(_ view: GuestPictureInPictureAnchorView, context: Context) {}
}

final class GuestPictureInPictureAnchorView: UIView {
    private let hosted: AVSampleBufferDisplayLayer

    init(layer: AVSampleBufferDisplayLayer) {
        hosted = layer
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        self.layer.addSublayer(layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        hosted.frame = bounds
    }
}

#endif

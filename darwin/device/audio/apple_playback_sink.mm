// SPDX-License-Identifier: GPL-2.0-or-later

#include "playback_sink.hpp"

#include "audio_background.hpp"
#include "audio_session.hpp"
#include "interruption_record.hpp"
#include "output_claim.hpp"
#include "playback_mute_clock.hpp"
#include "playback_output_cycle.hpp"
#include "platform/audio_figures.hpp"
#include "playback_output_recovery.hpp"
#include "playback_rest.hpp"
#include "playback_underrun.hpp"
#include "protocol.hpp"
#include "release_deferral.hpp"

#import <AVFAudio/AVFAudio.h>
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#if !TARGET_OS_IPHONE
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#endif

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace uml::audio {
namespace {

struct NotificationFlags final {
    explicit NotificationFlags(std::shared_ptr<const Waker> source)
        : wake(std::move(source))
    {
    }

    void signal(std::atomic_bool& flag) noexcept
    {
        flag.store(true, std::memory_order_release);
        wake->notify();
    }

    /* The number of the engine that signals: an engine's notifications count
     * only while it is the current one, so that an engine just dropped, or one
     * not yet adopted, never speaks for its successor. A new number is taken
     * before the engine it names is made. */
    [[nodiscard]] std::uint64_t nextEngine() noexcept
    {
        return engineNumber.fetch_add(1, std::memory_order_acq_rel) + 1U;
    }

    std::shared_ptr<const Waker> wake;
    // The engine or the route changed: set by the engine's own notification,
    // and on iOS by the session's route change too.
    std::atomic_bool configurationChanged {};
    // The engine's own notification arrived, as opposed to a route change.
    std::atomic_bool engineChanged {};
    std::atomic<std::uint64_t> engineNumber {};
    // Advanced when the system takes the session or deactivates it: a claim
    // taken at an earlier value is no longer good, and an activation decided
    // at one is not made.
    std::atomic<std::uint64_t> sessionEpoch {};
#if TARGET_OS_IPHONE
    /* What the system reported about an interruption: its beginning, or its
     * end with the system's advice on resuming, which belongs to that end. The
     * events are kept in the order they came, because the device thread acts on
     * them later and an end followed by a new beginning is not a beginning
     * followed by an end: the first leaves the sink interrupted, and the second
     * would resume it on the advice of an interruption that is over. */
    struct InterruptionEvent final {
        bool began {};
        bool resumeRecommended {};
        // For a beginning, the number the session's record gave it.
        std::uint64_t number {};
    };

    /* A notice that invalidates the session is in the ring before the epoch
     * moves: a decision bound to an epoch has then drained every notice that
     * preceded it, and any later one has moved the epoch past it, or will. */
    void report(InterruptionEvent event)
    {
        {
            const std::lock_guard guard(eventsLock);
            // A device thread that never looks cannot be answered, and only
            // the latest events can matter.
            if (events.size() == maximumEvents)
                events.erase(events.begin());
            events.push_back(event);
        }
        if (event.began)
            sessionEpoch.fetch_add(1, std::memory_order_release);
        wake->notify();
    }

    /* The system deactivated the session with no interruption to report. */
    void invalidateSession() noexcept
    {
        sessionEpoch.fetch_add(1, std::memory_order_release);
        wake->notify();
    }

    [[nodiscard]] std::vector<InterruptionEvent> takeInterruptionEvents()
    {
        const std::lock_guard guard(eventsLock);
        return std::exchange(events, {});
    }

    static constexpr std::size_t maximumEvents = 32;
    std::mutex eventsLock;
    std::vector<InterruptionEvent> events;
#endif
};

class CompletionQueue final {
public:
    static constexpr std::size_t capacity = 512;

    CompletionQueue()
    {
        for (std::size_t index = 0; index < cells_.size(); ++index)
            cells_[index].sequence.store(index, std::memory_order_relaxed);
    }

    void push(const PlaybackCompletion& completion) noexcept
    {
        const auto position =
            enqueuePosition_.fetch_add(1, std::memory_order_relaxed);
        auto& cell = cells_[position % capacity];
        while (cell.sequence.load(std::memory_order_acquire) != position) {
        }
        cell.completion = completion;
        cell.sequence.store(position + 1U, std::memory_order_release);
    }

    [[nodiscard]] bool pop(PlaybackCompletion& completion) noexcept
    {
        auto& cell = cells_[dequeuePosition_ % capacity];
        if (cell.sequence.load(std::memory_order_acquire) !=
            dequeuePosition_ + 1U) {
            return false;
        }
        completion = cell.completion;
        cell.sequence.store(
            dequeuePosition_ + capacity, std::memory_order_release);
        ++dequeuePosition_;
        return true;
    }

private:
    struct Cell final {
        std::atomic<std::size_t> sequence {};
        PlaybackCompletion completion {};
    };

    std::array<Cell, capacity> cells_;
    std::atomic<std::size_t> enqueuePosition_ {};
    std::size_t dequeuePosition_ {};
};

/* The host's clock for the underrun watch: nanoseconds on a steady clock, never
 * 0. */
[[nodiscard]] std::uint64_t steadyNanoseconds() noexcept
{
    return static_cast<std::uint64_t>(
        std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now().time_since_epoch())
            .count()) + 1U;
}

struct PlaybackState final {
    struct Slot final {
        AVAudioPCMBuffer* __strong buffer {};
        std::atomic<std::uint64_t> ticket {};
        std::uint64_t requestId {};
        // The device completed the period early: its sound is the cushion.
        // The device thread's.
        bool ahead {};
    };

    explicit PlaybackState(std::shared_ptr<const Waker> source)
        : wake(std::move(source))
        , slots(std::make_unique<Slot[]>(protocol::maximumPeriods))
    {
    }

    // `latencyBytes` is how long the period still takes to be heard (see
    // PlaybackCompletion): the periods still queued are the guest's to count.
    // `consumedByOutput` is for the player's own completion handler: if the
    // period was the last the player held, the player has run dry
    // (UnderrunWatch).
    void finish(
        std::uint64_t requestId,
        PlaybackOutcome outcome,
        std::uint32_t latencyBytes,
        bool consumedByOutput = false) noexcept
    {
        const auto before = consumePending();
        if (before == 0)
            return;
        if (consumedByOutput) {
            const auto at = steadyNanoseconds();
            underruns.consumed(before - 1U, at);
            lastConsumed.store(at, std::memory_order_relaxed);
            if (watchFirstConsumed.exchange(false, std::memory_order_acq_rel))
                firstConsumed.store(at, std::memory_order_release);
        }
        finished[static_cast<std::size_t>(outcome)].fetch_add(
            1, std::memory_order_relaxed);
        completions.push({
            .requestId = requestId,
            .latencyBytes = latencyBytes,
            .outcome = outcome,
        });
        wake->notify();
    }

    void discard() noexcept { (void)consumePending(); }

private:
    // The periods that were pending before this one, 0 when none was.
    [[nodiscard]] std::uint32_t consumePending() noexcept
    {
        auto previous = pending.load(std::memory_order_acquire);
        while (previous != 0 &&
               !pending.compare_exchange_weak(
                   previous, previous - 1U, std::memory_order_acq_rel)) {
        }
        return previous;
    }

public:
    std::shared_ptr<const Waker> wake;
    std::unique_ptr<Slot[]> slots;
    CompletionQueue completions;
    std::atomic<std::uint32_t> pending {};
    // Whether the player ran out of sound while the stream played.
    UnderrunWatch underruns;
    // Periods completed so far, by outcome, and how many of the played ones
    // a mute completed rather than the output: only the pace check reads
    // them.
    std::array<std::atomic<std::uint64_t>, 3> finished {};
    std::atomic<std::uint64_t> finishedByMute {};
    // What a period the output consumed reports, set whenever the output
    // starts (measureOutputLatency).
    std::atomic<std::uint32_t> outputLatencyBytes {};
    // When the output last consumed a period (steadyNanoseconds), for the
    // schedule the output's rest carries on; and, once the device thread asks
    // to watch (`watchFirstConsumed`), when it consumed the first one after
    // that.
    std::atomic<std::uint64_t> lastConsumed {};
    std::atomic<bool> watchFirstConsumed {};
    std::atomic<std::uint64_t> firstConsumed {};
    // Bumped when a mute or a new engine takes over the queued periods: the
    // completion handlers of buffers scheduled before it then stand down.
    std::atomic<std::uint64_t> epoch {};
    // The slots the sink uses: the guest's periods (`guestSlots`) and the
    // ones reserved beyond them for the media cushion.
    std::size_t slotCount {};
    std::size_t guestSlots {};
    std::uint32_t periodBytes {};
    std::uint64_t nextTicket {1};
    std::size_t nextSlot {};
};

/* The engine and the player node on it, which are made and replaced
 * together. */
struct Output final {
    AVAudioEngine* __strong engine {};
    AVAudioPlayerNode* __strong player {};
    // The player is connected and the engine prepared: false for an engine
    // made when its output had no route (see makeOutput).
    bool connected {};
    // Listens for the engine's configuration changes.
    id __strong observer {};
};

// Listens for the configuration changes of `engine` while it is engine
// `number`, the current one (NotificationFlags::nextEngine).
[[nodiscard]] id observeEngine(AVAudioEngine* engine, std::uint64_t number,
    const std::shared_ptr<NotificationFlags>& notifications)
{
    const std::weak_ptr<NotificationFlags> weakNotifications = notifications;
    return [[NSNotificationCenter defaultCenter]
        addObserverForName:AVAudioEngineConfigurationChangeNotification
                    object:engine
                     queue:nil
                usingBlock:^(NSNotification*) {
                  const auto flags = weakNotifications.lock();
                  if (!flags || flags->engineNumber.load(
                                    std::memory_order_acquire) != number)
                      return;
                  flags->engineChanged.store(true, std::memory_order_release);
                  flags->signal(flags->configurationChanged);
                }];
}

// Whether the engine's output node reports a route: a rate and channels.
[[nodiscard]] bool outputRouteUp(AVAudioEngine* engine) noexcept
{
    @try {
        AVAudioFormat* const format = [engine.outputNode outputFormatForBus:0];
        return format != nil && format.sampleRate > 0.0 &&
            format.channelCount > 0;
    } @catch (NSException*) {
        return false;
    }
}

/* The engine calls that report an error exist from iOS 27: `connect:to:format:
 * error:` and `playAndReturnError:`. Below it the calls without a report are
 * the only ones, and a failure there raises an exception, which every caller
 * already catches. iOS 27 deprecates the old calls, which a host from iOS 27
 * on (macOS included) never reaches. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
[[nodiscard]] bool connectPlayer(AVAudioEngine* engine,
    AVAudioPlayerNode* player, AVAudioFormat* format, NSError** error)
{
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 270000
    if (@available(iOS 27.0, *)) {
        return [engine connect:player
                            to:engine.mainMixerNode
                        format:format
                         error:error];
    }
#else
    (void)error;
#endif
    [engine connect:player to:engine.mainMixerNode format:format];
    return true;
}

[[nodiscard]] bool startPlayer(AVAudioPlayerNode* player, NSError** error)
{
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 270000
    if (@available(iOS 27.0, *))
        return [player playAndReturnError:error];
#else
    (void)error;
#endif
    // `play` reports nothing, and it returns with the player stopped when its
    // engine stopped between the engine's start and this call, as a change of
    // the format or the route does. What counts is that the player plays.
    [player play];
    return player.isPlaying;
}
#pragma clang diagnostic pop

/* An engine with a player node, connected for `format` and prepared. It takes
 * the output route as it is when it is made, so it is made only once the
 * session is active (see EngineHealth), and with no other engine alive: an
 * engine made while another that lost the route still exists gets none either.
 * An engine whose output has no route is left unconnected, because connecting
 * it would build the graph on a format that does not exist, and it is replaced
 * before it is started anyway. */
[[nodiscard]] Output makeOutput(AVAudioFormat* format,
    const std::shared_ptr<NotificationFlags>& notifications)
{
    Output output;
    // What the engine just dropped says from now on is not for this one, and
    // what this one says is heard from the moment it exists, before it starts.
    const auto number = notifications->nextEngine();
    notifications->engineChanged.store(false, std::memory_order_release);
    output.engine = [[AVAudioEngine alloc] init];
    output.observer = observeEngine(output.engine, number, notifications);
    output.player = [[AVAudioPlayerNode alloc] init];
    @try {
        [output.engine attachNode:output.player];
        if (format != nil && outputRouteUp(output.engine)) {
            NSError* error = nil;
            if (connectPlayer(output.engine, output.player, format, &error)) {
                [output.engine prepare];
                output.connected = true;
            }
        }
    } @catch (NSException*) {
        // Before iOS 27 a connection that fails raises. The pair is returned
        // as it is, unconnected, with its observer: an exception that left
        // here would drop the observer's token, and the registration would
        // outlive every owner that could remove it.
        output.connected = false;
    }
    return output;
}

enum class EngineStart : std::uint8_t {
    running,
    // The output node reports no route: nothing was started.
    noRoute,
    failed,
    // An exception was raised: terminal, never a wait.
    raised,
};

/* Starts the engine of `output` with the session active. An engine that is to
 * be replaced (`stale`, or its output node has no route) is stopped and
 * dropped, and one made now takes its place; so is one that will not start
 * though it had a route, once. `output` must hold the only references to the
 * old pair, or the old engine outlives its replacement. `replaced` is set when
 * `output` holds a fresh pair for the caller to adopt, and `epoch` is bumped
 * before the old player goes, so that the completion handlers of the buffers
 * it holds stand down. An engine whose output has no route is never started:
 * starting it fails and teaches nothing. It runs on the device thread and on
 * the thread that takes the session back, and touches nothing of the sink. */
[[nodiscard]] EngineStart startEngine(Output& output, AVAudioFormat* format,
    bool stale, std::atomic<std::uint64_t>& epoch, bool& replaced,
    const std::shared_ptr<NotificationFlags>& notifications) noexcept
{
    @try {
        NSError* error = nil;
        for (;;) {
            if (mustReplaceEngine(stale, outputRouteUp(output.engine))) {
                epoch.fetch_add(1, std::memory_order_acq_rel);
                if (output.observer != nil) {
                    [[NSNotificationCenter defaultCenter]
                        removeObserver:output.observer];
                }
                @try {
                    [output.player stop];
                    [output.engine stop];
                } @catch (NSException*) {
                }
                output = {};
                output = makeOutput(format, notifications);
                replaced = true;
                stale = false;
                if (!outputRouteUp(output.engine))
                    return EngineStart::noRoute;
                if (!output.connected)
                    return EngineStart::failed;
            }
            if (!outputRouteUp(output.engine))
                return EngineStart::noRoute;
            if (output.engine.isRunning ||
                [output.engine startAndReturnError:&error])
                return EngineStart::running;
            if (!outputRouteUp(output.engine))
                return EngineStart::noRoute;
            if (replaced)
                return EngineStart::failed;
            stale = true;
        }
    } @catch (NSException*) {
        return EngineStart::raised;
    }
}

[[nodiscard]] constexpr session::Client sessionClient(
    PlaybackOutput output) noexcept
{
    return output == PlaybackOutput::first ? session::Client::playback
                                           : session::Client::playbackSecond;
}

/* The process's audio session, as one of the playback outputs holds it: each
 * output is a client of its own. */
class PlaybackSessionPort final : public SessionPort {
public:
    explicit PlaybackSessionPort(session::Client client) noexcept
        : client_(client)
    {
    }

    [[nodiscard]] session::Acquired acquire(
        session::Guard guard) noexcept override
    {
        return session::acquire(client_, guard);
    }

    void release() noexcept override { session::release(client_); }

private:
    session::Client client_;
};

/* The process's output cycles: what each playback output asks, which the
 * macOS output device is set to the shortest of (see OutputCycles). */
[[nodiscard]] OutputCycles& processOutputCycles() noexcept
{
    static OutputCycles cycles;
    return cycles;
}

class ApplePlaybackSink final : public PlaybackSink {
public:
    ApplePlaybackSink(std::shared_ptr<const Waker> waker,
        std::shared_ptr<AudioBackground> background, PlaybackOutput output)
        : output_(output)
        , wake_(std::move(waker))
        , background_(std::move(background))
        , notifications_(std::make_shared<NotificationFlags>(wake_))
        , state_(std::make_shared<PlaybackState>(wake_))
        , engine_([[AVAudioEngine alloc] init])
        , player_([[AVAudioPlayerNode alloc] init])
        , sessionPort_(sessionClient(output))
        , conditions_(notifications_->sessionEpoch, background_.get())
        , claim_(sessionPort_, conditions_)
    {
        // What the host set before this output existed is the mode in force:
        // the first look at the levels acts on it.
        [engine_ attachNode:player_];
        configurationObserver_ =
            observeEngine(engine_, notifications_->nextEngine(), notifications_);
#if TARGET_OS_IPHONE
        const std::weak_ptr<NotificationFlags> weakNotifications =
            notifications_;
        // Each beginning is counted in the session's record by the
        // notification itself, so that an output made later finds it there.
        const session::Client client = sessionClient(output);
        routeObserver_ = [[NSNotificationCenter defaultCenter]
            addObserverForName:AVAudioSessionRouteChangeNotification
                        object:[AVAudioSession sharedInstance]
                         queue:nil
                    usingBlock:^(NSNotification*) {
                      const auto flags = weakNotifications.lock();
                      if (!flags)
                          return;
                      flags->signal(flags->configurationChanged);
                    }];
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 270000
        if (@available(iOS 27.0, *)) {
            /* iOS 27 replaces the interruption notification with two: the
             * session becoming inactive, which also reports the app's own
             * deactivations, and the system's resumption recommendation. An
             * interruption is a deactivation that carries an interruption
             * context. Every recommendation ends the interruption; whether the
             * sink takes the session back at once depends on its advice (see
             * endInterruption). */
            deactivationObserver_ = [[NSNotificationCenter defaultCenter]
                addObserverForName:AVAudioSessionDidBecomeInactiveNotification
                            object:[AVAudioSession sharedInstance]
                             queue:nil
                        usingBlock:^(NSNotification* notification) {
                          const auto flags = weakNotifications.lock();
                          if (!flags)
                              return;
                          const AVAudioSessionDeactivationContext* context =
                              notification.userInfo[
                                  AVAudioSessionDeactivationContextKey];
                          if (context.interruptionContext != nil)
                              flags->report({.began = true,
                                  .number = session::interruptions()
                                                .posted(client)});
                          else if (context.source ==
                                   AVAudioSessionDeactivationSourceSystem)
                              flags->invalidateSession();
                        }];
            resumptionObserver_ = [[NSNotificationCenter defaultCenter]
                addObserverForName:
                    AVAudioSessionResumptionRecommendationNotification
                            object:[AVAudioSession sharedInstance]
                             queue:nil
                        usingBlock:^(NSNotification* notification) {
                          const auto flags = weakNotifications.lock();
                          if (!flags)
                              return;
                          const AVAudioSessionResumptionContext* context =
                              notification.userInfo[
                                  AVAudioSessionResumptionContextKey];
                          flags->report({.resumeRecommended =
                                  context.recommendation ==
                                  AVAudioSessionResumptionRecommendationShouldResume});
                        }];
        } else
#endif
        {
            /* Before iOS 27 the system posts one notification, for an
             * interruption's beginning and its end. The sink resumes on every
             * end it reports, and takes the session back at once only on the
             * system's advice, which the end's options carry. iOS 27
             * deprecates the notification, which a system from iOS 27 on
             * never reaches here. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            interruptionObserver_ = [[NSNotificationCenter defaultCenter]
                addObserverForName:AVAudioSessionInterruptionNotification
                            object:[AVAudioSession sharedInstance]
                             queue:nil
                        usingBlock:^(NSNotification* notification) {
                          const auto flags = weakNotifications.lock();
                          if (!flags)
                              return;
                          const NSNumber* type = notification.userInfo[
                              AVAudioSessionInterruptionTypeKey];
                          if (type.unsignedIntegerValue ==
                              AVAudioSessionInterruptionTypeBegan) {
                              flags->report({.began = true,
                                  .number = session::interruptions()
                                                .posted(client)});
                              return;
                          }
                          const NSNumber* options = notification.userInfo[
                              AVAudioSessionInterruptionOptionKey];
                          flags->report({.resumeRecommended =
                                  (options.unsignedIntegerValue &
                                      AVAudioSessionInterruptionOptionShouldResume) != 0});
                        }];
#pragma clang diagnostic pop
        }
#endif
    }

    ~ApplePlaybackSink() override
    {
        // A resumption in flight holds the engine and its observer until reset
        // has waited for it.
        reset();
        @try {
            [[NSNotificationCenter defaultCenter]
                removeObserver:configurationObserver_];
#if TARGET_OS_IPHONE
            [[NSNotificationCenter defaultCenter] removeObserver:routeObserver_];
            for (id observer : {deactivationObserver_, resumptionObserver_,
                                    interruptionObserver_}) {
                if (observer != nil)
                    [[NSNotificationCenter defaultCenter]
                        removeObserver:observer];
            }
#endif
        } @catch (NSException*) {
        }
        @try {
            [engine_ detachNode:player_];
        } @catch (NSException*) {
        }
    }

    [[nodiscard]] bool configure(
        const PlaybackParameters& parameters) override
    {
#if TARGET_OS_IPHONE
        settleResumption();
#endif
        refresh(false);
        // Queued periods belong to the current state, and their completions
        // arrive only there: replacing it would strand them, so they must
        // come back first, as prepare() also requires.
        if (state_->pending.load(std::memory_order_acquire) != 0)
            return false;
        @try {
            [player_ stop];
            [engine_ stop];
            // A stream set up again ends at once, what a release that waited
            // was to end included.
            endDeferral_.forget();
            disarmEndTimer();
            forgetRest(RestEnd::configure);
            streamEnded();
#if TARGET_OS_IPHONE
            endStreamMute();
#endif
            configured_ = false;
            prepared_ = false;
            running_ = false;
            state_ = std::make_shared<PlaybackState>(wake_);
            auto state = state_;
            state->slotCount = parameters.bufferBytes / parameters.periodBytes;
            state->guestSlots = state->slotCount;
            state->periodBytes = parameters.periodBytes;
            parked_ = false;
            format_ = [[AVAudioFormat alloc]
                initWithCommonFormat:AVAudioPCMFormatInt16
                         sampleRate:parameters.sampleRate
                           channels:parameters.channels
                        interleaved:YES];
            if (format_ == nil || state->slotCount == 0 ||
                state->slotCount > protocol::maximumPeriods)
                return false;
            const auto frameCapacity = static_cast<AVAudioFrameCount>(
                parameters.periodBytes /
                (parameters.channels * parameters.bytesPerSample));
#if TARGET_OS_IPHONE
            muteClock_ = MuteClock(parameters.sampleRate, frameCapacity);
#endif
            periodFrames_ = frameCapacity;
            rest_.configure(
                parameters.sampleRate, frameCapacity, state->slotCount);
            periodsPerSecond_ = static_cast<double>(parameters.sampleRate) /
                static_cast<double>(frameCapacity);
            outputCycle_ = OutputCycle::seconds(parameters);
            // iOS asks the session, which the next activation applies.
            session::preferIoCycle(sessionClient(output_), outputCycle_);
            processOutputCycles().ask(outputIndex(), outputCycle_);
            paceSampled_ = {};
            for (std::size_t index = 0; index < state->slotCount; ++index) {
                state->slots[index].buffer = [[AVAudioPCMBuffer alloc]
                    initWithPCMFormat:format_
                        frameCapacity:frameCapacity];
                if (state->slots[index].buffer == nil)
                    return false;
            }
            // An engine that is to be replaced is connected when its
            // replacement is made, with the session active.
            if (!health_.mustReplace(outputRouteUp(engine_))) {
                [engine_ disconnectNodeOutput:player_];
                NSError* connectError = nil;
                if (!connectPlayer(engine_, player_, format_, &connectError)) {
                    configured_ = false;
                    prepared_ = false;
                    running_ = false;
                    fault("the engine would not connect");
                    return false;
                }
#if !TARGET_OS_IPHONE
                applyOutputCycle();
#endif
            }
            configured_ = true;
            prepared_ = false;
            running_ = false;
            faulted_ = false;
            return true;
        } @catch (NSException*) {
            configured_ = false;
            prepared_ = false;
            running_ = false;
            fault("the sink could not be configured");
            return false;
        }
    }

    [[nodiscard]] bool prepare() override
    {
#if TARGET_OS_IPHONE
        settleResumption();
#endif
        refresh(false);
        if (!configured_ || state_->pending.load(std::memory_order_acquire) != 0)
            return false;
        @try {
            // A release that waited keeps its own time through a prepare,
            // and ends here when that has passed or the output must end it;
            // the engine of one that still waits still runs, and needs no
            // preparing.
            serviceEnd(true);
            if (!health_.mustReplace(outputRouteUp(engine_)) &&
                !engine_.isRunning)
                [engine_ prepare];
            prepared_ = true;
            faulted_ = false;
            return true;
        } @catch (NSException*) {
            fault("the engine would not prepare");
            return false;
        }
    }

    /* An output that will not start does not fail the guest's stream. The
     * stream runs, the sink discards what it is given (enqueue() reports
     * it), the device paces the guest on its own clock, and the next route
     * change or end of an interruption tries the output again. A false
     * return means only that the sink was not prepared. */
    [[nodiscard]] bool start() override
    {
        if (!configured_ || !prepared_)
            return false;
#if TARGET_OS_IPHONE
        settleResumption();
#endif
        refresh(false);
        // A stream that recovers from an underrun starts again without being
        // set up: its release withdrew the request that set up made.
        askOutputCycle(outputCycle_);
        state_->underruns.forget();
        // A start that finds the output at rest (the plan's restart) ends it
        // here: the engine starts below.
        handBackRest(RestEnd::guestStart);
        // A release that waited for this start finds the engine running and
        // the session claimed: both are the stream's again as they stand.
        const bool kept = endDeferral_.started();
        disarmEndTimer();
        // A paused output plays nothing and holds no session: the stream runs
        // and the device paces the guest until the mode changes.
        if (effective_ == BackgroundMode::paused) {
            running_ = true;
            faulted_ = false;
            return true;
        }
        running_ = true;
#if TARGET_OS_IPHONE
        // A mute that said so, and that this start ends, says that it ended.
        const bool mutedLogged = muted_ && muteLogged_;
        // Another app holds the session: the stream starts muted and the
        // sink takes the session when that app lets go, not before.
        bool sessionReady = false;
        if (interrupted_) {
            if (session::otherAudioPlaying()) {
                faulted_ = false;
                enterMute();
                return true;
            }
            switch (takeNow(kept)) {
            case Take::taken:
                break;
            case Take::paused:
                faulted_ = false;
                return true;
            case Take::refused:
                faulted_ = false;
                enterMute();
                return true;
            }
            leaveMute();
            sessionReady = true;
        }
        if (!sessionReady) {
            switch (takeNow(kept)) {
            case Take::taken:
                break;
            case Take::paused:
                faulted_ = false;
                return true;
            case Take::refused:
                // An interruption began while the session was asked for: it
                // owns the mute and its way back.
                if (interrupted_) {
                    faulted_ = false;
                    enterMute();
                    return true;
                }
                // The system would not activate the session, as when the
                // guest resumes before the app is active: play muted and ask
                // again.
                if (waitForOutput(WaitCause::session))
                    return true;
                failToStart();
                return true;
            }
        }
#else
        switch (takeNow(kept)) {
        case Take::taken:
            break;
        case Take::paused:
            faulted_ = false;
            return true;
        case Take::refused:
            failToStart();
            return true;
        }
#endif
#if TARGET_OS_IPHONE
        // A wait that this start found under way (a recovery that failed
        // while the start settled it) is this start's attempt, and its mute
        // goes on through the bring-up: the sound it holds is handed to the
        // player once the player runs and, for media the host holds, is
        // paused (a player that is given periods first renders them between
        // its play and its pause). If the bring-up fails, the wait goes on
        // with its first deadline.
        const bool waited =
            cushionStream() && muted_ && routeWait_.waiting();
#endif
        const auto brought = bringUpOutput();
        switch (brought) {
        case OutputStart::running:
            faulted_ = false;
#if TARGET_OS_IPHONE
            if (waited)
                leaveMute();
            if (mutedLogged && !muted_)
                sayResumed(Clock::now());
#endif
            return true;
        case OutputStart::noRoute:
#if TARGET_OS_IPHONE
            if (waited)
                enterMute(nullptr);
#endif
            if (waitForOutput(WaitCause::route))
                return true;
            break;
        case OutputStart::failed:
        case OutputStart::raised: {
            const bool raised = brought == OutputStart::raised;
            // An exception ends the output: its player stops and the
            // callbacks of what it holds stand down before the periods go
            // back and the session with them. A wait that goes on keeps the
            // mute that it is in, which no longer stops an engine that runs
            // under a player that would not play.
#if TARGET_OS_IPHONE
            if (raised || waited)
                haltOutput();
            if (waited && !raised)
                enterMute(nullptr);
#else
            if (raised)
                haltOutput();
#endif
            // A stream with the cushion's slots waits for the output, with
            // the session it took (see waitOnFailure); an exception is not
            // waited for.
            if (waitOnFailure(raised))
                return true;
#if TARGET_OS_IPHONE
            if (waited)
                endMute();
#endif
            break;
        }
        }
        claim_.release();
        failToStart();
        return true;
    }

    void stop() noexcept override
    {
#if TARGET_OS_IPHONE
        settleResumption();
#endif
        @try {
            refresh(false);
            [player_ pause];
        } @catch (NSException*) {
        }
        handBackRest(RestEnd::guestStop);
        // A restart from the rest ends with the stream: a recovery that
        // follows is not it.
        restartWatch_.retire();
        state_->underruns.forget();
        running_ = false;
#if TARGET_OS_IPHONE
        cancelMuteTimer();
        // A stopped stream waits for no route: its periods go back to the
        // player, which holds them, and start() asks again.
        if (routeWait_.waiting() || restMute_) {
            routeWait_.end();
            if (!interrupted_)
                leaveMute();
        }
#endif
    }

    void release() noexcept override
    {
#if TARGET_OS_IPHONE
        settleResumption();
#endif
        @try {
            refresh(false);
            [player_ stop];
        } @catch (NSException*) {
        }
        abortPending();
        forgetRest(RestEnd::release);
        // A released stream asks nothing of the output's cycle until it is set
        // up again or starts again; the cycle of an output that remains
        // applies.
        askOutputCycle(0.0);
        // The engine's pause and the session's return wait for a start that
        // may follow at once (ReleaseDeferral), unless something ends the
        // stream for good. The player has stopped and the periods are back
        // whichever it is.
        EndEffects effects {*this};
        endDeferral_.released(std::chrono::steady_clock::now(),
            ReleaseDeferral::mustEndAtRelease(endInputs(), engineRanStream()),
            effects);
        armEndTimer();
#if TARGET_OS_IPHONE
        endStreamMute();
#endif
        prepared_ = false;
        running_ = false;
        faulted_ = false;
    }

    void reset() noexcept override
    {
#if TARGET_OS_IPHONE
        settleResumption();
#endif
        // What the host asked before the reset was about the guest that ends
        // with it: its setting stays, and none of its other effects, so a
        // media request that has not been applied does not claim the session
        // again behind the reset.
        forgetPendingRequests();
        @try {
            [player_ stop];
            [engine_ stop];
        } @catch (NSException*) {
        }
        // The guest is quiesced or gone: the session goes back in every mode,
        // and no release is left waiting; the timer that woke the thread for
        // it is gone before the sink is.
        endDeferral_.forget();
        cancelEndTimer();
        forgetRest(RestEnd::reset);
        cancelRestTimer();
        askOutputCycle(0.0);
        claim_.release();
#if TARGET_OS_IPHONE
        endStreamMute();
#endif
        try {
            state_ = std::make_shared<PlaybackState>(wake_);
        } catch (...) {
            // Reset is a transport teardown boundary and cannot report an
            // allocation failure. The stopped state remains safe to replace
            // on the next successful configure request.
        }
        held_ = false;
        parked_ = false;
        configured_ = false;
        prepared_ = false;
        running_ = false;
        faulted_ = false;
    }

    [[nodiscard]] PlaybackEnqueueResult enqueue(
        std::uint64_t requestId,
        std::span<const std::uint8_t> pcm) override
    {
        auto state = state_;
        if (!prepared_ || pcm.size() != state->periodBytes ||
            state->slotCount == 0)
            return PlaybackEnqueueResult::failed;
        if (faulted_ || effective_ == BackgroundMode::paused) {
            ++arrived_;
            ++declined_;
            return PlaybackEnqueueResult::discarded;
        }
        PlaybackState::Slot* selected = nullptr;
        std::size_t selectedIndex = 0;
        for (std::size_t offset = 0; offset < state->slotCount; ++offset) {
            const auto index = (state->nextSlot + offset) % state->slotCount;
            if (state->slots[index].ticket.load(std::memory_order_acquire) ==
                0) {
                selected = &state->slots[index];
                selectedIndex = index;
                state->nextSlot = (index + 1U) % state->slotCount;
                break;
            }
        }
        if (selected == nullptr)
            return PlaybackEnqueueResult::retry;
        std::uint64_t ticket {};
        @try {
            selected->buffer.frameLength = selected->buffer.frameCapacity;
            auto* audioBuffer = selected->buffer.mutableAudioBufferList;
            if (audioBuffer == nullptr || audioBuffer->mNumberBuffers != 1 ||
                audioBuffer->mBuffers[0].mData == nullptr ||
                static_cast<std::size_t>(
                    audioBuffer->mBuffers[0].mDataByteSize) < pcm.size())
                return PlaybackEnqueueResult::discarded;
            std::memcpy(audioBuffer->mBuffers[0].mData, pcm.data(), pcm.size());

            ticket = state->nextTicket++;
            selected->requestId = requestId;
            selected->ahead = false;
            selected->ticket.store(ticket, std::memory_order_release);
            [[maybe_unused]] const auto queued =
                state->pending.fetch_add(1, std::memory_order_release);
            ++arrived_;
            if (restArmed() || rest_.resting()) {
                RestEffects effects {*this};
                switch (rest_.arrived(restArmed(), pcm, queued == 0,
                    OutputRest::Clock::now(), effects, queued)) {
                case OutputRest::Verdict::play:
                    break;
                case OutputRest::Verdict::held:
                    // The rest clock completes the period; nothing is played.
                    state->underruns.forget();
                    armRest();
                    return PlaybackEnqueueResult::accepted;
                case OutputRest::Verdict::resumed:
                    // The rest ended with this period, which the mute clock
                    // completes with the others while the output starts.
                    state->underruns.forget();
#if TARGET_OS_IPHONE
                    armMute();
#endif
                    return PlaybackEnqueueResult::accepted;
                }
            } else {
                rest_.disarmed();
            }
#if TARGET_OS_IPHONE
            if (muted_) {
                // The mute clock completes the period; nothing is played.
                state->underruns.forget();
                if (queued == 0)
                    muteClock_.restart(MuteClock::Clock::now());
                armMute();
                return PlaybackEnqueueResult::accepted;
            }
#endif
            // The player had played all it was given before this period
            // arrived, and the guest was playing: the host output underran.
            if (running_ &&
                state->underruns.arrived(queued, steadyNanoseconds(),
                    static_cast<std::uint64_t>(outputCycle_ * 1e9))) {
                ::uml::platform::noteAudioUnderrun();
            }
            schedule(state, selectedIndex, ticket, requestId);
            return PlaybackEnqueueResult::accepted;
        } @catch (NSException*) {
            if (ticket != 0) {
                auto expected = ticket;
                if (selected->ticket.compare_exchange_strong(
                        expected, 0, std::memory_order_acq_rel))
                    state->discard();
            }
            fault("a period could not be queued");
            return PlaybackEnqueueResult::discarded;
        }
    }

    void handleEvents() override
    {
        @try {
            // The thread that takes the session back is not waited for: the
            // clock keeps serving the guest, and a change that comes meanwhile
            // is applied when the engine is handed back.
            refresh();
            watchPace();
            watchRestart();
            serviceEnd();
            lookRest();
            serviceRest();
#if TARGET_OS_IPHONE
            // A resumption in flight owns the engine: a configuration change
            // it provokes is acted on once it has ended.
            const bool settled = resumption_ == nullptr;
#else
            const bool settled = true;
#endif
            const bool configurationChanged = settled &&
                notifications_->configurationChanged.exchange(
                    false, std::memory_order_acq_rel);
            const bool engineChanged = configurationChanged &&
                notifications_->engineChanged.exchange(
                    false, std::memory_order_acq_rel);
            if (configurationChanged && configured_) {
                // The cushion's sound survives the change: the handlers of
                // the buffers the player holds stand down, so that stopping it
                // does not complete them as played, and the output plays that
                // sound again when it runs.
                const bool keepsAhead = holdsAhead();
                if (keepsAhead)
                    state_->epoch.fetch_add(1, std::memory_order_acq_rel);
                [player_ stop];
                [engine_ stop];
                // A muted sink's periods belong to the mute clock.
                if (!mutedNow()) {
                    if (keepsAhead)
                        abortPendingKeepingAhead();
                    else
                        abortPending();
                }
#if !TARGET_OS_IPHONE
                // The output may be another device now.
                applyOutputCycle();
#endif
                // An engine the change caught without a session or a route is
                // replaced when the output starts, not prepared again.
                health_.configurationChanged(
                    engineChanged, claim_.good(), outputRouteUp(engine_));
                if (!health_.stale())
                    [engine_ prepare];
                // A stream that stopped for good after a failure stays
                // failed, so that no period is held for a player that does
                // not run; a start tries again.
                if (running_)
                    faulted_ = false;
            }
            if (configurationChanged && running_ && !mutedNow() &&
                effective_ != BackgroundMode::paused) {
                auto result = OutputStart::failed;
                bool refused = false;
                const auto taken = takeNow();
                if (taken == Take::taken) {
                    result = bringUpOutput();
                    // The engine that was kept runs the player again with
                    // nothing scheduled: the cushion's sound plays on.
                    if (result == OutputStart::running)
                        playParked();
                } else if (taken == Take::refused) {
                    refused = true;
                } else {
                    // Paused since: the change waits for the mode to end.
                    result = OutputStart::running;
                }
                if (result == OutputStart::running) {
                    faulted_ = false;
                } else if (refused && waitForOutput(WaitCause::session)) {
                    // Asked again by the mute's poll.
                } else if (result != OutputStart::noRoute) {
                    if (!waitOnFailure(result == OutputStart::raised))
                        failOutput("the output did not restart after a change");
                } else if (!waitForOutput(WaitCause::route)) {
                    abortPending();
                    // A missing route is asked for again with the next change.
                    running_ = true;
                    fault("the output did not restart after a change");
                }
            }
#if TARGET_OS_IPHONE
            // The route that was missing may be back: ask for it at once.
            if (configurationChanged && routeWait_.waiting())
                nextHintPoll_ = Clock::now();
            serviceMute();
            // A change that waited for the hand-back of the engine.
            if (resumption_ == nullptr)
                refresh();
#endif
        } @catch (NSException*) {
            failOutput("the output raised an exception");
#if TARGET_OS_IPHONE
            endMute();
#endif
        }
    }

    [[nodiscard]] bool quietUnderHold(
        std::uint64_t generation) noexcept override
    {
        // The last look read this hold, the output acted on it as paused, and
        // no claim or thread of the output's can take the session.
        return ackGeneration_ == generation &&
            effective_ == BackgroundMode::paused && !claim_.held()
#if TARGET_OS_IPHONE
            && resumption_ == nullptr
#endif
            ;
    }

    [[nodiscard]] bool takeCompletion(
        PlaybackCompletion& completion) override
    {
        return state_->completions.pop(completion);
    }

    /* The media cushion (see PlaybackSink). The sink holds the sound it was
     * given in slots, each one a buffer the player holds from its arrival: the
     * guest's periods, and the ones reserved beyond them. */
    [[nodiscard]] bool reserve(std::size_t periods) override
    {
        const auto state = state_;
        if (!configured_ || state->guestSlots == 0)
            return false;
        const auto total = state->guestSlots + periods;
        if (total > protocol::maximumPeriods)
            return false;
        if (total <= state->slotCount)
            return true;
        @try {
            for (std::size_t index = state->slotCount; index < total; ++index) {
                if (state->slots[index].buffer != nil)
                    continue;
                state->slots[index].buffer = [[AVAudioPCMBuffer alloc]
                    initWithPCMFormat:format_
                        frameCapacity:periodFrames_];
                if (state->slots[index].buffer == nil)
                    return false;
            }
        } @catch (NSException*) {
            return false;
        }
        state->slotCount = total;
        return true;
    }

    void markAhead(std::uint64_t requestId) noexcept override
    {
        const auto state = state_;
        for (std::size_t index = 0; index < state->slotCount; ++index) {
            auto& slot = state->slots[index];
            if (slot.ticket.load(std::memory_order_acquire) != 0 &&
                slot.requestId == requestId) {
                slot.ahead = true;
                return;
            }
        }
    }

    void hold(bool held) noexcept override
    {
        held_ = held;
        if (!configured_ || !running_)
            return;
        if (mutedNow()) {
#if TARGET_OS_IPHONE
            // A mute plays nothing while the host holds the media: its clock
            // starts again where the hold ends.
            if (!held && muted_) {
                muteClock_.restart(MuteClock::Clock::now());
                armMute();
            }
#endif
            return;
        }
        @try {
            if (held)
                [player_ pause];
            else if (engine_.isRunning && !player_.isPlaying &&
                effective_ != BackgroundMode::paused) {
                NSError* error = nil;
                (void)startPlayer(player_, &error);
            }
        } @catch (NSException*) {
        }
    }

    void flushQueued() noexcept override
    {
        // The handlers of the buffers the player holds stand down first, so
        // that stopping it does not complete them as played.
        state_->epoch.fetch_add(1, std::memory_order_acq_rel);
        @try {
            [player_ stop];
        } @catch (NSException*) {
        }
        abortPending();
        parked_ = false;
        // The player plays on with what the guest gives next.
        if (configured_ && running_ && !held_ && !mutedNow() &&
            effective_ != BackgroundMode::paused) {
            @try {
                if (engine_.isRunning) {
                    NSError* error = nil;
                    (void)startPlayer(player_, &error);
                }
            } @catch (NSException*) {
            }
        }
    }

    [[nodiscard]] std::uint32_t outputLatencyBytes() const noexcept override
    {
        return state_->outputLatencyBytes.load(std::memory_order_relaxed);
    }

private:
    [[nodiscard]] std::size_t outputIndex() const noexcept
    {
        return output_ == PlaybackOutput::first ? 0U : 1U;
    }

    /* One line on the standard error. Every line begins with "Audio"; the
     * second output's says "Audio (second output)" instead, so that the two
     * outputs' lines tell apart. */
    void say(const char* text) const noexcept
    {
        if (output_ == PlaybackOutput::first || std::strncmp(text, "Audio", 5) != 0) {
            std::fputs(text, stderr);
            return;
        }
        std::fprintf(stderr, "Audio (second output)%s", text + 5);
    }

    [[gnu::format(printf, 2, 3)]] void sayf(const char* format, ...) const noexcept
    {
        std::array<char, 512> text {};
        std::va_list arguments;
        va_start(arguments, format);
        std::vsnprintf(text.data(), text.size(), format, arguments);
        va_end(arguments);
        say(text.data());
    }

    void schedule(
        std::shared_ptr<PlaybackState> state,
        std::size_t index,
        std::uint64_t ticket,
        std::uint64_t requestId)
    {
        const auto epoch = state->epoch.load(std::memory_order_acquire);
        [player_
            scheduleBuffer:state->slots[index].buffer
            completionCallbackType:AVAudioPlayerNodeCompletionDataConsumed
            completionHandler:^(AVAudioPlayerNodeCompletionCallbackType) {
              if (state->epoch.load(std::memory_order_acquire) != epoch)
                  return;
              auto& slot = state->slots[index];
              auto expected = ticket;
              if (slot.ticket.compare_exchange_strong(
                      expected, 0, std::memory_order_acq_rel)) {
                  state->finish(requestId, PlaybackOutcome::played,
                      state->outputLatencyBytes.load(
                          std::memory_order_relaxed),
                      true);
              }
            }];
    }

    /* The output plays again after the host's hold: the cushion's sound that
     * stayed in its slots goes to the player, oldest first. A mute holds it
     * for the mute clock, which hands it back when the output runs. */
    void playParked() noexcept
    {
        // A sink that cannot play keeps the sound parked: the flag ends when
        // the slots are scheduled.
        if (!parked_ || mutedNow() || !running_ || faulted_)
            return;
        @try {
            scheduleQueued();
        } @catch (NSException*) {
            abortPending();
            fault("a period could not be queued");
        }
    }

    // Hands the periods the sink holds to the player, oldest first. Every
    // period the sink holds goes, the cushion's parked sound included, so
    // nothing is left parked to be scheduled again.
    void scheduleQueued()
    {
        parked_ = false;
        const auto state = state_;
        std::array<std::pair<std::uint64_t, std::size_t>,
            protocol::maximumPeriods> queued;
        std::size_t count = 0;
        for (std::size_t index = 0; index < state->slotCount; ++index) {
            const auto ticket =
                state->slots[index].ticket.load(std::memory_order_acquire);
            if (ticket != 0)
                queued[count++] = {ticket, index};
        }
        std::sort(queued.begin(), queued.begin() + count);
        for (std::size_t position = 0; position < count; ++position) {
            const auto [ticket, index] = queued[position];
            schedule(state, index, ticket, state->slots[index].requestId);
        }
    }

    // The period completes as played: the mute clock and the rest clock keep
    // the rate the output would have, so the device has nothing left to pace.
    void completeOldest(PlaybackState& state) noexcept
    {
        std::size_t oldest = state.slotCount;
        std::uint64_t oldestTicket {};
        for (std::size_t index = 0; index < state.slotCount; ++index) {
            const auto ticket =
                state.slots[index].ticket.load(std::memory_order_acquire);
            if (ticket != 0 && (oldest == state.slotCount ||
                                   ticket < oldestTicket)) {
                oldest = index;
                oldestTicket = ticket;
            }
        }
        if (oldest == state.slotCount)
            return;
        auto expected = oldestTicket;
        if (state.slots[oldest].ticket.compare_exchange_strong(
                expected, 0, std::memory_order_acq_rel)) {
            state.finishedByMute.fetch_add(1, std::memory_order_relaxed);
            state.finish(
                state.slots[oldest].requestId, PlaybackOutcome::played, 0);
        }
    }

#if TARGET_OS_IPHONE
    using Clock = MuteClock::Clock;

    // How often a muted sink asks whether the app that took the session is
    // still playing.
    // The poll that asks whether another app let go of the session is also
    // the retry of a start that found no route or no session.
    static constexpr auto hintPollInterval = routeRetryInterval;
    // A mute that starts within this long of a recovery is not logged.
    static constexpr auto flapInterval = std::chrono::seconds(10);

    /* iOS posts the end of an interruption only when the interrupting app
     * deactivates its session. An app that simply stops, or is killed, posts
     * none, and a sink that waited for it would stay paused for as long as
     * the app is in front, while the guest, which sees no pause, times out
     * every write. So an interrupted sink is muted instead: its queued periods
     * complete on the schedule the audio hardware would have kept, the guest's
     * clock keeps running, and the sink takes the session back as soon as the
     * system advises resuming or no other app is playing primary audio (see
     * endInterruption). */

    /* Takes in the notifications that arrived since the last look, so that a
     * request that follows them sees the interruption they report: that one
     * began, and the last end that no later beginning overtook, with the
     * system's advice. An end that a later beginning has overtaken is not
     * acted on: taking the session back now would take it from the app that
     * has it again. Acts on nothing. */
    [[nodiscard]] bool absorb() noexcept
    {
        bool began = false;
        for (const auto& event : notifications_->takeInterruptionEvents()) {
            if (event.began) {
                began = true;
                interrupted_.began(event.number);
                ++interruptions_;
                endPending_ = false;
                continue;
            }
            endPending_ = true;
            endAdvice_ = event.resumeRecommended;
        }
        return began;
    }

    // The system took the session while the stream runs, or the output has no
    // route: mute, or restart a mute the stream was stopped in. `line` is
    // what a mute that is not a flap says, and `cause` what a rest in force
    // says when the mute ends it. No `line` is a mute that goes on: a wait
    // that a hand-back which did not play took back into the mute, which
    // already said so and keeps its start.
    void enterMute(const char* line =
                       "Audio muted: another app holds the audio session\n",
        RestEnd cause = RestEnd::interruption)
    {
        const auto now = Clock::now();
        if (!muted_) {
            // The periods the output rested with are the mute clock's now.
            if (rest_.forget())
                sayRestEnded(cause);
            disarmRestTimer();
            muted_ = true;
            if (line != nullptr) {
                muteStarted_ = now;
                // One line per mute, and none for a mute that follows a
                // recovery closely: a session the system keeps taking back
                // would otherwise log every second.
                muteLogged_ = !flap_.flapping(now);
            }
            // The handlers of buffers the player still holds stand down:
            // their periods are the clock's from here on.
            state_->epoch.fetch_add(1, std::memory_order_acq_rel);
            @try {
                [player_ stop];
                [engine_ pause];
            } @catch (NSException*) {
            }
            if (muteLogged_ && line != nullptr)
                say(line);
        }
        muteClock_.restart(now);
        nextHintPoll_ = now + hintPollInterval;
        armMute();
    }

    // Hands the periods the mute clock still holds back to the player, oldest
    // first, and ends the mute without touching the session.
    void leaveMute()
    {
        if (muted_)
            scheduleQueued();
        endMute();
    }

    /* The stream's mute ends: its periods are no longer the mute clock's.
     * The interruption does not. It is the session's, held by the app that
     * took it, and only the system's word that it is over, the session taken
     * back, or no other app playing ends it; a stream that is torn down and
     * set up again, as when the guest suspends and resumes, finds the session
     * as it was left. */
    void endStreamMute() noexcept
    {
        muted_ = false;
        restMute_ = false;
        routeWait_.end();
        cancelMuteTimer();
    }

    // Forgets any interruption: the session is ours again, or the sink faulted.
    void endMute() noexcept
    {
        endStreamMute();
        interrupted_.settle();
    }

    /* The system says the interrupter let go. Taking the session back
     * activates it, and a playback session that does not mix with others
     * interrupts an app that plays, such as a call. So the sink takes it back
     * at once only on the system's advice to resume. Without that advice an
     * app that still plays keeps the session: the sink stays muted, its
     * periods keep completing on the mute clock, and the next hint poll takes
     * the session back once that app has stopped. A stream that is not running
     * stays interrupted, and its next start asks the same question. */
    void endInterruption(bool resumeRecommended, bool mayResume)
    {
        if (!resumeRecommended && session::otherAudioPlaying())
            return;
        if (!muted_) {
            interrupted_.settle();
            return;
        }
        // A command that is tearing the stream down does not start a thread
        // for it: nothing would collect that thread once the stream stopped.
        if (running_ && mayResume)
            beginResume(cushionStream() && !resumeRecommended);
        else
            leaveMute();
    }

    /* Taking the session back from an app that has just stopped, starting the
     * engine on the route that follows, and the audio hardware's first cycle
     * each take as long as the system takes: measured on an iPad mini 6, about
     * 70, 75 and 210 ms. The device thread completes the guest's periods, and
     * a guest whose write waits for one longer than its stream's buffer lasts
     * (as little as 100 ms with the usual four periods) gets an I/O error. So
     * the session and the engine are taken over on another thread, which
     * plays one short buffer of silence and waits for the player to consume
     * it, while the mute clock goes on completing periods here. The device
     * thread finishes the resumption when the other thread reports; see
     * completeResume. */
    struct Resumption final {
        using Outcome = ResumeResult;

        std::mutex mutex;
        std::condition_variable ended;
        bool finished {};
        Outcome outcome {Outcome::sessionRefused};
        // The attempt ended in an exception: terminal, never a wait.
        bool raised {};
        // The engine and player the thread works on. The sink hands its own
        // over (it has none while the thread runs, and the muted stream
        // needs none) and takes back what the thread leaves, which is a
        // fresh pair if the sink's was not fit to start.
        Output output;
        bool replaced {};
        // Interruptions that had begun when the thread was started.
        std::uint64_t interruptions {};
        // The session's epoch the decision to take it back was made at: the
        // thread asks for the session under a guard bound to it, and the
        // claim it hands over is good as long as the epoch stands.
        std::uint64_t decided {};
        // The device thread no longer wants the session taken back: the
        // thread's wait for the first cycle of the engine ends.
        std::atomic<bool> cancelled {};
        dispatch_semaphore_t __strong rendered {};
    };

    /* What the thread that takes the session back asks the session layer
     * before each of its calls: the claim's own conditions, and for an attempt
     * the system did not advise (`unadvised`) that no other app plays
     * (mayActivate), as late as the layer lets it ask. */
    struct ActivationGuard final {
        const Claim::Decision& decision;
        bool unadvised;

        [[nodiscard]] session::Guard guard() const noexcept
        {
            return {&ActivationGuard::check, this};
        }

    private:
        [[nodiscard]] static bool check(const void* context) noexcept
        {
            const auto& self = *static_cast<const ActivationGuard*>(context);
            return self.decision.guard()() &&
                mayActivate(self.unadvised,
                    self.unadvised && session::otherAudioPlaying());
        }
    };

    // Starts taking the session back, unless that is already under way. An
    // attempt the system did not advise (`unadvised`: the poll's, or the end
    // of an interruption with no advice to resume) of a stream with the
    // cushion's sound looks again whether another app plays, immediately
    // before the session is taken (mayActivate).
    void beginResume(bool unadvised = false)
    {
        if (resumption_ != nullptr)
            return;
        const auto resumption = std::make_shared<Resumption>();
        resumption_ = resumption;
        nextHintPoll_ = Clock::now() + hintPollInterval;
        resumption->output =
            Output {engine_, player_, true, configurationObserver_};
        resumption->interruptions = interruptions_;
        resumption->decided = decided_;
        resumption->rendered = dispatch_semaphore_create(0);
        engine_ = nil;
        player_ = nil;
        configurationObserver_ = nil;
        AVAudioFormat* const format = format_;
        const bool stale = health_.stale();
        const auto state = state_;
        const auto notifications = notifications_;
        // A few milliseconds of silence, played once the engine runs: see
        // the worker below.
        AVAudioPCMBuffer* const probe = [[AVAudioPCMBuffer alloc]
            initWithPCMFormat:format_
                frameCapacity:256];
        if (probe != nil) {
            probe.frameLength = 256;
            const AudioBufferList* const list = probe.audioBufferList;
            for (UInt32 index = 0; index < list->mNumberBuffers; ++index)
                std::memset(list->mBuffers[index].mData, 0,
                    list->mBuffers[index].mDataByteSize);
        }
        const std::weak_ptr<NotificationFlags> weakNotifications =
            notifications_;
        const std::shared_ptr<AudioBackground> hub = background_;
        const std::uint64_t decided = decided_;
        const session::Client client = sessionClient(output_);
        dispatch_async(
            dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
              auto outcome = Resumption::Outcome::sessionRefused;
              Output& output = resumption->output;
              bool replaced = false;
              bool raised = false;
              @try {
                  const Conditions conditions(
                      notifications->sessionEpoch, hub.get());
                  const Claim::Decision decision {conditions, decided};
                  // An attempt from a wait looks for another app first, which
                  // spares the category change, and again in the guard.
                  const ActivationGuard activation {decision, unadvised};
                  const auto taken =
                      mayActivate(unadvised,
                          unadvised && session::otherAudioPlaying())
                      ? session::acquire(client, activation.guard())
                      : session::Acquired::refused;
                  if (taken == session::Acquired::superseded) {
                      outcome = Resumption::Outcome::superseded;
                  } else if (taken == session::Acquired::activated) {
                      NSError* error = nil;
                      // An engine made before the route went, or while it was
                      // away, is replaced by one made with the session taken.
                      const auto started = startEngine(output, format, stale,
                          state->epoch, replaced, notifications);
                      const bool running = started == EngineStart::running;
                      raised = started == EngineStart::raised;
                      outcome = running ? Resumption::Outcome::ready
                          : started == EngineStart::noRoute
                          ? Resumption::Outcome::noRoute
                          : Resumption::Outcome::engineFailed;
                      // The player starts here, with nothing scheduled, so
                      // the periods handed to it later start at once instead
                      // of after the player's own start-up.
                      if (running) {
                          AVAudioPlayerNode* const player = output.player;
                          (void)startPlayer(player, &error);
                          // The engine reports that it runs well before the
                          // audio hardware delivers its first cycle: a fifth
                          // of a second has been measured on the iPad mini
                          // 6. The guest is served by the mute clock until
                          // then, so the first of its periods that the
                          // player gets does not wait out that start-up. The
                          // probe is consumed by the first cycle that runs;
                          // an engine that never renders is left to the
                          // guest's own timeout after a second.
                          if (probe != nil) {
                              dispatch_semaphore_t const rendered =
                                  resumption->rendered;
                              [player
                                  scheduleBuffer:probe
                                  completionCallbackType:
                                      AVAudioPlayerNodeCompletionDataConsumed
                                  completionHandler:^(
                                      AVAudioPlayerNodeCompletionCallbackType) {
                                    dispatch_semaphore_signal(rendered);
                                  }];
                              (void)dispatch_semaphore_wait(rendered,
                                  dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
                          }
                      }
                  }
              } @catch (NSException*) {
                  outcome = Resumption::Outcome::engineFailed;
                  raised = true;
              }
              {
                  const std::lock_guard lock(resumption->mutex);
                  resumption->outcome = outcome;
                  resumption->raised = raised;
                  resumption->replaced = replaced;
                  resumption->finished = true;
              }
              resumption->ended.notify_all();
              if (const auto flags = weakNotifications.lock())
                  flags->wake->notify();
            });
    }

    // Waits for a resumption in flight and applies its outcome: the command
    // that waits changes the stream, and the engine is not to be changed
    // under the thread that is starting it.
    void settleResumption() noexcept
    {
        if (resumption_ == nullptr)
            return;
        {
            std::unique_lock lock(resumption_->mutex);
            resumption_->ended.wait(
                lock, [this] { return resumption_->finished; });
        }
        const auto outcome = resumption_->outcome;
        const bool raised = resumption_->raised;
        const bool interruptedSince =
            interruptions_ != resumption_->interruptions;
        collectResumption();
        // An engine that would not start ends the output, as it does when the
        // device thread finds it out itself.
        if (outcome == Resumption::Outcome::engineFailed)
            failRecovery(interruptedSince, raised);
    }

    // Asks the thread that is taking the session back to give up, and ends
    // the wait it may be in; it is not waited for here.
    void cancelResumption() noexcept
    {
        if (resumption_ == nullptr)
            return;
        resumption_->cancelled.store(true, std::memory_order_release);
        dispatch_semaphore_signal(resumption_->rendered);
    }

    /* The engine did not start after the session came back: the output ends
     * and the session goes back, and what the host asked for while the thread
     * ran is about the stream that ended, so it claims nothing after it. An
     * interruption that began while the thread ran is not over because the
     * thread failed: it keeps the session and its way back. */
    void failRecovery(
        bool interruptedSince = false, bool raised = false) noexcept
    {
        // A stream with the cushion's slots waits for the engine instead, in
        // the mute that kept its sound, with the session it took and the
        // wait's first deadline. An interruption that began meanwhile owns
        // the mute and its way back, so no wait begins then. An exception is
        // terminal.
        if (cushionStream() && !raised) {
            if (!interruptedSince) {
                interrupted_.settle();
                (void)waitOnFailure();
            }
            nextHintPoll_ = Clock::now() + hintPollInterval;
            armMute();
            return;
        }
        restartFailed("the engine did not start after the session came back");
        failOutput("the engine did not start after the session came back");
        if (interruptedSince)
            endStreamMute();
        else
            endMute();
        forgetPendingRequests();
    }

    // Takes back the engine and player a finished resumption worked on, and
    // the claim the thread made.
    void collectResumption() noexcept
    {
        const auto resumption = resumption_;
        resumption_.reset();
        // The thread took the session for the output unless the system
        // refused it, or the guard stopped the call.
        if (resumption->outcome != Resumption::Outcome::sessionRefused &&
            resumption->outcome != Resumption::Outcome::superseded)
            claim_.adopt(resumption->decided);
        adoptOutput(std::move(resumption->output), resumption->replaced);
    }

    // The mute that said so ends: how long it lasted.
    void sayResumed(Clock::time_point resumed) noexcept
    {
        const auto milliseconds =
            std::chrono::duration_cast<std::chrono::milliseconds>(
                resumed - muteStarted_);
        sayf("Audio resumed after %lld ms\n",
            static_cast<long long>(milliseconds.count()));
    }

    /* Plays again with the session taken and the engine running: hands the
     * periods the mute clock still holds to the player and ends the mute. A
     * failure of the engine itself ends the mute too, as a fault. */
    void completeResume()
    {
        bool playing = false;
        bool raised = false;
        // Leaving the mute ends the wait of a stream with the cushion's
        // slots before the player has started: its first deadline goes on
        // if the player does not play.
        const RouteWait carriedWait = routeWait_;
        // The mute is the rest's restart or a recovery's: only the second
        // arms the flap suppression of the interruption lines.
        const bool fromRest = restMute_;
        @try {
            NSError* error = nil;
            if (!engine_.isRunning) {
                // The engine stopped between the hand-back and now, as it does
                // when the route goes: a start of this engine would fail for
                // good. Ask again, with a fresh one and the wait's deadline.
                interrupted_.settle();
                (void)waitForOutput(WaitCause::route);
                nextHintPoll_ = Clock::now();
                armMute();
                return;
            }
            measureOutputLatency();
            // The first period the output consumes from here is the one a
            // restart from the rest reports (watchRestart).
            if (restartWatch_.active())
                state_->watchFirstConsumed.store(
                    true, std::memory_order_release);
            if (held_) {
                // The host holds the guest's media: the player, which the
                // thread that took the session back started, is checked and
                // paused while it holds nothing, and is handed the periods
                // after that, so that none of the held sound plays in between.
                playing = startPlayer(player_, &error);
                if (playing) {
                    [player_ pause];
                    leaveMute();
                }
            } else {
                leaveMute();
                playing = startPlayer(player_, &error);
            }
        } @catch (NSException*) {
            raised = true;
        }
        // An exception is terminal whatever came before it.
        if (raised)
            playing = false;
        if (playing) {
            faulted_ = false;
            const auto resumed = Clock::now();
            flap_.resumed(resumed, fromRest);
            restartWatch_.started(resumed);
            if (muteLogged_)
                sayResumed(resumed);
            return;
        }
        // A player that will not play takes the periods back into the mute,
        // and the stream stays in its wait; an exception stays terminal.
        if (cushionStream()) {
            // The engine the thread started stops here: a hand-back under the
            // host's hold went on in the mute, which would not stop it.
            haltOutput();
            routeWait_ = carriedWait;
            if (waitOnFailure(raised)) {
                nextHintPoll_ = Clock::now() + hintPollInterval;
                armMute();
                return;
            }
        }
        restartFailed("the engine did not start after the session came back");
        failOutput("the engine did not start after the session came back");
        endMute();
    }

    /* The wait of a stream with the cushion's slots counts the time the app
     * ran. It is looked at wherever the device thread has been away from it
     * for a while: at each turn, at the beginning of an interruption that
     * ends it, and at a failure site after a call that blocked. A look that
     * comes long after the last was a suspension, which the clock counts: the
     * periods that fell due meanwhile were not played, so the mute's clock
     * goes on from here instead of completing them at once, and the wait is
     * owed an attempt before it may expire. */
    void lookAtWait(Clock::time_point now)
    {
        if (cushionStream() && routeWait_.look(now) != Clock::duration::zero())
            muteClock_.restart(now);
    }

    // Completes the periods that are due, finishes a resumption that has
    // ended and asks whether to take the session back; runs on the device
    // thread, on every device event.
    void serviceMute()
    {
        if (!muted_ || !running_)
            return;
        const auto now = Clock::now();
        const auto state = state_;
        lookAtWait(now);
        if (held_) {
            // The media the host holds keeps its sound: the mute's clock
            // does not consume it, and runs on from the end of the hold.
            muteClock_.restart(now);
        } else {
            while (state->pending.load(std::memory_order_acquire) != 0 &&
                   muteClock_.take(now)) {
                completeOldest(*state);
            }
        }
        const bool inFlight = resumption_ != nullptr;
        const bool pollDue = !inFlight && now >= nextHintPoll_;
        // An interruption ends a wait (refresh), so a wait that expires never
        // reports an interruption as a failure.
        const auto action = pollAction({.running = running_,
            .muted = muted_,
            .resumptionInFlight = inFlight,
            .interrupted = static_cast<bool>(interrupted_),
            .expired = routeWait_.expired(now),
            .pollDue = pollDue,
            .otherAudioPlaying = pollDue && session::otherAudioPlaying()});
        if (action == PollAction::expire) {
            expireWait();
            return;
        }
        if (inFlight) {
            auto outcome = Resumption::Outcome::sessionRefused;
            bool finished = false;
            bool raised = false;
            {
                const std::lock_guard lock(resumption_->mutex);
                finished = resumption_->finished;
                outcome = resumption_->outcome;
                raised = resumption_->raised;
            }
            if (finished) {
                const bool interruptedSince =
                    interruptions_ != resumption_->interruptions;
                // A change of the engine or the route that came while the
                // thread started the engine concerns that engine.
                const bool changedSince =
                    notifications_->configurationChanged.load(
                        std::memory_order_acquire);
                // The host paused the output while the thread was at work.
                const bool cancelled = resumption_->cancelled.load(
                    std::memory_order_acquire);
                collectResumption();
                // An engine that did not start fails the output whatever came
                // meanwhile: the session the thread took goes back.
                if (outcome == Resumption::Outcome::engineFailed) {
                    failRecovery(interruptedSince, raised);
                    return;
                }
                // The pause is applied before any of the guest's audio goes
                // to the player: the plan stops the output and gives the
                // session back. A pause that has ended since leaves the stream
                // muted, and the next poll takes the session again.
                if (cancelled) {
                    nextHintPoll_ = now;
                    refresh();
                    armMute();
                    return;
                }
                // The session is taken already, so another app that plays now
                // is a reason to stay muted, not to play over it: only for a
                // stream that waits with the cushion's sound.
                const bool otherAudio = outcome == Resumption::Outcome::ready &&
                    cushionStream() && routeWait_.waiting() &&
                    session::otherAudioPlaying();
                switch (handback(
                    outcome, interruptedSince, changedSince, otherAudio)) {
                case HandbackAction::play:
                    completeResume();
                    return;
                case HandbackAction::fail:
                    failRecovery();
                    return;
                case HandbackAction::waitForRoute:
                    // The session is ours again, so the interruption is over;
                    // the output has no route, and the wait for it is bounded.
                    interrupted_.settle();
                    (void)waitForOutput(WaitCause::route);
                    nextHintPoll_ = now + hintPollInterval;
                    break;
                case HandbackAction::askAgain:
                    // The engine is gone with the route; ask again at once,
                    // with the wait's deadline so that a route that keeps
                    // changing cannot keep the sink asking for good.
                    interrupted_.settle();
                    (void)waitForOutput(WaitCause::route);
                    nextHintPoll_ = now;
                    break;
                case HandbackAction::stayMuted:
                    // Another app still holds the session, or an interruption
                    // began meanwhile: stay muted and ask again after the next
                    // poll interval.
                    // The thread took the session and started the output
                    // before the interruption began or that app began to
                    // play: the output it started stops, and the session
                    // goes back to the app, unless an interruption owns it.
                    if (outcome == Resumption::Outcome::ready)
                        haltOutput();
                    if (otherAudio && !interruptedSince)
                        claim_.release();
                    nextHintPoll_ = now + hintPollInterval;
                    break;
                }
            } else {
                nextHintPoll_ = now + hintPollInterval;
            }
        } else if (pollDue) {
            nextHintPoll_ = now + hintPollInterval;
            // The wait's attempt is made, or declined for another app that
            // plays: either way it is no longer owed.
            routeWait_.attempted();
            if (action == PollAction::attempt)
                beginResume(cushionStream());
        }
        armMute();
    }

    /* The end of a wait whose time ran out, whoever sees it (the poll, or the
     * site of a failed start): the output has failed. Another change of the
     * route, or the next start, asks again. Every period it held is given
     * back once, and the session it took goes back with them (ExpiryAction).
     * The stream stays running. */
    void expireWait() noexcept
    {
        const WaitCause cause = routeWait_.cause();
        const char* const reason = cause == WaitCause::route
            ? "the output route did not come back"
            : cause == WaitCause::restart
            ? "the output did not restart in time"
            : "the audio session would not activate";
        const ExpiryAction end = expiryAction();
        if (end.sayFailure)
            restartFailed(reason);
        if (end.stopOutput)
            haltOutput();
        if (end.retireTickets)
            abortPending();
        if (end.releaseSession)
            claim_.release();
        if (end.sayFailure)
            fault(reason);
        if (!end.keepRunning)
            running_ = false;
        if (end.endWait)
            endMute();
    }

    // Wakes the device thread when the next period or the next poll is due.
    void armMute()
    {
        if (!muted_ || !running_) {
            cancelMuteTimer();
            return;
        }
        auto next = nextHintPoll_;
        if (!held_ && state_->pending.load(std::memory_order_acquire) != 0)
            next = std::min(next, muteClock_.deadline());
        if (muteTimer_ == nil) {
            muteTimer_ = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
            if (muteTimer_ == nil)
                return;
            const std::weak_ptr<NotificationFlags> weakNotifications =
                notifications_;
            dispatch_source_set_event_handler(muteTimer_, ^{
              if (const auto flags = weakNotifications.lock())
                  flags->wake->notify();
            });
            dispatch_resume(muteTimer_);
        }
        const auto delay = std::max(
            Clock::duration::zero(), next - Clock::now());
        dispatch_source_set_timer(muteTimer_,
            dispatch_time(DISPATCH_TIME_NOW,
                std::chrono::duration_cast<std::chrono::nanoseconds>(delay)
                    .count()),
            DISPATCH_TIME_FOREVER, NSEC_PER_MSEC);
    }

    void cancelMuteTimer() noexcept
    {
        if (muteTimer_ != nil) {
            dispatch_source_cancel(muteTimer_);
            muteTimer_ = nil;
        }
    }
#endif

    /* A guest that plays has its periods complete at the rate of real audio,
     * whoever completes them: the output, the mute clock, or the device's
     * pacing of the periods the sink discards. Periods arriving much faster
     * for seconds on end mean the guest's clock runs ahead of audio, which
     * nothing else reports, so the sink says so, with who completed them and
     * what the output is doing. A guest that writes a backlog stays under it:
     * a sample covers two seconds. */
    void watchPace() noexcept
    {
        if (!running_ || periodsPerSecond_ <= 0.0) {
            paceSampled_ = {};
            return;
        }
        const auto now = std::chrono::steady_clock::now();
        const auto state = state_;
        const std::array<std::uint64_t, 4> counts {
            arrived_,
            state->finished[static_cast<std::size_t>(PlaybackOutcome::played)]
                    .load(std::memory_order_relaxed) -
                state->finishedByMute.load(std::memory_order_relaxed),
            state->finishedByMute.load(std::memory_order_relaxed),
            state->finished[static_cast<std::size_t>(PlaybackOutcome::discarded)]
                    .load(std::memory_order_relaxed) +
                declined_,
        };
        if (paceSampled_ == std::chrono::steady_clock::time_point {}) {
            paceSampled_ = now;
            paceCounts_ = counts;
            return;
        }
        const auto span = std::chrono::duration<double>(now - paceSampled_);
        if (span < std::chrono::seconds(2))
            return;
        const double rate =
            static_cast<double>(counts[0] - paceCounts_[0]) / span.count();
        if (rate > periodsPerSecond_ * 1.25 &&
            (paceLogged_ == std::chrono::steady_clock::time_point {} ||
                now - paceLogged_ >= std::chrono::seconds(10))) {
            paceLogged_ = now;
            double hardwareRate = 0.0;
            double engineRate = 0.0;
            bool engineRunning = false;
            bool playerPlaying = false;
            @try {
                engineRate =
                    [engine_.outputNode outputFormatForBus:0].sampleRate;
                engineRunning = engine_.isRunning;
                playerPlaying = player_.isPlaying;
#if TARGET_OS_IPHONE
                hardwareRate = [AVAudioSession sharedInstance].sampleRate;
#endif
            } @catch (NSException*) {
            }
            sayf("Audio pace: %.0f periods/s arrive, %.0f expected (completed "
                "by the output %llu, the mute clock %llu, the device's "
                "pacing %llu in %.1f s; periods of %u frames, engine %s, "
                "player %s, hardware %.0f Hz, engine output %.0f Hz)\n",
                rate, periodsPerSecond_,
                static_cast<unsigned long long>(counts[1] - paceCounts_[1]),
                static_cast<unsigned long long>(counts[2] - paceCounts_[2]),
                static_cast<unsigned long long>(counts[3] - paceCounts_[3]),
                span.count(), periodFrames_,
                engineRunning ? "runs" : "stopped",
                playerPlaying ? "plays" : "stopped", hardwareRate, engineRate);
        }
        paceSampled_ = now;
        paceCounts_ = counts;
    }

    /* A period completes once the player has consumed it, before it is
     * heard: the output reads it a cycle, and on macOS a safety offset,
     * ahead of the hardware, which then takes its own latency. A played
     * completion reports all of it (PlaybackCompletion). Each route has its
     * own, so the device thread measures it whenever the engine starts,
     * before the player gets a period. */
    void measureOutputLatency() noexcept
    {
        double seconds = 0.0;
        @try {
            seconds = outputLatency();
        } @catch (NSException*) {
        }
        // The bound keeps a wrong value from overflowing the status; even a
        // wireless output stays well inside it.
        seconds = std::isfinite(seconds) ? std::clamp(seconds, 0.0, 5.0) : 0.0;
        const auto frames =
            static_cast<std::uint32_t>(std::lround(seconds * format_.sampleRate));
        state_->outputLatencyBytes.store(
            frames * format_.streamDescription->mBytesPerFrame,
            std::memory_order_relaxed);
        rest_.latency(frames);
    }

#if TARGET_OS_IPHONE
    // The session's output latency and IO cycle, which together are the
    // output's latency on iOS.
    [[nodiscard]] double outputLatency() const
    {
        AVAudioSession* const session = [AVAudioSession sharedInstance];
        return session.outputLatency + session.IOBufferDuration;
    }
#else
    // The device's and its stream's latency, which the engine reports, and
    // the cycle and safety offset by which the device reads ahead of them,
    // which it counts in its own frames.
    [[nodiscard]] double outputLatency() const
    {
        const double presentation = engine_.outputNode.presentationLatency;
        AudioUnit unit = engine_.outputNode.audioUnit;
        const double rate = [engine_.outputNode outputFormatForBus:0].sampleRate;
        AudioDeviceID device = kAudioObjectUnknown;
        UInt32 size = sizeof(device);
        if (unit == nullptr || rate <= 0.0 ||
            AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global, 0, &device, &size) != noErr)
            return presentation + outputCycle_;
        UInt32 cycle = 0;
        size = sizeof(cycle);
        if (AudioUnitGetProperty(unit, kAudioDevicePropertyBufferFrameSize,
                kAudioUnitScope_Global, 0, &cycle, &size) != noErr)
            cycle = static_cast<UInt32>(std::lround(outputCycle_ * rate));
        const AudioObjectPropertyAddress address {
            kAudioDevicePropertySafetyOffset,
            kAudioObjectPropertyScopeOutput,
            kAudioObjectPropertyElementMain,
        };
        UInt32 safety = 0;
        size = sizeof(safety);
        if (AudioObjectGetPropertyData(
                device, &address, 0, nullptr, &size, &safety) != noErr)
            safety = 0;
        return presentation + (cycle + safety) / rate;
    }
#endif

#if !TARGET_OS_IPHONE
    /* Asks the output device for the stream's IO cycle (OutputCycle), which
     * the device counts in its own frames and only within the range it
     * supports. Core Audio keeps the cycle for this process alone. A device
     * that refuses keeps its own cycle, which only lengthens the latency. */
    void applyOutputCycle() noexcept
    {
        @try {
            AudioUnit unit = engine_.outputNode.audioUnit;
            const double rate = [engine_.outputNode outputFormatForBus:0].sampleRate;
            // The device keeps one cycle for this process, whichever output
            // asks: the shortest any output asks (OutputCycles).
            double cycle = processOutputCycles().shortest();
            if (cycle <= 0.0)
                cycle = outputCycle_;
            if (unit == nullptr || cycle <= 0.0 || rate <= 0.0)
                return;
            AudioDeviceID device = kAudioObjectUnknown;
            UInt32 size = sizeof(device);
            if (AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global, 0, &device, &size) != noErr)
                return;
            const AudioObjectPropertyAddress address {
                kAudioDevicePropertyBufferFrameSizeRange,
                kAudioObjectPropertyScopeOutput,
                kAudioObjectPropertyElementMain,
            };
            AudioValueRange range {};
            size = sizeof(range);
            if (AudioObjectGetPropertyData(
                    device, &address, 0, nullptr, &size, &range) != noErr ||
                range.mMaximum < range.mMinimum || range.mMinimum < 1.0)
                return;
            const auto frames = static_cast<UInt32>(std::clamp(
                std::lround(cycle * rate),
                std::lround(range.mMinimum), std::lround(range.mMaximum)));
            // A write the device refused leaves it where it was: the cycle is
            // asked for again at the next change of a request.
            if (AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize,
                    kAudioUnitScope_Global, 0, &frames, sizeof(frames)) ==
                noErr)
                processOutputCycles().applied(cycle);
        } @catch (NSException*) {
        }
    }
#endif

    /* This output's request for the IO cycle changes (0 withdraws it). On
     * macOS the device keeps one cycle for the process, so the cycle that is
     * now the shortest asked is set when it is not the one the device runs at;
     * iOS asks the session, whose clients each state their own. */
    void askOutputCycle(double seconds) noexcept
    {
#if TARGET_OS_IPHONE
        processOutputCycles().ask(outputIndex(), seconds);
#else
        if (processOutputCycles().set(outputIndex(), seconds) > 0.0)
            applyOutputCycle();
#endif
    }

    enum class OutputStart : std::uint8_t {
        running,
        // The output has no route, so it was not started.
        noRoute,
        failed,
        // An exception was raised: terminal, never a wait.
        raised,
    };

    /* Starts the engine and the player with the session active, and measures
     * the output's latency in between, before the player plays, so that its
     * first completion has it. An engine that is not fit to start is replaced
     * first (startEngine). */
    [[nodiscard]] OutputStart bringUpOutput() noexcept
    {
        // The pair is the call's alone until it is adopted again, so that an
        // engine that is replaced is gone before its replacement is made.
        Output output {engine_, player_, true, configurationObserver_};
        engine_ = nil;
        player_ = nil;
        configurationObserver_ = nil;
        bool replaced = false;
        const auto started = startEngine(output, format_, health_.stale(),
            state_->epoch, replaced, notifications_);
        adoptOutput(std::move(output), replaced);
        if (started != EngineStart::running) {
            return started == EngineStart::noRoute ? OutputStart::noRoute
                : started == EngineStart::raised   ? OutputStart::raised
                                                   : OutputStart::failed;
        }
        @try {
            NSError* error = nil;
            measureOutputLatency();
            if (startPlayer(player_, &error)) {
                // The host holds the guest's media: the player waits, with
                // what it was given.
                if (held_)
                    [player_ pause];
                return OutputStart::running;
            }
        } @catch (NSException*) {
            return OutputStart::raised;
        }
        return OutputStart::failed;
    }

    /* Takes the engine and player back from a call or a thread that had them
     * to itself. A fresh pair (`replaced`) also takes over the periods queued
     * on the old player, unless a mute holds them. */
    void adoptOutput(Output output, bool replaced) noexcept
    {
        if (output.engine == nil || output.player == nil) {
            // Nothing could be made: an unconnected pair stands in, so that
            // the sink always has one, and the next start tries again.
            if (output.observer != nil) {
                [[NSNotificationCenter defaultCenter]
                    removeObserver:output.observer];
            }
            output = {};
            const auto number = notifications_->nextEngine();
            output.engine = [[AVAudioEngine alloc] init];
            output.observer = observeEngine(output.engine, number, notifications_);
            output.player = [[AVAudioPlayerNode alloc] init];
            @try {
                [output.engine attachNode:output.player];
            } @catch (NSException*) {
            }
            replaced = true;
        }
        engine_ = output.engine;
        player_ = output.player;
        configurationObserver_ = output.observer;
        if (!replaced)
            return;
        // What the new engine and the route signalled while it was made and
        // started stays signalled: the device thread acts on it. What the old
        // engine signalled is not heard (see observeEngine).
        // An engine made with no route is not fit to start whatever its
        // output reports later.
        if (output.connected)
            health_.replaced();
        else
            health_.invalidate();
#if !TARGET_OS_IPHONE
        applyOutputCycle();
#endif
        if (output.connected && !mutedNow()) {
            @try {
                scheduleQueued();
            } @catch (NSException*) {
                abortPending();
                fault("a period could not be queued");
            }
        }
    }

    // The periods the sink holds are a clock's, not the player's.
    [[nodiscard]] bool mutedNow() const noexcept
    {
#if TARGET_OS_IPHONE
        return muted_ || rest_.resting();
#else
        return rest_.resting();
#endif
    }

    /* The output cannot start yet, for want of a route or of a session the
     * system would activate: the stream plays muted, and the mute's poll
     * starts the output again with a fresh engine (RouteWait). The wait says
     * once what it awaits, so that a log tells the two apart. macOS has no
     * mute to wait in, and a route that returns there announces itself as a
     * change of the engine's configuration; false says to report the
     * failure. */
    [[nodiscard]] bool waitForOutput(WaitCause cause)
    {
#if TARGET_OS_IPHONE
        const bool said = routeWait_.waiting() && routeWait_.cause() == cause;
        routeWait_.begin(Clock::now(), cause);
        faulted_ = false;
        const char* const line = cause == WaitCause::route
            ? "Audio muted: the output route is not available\n"
            : cause == WaitCause::restart
            ? "Audio muted: the output would not restart\n"
            : "Audio muted: the audio session would not activate\n";
        if (!muted_) {
            // A wait that is under way and is not muted is one that a
            // hand-back which did not play took back (completeResume).
            enterMute(said ? nullptr : line,
                cause == WaitCause::session ? RestEnd::session
                                            : RestEnd::route);
        } else if (!said && muteLogged_) {
            // Already muted, by an interruption that has just ended or by the
            // other cause.
            say(line);
        }
        return true;
#else
        (void)cause;
        return false;
#endif
    }

    /* Whether the stream has the cushion's slots, which only a cushion that
     * was reserved gives it (reserve() is never called with the cushion
     * off). */
    [[nodiscard]] bool cushionStream() const noexcept
    {
        const auto state = state_;
        return state->slotCount > state->guestSlots;
    }

    /* A start or a restart of the output that failed. A stream with the
     * cushion's slots on iOS waits for the output in the mute, with the wait's
     * deadline and the session it took: the mute keeps the sound it holds, the
     * poll asks again, and only the end of the wait gives up (expireWait),
     * once. A wait under way keeps its first deadline. False says to fail as
     * the output always did: a stream with no cushion, macOS (which has no
     * mute to wait in), and a failure that was an exception (`raised`). */
    [[nodiscard]] bool waitOnFailure(bool raised = false)
    {
#if TARGET_OS_IPHONE
        // The call that failed may have blocked across a suspension.
        const auto now = Clock::now();
        lookAtWait(now);
        const auto action = failureAction(
            cushionStream(), true, raised, routeWait_.expired(now));
        if (action == FailureAction::expire) {
            expireWait();
            return true;
        }
        if (action == FailureAction::wait)
            return waitForOutput(WaitCause::restart);
        return false;
#else
        return failureAction(cushionStream(), false, raised, false) !=
            FailureAction::fail;
#endif
    }

    void failToStart() noexcept
    {
        // Periods queued before the start will never play.
        abortPending();
        fault("the output would not start");
    }

    /* The output cannot play: the sink discards what it is given and the
     * device paces the guest on its own clock, so the guest hears nothing and
     * notices nothing. One line says so, and a sink that faults again and
     * again says it once in ten seconds. */
    void fault(const char* reason) noexcept
    {
        faulted_ = true;
        const auto now = std::chrono::steady_clock::now();
        if (faultLogged_ != std::chrono::steady_clock::time_point {} &&
            now - faultLogged_ < std::chrono::seconds(10))
            return;
        faultLogged_ = now;
        sayf("Audio output unavailable (%s): periods are discarded and the "
             "device paces the guest\n", reason);
    }

    /* Hands back every queued period unplayed. The device completes them
     * on its period clock rather than at once. */
    void abortPending() noexcept
    {
        auto state = state_;
        state->underruns.forget();
        for (std::size_t index = 0; index < state->slotCount; ++index) {
            const auto ticket =
                state->slots[index].ticket.exchange(0, std::memory_order_acq_rel);
            if (ticket != 0)
                state->finish(state->slots[index].requestId,
                              PlaybackOutcome::discarded, 0);
        }
    }

    /* What the output takes in at every entry of the device thread, and what
     * it does with it. Every input is read before anything is done: the
     * session's epoch (before the notifications are drained, so that the
     * decision rests on at least the notices that preceded it), the system's
     * notifications, the mode and the host's hold. Then the output acts: a
     * beginning mutes a running stream, and the plan (output_claim.hpp) takes
     * it from what it last acted on to what the effective mode is now. A
     * thread that is taking the session back owns the engine, and what the
     * plan would change waits for its hand-back; if the output is paused it is
     * asked to give up. `mayStart` is false for a command that tears the
     * stream down, so that leaving paused does not start an output it is
     * about to stop. */
    void refresh(bool mayStart = true)
    {
        for (int pass = 0; pass < 2; ++pass) {
            decided_ = notifications_->sessionEpoch.load(std::memory_order_acquire);
#if TARGET_OS_IPHONE
            const bool began = absorb();
#endif
            const auto word = background_ ? background_->modeWord()
                                          : AudioBackground::ModeWord {};
            const auto hold = background_ ? background_->hold()
                                          : AudioBackground::Hold {};
            effective_ = hold.on ? BackgroundMode::paused : word.mode;
            ackGeneration_ = hold.on ? hold.generation : 0;
            mediaPaused_ = background_ && background_->mediaPaused();
#if TARGET_OS_IPHONE
            if (began) {
                // The interruption owns the mute now and has its own way
                // back. A wait for the route is over: it begins again, with a
                // full limit, if the output has no route when the
                // interruption ends. A paused output has no output to mute:
                // it takes the session back, if it needs it, when the mode
                // changes. If the app was asleep, the mute's clock goes on
                // from here (serviceMute does that for a wait that goes on).
                lookAtWait(Clock::now());
                routeWait_.end();
                if (running_ && !muted_ &&
                    effective_ != BackgroundMode::paused)
                    enterMute();
            }
            if (resumption_ != nullptr) {
                if (effective_ == BackgroundMode::paused)
                    cancelResumption();
                return;
            }
#endif
            PlanInput in;
            in.effective = effective_;
            in.decided = decided_;
            in.modeSet = word.sets != modeSeen_;
            modeSeen_ = word.sets;
            in.streamLive = endDeferral_.live(prepared_, running_);
            in.running = running_ && mayStart;
#if TARGET_OS_IPHONE
            in.interrupted = interrupted_;
            in.otherAudioPlaying = session::otherAudioPlaying();
            in.endPending = std::exchange(endPending_, false);
            in.resumeAdvised = endAdvice_;
#endif
            Effects effects {*this, mayStart};
            if (!plan_.run(in, claim_, effects))
                return;
        }
    }

    // What the plan does, on the device thread.
    struct Effects final : PlanEffects {
        Effects(ApplePlaybackSink& sink, bool mayStart) noexcept
            : sink(sink)
            , mayStart(mayStart)
        {
        }

        void settleWorker() override
        {
#if TARGET_OS_IPHONE
            sink.cancelResumption();
            sink.settleResumption();
#endif
        }
        void silence() override { sink.silenceOutput(true); }
        void endInterruption(bool resumeAdvised) override
        {
#if TARGET_OS_IPHONE
            sink.endInterruption(resumeAdvised, mayStart);
#else
            (void)resumeAdvised;
#endif
        }
        void endWhilePaused(bool resumeAdvised) override
        {
#if TARGET_OS_IPHONE
            // Nothing is taken back while paused; the interruption is over
            // when the system says so, or no other app plays.
            if (resumeAdvised || !session::otherAudioPlaying())
                sink.interrupted_.settle();
#else
            (void)resumeAdvised;
#endif
        }
        void restart() override
        {
            // The guest's stream runs and the output left it: start it as the
            // guest's own start would, with every check that has.
            sink.running_ = false;
            (void)sink.start();
            sink.playParked();
        }
        bool interruptedAfterEnd(bool looked) override
        {
#if TARGET_OS_IPHONE
            (void)looked;
            return sink.interrupted_;
#else
            return looked;
#endif
        }

        ApplePlaybackSink& sink;
        bool mayStart;
    };

    enum class Take : std::uint8_t {
        taken,
        refused,
        // The mode is paused (or the host holds the guest): nothing is taken.
        paused,
    };

    /* Takes the session for the stream, deciding again from fresh inputs
     * once when the activation was superseded (the session moved, or the mode
     * or the hold arrived, since the decision was taken). A second
     * supersession counts as a refusal, so a session that keeps moving cannot
     * keep the device thread asking. */
    [[nodiscard]] Take takeNow(bool keptByRelease = false)
    {
        for (int pass = 0; pass < 2; ++pass) {
            if (effective_ == BackgroundMode::paused)
                return Take::paused;
            const auto result =
                claim_.useForStart(effective_, keptByRelease, decided_);
            if (result == session::Acquired::activated)
                return Take::taken;
            if (result == session::Acquired::refused)
                return Take::refused;
            if (pass == 0) {
#if TARGET_OS_IPHONE
                const auto interruptions = interruptions_;
#endif
                refresh(false);
                // The look applied a pause or a hold that arrived meanwhile,
                // which ends any mute: a paused output is not muted and asks
                // for no session, whatever began with it.
                if (effective_ == BackgroundMode::paused)
                    return Take::paused;
#if TARGET_OS_IPHONE
                // An interruption began meanwhile and has not ended: the
                // session is that app's, whatever the one before said, and
                // the output asks again when the system or the hint says it
                // is free.
                if (interrupted_ && interruptions_ != interruptions)
                    return Take::refused;
#endif
            }
        }
        return Take::refused;
    }

    void streamEnded() noexcept { claim_.endStream(effective_); }

    /* What the end of a stream does for ReleaseDeferral. */
    struct EndEffects final : ReleaseDeferral::Effects {
        explicit EndEffects(ApplePlaybackSink& sink) noexcept
            : sink(sink)
        {
        }

        void pauseEngine() noexcept override
        {
            @try {
                [sink.engine_ pause];
            } @catch (NSException*) {
            }
        }
        void giveSessionBack() noexcept override { sink.streamEnded(); }

        ApplePlaybackSink& sink;
    };

    [[nodiscard]] ReleaseDeferral::Inputs endInputs() const noexcept
    {
        return {
            .effective = effective_,
            .claimGood = claim_.good(),
            .faulted = faulted_,
#if TARGET_OS_IPHONE
            .interrupted = interrupted_,
            .muted = muted_,
            .waitingForOutput = routeWait_.waiting(),
            .resuming = resumption_ != nullptr,
#endif
        };
    }

    [[nodiscard]] bool mustEndAtOnce() const noexcept
    {
        return ReleaseDeferral::mustEndAtOnce(endInputs());
    }

    // Whether the engine is running with a route to play on.
    [[nodiscard]] bool engineRanStream() const noexcept
    {
        @try {
            return engine_.isRunning && outputRouteUp(engine_);
        } @catch (NSException*) {
            return false;
        }
    }

    /* A release that waited is performed when its time has come, and at once
     * when the output must end the stream after all: on every look of the
     * device thread, which the timer wakes at the deadline. */
    void serviceEnd(bool preparing = false) noexcept
    {
        if (!endDeferral_.pending())
            return;
        if (running_) {
            // A start takes the release over before it runs the stream.
            endDeferral_.forget();
            disarmEndTimer();
            return;
        }
        EndEffects effects {*this};
        const auto now = std::chrono::steady_clock::now();
        if (preparing)
            endDeferral_.prepared(now, mustEndAtOnce(), effects);
        else
            endDeferral_.look(now, mustEndAtOnce(), effects);
        if (!endDeferral_.pending())
            disarmEndTimer();
    }

    // Wakes the device thread when a release that waits is due.
    void armEndTimer()
    {
        if (!endDeferral_.pending()) {
            disarmEndTimer();
            return;
        }
        if (endTimer_ == nil) {
            endTimer_ = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
            if (endTimer_ == nil)
                return;
            // The handler holds the notification state, which outlives the
            // sink's use of it, and never the sink: a firing that comes after
            // the sink is gone finds nothing to wake.
            const std::weak_ptr<NotificationFlags> weakNotifications =
                notifications_;
            dispatch_source_set_event_handler(endTimer_, ^{
              if (const auto flags = weakNotifications.lock())
                  flags->wake->notify();
            });
            dispatch_resume(endTimer_);
        }
        const auto delay = std::max(std::chrono::steady_clock::duration::zero(),
            endDeferral_.deadline() - std::chrono::steady_clock::now());
        dispatch_source_set_timer(endTimer_,
            dispatch_time(DISPATCH_TIME_NOW,
                std::chrono::duration_cast<std::chrono::nanoseconds>(delay)
                    .count()),
            DISPATCH_TIME_FOREVER, NSEC_PER_MSEC);
    }

    void disarmEndTimer() noexcept
    {
        if (endTimer_ != nil)
            dispatch_source_set_timer(
                endTimer_, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    }

    void cancelEndTimer() noexcept
    {
        if (endTimer_ != nil) {
            dispatch_source_cancel(endTimer_);
            endTimer_ = nil;
        }
    }

    /* The output may rest now (on iOS): the stream runs, the application says
     * the media session it keeps is paused in the media mode, and no
     * interruption, mute or resumption owns the engine (OutputRest). */
    [[nodiscard]] bool restArmed() const noexcept
    {
#if TARGET_OS_IPHONE
        return running_ && !faulted_ &&
            OutputRest::armed(effective_, mediaPaused_) && !muted_ &&
            !interrupted_ && resumption_ == nullptr;
#else
        // The output starts again off the device thread only where a
        // resumption can do it (restartFromRest).
        return false;
#endif
    }

    // What the rest does, on the device thread.
    struct RestEffects final : OutputRest::Effects {
        explicit RestEffects(ApplePlaybackSink& sink) noexcept
            : sink(sink)
        {
        }

        void pause() override { sink.pauseForRest(); }
        void resume(const MuteClock& clock) override
        {
            sink.restartFromRest(clock);
        }
        [[nodiscard]] std::size_t held() const override
        {
            return static_cast<std::size_t>(
                sink.state_->pending.load(std::memory_order_acquire));
        }
        void complete() override { sink.completeOldest(*sink.state_); }
        [[nodiscard]] OutputRest::Clock::time_point lastConsumed() const override
        {
            // steadyNanoseconds() counts one nanosecond ahead of the clock.
            const auto at =
                sink.state_->lastConsumed.load(std::memory_order_relaxed);
            return OutputRest::Clock::time_point(
                std::chrono::duration_cast<OutputRest::Clock::duration>(
                    std::chrono::nanoseconds(at == 0 ? 0 : at - 1U)));
        }

        ApplePlaybackSink& sink;
    };

    /* The engine pauses and the player stops, with the session kept: the
     * handlers of the periods the player holds stand down first, so that
     * stopping it does not complete them as played, and the periods are the
     * rest clock's. */
    void pauseForRest() noexcept
    {
        state_->epoch.fetch_add(1, std::memory_order_acq_rel);
        state_->underruns.forget();
        @try {
            [player_ stop];
            [engine_ pause];
        } @catch (NSException*) {
        }
        armRest();
        say("Audio engine paused: the media session is paused\n");
    }

    /* The rest ends where it stands. The guest's ring holds a few milliseconds
     * of periods and its write fails after a hundred, and a start of the
     * output takes much longer than that (see Resumption). So the periods the
     * clock held stay the sink's, as a mute's, completed on the rest's own
     * schedule, while the engine is started on the thread that takes the
     * session back; the device thread hands them to the player when that
     * thread reports (completeResume). macOS never rests: its output starts
     * as the guest's own start does (restArmed). */
    void restartFromRest(const MuteClock& clock)
    {
#if TARGET_OS_IPHONE
        disarmRestTimer();
        const auto now = Clock::now();
        muted_ = true;
        restMute_ = true;
        muteStarted_ = now;
        muteLogged_ = false;
        muteClock_ = clock;
        restartWatch_.begin(now);
        state_->firstConsumed.store(0, std::memory_order_release);
        state_->watchFirstConsumed.store(false, std::memory_order_release);
        armMute();
        beginResume();
#else
        (void)clock;
#endif
    }

    /* Says once, when the output consumes the first period after a restart
     * from the rest, whether it really started and how long it took: from the
     * end of the rest to the engine running, and to the first period the
     * output consumed. */
    void watchRestart() noexcept
    {
        if (!restartWatch_.running())
            return;
        const auto first =
            state_->firstConsumed.load(std::memory_order_acquire);
        if (first == 0)
            return;
        // steadyNanoseconds() counts one nanosecond ahead of the clock.
        if (const auto report = restartWatch_.consumed(
                std::chrono::steady_clock::time_point(
                    std::chrono::nanoseconds(first - 1U)))) {
            sayf("Audio engine restarted: output running after %lld ms, first "
                 "period consumed after %lld ms\n",
                static_cast<long long>(report->running.count()),
                static_cast<long long>(report->consumed.count()));
        }
    }

    /* A restart from the rest that did not give an output: says so, and ends
     * the watch. */
    void restartFailed(const char* reason) noexcept
    {
        if (const auto took =
                restartWatch_.failed(std::chrono::steady_clock::now())) {
            sayf("Audio engine did not restart after %lld ms: %s\n",
                static_cast<long long>(took->count()), reason);
        }
    }

    // A rest in force that ends without its own restart says why, once.
    void sayRestEnded(RestEnd cause) noexcept
    {
        sayf("Audio rest ended without a restart: %s\n", restEndCause(cause));
    }

    // The stream or the output ends: no rest, and no restart to report.
    void forgetRest(RestEnd cause) noexcept
    {
        if (rest_.forget())
            sayRestEnded(cause);
        disarmRestTimer();
        restartWatch_.retire();
    }

    /* A rest that ends without the engine (a stop, or a start that follows
     * the plan's restart): the periods the clock held go back to the player,
     * which holds them. */
    void handBackRest(RestEnd cause) noexcept
    {
        if (!rest_.forget())
            return;
        sayRestEnded(cause);
        disarmRestTimer();
        @try {
            scheduleQueued();
        } @catch (NSException*) {
            abortPending();
            fault("a period could not be queued");
        }
    }

    // The levels may have ended the rest.
    void lookRest()
    {
        RestEffects effects {*this};
        rest_.look(restArmed(), OutputRest::Clock::now(), effects);
        armRest();
    }

    // Completes the periods that are due on the rest clock.
    void serviceRest()
    {
        if (!rest_.resting())
            return;
        RestEffects effects {*this};
        rest_.service(OutputRest::Clock::now(), effects);
        armRest();
    }

    // Wakes the device thread when the next period of the rest is due.
    void armRest()
    {
        if (!rest_.resting() ||
            state_->pending.load(std::memory_order_acquire) == 0) {
            disarmRestTimer();
            return;
        }
        if (restTimer_ == nil) {
            restTimer_ = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
            if (restTimer_ == nil)
                return;
            const std::weak_ptr<NotificationFlags> weakNotifications =
                notifications_;
            dispatch_source_set_event_handler(restTimer_, ^{
              if (const auto flags = weakNotifications.lock())
                  flags->wake->notify();
            });
            dispatch_resume(restTimer_);
        }
        const auto delay = std::max(OutputRest::Clock::duration::zero(),
            rest_.deadline() - OutputRest::Clock::now());
        dispatch_source_set_timer(restTimer_,
            dispatch_time(DISPATCH_TIME_NOW,
                std::chrono::duration_cast<std::chrono::nanoseconds>(delay)
                    .count()),
            DISPATCH_TIME_FOREVER, NSEC_PER_MSEC);
    }

    void disarmRestTimer() noexcept
    {
        if (restTimer_ != nil)
            dispatch_source_set_timer(
                restTimer_, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    }

    void cancelRestTimer() noexcept
    {
        if (restTimer_ != nil) {
            dispatch_source_cancel(restTimer_);
            restTimer_ = nil;
        }
    }

    /* A device reset ends the guest the earlier requests were about. What the
     * host set stays; the effects of the requests that were not applied yet
     * do not happen. */
    void forgetPendingRequests() noexcept
    {
        if (!background_)
            return;
        const auto word = background_->modeWord();
        modeSeen_ = word.sets;
        plan_.forget(background_->hold().on ? BackgroundMode::paused
                                            : word.mode);
    }

    /* The output's I/O stops: the handlers of the buffers the player holds
     * stand down first, so that stopping it does not complete them as played,
     * and no output runs on a session that is given back. */
    void haltOutput() noexcept
    {
        state_->epoch.fetch_add(1, std::memory_order_acq_rel);
        @try {
            [player_ stop];
            [engine_ pause];
        } @catch (NSException*) {
        }
    }

    /* The output's I/O stops and the periods it holds go back unplayed, for
     * the device to pace: the handlers of the buffers the player holds stand
     * down first, so that stopping the player does not complete them as
     * played. Nothing else is touched, so a caller gives the session back
     * only after this. */
    void silenceOutput(bool keepAhead = false) noexcept
    {
        // The engine pauses here, so no release is left waiting to pause it.
        endDeferral_.forget();
        disarmEndTimer();
        forgetRest(RestEnd::silence);
        haltOutput();
#if TARGET_OS_IPHONE
        endStreamMute();
#endif
        if (keepAhead)
            abortPendingKeepingAhead();
        else
            abortPending();
    }

    // Whether a period the sink holds is the cushion's: sound the guest was
    // told is played.
    [[nodiscard]] bool holdsAhead() const noexcept
    {
        const auto state = state_;
        for (std::size_t index = 0; index < state->slotCount; ++index) {
            if (state->slots[index].ahead &&
                state->slots[index].ticket.load(std::memory_order_acquire) != 0) {
                return true;
            }
        }
        return false;
    }

    /* The host holds the guest, or pauses the output: the periods the guest
     * still owes go back, and the cushion's sound stays in its slots, for the
     * output to play when it runs again. */
    void abortPendingKeepingAhead() noexcept
    {
        auto state = state_;
        state->underruns.forget();
        for (std::size_t index = 0; index < state->slotCount; ++index) {
            auto& slot = state->slots[index];
            if (slot.ahead &&
                slot.ticket.load(std::memory_order_acquire) != 0) {
                parked_ = true;
                continue;
            }
            const auto ticket =
                slot.ticket.exchange(0, std::memory_order_acq_rel);
            if (ticket != 0)
                state->finish(slot.requestId, PlaybackOutcome::discarded, 0);
        }
    }

    /* The output cannot run again until the guest starts it: it stops, its
     * periods go back, and the session is given back whatever the mode keeps,
     * so that no claim outlives an output that failed. */
    void failOutput(const char* reason) noexcept
    {
        silenceOutput();
        running_ = false;
        claim_.release();
        fault(reason);
    }

    // Which of the guest's playback streams this output plays. The first
    // behaves as the only one always did; the second is another player with an
    // engine and a session client of its own, and says so in the lines it
    // prints.
    const PlaybackOutput output_;
    std::shared_ptr<const Waker> wake_;
    std::shared_ptr<AudioBackground> background_;
    std::shared_ptr<NotificationFlags> notifications_;
    std::shared_ptr<PlaybackState> state_;
    AVAudioEngine* __strong engine_;
    AVAudioPlayerNode* __strong player_;
    AVAudioFormat* __strong format_;
    id __strong configurationObserver_;
#if TARGET_OS_IPHONE
    id __strong routeObserver_;
    // iOS 27 posts two notifications for an interruption (the first two
    // observers) and earlier systems one (the third).
    id __strong deactivationObserver_;
    id __strong resumptionObserver_;
    id __strong interruptionObserver_;
    // The system has the session, and no end has come yet. An output made
    // while the first one is interrupted joins its interruption.
    session::Interrupted interrupted_ {session::interruptions(),
        sessionClient(output_),
        output_ == PlaybackOutput::first
            ? std::nullopt
            : std::optional {session::Client::playback}};
    // How many interruptions have begun.
    std::uint64_t interruptions_ {};
    // An end of an interruption that no beginning overtook, not acted on yet,
    // and the system's advice with it.
    bool endPending_ {};
    bool endAdvice_ {};
    // The stream runs but plays nothing: the mute clock completes its periods.
    bool muted_ {};
    MuteClock muteClock_;
    // The output has no route and the stream plays muted until it returns.
    RouteWait routeWait_;
    // The session and engine being taken back on another thread, if any.
    std::shared_ptr<Resumption> resumption_;
    Clock::time_point muteStarted_ {};
    Clock::time_point nextHintPoll_ {};
    FlapGuard flap_ {flapInterval};
    bool muteLogged_ {};
    // The mute is the rest's restart (restartFromRest), not an interruption or
    // a wait for the output: a stopped stream gives its periods back.
    bool restMute_ {};
    dispatch_source_t __strong muteTimer_ {};
#endif
    EngineHealth health_;
    // The claim on the audio session, what it is judged against, and what the
    // output last acted on.
    PlaybackSessionPort sessionPort_;
    Conditions conditions_;
    Claim claim_;
    OutputPlan plan_;
    // The end of a stream that waits for a start, and the timer that wakes
    // the device thread when it is due.
    ReleaseDeferral endDeferral_;
    dispatch_source_t __strong endTimer_ {};
    // The engine's rest while the media session is paused, the timer that
    // wakes the device thread for the periods its clock completes, and
    // whether the application said the session is paused at the last look.
    OutputRest rest_;
    dispatch_source_t __strong restTimer_ {};
    bool mediaPaused_ {};
    // What the last look read: the mode in force (paused while the host
    // holds the guest), the session's epoch before the notifications were
    // drained, how many times the application had set the mode, and the
    // generation of the host's hold when it was on.
    BackgroundMode effective_ {BackgroundMode::front};
    std::uint64_t decided_ {};
    // A restart from the rest under way or not yet reported (watchRestart).
    RestartWatch restartWatch_;
    std::uint64_t modeSeen_ {};
    std::uint64_t ackGeneration_ {};
    bool configured_ {};
    bool prepared_ {};
    bool running_ {};
    bool faulted_ {};
    // The host holds the guest's media: the player waits with what it holds.
    bool held_ {};
    // The cushion's sound stays in the slots while the output is paused.
    bool parked_ {};
    std::chrono::steady_clock::time_point faultLogged_ {};
    // The completion counts the pace check last looked at, and when.
    std::chrono::steady_clock::time_point paceSampled_ {};
    std::chrono::steady_clock::time_point paceLogged_ {};
    std::array<std::uint64_t, 4> paceCounts_ {};
    double periodsPerSecond_ {};
    // The IO cycle the stream asks of the output, in seconds.
    double outputCycle_ {};
    std::uint32_t periodFrames_ {};
    // Periods the guest has handed in, and how many of them the sink refused
    // to play because the output is unavailable: device thread only.
    std::uint64_t arrived_ {};
    std::uint64_t declined_ {};
};

} // namespace

std::unique_ptr<PlaybackSink> makeApplePlaybackSink(
    std::shared_ptr<const Waker> waker,
    std::shared_ptr<AudioBackground> background,
    PlaybackOutput output)
{
    @try {
        return std::make_unique<ApplePlaybackSink>(
            std::move(waker), std::move(background), output);
    } @catch (NSException* exception) {
        const char* reason = exception.reason.UTF8String;
        throw std::runtime_error(
            "initializing Apple audio failed: " +
            std::string(reason == nullptr ? "unknown AVFAudio exception" : reason));
    }
}

} // namespace uml::audio

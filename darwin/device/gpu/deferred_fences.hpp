// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "protocol.hpp"

#include <array>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <vector>

namespace uml::gpu {

/* The renderer fence a deferred control command completes behind: the ring
 * that queued it and the host cookie the renderer retires. */
struct DeferredFence {
    std::uint32_t contextId {};
    std::uint32_t ringIndex {};
    std::uint64_t cookie {};
};

/* The intervals of the device's poll, in microseconds: the first, and what
 * each poll that finds the held fences busy waits next. The last is the
 * longest a retired fence waits for the poll that completes it. */
inline constexpr std::array<std::intptr_t, 5> fencePollSchedule {
    100, 200, 400, 800, 1000};

/* When the poll timer is due, as the device last programmed it. The kernel
 * restarts a timer that is armed again, so asking for a look sooner must not
 * arm one that is already due sooner: that would push its tick back. The
 * device keeps the deadline itself, since the kernel does not report it. */
class FencePollDeadline {
public:
    using Clock = std::chrono::steady_clock;

    /* Stamps the deadline of a timer that fires `microseconds` after `now`,
     * then runs `program(microseconds)`, which arms it. The stamp is made
     * before the kernel starts the interval, so it is never later than the
     * kernel's deadline: a tick that is due is never taken for one that is
     * not, and a thread that is descheduled between the two costs the
     * request for an earlier look at most the interval. */
    template <typename Program>
    void arm(
        Clock::time_point now,
        std::intptr_t microseconds,
        Program&& program)
    {
        deadline_ = now + std::chrono::microseconds(microseconds);
        program(microseconds);
    }

    /* A tick was delivered, or the timer was cancelled. */
    void disarmed() noexcept { deadline_.reset(); }

    /* Whether the timer must be armed again for the held fences to be looked
     * at within the first interval of `now`: it is not armed, or it is due
     * later than that. A tick that is due sooner, or already due, stays. */
    [[nodiscard]] bool needsBringingForward(Clock::time_point now) const noexcept
    {
        return !deadline_ ||
            *deadline_ > now + std::chrono::microseconds(fencePollSchedule.front());
    }

    [[nodiscard]] std::optional<Clock::time_point> deadline() const noexcept
    {
        return deadline_;
    }

private:
    std::optional<Clock::time_point> deadline_;
};

/* One connection's control commands that wait on a renderer fence, and what
 * the connection has learned about each ring's retirement.
 *
 * Everything held here belongs to a live context. Destroying a context takes
 * its renderer fence state with it, so the connection forgets the context in
 * the same step: its held commands complete, since nothing is left to retire
 * them, and its rings' escape counts go, so the next context the guest gives
 * the same ID starts with a ring that has never failed. */
class DeferredFences {
public:
    using Clock = std::chrono::steady_clock;

    /* One window of the two-stage escape in fence_deadline.hpp. A renderer
     * fence covers a single Virgl submission, which takes milliseconds; a
     * host that kills a GPU workload for running too long kills it in well
     * under a second. So this bounds a fence that is stuck, not one that is
     * slow, and the only thing a longer window buys is a longer stall. It
     * costs two windows to clear each stuck fence, and a Vulkan CTS group
     * whose shaders exceed the device's command-buffer limit produced
     * fourteen of them in twelve cases. Fifteen seconds still leaves three
     * orders of magnitude over a real submission. */
    static constexpr auto maximumFenceWait = std::chrono::seconds(15);

    struct Completion {
        std::uint64_t requestId {};
        std::vector<std::uint8_t> response;
    };

    DeferredFences();

    /* No command is waiting on the renderer. */
    [[nodiscard]] bool empty() const noexcept
    {
        return pending_.empty();
    }

    /* Held commands and completions the transport has not taken yet together
     * fill the largest virtqueue, so another deferral has to wait. */
    [[nodiscard]] bool full() const noexcept;

    /* A held fence has spent its first window, so queue ordering no longer
     * holds later commands back. */
    [[nodiscard]] bool orderingRelaxed() const noexcept
    {
        return orderingRelaxed_;
    }

    /* Makes room for one more defer(), so that it allocates nothing. The
     * transport holds a command only after the device has run it, and a
     * failure then would leave the command committed with nothing held to
     * answer the guest. So it calls this before the device runs a command
     * that may defer; it throws bad_alloc with nothing changed. */
    void reserveDefer();

    void defer(
        std::uint64_t requestId,
        const protocol::GpuControlHeader& requestHeader,
        std::vector<std::uint8_t> response,
        const DeferredFence& fence,
        Clock::time_point now);

    /* The guest destroyed this context. */
    void forgetContext(std::uint32_t contextId);

    /* The host's GPU is kept from the guest (the request gate has closed):
     * every held command completes at once, without the renderer. Returns how
     * many. */
    std::size_t completeAll();

    /* Calls poll(contextId) once for each context with a held command. */
    template <typename Poll>
    void forEachContext(Poll&& poll) const
    {
        for (const auto& entry : activeContexts_)
            poll(entry.contextId);
    }

    /* A look at the held fences, which is `retire()`, is due when the first
     * interval has passed since the last one, or since the first fence was
     * held. The device looks before it runs a command if one is due, so a
     * fence that is ready does not wait behind the command's encoding for a
     * tick that the command delays. */
    [[nodiscard]] bool lookDue(Clock::time_point now) const noexcept
    {
        return !pending_.empty() &&
            now - lastLook_ >=
            std::chrono::microseconds(fencePollSchedule.front());
    }

    /* A completion is waiting for the transport to take it. */
    [[nodiscard]] bool hasCompletion() const noexcept
    {
        return !completions_.empty();
    }

    /* Completes each held command whose fence the renderer has retired, or
     * that has spent both of its windows. status(fence) answers 0 for a
     * retired fence and EBUSY for a busy one; any other answer is a renderer
     * failure and throws. A tick of the timer that retires nothing backs the
     * next one off, which `backOff` asks for; see nextPollMicroseconds().
     * Whether any command left the queue. */
    template <typename Status>
    bool retire(Clock::time_point now, Status&& status, bool backOff = true)
    {
        lastLook_ = now;
        bool retiredAny = false;
        for (std::size_t index = 0; index < pending_.size();) {
            if (settle(index, status(pending_[index].fence), now))
                retiredAny = true;
            else
                ++index;
        }
        if (pending_.empty())
            orderingRelaxed_ = false;
        if (pending_.empty() || retiredAny)
            busyPolls_ = 0;
        else if (backOff && busyPolls_ + 1U < fencePollSchedule.size())
            ++busyPolls_;
        return retiredAny;
    }

    /* Starts the poll's intervals over from the first: the guest handed the
     * host more work, which a fence may be waiting for. */
    void restartBackoff() noexcept { busyPolls_ = 0; }

    /* How long the poll timer waits before the next look at the held fences.
     * A fence usually retires within a fraction of a millisecond, so a poll
     * starts at 100 us, and each poll that finds every fence still busy
     * doubles the wait up to a millisecond, which is the most any retirement
     * is delayed. A new held command, any command that hands the host work,
     * a retirement and a forgotten context start over at 100 us. */
    [[nodiscard]] std::intptr_t nextPollMicroseconds() const noexcept
    {
        return fencePollSchedule[busyPolls_];
    }

    [[nodiscard]] bool takeCompletion(Completion& completion);
    void clear() noexcept;

private:
    struct Pending {
        std::uint64_t requestId {};
        std::vector<std::uint8_t> response;
        DeferredFence fence;
        Clock::time_point deadline;
        /* The held command's type, which an overdue report names. */
        std::uint32_t commandType {};
        /* Whether this fence has already spent its ordering-release window.
         * Connection-wide relaxation is a consequence of some fence escaping,
         * not evidence that this one has had its second chance. */
        bool orderingReleased {};
    };

    /* How many fences in a row this ring has completed without the renderer.
     * A ring is few per connection: one per Venus guest queue, and one for
     * every Virgl context. */
    struct RingEscapes {
        std::uint32_t contextId {};
        std::uint32_t ringIndex {};
        unsigned consecutive {};
    };

    struct ActiveContext {
        std::uint32_t contextId {};
        std::size_t count {};
    };

    /* Whether the held command at index left the queue. */
    [[nodiscard]] bool settle(
        std::size_t index,
        int status,
        Clock::time_point now);
    void complete(std::size_t index);
    void addActiveContext(std::uint32_t contextId);
    void removeActiveContext(std::uint32_t contextId) noexcept;
    [[nodiscard]] RingEscapes& escapesForRing(const DeferredFence& fence);
    void reportOverdueFence(
        const Pending& pending,
        const char* action) const noexcept;
    void reportRingStoppedRetiring(const DeferredFence& fence) const noexcept;

    std::vector<Pending> pending_;
    std::vector<ActiveContext> activeContexts_;
    std::vector<Completion> completions_;
    std::vector<RingEscapes> ringEscapes_;
    /* Set when an overdue fence releases queue ordering, and cleared once
     * every held command has completed. */
    bool orderingRelaxed_ {};
    /* The polls in a row that found every held fence busy, from the last
     * time the interval started over; an index into fencePollSchedule. */
    std::size_t busyPolls_ {};
    /* When the held fences were last looked at, or the first of them was
     * held. */
    Clock::time_point lastLook_ {};
};

/* The device's poll for held fences and renderer work: a timer on the
 * device's kqueue that fires once, an interval after it is armed.
 *
 * The server arms it after the device has run a command, when a failure
 * would leave the command committed and fail the connection. So the timer's
 * knote is added once, disabled, with the queue, and arming, firing and
 * cancelling only modify it, which allocates nothing in the kernel: a
 * dispatched timer is disabled rather than deleted when it fires. Once the
 * knote is added, only a broken queue fails to arm it. Arming a timer that
 * is already armed restarts its interval. */
inline constexpr std::uintptr_t fenceTimerIdentifier = 1;
#if UML_GPU_DEVICE_TESTING
/* Test builds: `observer(microseconds)` runs for every arming of the fence
 * timer on `queue`, whichever code arms it. An empty observer removes the
 * queue's. */
void observeFenceTimer(
    int queue, std::function<void(std::intptr_t)> observer);
#endif
void addFenceTimer(int queue);
void armFenceTimer(
    int queue, std::intptr_t microseconds = fencePollSchedule.front());
void cancelFenceTimer(int queue) noexcept;

} // namespace uml::gpu

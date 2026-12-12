// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/arm64/aot/aot_runtime.hpp"
#include "cpu/arm64/code_synchronization.hpp"
#include "cpu/arm64/cpu_state.hpp"
#include "cpu/arm64/detail/floating_exception.hpp"
#include "cpu/execution_types.hpp"
#include "memory/static_guest_memory.hpp"
#include "uml_darwin_static_mmu.h"

#if UML_AOT_DIAGNOSTICS
#include "cpu/arm64/aot/aot_diagnostics.hpp"
#endif

#include <array>
#include <cstddef>
#include <cstdint>
#include <optional>

/* The series of AOT entries one engine dispatch makes (docs/architecture.md,
 * "Ahead-of-time code"), shared by the arm64 executors. The loop decides
 * whether rewritten code may be entered, finds the entry, enters it and
 * judges how it left; what depends on the executor is the host's:
 *
 *   static constexpr std::uint64_t entry_budget()
 *       The budget units one series may charge before it returns to the
 *       engine, which bounds how long a vCPU goes without polling for an
 *       interrupt.
 *   void *execution_context()
 *       The executor's own, which the binder and the sequence reads use.
 *   bool single_step() const
 *   std::optional<EnterResult> enter(CpuState &, const Hit &, budget,
 *                                    const CrossTable &)
 *       Enters rewritten code (aot::enter), inside whatever the executor
 *       publishes around a store; nothing when the executor cannot take the
 *       entry now (the series ends and the engine runs its block).
 *   StepResult step(CpuState &, StaticGuestMemory &, std::size_t &retired)
 *       Runs the instruction rewritten code left to the engine, or the block
 *       at it, and says how the series goes on.
 *
 * The component includes no engine: the host is the one place that names
 * one.
 *
 * How long a series runs without returning to the dispatcher, which is how
 * long a vCPU goes without polling for an interrupt, a signal, a mapping
 * change or the stop token, is bounded by the host's budget: it is charged
 * for what each entry reports and, for each entry, the unpaid run it may
 * have started with (aot_unpaid_run), and for the instructions the engine
 * stepped, so the last entry is given what is left and may run one unpaid
 * run and two instructions (the charge point's own word and the entry's last
 * one) past it. A series that ends in an entry therefore runs at most
 * 16384 + 32 + 2 = 16418 instructions on the gadget host and
 * 4096 + 32 + 2 = 4130 on the JIT host. One that ends in a step follows
 * entries that stopped inside the budget (an entry that used it up does not
 * end in a step), which ran at most the budget and one unpaid run, and then
 * runs the step: one instruction on the gadget host, inside the 16418, and on
 * the JIT host the translated block at the PC, up to 64 instructions
 * (maximum_block_instructions), so a JIT series runs at most
 * 4096 + 32 + 64 = 4192. The differential test holds both numbers on both
 * hosts (dispatch_bound()). A call that ran any entry returns to
 * the dispatcher, whatever it reported; only a call that ran nothing leaves
 * the instruction to the engine's own block, which on the gadget host runs up
 * to the engine's chain limit before it polls, and on the JIT host is the
 * block the JIT compiles and runs (also up to its chain limit, with links).
 * The count the series reports is the entries' own, which a build that counts
 * each instruction makes exact (executor.cpp states what the others report):
 * a call that ran an entry reports at least one (one entry of a call may
 * report 0 after an unpaid run), and a call retried after its step could not
 * be built may charge the charge point it paid before again. */
namespace uml::cpu::arm64::aot {

/* How a host's step ended: the event of the instruction it ran, and whether
 * the series may enter rewritten code again after it (an event other than
 * `continued` always ends the series). */
struct StepResult final {
	::uml::cpu::EngineEvent event{::uml::cpu::EngineEvent::continued};
	bool series_continues{true};
};

/* What one executor keeps between dispatches of its series: the binder, the
 * address of the last instruction the engine ran for rewritten code and that
 * faulted, and how often entries at an address ended short. */
struct EntryState final {
	Binder binder;
	/* The address of the last instruction the engine ran for rewritten code
	 * and that faulted (1: none). The guest resumes at it once the fault is
	 * handled, and the engine runs it again: a copy into fresh memory
	 * faults once per page, and entering rewritten code at each resume costs
	 * more than the page's copy. It is a hint: a resumed request may run on
	 * another executor, which has none, and entering is correct then too. */
	std::uint64_t retry_pc{1};
	/* How many entries in a row at an address retired fewer instructions
	 * than short_entry, by address. */
	struct ShortSlot final {
		std::uint64_t pc{1};
		std::uint8_t streak{};
		std::uint8_t skipped{};
	};
	static constexpr std::size_t short_slots = 4096;
	std::array<ShortSlot, short_slots> shorts{};
	/* The learning_epoch retry_pc and shorts were learned in. */
	std::uint64_t learning_epoch{};
};
/* What the cache budget charges each executor for this state (aot_runtime.hpp:
 * footprint()). */
static_assert(sizeof(EntryState) <= entry_state_allowance);

/* Entering and leaving rewritten code costs about what the engine takes for
 * half this many instructions, and an instruction in rewritten code still
 * costs a fraction of an engine instruction, so an entry pays only above the
 * break-even set here (chosen from a series at 48, 96 and 192). An address
 * whose entries keep retiring fewer is left to the engine, except for one
 * entry in short_again, which tells whether it has become worth entering. */
inline constexpr std::uint64_t short_entry = 96;
/* A series ends after this many entries, whatever they retired. An entry
 * that lands in a unit's interior and leaves before its first charge point
 * retires nothing yet moves the PC, so the budget alone would not bound a
 * series; the cap does, and with the budget it bounds what one dispatch
 * retires between two polls of the request's stop and interrupt token. */
inline constexpr unsigned series_entries = 32;
/* The unpaid run an entry may start with: an entry that lands at a word that
 * is not a charge point pays nothing for the instructions up to the next one,
 * at most tools/aot/rewrite.py's RUN_LIMIT. */
inline constexpr std::uint64_t aot_unpaid_run = 32;
inline constexpr std::uint8_t short_streak = 2;
inline constexpr std::uint8_t short_again = 64;

template<typename Host>
class EntryLoop final {
public:
	/* Runs rewritten code at cpu.pc for as long as it has any: the event the
	 * dispatch ends with, or nothing when the engine runs its own block at
	 * cpu.pc. The sequences are the ones the dispatcher read: the lookups
	 * validate against them, the engine's ISB compares with them
	 * (cpu.code_sequence_seen) and the loop leaves when either has moved
	 * since, so a change published after that read cannot go unseen. */
	[[nodiscard]] static std::optional<::uml::cpu::EngineEvent> run(
		Host &host, EntryState &state, CpuState &cpu,
		::uml::memory::StaticGuestMemory &memory, unsigned long generation,
		std::uint64_t code_changes, std::uint64_t mapping_changes,
		std::size_t &executed)
	{
		if (state.learning_epoch != learning_epoch()) {
			state.learning_epoch = learning_epoch();
			state.retry_pc = 1;
			state.shorts.fill(EntryState::ShortSlot{});
		}
#if UML_AOT_DIAGNOSTICS
		namespace diag = diagnostics;
		auto give_up = diag::EngineReason::no_progress;
		unsigned finds = 0;
#endif
		unsigned entered = 0;
		if (cpu.pc == state.retry_pc) {
#if UML_AOT_DIAGNOSTICS
			diag::note_engine_dispatch(state.binder, generation, cpu.pc,
				diag::EngineReason::retry);
			diag::note_dispatch(0, 0, 0);
#endif
			return std::nullopt;
		}
		state.retry_pc = 1;
		note_run_start();
		/* What the entries reported, and what they are charged against the
		 * host's budget: that and, for each entry, the unpaid run it may
		 * have started with, and the instructions the engine stepped. */
		std::size_t total = 0;
		std::size_t spent = 0;
		/* Whether an entry ran an instruction (or the engine stepped one) in
		 * this call; an entry that ends where it began having reported
		 * nothing did not. */
		bool advanced = false;
		const auto first = cpu.pc;
		for (;;) {
			/* An open exclusive monitor (the JIT records it in
			 * exclusive_size, the gadget engine in exclusive_key) is the
			 * engine's to complete, and so is the rest of a sequence the
			 * JIT's reservation bound has just cut (`cleared`): it is
			 * charged as the engine charges it, which the sequence's
			 * store-exclusive needs to come before the slice ends
			 * (jit_reservation_life.hpp). The rewritten code ignores the top
			 * address byte, as every Android process runs with, and keeps
			 * SP 16-byte aligned, which the engine checks for every
			 * SP-based access; a guest that has neither is the engine's
			 * alone. */
			if (cpu.exclusive_size != 0U || cpu.exclusive_key != 0U ||
			    cpu.jit_reservation.cleared) {
				note_refusal(Refusal::exclusive_monitor);
#if UML_AOT_DIAGNOSTICS
				give_up = diag::EngineReason::exclusive_monitor;
#endif
				break;
			}
			if (!cpu.tbi_enabled) {
				note_refusal(Refusal::tbi_disabled);
#if UML_AOT_DIAGNOSTICS
				give_up = diag::EngineReason::tbi_disabled;
#endif
				break;
			}
			if ((cpu.sp & 0xfU) != 0U) {
				note_refusal(Refusal::sp_misaligned);
#if UML_AOT_DIAGNOSTICS
				give_up = diag::EngineReason::sp_misaligned;
#endif
				break;
			}
			/* FPCR.FIZ, AH and NEP change what an FP instruction computes
			 * beyond what the host does under the same rounding mode,
			 * flush-to-zero and default-NaN bits; the engine's twin
			 * gadgets cover them, rewritten code does not. A state the
			 * runtime has not loaded yet keeps its FPCR aside. */
			if ((cpu.effective_fpcr() & fpcr_afp_controls) != 0U) {
				note_refusal(Refusal::fp_environment);
#if UML_AOT_DIAGNOSTICS
				give_up = diag::EngineReason::fp_environment;
#endif
				break;
			}
			const std::uint64_t pc_word = cpu.pc >> 2;
			const std::size_t short_index = static_cast<std::size_t>(
				(pc_word ^ (pc_word >> 12) ^ (pc_word >> 24) ^
				 static_cast<std::uint64_t>(generation)) &
				(EntryState::short_slots - 1U));
			auto &shorty = state.shorts[short_index];
			if (shorty.pc == cpu.pc && shorty.streak >= short_streak &&
			    ++shorty.skipped % short_again != 0U) {
				note_refusal(Refusal::short_entry);
#if UML_AOT_DIAGNOSTICS
				give_up = diag::EngineReason::short_entry;
#endif
				break;
			}
#if UML_AOT_DIAGNOSTICS
			++finds;
#endif
			const auto hit = state.binder.find(memory,
				host.execution_context(), generation, code_changes, cpu.pc);
			if (hit.native == nullptr) {
#if UML_AOT_DIAGNOSTICS
				give_up = diag::find_reason();
#endif
				break;
			}
			const auto start = cpu.pc;
			/* Rewritten code reads and writes the vector registers in
			 * place. */
			cpu.access_fp_state();
			cpu.gadget_indirect_miss = nullptr;
			const auto entering = host.enter(cpu, hit,
				Host::entry_budget() - spent,
				state.binder.cross(generation, code_changes));
			if (!entering) {
				note_refusal(Refusal::store_tracking);
#if UML_AOT_DIAGNOSTICS
				give_up = diag::EngineReason::store_tracking;
#endif
				break;
			}
			++entered;
			const auto result = *entering;
			total += static_cast<std::size_t>(result.retired);
			spent += static_cast<std::size_t>(result.retired) + aot_unpaid_run;
			/* The entry has changed the guest: whatever unwinds from here
			 * (the engine's catch adds `executed` to the request's count)
			 * must carry what the entries retired. */
			executed = total;
			if (shorty.pc != start) {
				shorty.pc = start;
				shorty.streak = 0;
				shorty.skipped = 0;
			}
			if (result.retired < short_entry &&
			    result.reason != Reason::step &&
			    result.reason != Reason::svc) {
				if (shorty.streak < 255U)
					++shorty.streak;
			} else {
				shorty.streak = 0;
			}
			if (result.reason == Reason::svc) {
				/* The system call the rewritten code left at: the PC is
				 * the instruction after it, the way the engine's own
				 * gadget leaves it, and the SVC has retired. A paid run's
				 * count includes it (a run is paid for up to and including
				 * its last instruction), and so does a counting layout's.
				 * An entry that starts at a word that is not a charge point
				 * pays for nothing and reports 0, the second of two calls in
				 * a row among them: the call is then the one instruction
				 * that retired, as for any other exit. */
				cpu.gadget_indirect_miss = nullptr;
				executed = total != 0 ? total : 1;
#if UML_AOT_DIAGNOSTICS
				diag::note_dispatch(finds, entered, total);
#endif
				return ::uml::cpu::EngineEvent::system_call;
			}
			if (result.reason == Reason::step) {
				/* The engine runs the one instruction the rewritten code
				 * left to it: it needs the guest's floating-point
				 * environment the way a stepped instruction does, and
				 * reports faults and system calls as any block does. */
				std::size_t stepped = 0;
				const auto began = step_begin();
				StepResult stepping;
				try {
					stepping = host.step(cpu, memory, stepped);
				} catch (...) {
					/* The step can fail after the entry before it (and
					 * the host's own committed prefix) has advanced the
					 * guest, as when the JIT cannot allocate the block it
					 * resolves the step with: both counts go out with the
					 * exception, as a block's committed prefix does. */
					step_end(began);
					executed = total + stepped;
					throw;
				}
				step_end(began);
				total += stepped;
				spent += stepped;
				advanced = true;
				if (stepping.event != ::uml::cpu::EngineEvent::continued) {
					if (stepping.event ==
					    ::uml::cpu::EngineEvent::memory_fault)
						state.retry_pc = cpu.pc;
					executed = total;
#if UML_AOT_DIAGNOSTICS
					diag::note_dispatch(finds, entered, total);
#endif
					return stepping.event;
				}
				/* An IC IVAU at an address the address space maps nothing
				 * at faults like a load, and the entry loop reports it at
				 * the instruction (the one before the PC) from the note
				 * the helper left. No instruction may run after it, or the
				 * loop would report the fault at whatever instruction the
				 * run stopped after. The kernel maps the page and the
				 * instruction runs again, in the engine. */
				if (has_unmapped_code_synchronization()) [[unlikely]] {
					state.retry_pc = cpu.pc - sizeof(std::uint32_t);
					executed = total;
#if UML_AOT_DIAGNOSTICS
					diag::note_dispatch(finds, entered, total);
#endif
					return ::uml::cpu::EngineEvent::continued;
				}
				if (!stepping.series_continues) {
					executed = total;
#if UML_AOT_DIAGNOSTICS
					diag::note_dispatch(finds, entered, total);
#endif
					return ::uml::cpu::EngineEvent::continued;
				}
			} else if (cpu.pc == start && result.retired == 0) {
#if UML_AOT_DIAGNOSTICS
				give_up = diag::EngineReason::no_progress;
#endif
				break;
			} else {
				advanced = true;
			}
			/* What run_block checks on entry is rechecked here before the
			 * next entry; any change returns to it. */
			const auto now = darwin_uml_static_vm_execution_context_sequences(
				host.execution_context());
			if (spent >= Host::entry_budget() || entered >= series_entries ||
			    host.single_step() ||
			    now.execution_interrupt != 0U ||
			    now.code_changes != code_changes ||
			    now.mapping_changes != mapping_changes ||
			    cpu.svcr != 0U ||
			    (cpu.effective_fpcr() &
			     arm64::detail::fpcr_exception_enable_mask) != 0U)
				break;
		}
		if (total == 0) {
			/* A call that ran nothing leaves the instruction to the engine.
			 * One that ran unpaid entries (a cycle of them can come back to
			 * where it began with nothing reported) returns for the
			 * dispatcher's poll instead: the engine block that would follow
			 * runs up to its own chain limit more before anything is read. */
			if (cpu.pc == first && !advanced) {
#if UML_AOT_DIAGNOSTICS
				diag::note_engine_dispatch(state.binder, generation, first,
					give_up);
				diag::note_dispatch(finds, entered, total);
#endif
				return std::nullopt;
			}
			total = 1;
		}
		executed = total;
#if UML_AOT_DIAGNOSTICS
		diag::note_dispatch(finds, entered, total);
#endif
		return ::uml::cpu::EngineEvent::continued;
	}
};

} // namespace uml::cpu::arm64::aot

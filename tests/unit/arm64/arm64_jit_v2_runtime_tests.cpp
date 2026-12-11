// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * The v2 backend's entry and exits: the trampoline that enters a unit, the
 * exit table (resume PC and refund of each kind of exit, and the progress
 * budget they feed), the frame a host unwinder walks through translated
 * code, and the thunks every slab of the arena carries.
 */
#include "jit_exclusive_run_support.hpp"
#include "jit_test_support.hpp"
#include "cpu/arm64/jit/jit_runtime_contract.hpp"
#include "cpu/arm64/jit/v2/v2_compiler.hpp"
#include "cpu/arm64/jit/v2/v2_indirect.hpp"
#include "cpu/arm64/jit/v2/v2_patch_table.hpp"
#include "cpu/arm64/jit/v2/v2_memory.hpp"
#include "cpu/arm64/jit/v2/v2_runtime.hpp"
#include "cpu/arm64/jit/v2/v2_unit.hpp"

#include <array>
#include <atomic>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <execinfo.h>
#include <memory>
#include <pthread.h>
#include <set>
#include <thread>
#include <unistd.h>
#include <vector>

using namespace uml::emulator::tests;

namespace {

namespace arm64 = uml::cpu::arm64;
namespace v2 = uml::cpu::arm64::jit::v2;
using arm64::CpuState;
using uml::cpu::arm64::jit::detail::ExecutableArena;
using uml::cpu::arm64::jit::detail::PatchedPageSet;
using v2::Event;
using v2::ExitKind;
using v2::UnitBuilder;

constexpr std::uint64_t unit_pc = 0x4f00'0000;
constexpr std::uint32_t add_x0_one = 0x9100'0400U;   // add x0, x0, #1
constexpr std::uint32_t nop = 0xd503'201fU;

struct Outcome final {
	Event event{};
	std::size_t retired{};
};

/* The one caller of the trampoline, with a name the unwinder checks. */
extern "C" [[gnu::noinline]] std::uint64_t uml_v2_test_enter(
	CpuState *cpu, uml::memory::Tlb *tlb, const void *entry,
	std::int64_t budget, std::int64_t b0, v2::RuntimeContext *context)
{
	const auto result =
		uml_arm64_jit_v2_enter(cpu, tlb, entry, budget, b0, context);
	asm volatile("" ::: "memory");
	return result;
}

/* The trampoline's caller with the caller's d8-d15 set and read back. It is
 * written in assembly so that no compiler-saved copy stands between the
 * values it sets and the ones the trampoline returns: it keeps the caller's
 * own d8-d15 as the calling convention asks and sets the eight sentinels
 * from `sentinels`, calls the trampoline, and stores the low halves it finds
 * in `seen`. */
extern "C" std::uint64_t uml_v2_test_enter_between_d8_to_d15(
	CpuState *cpu, uml::memory::Tlb *tlb, const void *entry,
	std::int64_t budget, std::int64_t b0, v2::RuntimeContext *context,
	const std::uint64_t *sentinels, std::uint64_t *seen);

asm(R"(
	.text
	.p2align	4
	.globl	_uml_v2_test_enter_between_d8_to_d15
_uml_v2_test_enter_between_d8_to_d15:
	sub	sp, sp, #96
	stp	x29, x30, [sp]
	stp	x19, x20, [sp, #16]
	stp	d8, d9, [sp, #32]
	stp	d10, d11, [sp, #48]
	stp	d12, d13, [sp, #64]
	stp	d14, d15, [sp, #80]
	mov	x19, x7
	ldp	d8, d9, [x6]
	ldp	d10, d11, [x6, #16]
	ldp	d12, d13, [x6, #32]
	ldp	d14, d15, [x6, #48]
	bl	_uml_arm64_jit_v2_enter
	stp	d8, d9, [x19]
	stp	d10, d11, [x19, #16]
	stp	d12, d13, [x19, #32]
	stp	d14, d15, [x19, #48]
	ldp	d8, d9, [sp, #32]
	ldp	d10, d11, [sp, #48]
	ldp	d12, d13, [sp, #64]
	ldp	d14, d15, [sp, #80]
	ldp	x19, x20, [sp, #16]
	ldp	x29, x30, [sp]
	add	sp, sp, #96
	ret
)");

[[nodiscard]] Outcome unpack(std::uint64_t result)
{
	const auto [event, retired] = arm64::unpack_jit_result(result);
	return {event, retired};
}

class Fixture final {
public:
	explicit Fixture(std::size_t arena_bytes = 1024 * 1024,
			 std::size_t slab_bytes = 0)
		: arena{arena_bytes}, tlb{std::make_unique<uml::memory::Tlb>()}
	{
		require(arena.valid());
		if (slab_bytes == 0)
			v2::use_slabs(arena);
		else
			arena.enable_slabs(v2::thunk_words(), slab_bytes);
	}

	/* Installs the unit and returns its code. */
	[[nodiscard]] const void *install(UnitBuilder &unit)
	{
		unit.finish();
		require(unit.ok());
		const auto installed = v2::install(arena, unit.words(), unit.fixups());
		require(installed.status == v2::InstallStatus::installed);
		return installed.code;
	}

	[[nodiscard]] Outcome run(const void *code, CpuState &cpu,
				  std::int64_t budget = v2::dispatch_budget)
	{
		return unpack(uml_v2_test_enter(&cpu, tlb.get(), code, budget,
						budget, &context));
	}

	ExecutableArena arena;
	std::unique_ptr<uml::memory::Tlb> tlb;
	v2::RuntimeContext context;
};

[[nodiscard]] CpuState distinct_state()
{
	CpuState cpu{};
	for (unsigned index = 0; index < 31; ++index)
		cpu.registers[index] = 0x0101'0101'0000'0000ULL * (index + 1U) + index;
	cpu.sp = 0x7fff'1234'5670ULL;
	cpu.pc = 0x1111;
	return cpu;
}

/* The design's exit table, as the rows of its section 2 state it. */
void the_exit_table_gives_each_exit_its_resume_and_refund()
{
	constexpr std::uint32_t length = 9;
	for (std::uint32_t index = 0; index < length; ++index) {
		const std::uint64_t pc = unit_pc + 4U * index;
		const std::uint64_t target = 0x5000'0000;
		/* external conditional (taken), end, SVC, BRK, illegal, semantic,
		 * ISB: the instruction counts; its resume is as the row says. */
		require(v2::exit_refund(ExitKind::conditional, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::conditional, unit_pc, index,
					   target) == target);
		require(v2::exit_row(ExitKind::conditional).event == Event::continued);
		require(v2::exit_refund(ExitKind::end, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::end, unit_pc, index, target) ==
			target);
		require(v2::exit_row(ExitKind::system_call).event ==
			Event::system_call);
		require(v2::exit_refund(ExitKind::system_call, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::system_call, unit_pc, index, 0) ==
			pc + 4);
		require(v2::exit_row(ExitKind::breakpoint).event == Event::breakpoint);
		require(v2::exit_refund(ExitKind::breakpoint, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::breakpoint, unit_pc, index, 0) ==
			pc);
		require(v2::exit_row(ExitKind::illegal).event ==
			Event::illegal_instruction);
		require(v2::exit_refund(ExitKind::illegal, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::illegal, unit_pc, index, 0) == pc);
		require(v2::exit_row(ExitKind::semantic).event == Event::continued);
		require(v2::exit_row(ExitKind::code_changed).event ==
			Event::continued);
		require(v2::exit_row(ExitKind::deferred_exclusive).event ==
			Event::continued);
		require(v2::exit_refund(ExitKind::semantic, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::semantic, unit_pc, index, 0) ==
			pc + 4);
		require(v2::exit_refund(ExitKind::code_changed, length, index) ==
			length - 1 - index);
		require(v2::exit_resume_pc(ExitKind::code_changed, unit_pc, index, 0) ==
			pc + 4);
		/* A data or alignment fault, and a deferred exclusive: the word does
		 * not retire, so its refund is one more. */
		require(v2::exit_row(ExitKind::fault).event == Event::memory_fault);
		require(v2::exit_refund(ExitKind::fault, length, index) ==
			length - index);
		require(v2::exit_resume_pc(ExitKind::fault, unit_pc, index, 0) == pc);
		require(v2::exit_refund(ExitKind::deferred_exclusive, length, index) ==
			length - index);
		require(v2::exit_resume_pc(ExitKind::deferred_exclusive, unit_pc,
					   index, 0) == pc);
		/* A back-edge the budget could not pay for, named by the
		 * instruction it goes back to: that instruction, with everything
		 * from it on refunded (the branch itself retired, and the charge
		 * took the instructions from the target to it again). */
		require(v2::exit_row(ExitKind::back_edge).event == Event::continued);
		require(v2::exit_refund(ExitKind::back_edge, length, index) ==
			length - index);
		require(v2::exit_resume_pc(ExitKind::back_edge, unit_pc, index, 0) ==
			pc);
	}
	/* The charge that fails: the unit's start, nothing run, all refunded. */
	require(v2::exit_refund(ExitKind::budget, length, 0) == length);
	require(v2::exit_resume_pc(ExitKind::budget, unit_pc, 0, 0) == unit_pc);
}

/* Every register, the stack pointer and the flags go in and come out of the
 * frame, and the guest's x18, x23-x29 are not the host's. */
void the_guest_state_goes_through_the_frame_unchanged()
{
	Fixture fixture;
	UnitBuilder unit{unit_pc, 1};
	unit.emit(nop);
	unit.exit(ExitKind::end, 0, 0x4f00'1000);
	const auto *code = fixture.install(unit);
	auto cpu = distinct_state();
	cpu.nzcv = 0xa000'0000U;
	const auto before = cpu;
	const auto outcome = fixture.run(code, cpu);
	require(outcome.event == Event::continued && outcome.retired == 1);
	require(cpu.pc == 0x4f00'1000);
	require(cpu.registers == before.registers);
	require(cpu.sp == before.sp);
	require(cpu.nzcv == before.nzcv);
}

/* The unit's own words see the guest's registers where the register map puts
 * them, write them back, and leave the flags their words set. */
void a_unit_reads_and_writes_the_registers_of_the_map()
{
	Fixture fixture;
	/* x1 = x2 + 5; guest x25 += 1 (the frame); SP += 16; cmp x1, x1. */
	UnitBuilder unit{unit_pc, 4};
	unit.emit(0x9100'1441U); // add x1, x2, #5
	unit.load_guest(v2::scratch0, 25);
	unit.emit(0x9100'0400U | (v2::scratch0 << 5U) | v2::scratch0);
	unit.store_guest(v2::scratch0, 25);
	unit.emit(0x9100'42f7U); // add x23, x23, #16: the guest's SP
	unit.emit(0xeb01'003fU); // cmp x1, x1
	unit.exit(ExitKind::end, 3, unit_pc + 16);
	const auto *code = fixture.install(unit);
	auto cpu = distinct_state();
	cpu.nzcv = 0;
	const auto before = cpu;
	const auto outcome = fixture.run(code, cpu);
	require(outcome.event == Event::continued && outcome.retired == 4);
	require(cpu.registers[1] == before.registers[2] + 5);
	require(cpu.registers[25] == before.registers[25] + 1);
	require(cpu.sp == before.sp + 16);
	require(cpu.nzcv == 0x6000'0000U); /* Z and C */
	for (unsigned index = 0; index < 31; ++index)
		if (index != 1 && index != 25)
			require(cpu.registers[index] == before.registers[index]);

	/* The flags the guest enters with are the host's while the unit runs. */
	UnitBuilder select{unit_pc, 1};
	select.emit(0x9a82'0020U); // csel x0, x1, x2, eq
	select.exit(ExitKind::end, 0, unit_pc + 4);
	const auto *selecting = fixture.install(select);
	for (const auto z : {0U, 1U}) {
		auto state = distinct_state();
		state.nzcv = z << 30U;
		const auto start = state;
		require(fixture.run(selecting, state).retired == 1);
		require(state.registers[0] ==
			(z != 0 ? start.registers[1] : start.registers[2]));
		require(state.nzcv == start.nzcv);
	}
}

/* Where an exit resumes the guest, as the design's table states it. */
enum class Resumes : std::uint8_t { target, the_word, the_next_word };

/* Each kind of exit of the table, at the middle and the ends of a unit of
 * five: its event, its resume PC and the instructions it retires, as the
 * design states them here (the table's own rows are not asked). */
void each_exit_reports_what_its_row_says()
{
	struct Row final {
		ExitKind kind;
		Event event;
		Resumes resumes;
		bool retires_its_word;
	};
	const std::array rows{
		Row{ExitKind::conditional, Event::continued, Resumes::target, true},
		Row{ExitKind::end, Event::continued, Resumes::target, true},
		Row{ExitKind::system_call, Event::system_call,
		    Resumes::the_next_word, true},
		Row{ExitKind::breakpoint, Event::breakpoint, Resumes::the_word, true},
		Row{ExitKind::illegal, Event::illegal_instruction,
		    Resumes::the_word, true},
		Row{ExitKind::fault, Event::memory_fault, Resumes::the_word, false},
		/* A semantic operation that completed, and an ISB that found the
		 * code changed: the next word, the dispatcher decides. */
		Row{ExitKind::semantic, Event::continued, Resumes::the_next_word,
		    true},
		Row{ExitKind::code_changed, Event::continued,
		    Resumes::the_next_word, true},
		/* An exclusive left to the dispatcher: the word itself, not run. */
		Row{ExitKind::deferred_exclusive, Event::continued,
		    Resumes::the_word, false},
		/* A back-edge that the budget could not pay: the instruction it
		 * goes back to, which the unit's exit names by its index. */
		Row{ExitKind::back_edge, Event::continued, Resumes::the_word, false},
	};
	Fixture fixture;
	constexpr std::uint32_t length = 5;
	constexpr std::uint64_t target = 0x4f10'0000;
	for (const auto &row : rows) {
		for (std::uint32_t index = 0; index < length; ++index) {
			UnitBuilder unit{unit_pc, length};
			for (std::uint32_t before = 0; before < index; ++before)
				unit.emit(add_x0_one);
			unit.exit(row.kind, index, target);
			const auto *code = fixture.install(unit);
			CpuState cpu{};
			const auto outcome = fixture.run(code, cpu);
			const std::uint64_t word = unit_pc + 4U * index;
			require(outcome.event == row.event);
			require(cpu.pc ==
				(row.resumes == Resumes::target ? target
				 : row.resumes == Resumes::the_word ? word
								    : word + 4));
			require(outcome.retired ==
				index + (row.retires_its_word ? 1U : 0U));
			require(cpu.registers[0] == index);
		}
	}
}

/* A unit whose charge fails (the budget it was entered with is less than its
 * length) leaves at its start having run nothing and retired nothing. */
void a_failed_charge_leaves_at_the_start_with_nothing_run()
{
	Fixture fixture;
	UnitBuilder unit{unit_pc, 5};
	for (unsigned index = 0; index < 4; ++index)
		unit.emit(add_x0_one);
	unit.exit(ExitKind::end, 4, 0x4f20'0000);
	const auto *code = fixture.install(unit);
	for (const std::int64_t budget : {0, 1, 4}) {
		CpuState cpu{};
		const auto outcome = fixture.run(code, cpu, budget);
		require(outcome.event == Event::continued && outcome.retired == 0);
		require(cpu.pc == unit_pc && cpu.registers[0] == 0);
	}
	CpuState cpu{};
	const auto outcome = fixture.run(code, cpu, 5);
	require(outcome.retired == 5 && cpu.registers[0] == 4 &&
		cpu.pc == 0x4f20'0000);
}

/* A unit of 64 instructions entered with the dispatch's budget runs whole:
 * its charge cannot fail, so every dispatch makes progress. */
void a_full_unit_at_dispatch_start_runs_whole()
{
	static_assert(v2::dispatch_budget >= 64);
	Fixture fixture;
	UnitBuilder unit{unit_pc, 64};
	for (unsigned index = 0; index < 63; ++index)
		unit.emit(add_x0_one);
	unit.exit(ExitKind::end, 63, unit_pc + 64 * 4);
	const auto *code = fixture.install(unit);
	CpuState cpu{};
	const auto outcome = fixture.run(code, cpu);
	require(outcome.event == Event::continued && outcome.retired == 64);
	require(cpu.registers[0] == 63 && cpu.pc == unit_pc + 256);
}

/* The AOT step: a unit entered past its two-word charge, with a budget that
 * no charge empties, retires exactly the instructions it runs. */
void a_step_enters_past_the_charge_and_retires_its_instructions()
{
	Fixture fixture;
	for (const std::uint32_t length : {1U, 2U, 5U, 64U}) {
		UnitBuilder unit{unit_pc, length};
		for (std::uint32_t index = 0; index + 1 < length; ++index)
			unit.emit(add_x0_one);
		unit.emit(length == 1 ? nop : add_x0_one);
		unit.exit(ExitKind::end, length - 1, 0x4f30'0000);
		const auto *code = fixture.install(unit);
		CpuState cpu{};
		const auto outcome =
			unpack(v2::enter(cpu, *fixture.tlb, fixture.context, code, length, true));
		require(outcome.event == Event::continued);
		require(outcome.retired == length);
		require(cpu.registers[0] == (length == 1 ? 0U : length));
		require(cpu.pc == 0x4f30'0000);
		/* The same unit entered as a dispatch retires the same. */
		cpu = {};
		const auto dispatched =
			unpack(v2::enter(cpu, *fixture.tlb, fixture.context, code, length, false));
		require(dispatched.retired == length && cpu.pc == 0x4f30'0000);
	}
	/* A step runs a unit that a dispatch's small budget would refuse: the
	 * charge it skipped counts as paid, and nothing it leaves by is chained. */
	UnitBuilder unit{unit_pc, 3};
	unit.emit(add_x0_one);
	unit.emit(add_x0_one);
	unit.emit(add_x0_one);
	unit.exit(ExitKind::end, 2, 0x4f30'0000);
	const auto *code = fixture.install(unit);
	CpuState cpu{};
	require(fixture.run(code, cpu, 2).retired == 0);
	cpu = {};
	require(unpack(v2::enter(cpu, *fixture.tlb, fixture.context, code, 3, true)).retired == 3 &&
		cpu.registers[0] == 3);
	/* A step ending in a conditional exit counts the instructions it ran
	 * and not the ones after the branch: add; cbz x0 is taken at index 1
	 * of a unit of five whose charge was skipped. */
	UnitBuilder branchy{unit_pc, 5};
	branchy.emit(add_x0_one);
	branchy.exit(ExitKind::conditional, 1, 0x4f40'0000);
	const auto *branched = fixture.install(branchy);
	cpu = {};
	const auto partial =
		unpack(v2::enter(cpu, *fixture.tlb, fixture.context, branched, 5, true));
	require(partial.retired == 2 && cpu.pc == 0x4f40'0000);
}

/* The AOT step never chains: a target that the unit's exit has been linked
 * to is entered at its charge, which a step's budget fails, so the step
 * returns at the target with only its own instructions retired. The units
 * below are lowered as the compiler does (no second finish), and a site is
 * patched as the dispatcher patches it, through the arena. */
[[nodiscard]] const void *install_lowered(Fixture &fixture, UnitBuilder &unit)
{
	require(unit.ok());
	const auto installed = v2::install(fixture.arena, unit.words(), unit.fixups());
	require(installed.status == v2::InstallStatus::installed);
	return installed.code;
}

/* The words of `unit` that are a patch word of an exit site, in order. */
[[nodiscard]] std::vector<std::size_t> patch_sites(std::span<std::uint32_t> words)
{
	std::vector<std::size_t> sites;
	for (std::size_t index = 0; index < words.size(); ++index)
		if (words[index] == v2::site_nop)
			sites.push_back(index);
	return sites;
}

/* Links the site at `word` of the unit at `source` to `target` as the
 * dispatcher does, through the link table and the arena's word writer. The
 * units are `source_bytes` and `target_bytes` long. */
struct UnitAt final {
	const void *code;
	std::uint32_t bytes;
	std::uint64_t pc;
};

void link_site(Fixture &fixture, const UnitAt &source, std::size_t word,
	       const UnitAt &target)
{
	v2::PatchTable table{8, 8, fixture.arena.base()};
	/* The units of an arena are added in the order they lie in it. */
	const bool source_first = source.code < target.code;
	v2::UnitId ids[2]{};
	for (const bool is_source : {source_first, !source_first}) {
		const auto &unit = is_source ? source : target;
		const auto id = table.add_unit({.key = unit.pc,
						.entry = unit.code,
						.code_bytes = unit.bytes,
						.span_bytes = 4});
		require(id != v2::no_unit);
		ids[is_source ? 0 : 1] = id;
		table.activate(id, 0, 1);
	}
	struct ArenaWriter final {
		ExecutableArena *arena;
		PatchedPageSet patched;
	} arena_writer{&fixture.arena, {}};
	const v2::WordWriter writer{
		&arena_writer,
		[](void *self, void *site, std::uint32_t word) noexcept {
			auto &state = *static_cast<ArenaWriter *>(self);
			return state.arena->patch_word(site, word, state.patched);
		}};
	require(table.link(writer, ids[0],
			   static_cast<const std::uint32_t *>(source.code) + word,
			   ids[1], 1) == v2::LinkOutcome::linked);
}

/* A one-word unit of an SVC at `pc`, which a dispatch runs and a step never
 * reaches. */
[[nodiscard]] UnitAt install_svc_unit(Fixture &fixture, std::uint64_t pc)
{
	UnitBuilder unit{pc, 1};
	unit.exit(ExitKind::system_call, 0);
	unit.finish();
	const auto bytes = static_cast<std::uint32_t>(unit.words().size_bytes());
	return {install_lowered(fixture, unit), bytes, pc};
}

[[nodiscard]] UnitAt install_unit(Fixture &fixture, UnitBuilder &unit)
{
	const auto bytes = static_cast<std::uint32_t>(unit.words().size_bytes());
	return {install_lowered(fixture, unit), bytes, unit.pc()};
}

/* What a step and a dispatch do at a unit that leads to the SVC unit: the
 * step returns at the target having run only the unit's own instruction, and
 * the dispatch runs on into the SVC. */
void require_step_stops_at_the_target(Fixture &fixture, const void *code,
				      std::size_t length, std::uint64_t target_pc,
				      CpuState state)
{
	auto cpu = state;
	const auto step = unpack(
		v2::enter(cpu, *fixture.tlb, fixture.context, code, length, true));
	require(step.event == Event::continued && step.retired == 1);
	require(cpu.pc == target_pc);
	cpu = state;
	const auto dispatch = fixture.run(code, cpu);
	require(dispatch.event == Event::system_call && dispatch.retired == 2);
	require(cpu.pc == target_pc + 4);
}

void an_aot_step_taken_to_a_linked_svc_returns_at_the_target()
{
	Fixture fixture;
	const std::uint64_t target_pc = unit_pc + 8;
	const auto target = install_svc_unit(fixture, target_pc);
	/* cbnz x1, target: taken, to the SVC. */
	const std::array<std::uint32_t, 1> words{0xb500'0041U};
	UnitBuilder source{unit_pc, 1};
	v2::lower_unit(source, words);
	const auto sites = patch_sites(source.words());
	/* The not-taken exit's patch word, then the taken one's. */
	require(sites.size() == 2);
	const auto linked = install_unit(fixture, source);
	const auto *code = linked.code;
	CpuState state{};
	state.registers[1] = 1;
	/* Unlinked, the step leaves through the link exit at the same place. */
	{
		auto cpu = state;
		const auto step = unpack(
			v2::enter(cpu, *fixture.tlb, fixture.context, code, 1, true));
		require(step.event == Event::continued && step.retired == 1);
		require(cpu.pc == target_pc);
		require(fixture.context.site ==
			static_cast<const std::uint32_t *>(code) + sites[1]);
	}
	link_site(fixture, linked, sites[1], target);
	require_step_stops_at_the_target(fixture, code, 1, target_pc, state);
}

void an_aot_step_at_a_linked_end_returns_at_the_target()
{
	Fixture fixture;
	const std::uint64_t target_pc = unit_pc + 4;
	const auto target = install_svc_unit(fixture, target_pc);
	/* add x0, x0, #1, the unit's only word: its end leads to the SVC. */
	const std::array<std::uint32_t, 1> words{add_x0_one};
	UnitBuilder source{unit_pc, 1};
	v2::lower_unit(source, words);
	const auto sites = patch_sites(source.words());
	require(sites.size() == 1);
	const auto linked = install_unit(fixture, source);
	link_site(fixture, linked, sites[0], target);
	require_step_stops_at_the_target(fixture, linked.code, 1, target_pc,
					 CpuState{});
}

void an_aot_step_at_an_indirect_hit_returns_at_the_target()
{
	Fixture fixture;
	const std::uint64_t target_pc = unit_pc + 0x40;
	const auto target = install_svc_unit(fixture, target_pc);
	/* br x16. */
	const std::array<std::uint32_t, 1> words{0xd61f'0200U};
	UnitBuilder source{unit_pc, 1};
	v2::lower_unit(source, words);
	const auto *code = install_lowered(fixture, source);
	v2::IndirectTable table;
	const auto tag = v2::indirect_tag_bits(1, 0);
	require(table.train(target_pc, tag, target.code, 1));
	fixture.context.itab = table.entries();
	fixture.context.tag = tag;
	CpuState state{};
	state.registers[16] = target_pc;
	require_step_stops_at_the_target(fixture, code, 1, target_pc, state);
	/* Without the entry the probe misses, and the exit notes the miss. */
	table.clear();
	auto cpu = state;
	const auto missed = fixture.run(code, cpu);
	require(missed.event == Event::continued && missed.retired == 1 &&
		cpu.pc == target_pc && fixture.context.indirect_miss != 0);
}

/* A unit of five words with a back-edge, lowered as the compiler does:
 * add x1; L: add x0; cbnz x3, L; add x2; add x2. */
constexpr std::uint32_t add_x1_one = 0x9100'0421U;
constexpr std::uint32_t add_x2_one = 0x9100'0442U;
constexpr std::uint32_t cbnz_x3_back_one = 0xb5ff'ffe3U;  // cbnz x3, .-4

[[nodiscard]] const void *install_back_edge_unit(Fixture &fixture)
{
	const std::array<std::uint32_t, 5> words{add_x1_one, add_x0_one,
						 cbnz_x3_back_one, add_x2_one,
						 add_x2_one};
	UnitBuilder unit{unit_pc, 5};
	v2::lower_unit(unit, words);
	return install_lowered(fixture, unit);
}

/* A back-edge at j to t charges the instructions from t to j again; when
 * that charge empties the budget the unit leaves at t with the branch
 * retired and everything after t refunded (the design's L=5 case: a budget of
 * five takes the branch of the first pass, and leaves with three retired at
 * the second instruction). A budget that pays for passes runs them, and the
 * unit never retires more than it was given. */
void a_back_edge_the_budget_cannot_pay_resumes_at_its_target()
{
	Fixture fixture;
	const auto *code = install_back_edge_unit(fixture);
	CpuState taken{};
	taken.registers[3] = 1;
	for (std::int64_t budget = 5; budget <= 14; ++budget) {
		auto cpu = taken;
		const auto outcome = fixture.run(code, cpu, budget);
		/* The charge fails at the k-th taken back-edge: the passes paid
		 * for, and the one the exit refunds. */
		const auto passes = (budget - 5) / 2 + 1;
		require(outcome.event == Event::continued);
		require(outcome.retired == static_cast<std::size_t>(1 + 2 * passes));
		require(outcome.retired <= static_cast<std::size_t>(budget));
		require(cpu.pc == unit_pc + 4);
		require(cpu.registers[0] == static_cast<std::uint64_t>(passes));
		require(cpu.registers[1] == 1 && cpu.registers[2] == 0);
	}
	/* Not taken: the unit runs its five and leaves at its end. */
	CpuState fallen{};
	const auto outcome = fixture.run(code, fallen, 5);
	require(outcome.event == Event::continued && outcome.retired == 5);
	require(fallen.pc == unit_pc + 20 && fallen.registers[0] == 1 &&
		fallen.registers[2] == 2);
}

/* A loop in a unit runs without the dispatcher while the budget pays, and the
 * count it retires is the instructions it ran: a counted loop of three words
 * and a tail, whatever the iterations. */
void a_back_edge_loop_retires_every_pass_exactly()
{
	Fixture fixture;
	/* L: sub x3, x3, #1; add x0; cbnz x3, L; add x2 */
	const std::array<std::uint32_t, 4> words{0xd100'0463U, add_x0_one,
						 0xb5ff'ffc3U, add_x2_one};
	UnitBuilder unit{unit_pc, 4};
	v2::lower_unit(unit, words);
	const auto *code = install_lowered(fixture, unit);
	for (const std::uint64_t count : {1U, 2U, 7U, 100U, 1000U}) {
		CpuState cpu{};
		cpu.registers[3] = count;
		const auto outcome = fixture.run(code, cpu);
		require(outcome.event == Event::continued);
		require(outcome.retired == 3 * count + 1);
		require(cpu.registers[0] == count && cpu.registers[2] == 1);
		require(cpu.pc == unit_pc + 16);
	}
	/* More passes than a dispatch pays for: the unit leaves at its head
	 * with at most the dispatch's budget retired, and the guest has run
	 * exactly what the retired count says. */
	CpuState cpu{};
	cpu.registers[3] = 100000;
	const auto outcome = fixture.run(code, cpu);
	require(outcome.event == Event::continued);
	require(outcome.retired <= static_cast<std::size_t>(v2::dispatch_budget));
	require(outcome.retired > static_cast<std::size_t>(v2::dispatch_budget) - 64);
	require(cpu.pc == unit_pc && cpu.registers[2] == 0);
	require(cpu.registers[3] + cpu.registers[0] == 100000);
	require(outcome.retired == 3 * cpu.registers[0]);
}

/* The AOT step through a unit with a back-edge: a taken back-edge returns at
 * its head with the instructions up to and including the branch retired, and
 * the step does not run a second pass. */
void an_aot_step_with_a_taken_back_edge_returns_at_its_head()
{
	Fixture fixture;
	const auto *code = install_back_edge_unit(fixture);
	CpuState taken{};
	taken.registers[3] = 1;
	auto cpu = taken;
	auto step = unpack(v2::enter(cpu, *fixture.tlb, fixture.context, code, 5, true));
	require(step.event == Event::continued && step.retired == 3);
	require(cpu.pc == unit_pc + 4 && cpu.registers[0] == 1 &&
		cpu.registers[1] == 1 && cpu.registers[2] == 0);
	/* Entered again at the head: the same branch, the same count. */
	step = unpack(v2::enter(cpu, *fixture.tlb, fixture.context, code, 5, true));
	require(step.retired == 3);
	/* Not taken, the step runs to the unit's end. */
	CpuState fallen{};
	cpu = fallen;
	step = unpack(v2::enter(cpu, *fixture.tlb, fixture.context, code, 5, true));
	require(step.retired == 5 && cpu.pc == unit_pc + 20);
	/* A back-edge to the unit's first word: L: add x0; cbnz x3, L; add x2. */
	const std::array<std::uint32_t, 3> words{add_x0_one, 0xb5ff'ffe3U,
						 add_x2_one};
	UnitBuilder head{unit_pc, 3};
	v2::lower_unit(head, words);
	const auto *looped = install_lowered(fixture, head);
	cpu = taken;
	step = unpack(v2::enter(cpu, *fixture.tlb, fixture.context, looped, 3, true));
	require(step.event == Event::continued && step.retired == 2);
	require(cpu.pc == unit_pc && cpu.registers[0] == 1);
}

/* One call from translated code into the host, the way a later step's slow
 * paths will make it: the frame record at x29 chains the host's frames. */
struct Walk final {
	std::array<void *, 8> frames{};
	int count{};
};

Walk captured_walk;

extern "C" [[gnu::noinline]] void uml_v2_test_probe()
{
	captured_walk.count = ::backtrace(captured_walk.frames.data(),
					  static_cast<int>(captured_walk.frames.size()));
}

[[nodiscard]] bool inside(const void *address, const void *begin,
			  std::size_t bytes)
{
	const auto value = reinterpret_cast<std::uintptr_t>(address);
	const auto start = reinterpret_cast<std::uintptr_t>(begin);
	return value >= start && value < start + bytes;
}

void a_host_unwinder_walks_through_a_unit_by_its_frame_record()
{
	Fixture fixture;
	UnitBuilder unit{unit_pc, 3};
	unit.emit(nop);
	unit.load_constant(v2::scratch0,
			   reinterpret_cast<std::uintptr_t>(&uml_v2_test_probe));
	unit.emit(0xd63f'0000U | (v2::scratch0 << 5U)); // blr x26
	unit.exit(ExitKind::end, 2, 0x4f40'0000);
	const auto *code = fixture.install(unit);
	CpuState cpu{};
	captured_walk = {};
	require(fixture.run(code, cpu).event == Event::continued);
	/* [0] is the probe's own return, [1] the unit's call, [2] the caller of
	 * the trampoline, then its callers up to main. */
	require(captured_walk.count >= 5);
	require(inside(captured_walk.frames[1], code, 4096));
	Dl_info caller{};
	require(::dladdr(captured_walk.frames[2], &caller) != 0 &&
		caller.dli_saddr == reinterpret_cast<void *>(&uml_v2_test_enter));
	Dl_info main_info{};
	require(::dladdr(captured_walk.frames[captured_walk.count - 1],
			 &main_info) != 0);
}

/* A host signal that arrives while a unit runs sees the same frame: the
 * interrupted x29 chains to the caller of the trampoline. */
struct SignalWalk final {
	std::atomic<bool> seen{false};
	std::uintptr_t pc{};
	std::uintptr_t return_address{};
	std::uintptr_t second_return_address{};
};

SignalWalk signal_walk;
std::atomic<int> spin_flag{0};
/* The unit's code, [begin, end): a signal samples the frame only at a PC in
 * it. One that arrives before the unit started, or after it left, finds the
 * test's own frames and is left for the sender to send again. */
std::atomic<std::uintptr_t> unit_begin{0};
std::atomic<std::uintptr_t> unit_end{0};

void on_signal(int, siginfo_t *, void *context)
{
	auto *state = &static_cast<ucontext_t *>(context)->uc_mcontext->__ss;
	const std::uintptr_t pc = __darwin_arm_thread_state64_get_pc(*state);
	if (pc < unit_begin.load() || pc >= unit_end.load())
		return;
	signal_walk.pc = pc;
	const auto *frame =
		reinterpret_cast<const std::uintptr_t *>(
			__darwin_arm_thread_state64_get_fp(*state));
	signal_walk.return_address = frame[1];
	const auto *outer = reinterpret_cast<const std::uintptr_t *>(frame[0]);
	signal_walk.second_return_address = outer[1];
	signal_walk.seen.store(true);
	spin_flag.store(1);
}

void a_signal_inside_a_unit_sees_the_frame_record()
{
	Fixture fixture;
	/* load the flag's address, then spin until a handler sets it. */
	UnitBuilder unit{unit_pc, 3};
	unit.load_constant(v2::scratch0,
			   reinterpret_cast<std::uintptr_t>(&spin_flag));
	unit.emit(0xb940'0340U | v2::scratch1);  // ldr w27, [x26]
	unit.emit(0x34ff'ffe0U | v2::scratch1);  // cbz w27, back to the ldr
	unit.emit(nop);
	unit.exit(ExitKind::end, 2, 0x4f50'0000);
	const auto *code = fixture.install(unit);
	unit_begin.store(reinterpret_cast<std::uintptr_t>(code));
	unit_end.store(reinterpret_cast<std::uintptr_t>(code) +
		       unit.words().size() * sizeof(std::uint32_t));

	struct sigaction action{};
	action.sa_sigaction = on_signal;
	action.sa_flags = SA_SIGINFO;
	sigemptyset(&action.sa_mask);
	struct sigaction previous{};
	require(::sigaction(SIGUSR1, &action, &previous) == 0);
	spin_flag.store(0);
	signal_walk.seen.store(false);
	signal_walk.pc = signal_walk.return_address = signal_walk.second_return_address = 0;
	const auto target = ::pthread_self();
	/* A delivery outside the unit is ignored: this one arrives, to this
	 * thread, before the unit runs. */
	require(::pthread_kill(target, SIGUSR1) == 0);
	require(!signal_walk.seen.load());
	std::thread sender{[target] {
		for (unsigned attempt = 0; attempt < 500 && !signal_walk.seen.load();
		     ++attempt) {
			::usleep(10'000);
			if (!signal_walk.seen.load())
				::pthread_kill(target, SIGUSR1);
		}
		spin_flag.store(1); /* never leaves the unit spinning */
	}};
	CpuState cpu{};
	const auto outcome = fixture.run(code, cpu);
	sender.join();
	require(::sigaction(SIGUSR1, &previous, nullptr) == 0);
	unit_begin.store(0);
	unit_end.store(0);
	require(signal_walk.seen.load());
	require(outcome.event == Event::continued);
	require(inside(reinterpret_cast<const void *>(signal_walk.pc), code, 4096));
	Dl_info caller{};
	require(::dladdr(reinterpret_cast<void *>(signal_walk.return_address),
			 &caller) != 0 &&
		caller.dli_saddr == reinterpret_cast<void *>(&uml_v2_test_enter));
	/* The record behind it is the test's own frame. */
	require(signal_walk.second_return_address != 0);
}

/* A unit of any slab leaves through its own slab's thunk copy: every branch
 * it makes out of itself lands in that copy, and runs. */
void a_unit_in_a_later_slab_exits_through_its_own_thunk()
{
	constexpr std::size_t slab = 16 * 1024;
	Fixture fixture{4 * slab, slab};
	const auto thunk_bytes = v2::thunk_words().size_bytes();
	std::set<const void *> thunks;
	for (unsigned made = 0; made < 2000; ++made) {
		UnitBuilder unit{unit_pc, 64};
		for (unsigned index = 0; index < 63; ++index)
			unit.emit(add_x0_one);
		unit.exit(ExitKind::system_call, 63);
		unit.finish();
		require(unit.ok());
		const auto place = fixture.arena.placement(unit.words().size_bytes());
		if (!place)
			break;
		const auto installed =
			v2::install(fixture.arena, unit.words(), unit.fixups());
		require(installed.status == v2::InstallStatus::installed &&
			installed.code == place.code);
		thunks.insert(place.thunk);
		unsigned external = 0;
		for (const auto &fixup : unit.fixups().fixups()) {
			if (!fixup.external || fixup.kind != v2::FixupKind::branch26)
				continue;
			++external;
			const auto word = unit.words()[fixup.word];
			const auto displacement =
				(static_cast<std::int64_t>(word & 0x03ff'ffffU) << 38 >> 38) *
				4;
			const auto landing =
				reinterpret_cast<std::uintptr_t>(installed.code) +
				4U * fixup.word + displacement;
			const auto start = reinterpret_cast<std::uintptr_t>(place.thunk);
			require(landing >= start && landing < start + thunk_bytes);
		}
		require(external != 0);
		CpuState cpu{};
		const auto outcome = fixture.run(installed.code, cpu);
		require(outcome.event == Event::system_call && outcome.retired == 64);
		require(cpu.pc == unit_pc + 64 * 4 && cpu.registers[0] == 63);
	}
	require(thunks.size() >= 3);
}

/* A unit whose own displacement does not reach is refused, and the arena is
 * as it was; so is any unit where the arena has no thunk copies. */
void a_unit_that_does_not_reach_is_refused_and_stores_nothing()
{
	Fixture fixture;
	const auto before = fixture.arena.placement(16);
	std::vector<std::uint32_t> words(9000, nop);
	v2::FixupTable fixups;
	words[0] = 0x3600'0000U; /* tbz x0, #0, far */
	require(fixups.add({.word = 0, .kind = v2::FixupKind::test14,
			    .external = false, .target = 8999}));
	const auto installed = v2::install(fixture.arena, words, fixups);
	require(installed.status == v2::InstallStatus::out_of_reach &&
		installed.code == nullptr);
	require(words[0] == 0x3600'0000U);
	require(fixture.arena.placement(16).code == before.code);

	ExecutableArena bare{64 * 1024};
	require(bare.valid());
	UnitBuilder unit{unit_pc, 1};
	unit.emit(nop);
	unit.exit(ExitKind::end, 0, 0);
	unit.finish();
	const auto refused =
		v2::install(bare, unit.words(), unit.fixups());
	require(refused.status == v2::InstallStatus::out_of_reach);
}

/* The memory slow path (v2_memory.cpp, v2_trampolines.S): the bridge a stub
 * calls the refill through, and the terminal exit a refill that refuses leaves
 * by. Units here are hand-built with the entries of the context replaced, so
 * that what the bridge restores is the bridge's. */

/* One site per access, recorded as the executor records it. */
void record_sites(v2::RuntimeContext &context, const UnitBuilder &unit,
		  const void *code)
{
	require(context.sites.reserve_more(unit.sites().size()));
	const auto base = reinterpret_cast<std::uint64_t>(code);
	for (const auto &record : unit.sites()) {
		v2::MemSite site;
		site.pc = unit.pc() + 4U * record.index;
		site.refund = static_cast<std::uint32_t>(unit.length()) - record.index;
		site.instruction = record.instruction;
		site.stub = base + 4U * record.stub_word;
		site.resume = base + 4U * record.resume_word;
		site.helper = record.helper;
		site.write = record.write;
		site.span = record.span;
		site.sp_base = record.sp_base;
		context.sites.add(site);
	}
}

/* Lowers the guest word `access` as instruction `index` of `unit`. */
void lower_access(UnitBuilder &unit, std::uint32_t access, std::uint32_t index)
{
	const auto form = v2::decode_memory(access);
	require(form.has_value());
	v2::lower_memory(unit, access, *form, index);
}

struct RefillSeen final {
	unsigned calls{};
	std::uint64_t stub{};
	std::uint64_t address{};
	std::uint64_t guest_sp{};
	std::uint64_t fpcr{};
	std::uint64_t fpsr{};
};

RefillSeen refill_seen;
/* The host page the stub's refill serves the guest page of its access with. */
std::uintptr_t refill_host_page = 0;

[[nodiscard]] v2::RefillResult serve(v2::RuntimeContext *context,
				     std::uint64_t stub, std::uint64_t address,
				     std::uint64_t guest_sp)
{
	++refill_seen.calls;
	refill_seen.stub = stub;
	refill_seen.address = address;
	refill_seen.guest_sp = guest_sp;
	asm volatile("mrs %0, fpcr" : "=r"(refill_seen.fpcr));
	asm volatile("mrs %0, fpsr" : "=r"(refill_seen.fpsr));
	const auto *site = context->sites.find(stub);
	require(site != nullptr);
	/* The host's address of the access, as a delta from the guest's. */
	return {site->resume,
		refill_host_page + (address & 0xfffU) - address};
}

/* A refill that leaves nothing of the caller's alone that the C++ ABI lets it
 * take: the caller-saved registers, every vector register in full, the flags
 * and the FP environment. */
v2::RefillResult clobbering_refill(v2::RuntimeContext *context,
				   uml::memory::Tlb *, std::uint64_t stub,
				   std::uint64_t address,
				   std::uint64_t guest_sp) noexcept
{
	const auto result = serve(context, stub, address, guest_sp);
	asm volatile(
		"movz x9, #0x0300, lsl #16\n"
		"msr fpcr, x9\n"
		"movz x9, #0x9f\n"
		"movk x9, #0x8000, lsl #16\n"
		"msr fpsr, x9\n"
		"mov x9, #0\n"
		"cmp x9, #1\n"
		"movi v0.2d, #0xffffffffffffffff\n"
		"movi v1.2d, #0xffffffffffffffff\n"
		"movi v2.2d, #0xffffffffffffffff\n"
		"movi v3.2d, #0xffffffffffffffff\n"
		"movi v4.2d, #0xffffffffffffffff\n"
		"movi v5.2d, #0xffffffffffffffff\n"
		"movi v6.2d, #0xffffffffffffffff\n"
		"movi v7.2d, #0xffffffffffffffff\n"
		"movi v8.2d, #0xffffffffffffffff\n"
		"movi v9.2d, #0xffffffffffffffff\n"
		"movi v10.2d, #0xffffffffffffffff\n"
		"movi v11.2d, #0xffffffffffffffff\n"
		"movi v12.2d, #0xffffffffffffffff\n"
		"movi v13.2d, #0xffffffffffffffff\n"
		"movi v14.2d, #0xffffffffffffffff\n"
		"movi v15.2d, #0xffffffffffffffff\n"
		"movi v16.2d, #0xffffffffffffffff\n"
		"movi v17.2d, #0xffffffffffffffff\n"
		"movi v18.2d, #0xffffffffffffffff\n"
		"movi v19.2d, #0xffffffffffffffff\n"
		"movi v20.2d, #0xffffffffffffffff\n"
		"movi v21.2d, #0xffffffffffffffff\n"
		"movi v22.2d, #0xffffffffffffffff\n"
		"movi v23.2d, #0xffffffffffffffff\n"
		"movi v24.2d, #0xffffffffffffffff\n"
		"movi v25.2d, #0xffffffffffffffff\n"
		"movi v26.2d, #0xffffffffffffffff\n"
		"movi v27.2d, #0xffffffffffffffff\n"
		"movi v28.2d, #0xffffffffffffffff\n"
		"movi v29.2d, #0xffffffffffffffff\n"
		"movi v30.2d, #0xffffffffffffffff\n"
		"movi v31.2d, #0xffffffffffffffff\n"
		"movz x0, #0xd000\n"
		"movz x1, #0xd001\n"
		"movz x2, #0xd002\n"
		"movz x3, #0xd003\n"
		"movz x4, #0xd004\n"
		"movz x5, #0xd005\n"
		"movz x6, #0xd006\n"
		"movz x7, #0xd007\n"
		"movz x8, #0xd008\n"
		"movz x9, #0xd009\n"
		"movz x10, #0xd00a\n"
		"movz x11, #0xd00b\n"
		"movz x12, #0xd00c\n"
		"movz x13, #0xd00d\n"
		"movz x14, #0xd00e\n"
		"movz x15, #0xd00f\n"
		"movz x16, #0xd010\n"
		"movz x17, #0xd011\n"
		::: "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17", "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10", "v11", "v12", "v13", "v14", "v15", "v16", "v17", "v18", "v19", "v20", "v21", "v22", "v23", "v24", "v25", "v26", "v27", "v28", "v29", "v30", "v31", "cc", "memory");
	return result;
}

v2::RefillResult plain_refill(v2::RuntimeContext *context,
			      uml::memory::Tlb *, std::uint64_t stub,
			      std::uint64_t address,
			      std::uint64_t guest_sp) noexcept
{
	return serve(context, stub, address, guest_sp);
}

[[nodiscard]] constexpr std::uint32_t dup_2d(unsigned rd, unsigned rn)
{
	return 0x4e08'0c00U | (rn << 5U) | rd;
}

[[nodiscard]] constexpr std::uint32_t stp_q(unsigned rt, unsigned rt2,
					    unsigned rn, unsigned offset)
{
	return 0xad00'0000U | (((offset / 16U) & 0x7fU) << 15U) | (rt2 << 10U) |
	       (rn << 5U) | rt;
}

constexpr std::uint32_t msr_fpcr_x26 = 0xd51b'441aU;
constexpr std::uint32_t msr_fpsr_x26 = 0xd51b'443aU;

[[nodiscard]] constexpr std::uint32_t mrs_fpcr(unsigned rt)
{
	return 0xd53b'4400U | rt;
}

[[nodiscard]] constexpr std::uint32_t mrs_fpsr(unsigned rt)
{
	return 0xd53b'4420U | rt;
}

[[nodiscard]] std::uint64_t q_pattern(unsigned index)
{
	return 0x0123'4567'89ab'cdefULL * (index + 1U) + index;
}

/* Runs the unit and returns to the caller with the callee-saved low halves of
 * v8-v15 as the caller had them: a unit that seeds the vector registers
 * overwrites them, and the compiler saves what an asm statement clobbers. */
[[gnu::noinline]] Outcome run_keeping_d8_to_d15(Fixture &fixture,
						const void *code, CpuState &cpu)
{
	const auto outcome = fixture.run(code, cpu);
	asm volatile("" ::: "v8", "v9", "v10", "v11", "v12", "v13", "v14", "v15");
	return outcome;
}

/* A unit that holds the guest's vectors in q0-q31 has set the caller's
 * v8-v15 to the guest's and its own, and every kind of exit gives the caller
 * its d8-d15 back and the guest's vector file back to CpuState. */
void a_unit_holding_the_guest_vectors_returns_the_callers_d8_to_d15()
{
	for (const auto kind : {ExitKind::end, ExitKind::system_call}) {
		Fixture fixture;
		fixture.context.flags = UML_V2_FLAG_VECTORS;
		UnitBuilder unit{unit_pc, 1};
		/* The unit writes its own pattern over v8-v15. */
		for (unsigned index = 8; index < 16; ++index) {
			unit.load_constant(v2::scratch0, q_pattern(index));
			unit.emit(dup_2d(index, v2::scratch0));
		}
		if (kind == ExitKind::end)
			unit.exit(kind, 0, unit_pc + 4);
		else
			unit.exit(kind, 0);
		const auto *code = fixture.install(unit);

		CpuState cpu = distinct_state();
		for (unsigned index = 0; index < 32; ++index) {
			const std::uint64_t half = 0xa5a5'0000'0000'0000ULL | index;
			std::memcpy(cpu.vectors[index].bytes.data(), &half, sizeof(half));
			std::memcpy(cpu.vectors[index].bytes.data() + 8, &half,
				    sizeof(half));
		}
		constexpr std::array<std::uint64_t, 8> sentinels{
			0x5eed'0008'0000'0008ULL, 0x5eed'0009'0000'0009ULL,
			0x5eed'000a'0000'000aULL, 0x5eed'000b'0000'000bULL,
			0x5eed'000c'0000'000cULL, 0x5eed'000d'0000'000dULL,
			0x5eed'000e'0000'000eULL, 0x5eed'000f'0000'000fULL};
		std::array<std::uint64_t, 8> seen{};
		const auto outcome = unpack(uml_v2_test_enter_between_d8_to_d15(
			&cpu, fixture.tlb.get(), code, v2::dispatch_budget,
			v2::dispatch_budget, &fixture.context, sentinels.data(),
			seen.data()));
		require(outcome.event == (kind == ExitKind::end ? Event::continued
								: Event::system_call));
		/* The caller's d8-d15 are back, each one's own. */
		for (unsigned index = 0; index < 8; ++index)
			require(seen[index] == sentinels[index]);
		/* The guest's file went back to CpuState with the unit's pattern in
		 * v8-v15 and the guest's own in the others. */
		for (unsigned index = 0; index < 32; ++index) {
			std::uint64_t low = 0;
			std::memcpy(&low, cpu.vectors[index].bytes.data(), sizeof(low));
			require(low == (index >= 8 && index < 16
						? q_pattern(index)
						: (0xa5a5'0000'0000'0000ULL | index)));
		}
	}
}

/* The refill may use every caller-saved register, every vector register and
 * the flags and the FP environment, and the unit goes on with its own. */
void the_bridge_keeps_what_the_refill_may_not_change()
{
	for (const bool host_pair : {false, true}) {
		Fixture fixture;
		alignas(4096) static std::array<std::uint64_t, 512> host_page{};
		alignas(16) static std::array<std::uint64_t, 68> dump{};
		host_page = {};
		host_page[1] = 0x0f0f'1e1e'2d2d'3c3cULL;
		refill_host_page = reinterpret_cast<std::uintptr_t>(host_page.data());
		refill_seen = {};
		fixture.context.entries.refill = &clobbering_refill;

		constexpr std::uint64_t guest_fpcr = 0x0100'0000U;
		constexpr std::uint64_t guest_fpsr = 0x0000'0003U;
		UnitBuilder unit{unit_pc, 2};
		/* Instruction 0 sets the vector registers and the FP environment. */
		for (unsigned index = 0; index < 32; ++index) {
			unit.load_constant(v2::scratch0, q_pattern(index));
			unit.emit(dup_2d(index, v2::scratch0));
		}
		unit.load_constant(v2::scratch0, guest_fpcr);
		unit.emit(msr_fpcr_x26);
		unit.load_constant(v2::scratch0, guest_fpsr);
		unit.emit(msr_fpsr_x26);
		/* Instruction 1: ldr x0, [x1], which misses. */
		lower_access(unit, 0xf940'0020U, 1);
		for (unsigned pair = 0; pair < 16; ++pair)
			unit.emit(stp_q(2 * pair, 2 * pair + 1, 2, 32 * pair));
		/* x16 and x17 as the refill left them to the unit, before the
		 * reads of the FP environment reuse them. */
		unit.emit(0xf900'0000U | (66U << 10U) | (2U << 5U) | 16U);
		unit.emit(0xf900'0000U | (67U << 10U) | (2U << 5U) | 17U);
		unit.emit(mrs_fpcr(16));
		unit.emit(mrs_fpsr(17));
		unit.emit(0xf900'0000U | (64U << 10U) | (2U << 5U) | 16U);
		unit.emit(0xf900'0000U | (65U << 10U) | (2U << 5U) | 17U);
		unit.exit(ExitKind::end, 1, unit_pc + 8);
		const auto *code = fixture.install(unit);
		record_sites(fixture.context, unit, code);

		CpuState cpu = distinct_state();
		cpu.registers[1] = 0x6000'0000'0000ULL + 8;
		cpu.registers[2] = reinterpret_cast<std::uintptr_t>(dump.data());
		cpu.nzcv = 0x6000'0000U;
		cpu.sp = 0x7fff'0000'1230ULL;
		const auto before = cpu;
		/* The host pair the bridge installs when the guest's environment is
		 * live in the host (CpuState::gadget_fp_active). */
		cpu.gadget_fp_active = host_pair;
		cpu.gadget_host_fpcr = 0x00c0'0000U;
		cpu.gadget_host_fpsr = 0x0000'0010U;
		std::uint64_t saved_fpcr = 0;
		asm volatile("mrs %0, fpcr" : "=r"(saved_fpcr));
		const auto outcome = run_keeping_d8_to_d15(fixture, code, cpu);
		asm volatile("msr fpcr, %0" ::"r"(saved_fpcr));
		require(outcome.event == Event::continued);
		/* Both instructions retired, the access through the refill. */
		require(outcome.retired == 2);
		require(refill_seen.calls == 1);
		require(refill_seen.address == before.registers[1]);
		require(refill_seen.guest_sp == before.sp);
		require(cpu.registers[0] == host_page[1]);
		for (unsigned index = 3; index < 16; ++index)
			require(cpu.registers[index] == before.registers[index]);
		require(cpu.registers[17] == guest_fpsr);
		/* The refill clobbered x16 and x17: the unit has its own back. */
		require(dump[66] == before.registers[16]);
		require(dump[67] == before.registers[17]);
		require(cpu.registers[30] == before.registers[30]);
		require(cpu.nzcv == before.nzcv);
		for (unsigned index = 0; index < 32; ++index)
			require(dump[2 * index] == q_pattern(index) &&
				dump[2 * index + 1] == q_pattern(index));
		/* The guest's own environment is what the unit sees after. */
		require(dump[64] == guest_fpcr && dump[65] == guest_fpsr);
		/* The refill saw the host pair when it was installed, and the
		 * guest's own environment when it was not. */
		require(refill_seen.fpcr == (host_pair ? 0x00c0'0000U : guest_fpcr));
		require(refill_seen.fpsr == (host_pair ? 0x10U : guest_fpsr));
	}
}

/* A site table holds at most its capacity: what would take it beyond is
 * refused with nothing added, and clearing it makes the room again. */
void a_site_table_refuses_what_would_pass_its_capacity()
{
	v2::SiteTable table{4};
	require(table.capacity() == 4);
	require(table.reserve_more(3));
	for (std::uint64_t index = 0; index < 3; ++index) {
		v2::MemSite site;
		site.stub = 0x1000 + 16 * index;
		table.add(site);
	}
	require(table.size() == 3);
	require(!table.reserve_more(2));
	require(table.size() == 3);
	require(table.reserve_more(1));
	table.clear();
	require(table.size() == 0);
	require(table.reserve_more(4));
	require(!table.reserve_more(5));
	/* An arena's capacity is one record to 48 bytes, and a unit's worth at
	 * the least. */
	require(v2::site_capacity(16 * 1024) == 341);
	require(v2::site_capacity(1024) == v2::maximum_unit_instructions);
}

/* A hit never calls the refill; a miss calls it once and the unit goes on at
 * its label with the host's address. */
void a_hit_skips_the_refill_and_a_miss_calls_it_once()
{
	Fixture fixture;
	alignas(4096) static std::array<std::uint64_t, 512> host_page{};
	host_page = {};
	host_page[3] = 0x1234'5678'9abc'def0ULL;
	refill_host_page = reinterpret_cast<std::uintptr_t>(host_page.data());
	refill_seen = {};
	fixture.context.entries.refill = &plain_refill;
	UnitBuilder unit{unit_pc, 3};
	/* ldr x0, [x1, #24]; str x2, [x1, #32]; ldr x3, [x1, #24] */
	lower_access(unit, 0xf940'0c20U, 0);
	lower_access(unit, 0xf900'1022U, 1);
	lower_access(unit, 0xf940'0c23U, 2);
	unit.exit(ExitKind::end, 2, unit_pc + 12);
	const auto *code = fixture.install(unit);
	record_sites(fixture.context, unit, code);

	constexpr std::uint64_t guest_page = 0x6000'0000'1000ULL;
	CpuState cpu = distinct_state();
	cpu.registers[1] = guest_page;
	cpu.registers[2] = 0xfeed'f00dULL;
	/* The first read misses (the TLB is empty), and the unit goes on. */
	auto outcome = fixture.run(code, cpu);
	require(outcome.event == Event::continued && outcome.retired == 3);
	require(refill_seen.calls == 1 + 1 + 1);
	/* Fill the entry the way a translation does, for reads and writes. */
	auto &entry = fixture.tlb->entries[uml::memory::tlb_index(guest_page)];
	entry.read_page = guest_page >> 12;
	entry.read_data_minus_address = refill_host_page - guest_page;
	entry.write_page = guest_page >> 12;
	entry.write_data_minus_address = refill_host_page - guest_page;
	refill_seen = {};
	cpu = distinct_state();
	cpu.registers[1] = guest_page;
	cpu.registers[2] = 0xfeed'f00dULL;
	outcome = fixture.run(code, cpu);
	require(outcome.event == Event::continued && outcome.retired == 3);
	require(refill_seen.calls == 0);
	require(cpu.registers[0] == host_page[3] && cpu.registers[3] == host_page[3]);
	require(host_page[4] == 0xfeed'f00dULL);
	/* An entry that keys another page is a miss. */
	entry.read_page = (guest_page >> 12) + 1;
	entry.write_page = (guest_page >> 12) + 1;
	cpu = distinct_state();
	cpu.registers[1] = guest_page;
	outcome = fixture.run(code, cpu);
	require(outcome.event == Event::continued && outcome.retired == 3);
	require(refill_seen.calls == 3);
}

struct TerminalSeen final {
	unsigned calls{};
	std::uint64_t pc{};
	std::uint32_t instruction{};
	std::uint32_t refund{};
	v2::Helper helper{};
	bool write{};
	std::uint8_t span{};
	std::uint64_t sp{};
};

TerminalSeen terminal_seen;
Event terminal_event = Event::memory_fault;
std::size_t terminal_retired = 0;

v2::RefillResult refusing_refill(v2::RuntimeContext *context,
				 uml::memory::Tlb *, std::uint64_t stub,
				 std::uint64_t, std::uint64_t) noexcept
{
	return {0, reinterpret_cast<std::uint64_t>(context->sites.find(stub))};
}

std::uint64_t recording_terminal(CpuState *cpu, uml::memory::Tlb *,
				 const v2::MemSite *site,
				 v2::RuntimeContext *) noexcept
{
	++terminal_seen.calls;
	terminal_seen.pc = cpu->pc;
	terminal_seen.instruction = site->instruction;
	terminal_seen.refund = site->refund;
	terminal_seen.helper = site->helper;
	terminal_seen.write = site->write;
	terminal_seen.span = site->span;
	terminal_seen.sp = cpu->sp;
	/* A helper that completed its instruction moves the PC on. */
	if (terminal_event == Event::continued)
		cpu->pc += 4;
	return arm64::pack_jit_result(terminal_event, terminal_retired);
}

/* The terminal exit stores the state with the instruction's PC and runs the
 * helper; the unit's instructions before it retired, the helper's own count
 * is added, and nothing after it runs. */
void the_terminal_exit_reports_the_instruction_and_its_count()
{
	struct Row final {
		Event event;
		std::size_t helper_retired;
	};
	for (const auto row :
	     {Row{Event::memory_fault, 0}, Row{Event::continued, 1},
	      Row{Event::system_call, 1}}) {
		for (const std::uint32_t index : {0U, 2U, 4U}) {
			Fixture fixture;
			fixture.context.entries.refill = &refusing_refill;
			fixture.context.entries.terminal = &recording_terminal;
			terminal_seen = {};
			terminal_event = row.event;
			terminal_retired = row.helper_retired;
			constexpr std::uint32_t length = 5;
			UnitBuilder unit{unit_pc, length};
			for (std::uint32_t before = 0; before < index; ++before)
				unit.emit(add_x0_one);
			/* stp x2, x3, [x1] */
			lower_access(unit, 0xa900'0c22U, index);
			for (std::uint32_t after = index + 1; after < length; ++after)
				unit.emit(add_x0_one);
			unit.exit(ExitKind::end, length - 1, unit_pc + 4U * length);
			const auto *code = fixture.install(unit);
			record_sites(fixture.context, unit, code);
			CpuState cpu = distinct_state();
			cpu.registers[0] = 0;
			const auto outcome = fixture.run(code, cpu);
			require(terminal_seen.calls == 1);
			require(outcome.event == row.event);
			require(outcome.retired == index + row.helper_retired);
			require(terminal_seen.pc == unit_pc + 4U * index);
			require(terminal_seen.instruction == 0xa900'0c22U);
			require(terminal_seen.refund == length - index);
			require(terminal_seen.helper == v2::Helper::pair);
			require(terminal_seen.write && terminal_seen.span == 16);
			require(terminal_seen.sp == cpu.sp);
			/* The adds before the instruction ran, those after did not. */
			require(cpu.registers[0] == index);
			require(cpu.pc == unit_pc + 4U * index +
						  (row.event == Event::continued ? 4U : 0U));
		}
	}
}

/* With top-byte-ignore the unit untags the address of every base before it
 * probes: the refill is asked for the untagged address, and the entry it
 * fills serves the next tagged access, whatever the tag. */
void top_byte_ignore_probes_the_untagged_address()
{
	struct Row final {
		std::uint32_t word;
		std::uint64_t offset;
		bool loads;
	};
	constexpr std::uint64_t tag = 0xab00'0000'0000'0000ULL;
	constexpr std::uint64_t guest_page = 0x6000'0000'1000ULL;
	constexpr std::uint64_t address = guest_page + 0x40;
	for (const auto &row : {
		     Row{0xf940'0020U, 0, true},    // ldr x0, [x1]
		     Row{0xf940'0820U, 16, true},   // ldr x0, [x1, #16]
		     Row{0xf863'6820U, 0x20, true}, // ldr x0, [x1, x3]
		     Row{0xf863'4820U, 0x20, true}, // ldr x0, [x1, w3, uxtw]
		     Row{0xf940'03e0U, 0, true},    // ldr x0, [sp]
		     Row{0xf940'07e0U, 8, true},    // ldr x0, [sp, #8]
		     Row{0xa940'1020U, 0, true},    // ldp x0, x4, [x1]
		     Row{0xf840'8c20U, 8, true},    // ldr x0, [x1, #8]!
		     Row{0xf800'8422U, 0, false},   // str x2, [x1], #8
	     }) {
		Fixture fixture;
		alignas(4096) static std::array<std::uint64_t, 512> host_page{};
		for (std::size_t index = 0; index < host_page.size(); ++index)
			host_page[index] = 0x1000U + index;
		refill_host_page = reinterpret_cast<std::uintptr_t>(host_page.data());
		fixture.context.entries.refill = &plain_refill;
		UnitBuilder unit{unit_pc, 1, true};
		lower_access(unit, row.word, 0);
		unit.exit(ExitKind::end, 0, unit_pc + 4);
		const auto *code = fixture.install(unit);
		record_sites(fixture.context, unit, code);
		auto &entry = fixture.tlb->entries[uml::memory::tlb_index(guest_page)];

		for (const bool filled : {false, true}) {
			if (filled) {
				entry.read_page = guest_page >> 12;
				entry.read_data_minus_address = refill_host_page - guest_page;
				entry.write_page = guest_page >> 12;
				entry.write_data_minus_address = refill_host_page - guest_page;
			}
			refill_seen = {};
			CpuState cpu = distinct_state();
			cpu.registers[1] = tag | address;
			cpu.registers[2] = 0xfeed'f00dULL;
			cpu.registers[3] = 0x20;
			cpu.sp = tag | address;
			const auto before = cpu;
			require(fixture.run(code, cpu).event == Event::continued);
			/* A miss is asked for the untagged address, once; a hit asks
			 * for nothing. */
			require(refill_seen.calls == (filled ? 0U : 1U));
			if (!filled)
				require(refill_seen.address == address + row.offset);
			if (row.loads) {
				require(cpu.registers[0] ==
					0x1000U + (0x40U + row.offset) / 8U);
			} else {
				require(host_page[0x40 / 8] == 0xfeed'f00dULL);
			}
			/* A written-back base keeps its tag. */
			if (row.word == 0xf840'8c20U || row.word == 0xf800'8422U)
				require(cpu.registers[1] == before.registers[1] + 8U);
		}
	}
}

/* The AOT step enters a unit past its charge: a memory unit retires what it
 * runs, through a refill, and a terminal exit retires the instructions
 * before it and the helper's own. */
void a_step_through_a_memory_unit_retires_what_it_runs()
{
	alignas(4096) static std::array<std::uint64_t, 512> host_page{};
	host_page = {};
	host_page[2] = 0x0bad'cafe'0bad'cafeULL;
	refill_host_page = reinterpret_cast<std::uintptr_t>(host_page.data());
	constexpr std::uint64_t guest_page = 0x6000'0000'1000ULL;
	for (const bool refuses : {false, true}) {
		Fixture fixture;
		refill_seen = {};
		terminal_seen = {};
		terminal_event = Event::memory_fault;
		terminal_retired = 0;
		fixture.context.entries.refill = refuses ? &refusing_refill : &plain_refill;
		fixture.context.entries.terminal = &recording_terminal;
		constexpr std::uint32_t length = 4;
		UnitBuilder unit{unit_pc, length};
		unit.emit(add_x0_one);
		lower_access(unit, 0xf940'0820U, 1);  // ldr x0, [x1, #16]
		unit.emit(add_x0_one);
		unit.emit(add_x0_one);
		unit.exit(ExitKind::end, 3, unit_pc + 16);
		const auto *code = fixture.install(unit);
		record_sites(fixture.context, unit, code);
		CpuState cpu{};
		cpu.registers[0] = 100;
		cpu.registers[1] = guest_page;
		const auto outcome =
			unpack(v2::enter(cpu, *fixture.tlb, fixture.context, code, length, true));
		if (refuses) {
			require(outcome.event == Event::memory_fault);
			require(outcome.retired == 1 && terminal_seen.calls == 1);
			require(cpu.pc == unit_pc + 4 && cpu.registers[0] == 101);
		} else {
			require(outcome.event == Event::continued);
			require(outcome.retired == length && refill_seen.calls == 1);
			/* add, the load that replaced x0, then two adds. */
			require(cpu.registers[0] == 0x0bad'cafe'0bad'cafeULL + 2);
			require(cpu.pc == unit_pc + 16);
		}
	}
}

/* A misaligned SP leaves for the stub before the access even when the TLB
 * holds the page: the check is the unit's own, and the stub's refill, which
 * sees the SP, leaves for the terminal exit. */
void a_misaligned_sp_leaves_through_the_check_when_the_page_is_cached()
{
	Fixture fixture;
	alignas(4096) static std::array<std::uint64_t, 512> host_page{};
	host_page = {};
	refill_host_page = reinterpret_cast<std::uintptr_t>(host_page.data());
	terminal_seen = {};
	terminal_event = Event::memory_fault;
	terminal_retired = 0;
	/* The context's own refill: it leaves a misaligned SP for the terminal
	 * exit and is never reached by an access that finds its entry. */
	fixture.context.entries.terminal = &recording_terminal;
	constexpr std::uint64_t guest_page = 0x6000'0000'1000ULL;
	auto &entry = fixture.tlb->entries[uml::memory::tlb_index(guest_page)];
	entry.read_page = guest_page >> 12;
	entry.read_data_minus_address = refill_host_page - guest_page;
	entry.write_page = guest_page >> 12;
	entry.write_data_minus_address = refill_host_page - guest_page;
	/* ldr x0, [sp, #8] and str x2, [sp] */
	for (const std::uint32_t access : {0xf940'07e0U, 0xf900'03e2U}) {
		UnitBuilder unit{unit_pc, 1};
		lower_access(unit, access, 0);
		unit.exit(ExitKind::end, 0, unit_pc + 4);
		const auto *code = fixture.install(unit);
		record_sites(fixture.context, unit, code);
		terminal_seen = {};
		CpuState cpu = distinct_state();
		cpu.registers[0] = 0x7777;
		cpu.sp = guest_page + 0x808;
		const auto outcome = fixture.run(code, cpu);
		require(outcome.event == Event::memory_fault && outcome.retired == 0);
		/* The terminal exit ran with the instruction. */
		require(terminal_seen.calls == 1);
		require(terminal_seen.instruction == access && terminal_seen.sp == cpu.sp);
		require(cpu.registers[0] == 0x7777 && host_page[0x100] == 0);
		/* With SP aligned the same unit does the access. */
		cpu = distinct_state();
		cpu.sp = guest_page + 0x800;
		const auto aligned = fixture.run(code, cpu);
		require(aligned.event == Event::continued && aligned.retired == 1);
		require(terminal_seen.calls == 1 && cpu.registers[0] != 0x7777);
	}
}

/* An exclusive run resolves its write and its read translation before it
 * takes the monitor, and the two must be one host address: a page whose
 * halves of the TLB entry name different host pages (a write alias that is not
 * the read mapping) leaves through the run's mismatch exit, which runs the
 * load as the semantic instruction, with nothing of the run done. With one
 * address the same words complete. */
void an_exclusive_run_whose_tlb_halves_differ_leaves_by_its_mismatch_exit()
{
	using namespace uml::emulator::tests::a64;
	const std::vector<std::uint32_t> words{
		load_exclusive(3, false, 2, 1),
		add_sub_immediate(true, false, false, 2, 2, 1),
		store_exclusive(3, false, 4, 2, 1)};
	require(v2::unit_length(words) == 3);
	constexpr std::uint64_t guest_page = 0x6000'0000'1000ULL;
	alignas(16384) static std::array<std::uint64_t, 4096> read_page;
	alignas(16384) static std::array<std::uint64_t, 4096> write_page;
	struct Row final {
		bool different;
	};
	for (const auto row : {Row{false}, Row{true}}) {
		read_page.fill(0);
		write_page.fill(0);
		constexpr std::size_t slot = 0x40U / 8U;
		read_page[slot] = 0x1000;
		write_page[slot] = 0x2000;
		Fixture fixture;
		fixture.context.entries.terminal = &recording_terminal;
		terminal_seen = {};
		terminal_event = Event::continued;
		terminal_retired = 0;
		UnitBuilder unit{unit_pc, 3};
		v2::lower_unit(unit, words);
		require(unit.ok());
		const auto *code = fixture.install(unit);
		require(fixture.context.sites.reserve_more(unit.sites().size()));
		const auto base = reinterpret_cast<std::uint64_t>(code);
		std::size_t terminal_only_sites = 0;
		for (const auto &record : unit.sites()) {
			v2::MemSite site;
			site.pc = unit.pc() + 4U * record.index;
			site.refund = static_cast<std::uint32_t>(unit.length()) - record.index;
			site.instruction = record.instruction;
			site.stub = base + 4U * record.stub_word;
			site.resume = record.terminal_only ? 0U : base + 4U * record.resume_word;
			site.helper = record.helper;
			site.write = record.write;
			site.span = record.span;
			site.align = record.align;
			site.sp_base = record.sp_base;
			terminal_only_sites += record.terminal_only;
			fixture.context.sites.add(site);
		}
		/* The mismatch exit has a terminal-only record: no refill resumes it. */
		require(terminal_only_sites >= 1);
	auto &entry = fixture.tlb->entries[uml::memory::tlb_index(guest_page)];
		entry.read_page = guest_page >> 12;
		entry.read_data_minus_address =
			reinterpret_cast<std::uintptr_t>(read_page.data()) - guest_page;
		entry.write_page = guest_page >> 12;
		entry.write_data_minus_address =
			reinterpret_cast<std::uintptr_t>(row.different ? write_page.data()
								      : read_page.data()) -
			guest_page;
		CpuState cpu = distinct_state();
		cpu.registers[1] = guest_page + 0x40U;
		cpu.registers[2] = 0x7777;
		cpu.registers[4] = 0x8888;
		cpu.pc = unit_pc;
		const auto outcome = fixture.run(code, cpu);
		if (!row.different) {
			/* One host address: the run completed, and no exit was taken. */
			require(terminal_seen.calls == 0);
			require(outcome.event == Event::continued && outcome.retired == 3);
			require(cpu.registers[2] == 0x1001 && cpu.registers[4] == 0);
			require(read_page[slot] == 0x1001 && write_page[slot] == 0x2000);
			continue;
		}
		/* Two: the load is the semantic instruction's, nothing ran before it
		 * and neither page was touched. */
		require(terminal_seen.calls == 1);
		require(terminal_seen.helper == v2::Helper::exclusive);
		require(terminal_seen.instruction == words[0]);
		require(terminal_seen.pc == unit_pc);
		require(terminal_seen.refund == 3);
		require(outcome.event == Event::continued && outcome.retired == 0);
		require(cpu.registers[2] == 0x7777 && cpu.registers[4] == 0x8888);
		require(read_page[slot] == 0x1000 && write_page[slot] == 0x2000);
	}
}

/* A failed requirement aborts; this names the row that was running. */
const char *current_row = "";

void report_row(int)
{
	constexpr char prefix[] = "row: ";
	(void)!::write(2, prefix, sizeof(prefix) - 1);
	(void)!::write(2, current_row, std::strlen(current_row));
	(void)!::write(2, "\n", 1);
	std::signal(SIGABRT, SIG_DFL);
	std::raise(SIGABRT);
}

/* The one row to run (a substring of its name), when the test is given one. */
const char *only_row = nullptr;
std::size_t rows_run = 0;

void row(const char *name, void (*body)())
{
	if (only_row != nullptr && std::strstr(name, only_row) == nullptr)
		return;
	current_row = name;
	++rows_run;
	body();
}

#define ROW(name) row(#name, &name)

} // namespace

int main(int argc, char **argv)
{
	if (argc > 1)
		only_row = argv[1];
	require(jit_available() == 1);
	std::signal(SIGABRT, &report_row);
	ROW(the_exit_table_gives_each_exit_its_resume_and_refund);
	ROW(the_guest_state_goes_through_the_frame_unchanged);
	ROW(a_unit_reads_and_writes_the_registers_of_the_map);
	ROW(each_exit_reports_what_its_row_says);
	ROW(a_failed_charge_leaves_at_the_start_with_nothing_run);
	ROW(a_full_unit_at_dispatch_start_runs_whole);
	ROW(a_step_enters_past_the_charge_and_retires_its_instructions);
	ROW(an_aot_step_taken_to_a_linked_svc_returns_at_the_target);
	ROW(an_aot_step_at_a_linked_end_returns_at_the_target);
	ROW(an_aot_step_at_an_indirect_hit_returns_at_the_target);
	ROW(a_back_edge_the_budget_cannot_pay_resumes_at_its_target);
	ROW(a_back_edge_loop_retires_every_pass_exactly);
	ROW(an_aot_step_with_a_taken_back_edge_returns_at_its_head);
	ROW(a_host_unwinder_walks_through_a_unit_by_its_frame_record);
	ROW(a_signal_inside_a_unit_sees_the_frame_record);
	ROW(a_unit_in_a_later_slab_exits_through_its_own_thunk);
	ROW(a_unit_that_does_not_reach_is_refused_and_stores_nothing);
	ROW(a_unit_holding_the_guest_vectors_returns_the_callers_d8_to_d15);
	ROW(the_bridge_keeps_what_the_refill_may_not_change);
	ROW(a_site_table_refuses_what_would_pass_its_capacity);
	ROW(a_hit_skips_the_refill_and_a_miss_calls_it_once);
	ROW(the_terminal_exit_reports_the_instruction_and_its_count);
	ROW(top_byte_ignore_probes_the_untagged_address);
	ROW(a_misaligned_sp_leaves_through_the_check_when_the_page_is_cached);
	ROW(a_step_through_a_memory_unit_retires_what_it_runs);
	ROW(an_exclusive_run_whose_tlb_halves_differ_leaves_by_its_mismatch_exit);
	if (rows_run == 0) {
		std::fprintf(stderr, "no row matches \"%s\"\n", only_row);
		return 1;
	}
	return 0;
}

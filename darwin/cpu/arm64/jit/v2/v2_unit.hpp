// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/arm64/jit/v2/v2_abi.hpp"
#include "cpu/arm64/jit/v2/v2_fixups.hpp"

#include <array>
#include <cstddef>
#include <cstdint>
#include <span>

namespace uml::cpu::arm64::jit::v2 {

/* The A64 words a unit is made of that are not the guest's own. */
namespace encode {

[[nodiscard]] constexpr std::uint32_t movz(unsigned rd, std::uint16_t imm,
					   unsigned halfword) noexcept
{
	return 0xd280'0000U | (halfword << 21U) | (std::uint32_t{imm} << 5U) | rd;
}

[[nodiscard]] constexpr std::uint32_t movk(unsigned rd, std::uint16_t imm,
					   unsigned halfword) noexcept
{
	return 0xf280'0000U | (halfword << 21U) | (std::uint32_t{imm} << 5U) | rd;
}

/* x[rd] = x[rn] -/+ imm12, rn and rd not SP. */
[[nodiscard]] constexpr std::uint32_t sub_immediate(unsigned rd, unsigned rn,
						    unsigned imm12) noexcept
{
	return 0xd100'0000U | (imm12 << 10U) | (rn << 5U) | rd;
}

[[nodiscard]] constexpr std::uint32_t add_immediate(unsigned rd, unsigned rn,
						    unsigned imm12) noexcept
{
	return 0x9100'0000U | (imm12 << 10U) | (rn << 5U) | rd;
}

/* x[rt] = [sp + offset], offset a multiple of 8. */
[[nodiscard]] constexpr std::uint32_t load_sp(unsigned rt,
					      unsigned offset) noexcept
{
	return 0xf940'03e0U | ((offset / 8U) << 10U) | rt;
}

[[nodiscard]] constexpr std::uint32_t store_sp(unsigned rt,
					       unsigned offset) noexcept
{
	return 0xf900'03e0U | ((offset / 8U) << 10U) | rt;
}

/* UBFX x[rd], x[rn], #lsb, #width. */
[[nodiscard]] constexpr std::uint32_t ubfx(unsigned rd, unsigned rn,
					   unsigned lsb, unsigned width) noexcept
{
	return 0xd340'0000U | (lsb << 16U) | ((lsb + width - 1U) << 10U) |
	       (rn << 5U) | rd;
}

/* x[rd] = x[rn] + (x[rm] << shift). */
[[nodiscard]] constexpr std::uint32_t add_shifted(unsigned rd, unsigned rn,
						  unsigned rm,
						  unsigned shift) noexcept
{
	return 0x8b00'0000U | (rm << 16U) | (shift << 10U) | (rn << 5U) | rd;
}

/* x[rd] = x[rn] + extend(x[rm]) << amount: option 2 UXTW, 3 UXTX (LSL), 6
 * SXTW, 7 SXTX; rn and rd are not SP. */
[[nodiscard]] constexpr std::uint32_t add_extended(unsigned rd, unsigned rn,
						   unsigned rm, unsigned option,
						   unsigned amount) noexcept
{
	return 0x8b20'0000U | (rm << 16U) | (option << 13U) | (amount << 10U) |
	       (rn << 5U) | rd;
}

/* LDR and STR of x[rt] or w[rt] at [x[rn], #offset]: offset a multiple of the
 * size, at most 4095 of them. */
[[nodiscard]] constexpr std::uint32_t load_x(unsigned rt, unsigned rn,
					     unsigned offset) noexcept
{
	return 0xf940'0000U | ((offset / 8U) << 10U) | (rn << 5U) | rt;
}

[[nodiscard]] constexpr std::uint32_t store_x(unsigned rt, unsigned rn,
					      unsigned offset) noexcept
{
	return 0xf900'0000U | ((offset / 8U) << 10U) | (rn << 5U) | rt;
}

[[nodiscard]] constexpr std::uint32_t load_w(unsigned rt, unsigned rn,
					     unsigned offset) noexcept
{
	return 0xb940'0000U | ((offset / 4U) << 10U) | (rn << 5U) | rt;
}

[[nodiscard]] constexpr std::uint32_t store_w(unsigned rt, unsigned rn,
					      unsigned offset) noexcept
{
	return 0xb900'0000U | ((offset / 4U) << 10U) | (rn << 5U) | rt;
}

/* w[rd] = w[rn] & w[rm]; x[rd] = x[rn] - x[rm]. */
[[nodiscard]] constexpr std::uint32_t and_w(unsigned rd, unsigned rn,
					    unsigned rm) noexcept
{
	return 0x0a00'0000U | (rm << 16U) | (rn << 5U) | rd;
}

[[nodiscard]] constexpr std::uint32_t sub_x(unsigned rd, unsigned rn,
					    unsigned rm) noexcept
{
	return 0xcb00'0000U | (rm << 16U) | (rn << 5U) | rd;
}

/* x[rd] = x[rn] & ~63, rn the zero register for 31. */
[[nodiscard]] constexpr std::uint32_t and_clear_low_six(unsigned rd,
							unsigned rn) noexcept
{
	return 0x927a'e400U | (rn << 5U) | rd;
}

/* STP xzr, xzr, [x[rn], #offset], offset a multiple of 8 (-512..504). */
[[nodiscard]] constexpr std::uint32_t store_zero_pair(unsigned rn,
						      int offset) noexcept
{
	return 0xa900'7c1fU |
	       ((static_cast<std::uint32_t>(offset / 8) & 0x7fU) << 15U) |
	       (rn << 5U);
}

/* CBZ x[rt], with the displacement left to a fixup. */
[[nodiscard]] constexpr std::uint32_t compare_zero(unsigned rt) noexcept
{
	return 0xb400'0000U | rt;
}

/* A shifted EOR of X or W registers. */
[[nodiscard]] constexpr std::uint32_t eor_shifted_right(
	unsigned rd, unsigned rn, unsigned rm, unsigned shift,
	bool is_64_bit = true) noexcept
{
	return (is_64_bit ? 0xca40'0000U : 0x4a40'0000U) |
	       (rm << 16U) | (shift << 10U) | (rn << 5U) | rd;
}

/* x[rd] = x[rn] & 15. */
[[nodiscard]] constexpr std::uint32_t and_low_nibble(unsigned rd,
						     unsigned rn) noexcept
{
	return 0x9240'0c00U | (rn << 5U) | rd;
}

/* x[rd] = x[rn] & ((1 << bits) - 1), for 1 <= bits <= 63. */
[[nodiscard]] constexpr std::uint32_t and_low_bits(unsigned rd, unsigned rn,
						   unsigned bits) noexcept
{
	return 0x9240'0000U | ((bits - 1U) << 10U) | (rn << 5U) | rd;
}
/* LDP x[rt], x[rt2], [x[rn], #offset], offset a multiple of 8 (-512..504). */
[[nodiscard]] constexpr std::uint32_t load_pair(unsigned rt, unsigned rt2,
						unsigned rn,
						int offset) noexcept
{
	return 0xa940'0000U | ((static_cast<std::uint32_t>(offset / 8) & 0x7fU) << 15U) |
	       (rt2 << 10U) | (rn << 5U) | rt;
}

/* CBNZ x[rt] with the displacement left to a fixup. */
[[nodiscard]] constexpr std::uint32_t compare_nonzero(unsigned rt) noexcept
{
	return 0xb500'0000U | rt;
}

/* ADR x[rd], . (its own address). */
[[nodiscard]] constexpr std::uint32_t address_of_self(unsigned rd) noexcept
{
	return 0x1000'0000U | rd;
}

/* x[rd] = x[rn] -/+ (imm12 << 12). */
[[nodiscard]] constexpr std::uint32_t sub_immediate_shifted(
	unsigned rd, unsigned rn, unsigned imm12) noexcept
{
	return 0xd140'0000U | (imm12 << 10U) | (rn << 5U) | rd;
}

[[nodiscard]] constexpr std::uint32_t add_immediate_shifted(
	unsigned rd, unsigned rn, unsigned imm12) noexcept
{
	return 0x9140'0000U | (imm12 << 10U) | (rn << 5U) | rd;
}

/* x[rd] = x[rm], and x[rd] = xzr when rm is 31. */
[[nodiscard]] constexpr std::uint32_t move_x(unsigned rd,
					     unsigned rm) noexcept
{
	return 0xaa00'03e0U | (rm << 16U) | rd;
}

/* TBZ w[rt], #bit (a bit below 32), with the displacement left to a fixup. */
[[nodiscard]] constexpr std::uint32_t test_bit_zero_w(unsigned rt,
						      unsigned bit) noexcept
{
	return 0x3600'0000U | (bit << 19U) | rt;
}

/* TBNZ x[rt], #bit, with the displacement left to a fixup. */
[[nodiscard]] constexpr std::uint32_t test_bit_nonzero(unsigned rt,
						       unsigned bit) noexcept
{
	return 0x3700'0000U | ((bit >> 5U) << 31U) | ((bit & 31U) << 19U) | rt;
}

/* x[rd] = x[rn] | x[rm]. */
[[nodiscard]] constexpr std::uint32_t orr_x(unsigned rd, unsigned rn,
					    unsigned rm) noexcept
{
	return 0xaa00'0000U | (rm << 16U) | (rn << 5U) | rd;
}

/* BR x[rn]. */
[[nodiscard]] constexpr std::uint32_t branch_register(unsigned rn) noexcept
{
	return 0xd61f'0000U | (rn << 5U);
}

/* ADR x[rd], the word `words` before this one (a negative or zero distance
 * of at most a megabyte). */
[[nodiscard]] constexpr std::uint32_t address_behind(unsigned rd,
						     unsigned words) noexcept
{
	const auto bytes = static_cast<std::uint32_t>(-static_cast<int>(4U * words)) &
			   0x1f'ffffU;
	return 0x1000'0000U | ((bytes & 3U) << 29U) | ((bytes >> 2U) << 5U) | rd;
}

inline constexpr std::uint32_t branch = 0x1400'0000U;
inline constexpr std::uint32_t nop = 0xd503'201fU;

} // namespace encode

/* A memory access's cold stub, as the unit records it: what a MemSite
 * (v2_runtime.hpp) is made of once the unit has its place. */
struct SiteRecord final {
	/* The index of the stub's first word, and of the label the unit goes on
	 * at after a refill. */
	std::uint16_t stub_word{};
	std::uint16_t resume_word{};
	std::uint32_t instruction{};
	std::uint8_t index{};
	Helper helper{Helper::memory};
	bool write{};
	bool sp_base{};
	/* The bytes from the address the probe tests that the access (a run's
	 * accesses together) covers. */
	std::uint16_t span{};
	/* The alignment an ordered or atomic access needs to be served by its
	 * translation, 1 for no requirement. */
	std::uint8_t align{1};
	/* The stub has no label to go on at: whatever reaches it leaves
	 * through the terminal exit, a refill never resumes it. */
	bool terminal_only{};
};

inline constexpr std::uint16_t no_word = 0xffff;

/*
 * A unit under construction: the words of one translation of up to 64 guest
 * instructions and the fixups of its branches, with the shapes every unit
 * shares. A unit begins with its charge (`sub budget, budget, #length`, then
 * a test of the sign that leaves for the budget exit, which in a unit with a
 * store also fails in a dispatch that must track stores (budget_sign_bit,
 * v2_abi.hpp), and, in a unit that holds
 * SIMD&FP words, the test of what the dispatch set up), holds the lowering of
 * its guest instructions, and ends by leaving through ExitKind exits, each of
 * which adds back its refund, puts the guest PC to resume at in scratch0 and
 * branches to the exit of its slab's thunk copy. Nothing in the unit knows
 * where it will be placed: displacements are fixups, resolved at install().
 */
class UnitBuilder final {
public:
	/* The words of a unit: a guest instruction takes at most 21 of them (a
	 * pair through SP with a virtual register: the SP check, the address,
	 * the probe, the two loads, the access, the writeback and the stub),
	 * and the charge and exits take the few more. */
	static constexpr std::size_t capacity_words = 2048;

	/* A unit of `length` instructions, 1 to 64, at guest `pc`, for guest
	 * data addresses that ignore their top byte or not (`tbi`). */
	UnitBuilder(std::uint64_t pc, std::size_t length,
		    bool tbi = false) noexcept;
	/* A builder that holds no unit, and is not ok() until reset(): the one
	 * an executor keeps, so that its 12 KiB are off the stack of a compile. */
	UnitBuilder() noexcept = default;
	/* Begins a new unit as the constructor does, dropping the last one. */
	void reset(std::uint64_t pc, std::size_t length,
		   bool tbi = false) noexcept;

	/* Keeps the words after the charge for the unit's entry test of the
	 * dispatch's flags (entry_test_words, v2_abi.hpp): a lowering that may
	 * hold SIMD&FP words calls it once, before any word of the guest's is
	 * lowered, and finish() writes the test when the unit does hold them. A
	 * unit that holds them without it is not placed (it fails). */
	void reserve_entry_test() noexcept;

	/* False once a lowering overflowed the words or the fixups: the unit is
	 * then not to be installed. */
	[[nodiscard]] bool ok() const noexcept { return !failed_; }
	/* Marks the unit refused: a lowering found a form it cannot give. */
	void fail() noexcept { failed_ = true; }
	[[nodiscard]] std::uint64_t pc() const noexcept { return pc_; }
	[[nodiscard]] std::size_t length() const noexcept { return length_; }
	[[nodiscard]] bool tbi() const noexcept { return tbi_; }
	/* The next word's index: what a label bound here names. */
	[[nodiscard]] std::size_t here() const noexcept { return count_; }
	/* The instructions of the unit that store to memory, bit by index. */
	[[nodiscard]] std::uint64_t store_mask() const noexcept
	{
		return store_mask_;
	}
	void note_store(std::uint32_t index) noexcept
	{
		store_mask_ |= std::uint64_t{1} << index;
	}
	/* Whether the unit holds a word that reads or writes the guest's vector
	 * file or its FP status: it runs with the vectors in q0-q31 (the
	 * context's flags) and the dispatcher makes CpuState's vectors current
	 * first. Whether it needs the guest's FP environment live in the host's
	 * registers as well, which every word that computes in floating point
	 * or saturates does. The unit tests that its dispatch set them up at
	 * its entry, so that a link or an indirect hit may enter it from a unit
	 * that did not. */
	[[nodiscard]] bool uses_vectors() const noexcept { return vectors_; }
	[[nodiscard]] bool uses_fp_environment() const noexcept
	{
		return fp_environment_;
	}
	/* Whether the unit puts guest registers or flags back from CpuState on a
	 * path out (a fused exclusive run's side exit): CpuState is where a
	 * dispatch left them, so only a dispatch may enter the unit, not a link
	 * or an indirect hit. */
	[[nodiscard]] bool restores_entry_state() const noexcept
	{
		return restores_entry_state_;
	}
	void note_restores_entry_state() noexcept { restores_entry_state_ = true; }
	/* Whether a conditional branch that does not end the unit is in it: the
	 * unit holds more than one basic block (a superblock). */
	[[nodiscard]] bool superblock() const noexcept { return superblock_; }
	void note_superblock() noexcept { superblock_ = true; }
	void note_vectors() noexcept { vectors_ = true; }
	void note_fp_environment() noexcept
	{
		vectors_ = true;
		fp_environment_ = true;
	}
	/* The cold stubs finish() emitted, in the order of their words. */
	[[nodiscard]] std::span<const SiteRecord> sites() const noexcept
	{
		return {sites_.data(), site_count_};
	}
	[[nodiscard]] std::span<std::uint32_t> words() noexcept
	{
		return {words_.data(), count_};
	}
	[[nodiscard]] const FixupTable &fixups() const noexcept { return fixups_; }

	void emit(std::uint32_t word) noexcept;
	/* `host` = value, in as few words as MOVZ and MOVK take. */
	void load_constant(unsigned host, std::uint64_t value) noexcept;
	/* host = guest x`guest`, or guest x`guest` = host, for a register that
	 * lives in the frame. */
	void load_guest(unsigned host, unsigned guest) noexcept;
	void store_guest(unsigned host, unsigned guest) noexcept;
	/* Emits `word`, a branch whose displacement is left to a fixup of
	 * `kind`, to a word of the unit that bind_forward() names later. */
	[[nodiscard]] std::size_t emit_forward(std::uint32_t word,
					       FixupKind kind) noexcept;
	void bind_forward(std::size_t word) noexcept;

	/* Leaves at instruction `index` with the exit table's row for `kind`
	 * (v2_abi.hpp): `target` is where a branch goes. exit_register() leaves
	 * with the target already in scratch0. */
	void exit(ExitKind kind, std::uint32_t index,
		  std::uint64_t target = 0) noexcept;
	void exit_register(ExitKind kind, std::uint32_t index) noexcept;
	/* A leaving exit that a link can patch (ExitKind::end and conditional, to
	 * a target that is a constant): its refund, then a `nop` that becomes a
	 * branch to the target's unit, then the exit of exit() that names the
	 * site in x27 and goes to the thunk's link exit. */
	void link_exit(ExitKind kind, std::uint32_t index,
		       std::uint64_t target) noexcept;
	/* A leaving indirect branch through the host register `host` (not a
	 * scratch register, and not one that is written before the branch): the
	 * probe of the table of targets, the branch to what it names, and, on a
	 * miss, the exit with the target as the PC and the miss noted. */
	void exit_indirect(ExitKind kind, std::uint32_t index,
			   unsigned host) noexcept;

	/* Records the cold stub of a memory access: the conditional branches at
	 * words `first`, `second` and `third` (each but the first is no_word
	 * for none) all leave for it. finish() emits the stub and aims the
	 * branches at it. */
	void add_site(std::uint16_t first, std::uint16_t second,
		      const SiteRecord &site,
		      std::uint16_t third = no_word) noexcept;

	/* The lowering of guest instruction `index` begins at the next word: the
	 * word a back-edge to it branches to. Instructions begin in order. */
	void begin_instruction(std::uint32_t index) noexcept
	{
		if (index < word_of_.size())
			word_of_[index] = static_cast<std::uint16_t>(count_);
	}

	/* A conditional branch at instruction `index`, not the unit's last, whose
	 * taken side leaves the unit for `target`: emits `native`, a conditional
	 * branch with its displacement left to a fixup of `kind`, and goes on at
	 * the next word when it is not taken. Its exit, refunding what the unit
	 * did not run (exit_refund of ExitKind::conditional), is a linked exit
	 * that finish() places after the hot path. */
	void conditional_exit(std::uint32_t native, FixupKind kind,
			      std::uint32_t index, std::uint64_t target) noexcept;

	/* A conditional branch at instruction `index` whose taken side is a
	 * back-edge to instruction `target_index` of the unit (not after
	 * `index`): `inverse` is the branch that takes the opposite side, with
	 * its displacement left to a fixup of `kind`. Taken, the branch retires
	 * and instructions target_index to index run again, so it charges them
	 * (K = index - target_index + 1) and goes on at the target's first word;
	 * when the budget cannot pay, it leaves through the one exit of its
	 * target that finish() places (ExitKind::back_edge: the unit goes on at
	 * the target with L - target_index added back), so a unit whose loop
	 * outlasts the budget returns to the dispatcher. Not taken it goes on at
	 * the next word, with the flags and registers as they were. */
	void back_edge(std::uint32_t inverse, FixupKind kind, std::uint32_t index,
		       std::uint32_t target_index) noexcept;

	/* Whether the guest SP's 16-byte alignment has been tested on every path
	 * to the next instruction: the first access through SP tests it, the
	 * ones after it in the unit need not, until SP is written or a branch
	 * from a later instruction arrives (the back-edge target). */
	[[nodiscard]] bool sp_proven() const noexcept { return sp_proven_; }
	void prove_sp() noexcept { sp_proven_ = true; }
	void forget_sp() noexcept { sp_proven_ = false; }

	/* Ends the unit with the budget exit its charge leaves for, and the
	 * cold stubs. */
	void finish() noexcept;

private:
	void branch_to_exit(ExitKind kind, std::uint32_t index) noexcept;

	struct PendingSite final {
		std::uint16_t first{};
		std::uint16_t second{};
		std::uint16_t third{no_word};
		SiteRecord site{};
	};

	std::array<std::uint32_t, capacity_words> words_{};
	std::size_t count_{};
	FixupTable fixups_;
	std::array<PendingSite, maximum_unit_instructions> pending_{};
	std::size_t pending_count_{};
	std::array<SiteRecord, maximum_unit_instructions> sites_{};
	std::size_t site_count_{};
	/* The first word of each instruction's lowering. */
	std::array<std::uint16_t, maximum_unit_instructions> word_of_{};
	/* The conditional branches whose taken side finish() gives an exit. */
	struct ColdExit final {
		std::uint16_t word{};
		std::uint32_t index{};
		std::uint64_t target{};
	};
	static constexpr std::size_t cold_exit_capacity = 8;
	std::array<ColdExit, cold_exit_capacity> cold_exits_{};
	std::size_t cold_exit_count_{};
	/* The sign tests of the back-edges, each to the exit of its target. */
	struct BackEdgeTest final {
		std::uint16_t word{};
		std::uint8_t target_index{};
	};
	std::array<BackEdgeTest, maximum_unit_instructions> back_edge_tests_{};
	std::size_t back_edge_test_count_{};
	bool sp_proven_{};
	std::uint64_t pc_{};
	std::uint64_t store_mask_{};
	std::size_t length_{};
	bool tbi_{};
	bool vectors_{};
	bool superblock_{};
	bool fp_environment_{};
	bool restores_entry_state_{};
	/* The words after the charge are kept for the entry's test. */
	bool entry_test_{};
	bool failed_{true};
};

} // namespace uml::cpu::arm64::jit::v2

// SPDX-License-Identifier: GPL-2.0-or-later
#include "cpu/arm64/jit/v2/v2_memory.hpp"
#include "cpu/arm64/jit/v2/v2_probe.hpp"

#include "cpu/arm64/detail/instruction_primitives.hpp"
#include "cpu/host_capabilities.hpp"
#include "memory/tlb.hpp"

#include <algorithm>
#include <bit>
#include <cstddef>

namespace uml::cpu::arm64::jit::v2 {

namespace {

namespace detail = ::uml::cpu::arm64::detail;

constexpr unsigned t0 = scratch0;
constexpr unsigned t1 = scratch1;
constexpr unsigned t2 = scratch2;

/* A guest page, as the TLB keys it. */
constexpr std::uint64_t page_bytes = 4096;

/* The probe's constants are the TLB's layout (memory/tlb.hpp): the key is the
 * address shifted by the page shift. The slot uses the folded index and is
 * 32 bytes wide. The read key and delta are the entry's first two
 * words and the write key and delta its next two. */
constexpr unsigned page_shift = 12;
constexpr unsigned slot_bits = 14;
constexpr unsigned slot_shift = 5;
constexpr unsigned write_half = 16;
using Tlb = ::uml::memory::Tlb;
using TlbEntry = ::uml::memory::TlbEntry;
static_assert(page_bytes == std::uint64_t{1} << page_shift);
static_assert(slot_bits == ::uml::memory::tlb_index_bits);
static_assert(sizeof(TlbEntry) == std::size_t{1} << slot_shift);
static_assert(offsetof(Tlb, entries) == 0);
static_assert(offsetof(TlbEntry, read_page) == 0);
static_assert(offsetof(TlbEntry, read_data_minus_address) == 8);
static_assert(offsetof(TlbEntry, write_page) == write_half);
static_assert(offsetof(TlbEntry, write_data_minus_address) == write_half + 8);
/* An empty way holds a key that no address reaches (address 0 is page 0). */
static_assert(::uml::memory::tlb_empty_key == ~std::uint64_t{0});

/* One access takes at most this many fixups: the two branches that leave for
 * its stub (SP's alignment, the probe) and the stub's own branch. */
static_assert(3 <= fixups_per_instruction);

/* Whether guest x`guest` lives in the frame, not in a host register. */
[[nodiscard]] constexpr bool is_virtual(unsigned guest) noexcept
{
	return guest != 31U && !guest_in_host(guest);
}

/* The host register that holds a guest register as an address operand: SP is
 * x23, a pinned register is its own, and a frame-resident one is loaded into
 * `scratch`. */
[[nodiscard]] unsigned address_register(UnitBuilder &unit, unsigned guest,
					unsigned scratch) noexcept
{
	if (guest == 31U)
		return host_guest_sp;
	if (is_virtual(guest)) {
		unit.load_guest(scratch, guest);
		return scratch;
	}
	return guest;
}

/* The host register that holds a stored register: xzr for 31. */
[[nodiscard]] unsigned data_source(UnitBuilder &unit, unsigned guest,
				   unsigned scratch) noexcept
{
	if (guest == 31U)
		return host_zero;
	if (is_virtual(guest)) {
		unit.load_guest(scratch, guest);
		return scratch;
	}
	return guest;
}

/* The host register a loaded register is written in: xzr for 31, and for a
 * frame-resident register the scratch that the spill after the access reads. */
[[nodiscard]] constexpr unsigned data_destination(unsigned guest,
						  unsigned scratch) noexcept
{
	if (guest == 31U)
		return host_zero;
	return is_virtual(guest) ? scratch : guest;
}

/* scratch0 = the address: `base` plus `displacement`, and untagged where the
 * guest's data addresses ignore their top byte. */
void emit_address(UnitBuilder &unit, unsigned base,
		  std::int64_t displacement) noexcept
{
	if (displacement == 0) {
		if (unit.tbi())
			unit.emit(encode::ubfx(t0, base, 0, 56));
		else if (base != t0)
			unit.emit(encode::move_x(t0, base));
		return;
	}
	const bool negative = displacement < 0;
	const auto magnitude = static_cast<std::uint64_t>(
		negative ? -displacement : displacement);
	if (magnitude >= (std::uint64_t{1} << 24)) {
		unit.fail();
		return;
	}
	const auto high = static_cast<unsigned>(magnitude >> 12U);
	const auto low = static_cast<unsigned>(magnitude & 0xfffU);
	unsigned source = base;
	if (high != 0U) {
		unit.emit(negative ? encode::sub_immediate_shifted(t0, source, high)
				   : encode::add_immediate_shifted(t0, source, high));
		source = t0;
	}
	if (low != 0U)
		unit.emit(negative ? encode::sub_immediate(t0, source, low)
				   : encode::add_immediate(t0, source, low));
	if (unit.tbi())
		unit.emit(encode::ubfx(t0, t0, 0, 56));
}

/* The probe of the TLB for the address in scratch0 (the design's section 3):
 * the slot of the last byte's page holds the key and the delta of the read
 * pair at +0 and of the write pair at +16, and the key must be the page of
 * the first byte, which also finds a crossing as a miss. `whole` says that
 * the address proof covers every byte, so the last byte's page is the first's.
 * Leaves with scratch2 = the delta and scratch0 = the address. Returns the
 * index of the branch that leaves for the stub. */
[[nodiscard]] std::size_t emit_probe(UnitBuilder &unit, bool write,
				     unsigned span, bool whole) noexcept
{
	unsigned last = t0;
	if (!whole && span > 1U) {
		unit.emit(encode::add_immediate(t1, t0, span - 1U));
		last = t1;
	}
	unit.emit(encode::eor_shifted_right(t2, last, last,
		::uml::memory::tlb_index_fold_shift, false));
	unit.emit(encode::ubfx(t2, t2, page_shift, slot_bits));
	unit.emit(encode::add_shifted(t2, host_tlb, t2, slot_shift));
	unit.emit(encode::load_pair(t1, t2, t2, write ? write_half : 0));
	unit.emit(encode::eor_shifted_right(t1, t1, t0, page_shift));
	return unit.emit_forward(encode::compare_nonzero(t1),
				 FixupKind::condition19);
}

/* Guest SP is 16-byte aligned, or the access leaves for its stub. */
[[nodiscard]] std::size_t emit_sp_check(UnitBuilder &unit) noexcept
{
	unit.emit(encode::and_low_nibble(t1, host_guest_sp));
	return unit.emit_forward(encode::compare_nonzero(t1),
				 FixupKind::condition19);
}

/* The base register, moved by `displacement` after the access. */
void emit_writeback(UnitBuilder &unit, unsigned rn,
		    std::int64_t displacement) noexcept
{
	const bool negative = displacement < 0;
	const auto magnitude =
		static_cast<unsigned>(negative ? -displacement : displacement);
	const auto step = [&](unsigned destination, unsigned source) {
		unit.emit(negative
				  ? encode::sub_immediate(destination, source, magnitude)
				  : encode::add_immediate(destination, source, magnitude));
	};
	if (rn == 31U) {
		step(host_guest_sp, host_guest_sp);
	} else if (is_virtual(rn)) {
		unit.load_guest(t0, rn);
		step(t0, t0);
		unit.store_guest(t0, rn);
	} else {
		step(rn, rn);
	}
}

/* The base register, moved by the guest register `rm` after the access. */
void emit_register_writeback(UnitBuilder &unit, unsigned rn,
			     unsigned rm) noexcept
{
	const unsigned offset = data_source(unit, rm, t1);
	if (rn == 31U) {
		unit.emit(encode::add_shifted(host_guest_sp, host_guest_sp, offset, 0));
	} else if (is_virtual(rn)) {
		unit.load_guest(t0, rn);
		unit.emit(encode::add_shifted(t0, t0, offset, 0));
		unit.store_guest(t0, rn);
	} else {
		unit.emit(encode::add_shifted(rn, rn, offset, 0));
	}
}

/* LDR/STR x[rt], [x[scratch2], x[scratch0]]: the host's own access through
 * the delta, with the size and opcode of the guest's. */
[[nodiscard]] constexpr std::uint32_t register_access(std::uint32_t bits,
						      unsigned rt,
						      bool vector) noexcept
{
	return 0x3820'6800U | (vector ? 0x0400'0000U : 0U) |
	       (bits & 0xc0c0'0000U) | (t0 << 16U) | (t2 << 5U) | rt;
}

/* LDP/STP x[rt], x[rt2], [x[scratch0]]. */
[[nodiscard]] constexpr std::uint32_t pair_access(std::uint32_t bits,
						  unsigned rt, unsigned rt2,
						  bool vector) noexcept
{
	return 0x2900'0000U | (vector ? 0x0400'0000U : 0U) |
	       (bits & 0xc040'0000U) | (rt2 << 10U) | (t0 << 5U) | rt;
}

/* The structure access `word` of the guest on the host address in scratch0:
 * the post-index form becomes the plain one. */
[[nodiscard]] constexpr std::uint32_t structure_access(
	std::uint32_t access) noexcept
{
	return access | (t0 << 5U);
}

} // namespace

namespace {

/* LD1-LD4 and ST1-ST4, to and from whole registers, to a lane, and
 * replicating (`single`): the legacy emitter's own allocation checks
 * (jit_compiler_memory.cpp, emit_simd_structure_memory). */
[[nodiscard]] std::optional<MemoryForm> decode_structure(std::uint32_t word,
							 bool single) noexcept
{
	using Mode = MemoryForm::Mode;
	if (!::uml::cpu::host_capabilities().advanced_simd)
		return std::nullopt;
	const bool load = (word & 0x0040'0000U) != 0U;
	const bool post_index = (word & 0x0080'0000U) != 0U;
	const unsigned offset_register = (word >> 16) & 31U;
	if (!post_index && offset_register != 0U)
		return std::nullopt;
	const std::size_t vector_size = (word & 0x4000'0000U) != 0U ? 16U : 8U;
	unsigned register_count = 0;
	std::size_t element_size = 0;
	if (!single) {
		const unsigned opcode = (word >> 12) & 15U;
		const bool interleaved = opcode == 8U || opcode == 4U || opcode == 0U;
		register_count = opcode == 7U    ? 1U
				 : opcode == 10U ? 2U
				 : opcode == 6U  ? 3U
				 : opcode == 2U  ? 4U
				 : opcode == 8U  ? 2U
				 : opcode == 4U  ? 3U
				 : opcode == 0U  ? 4U
						 : 0U;
		const unsigned size = (word >> 10) & 3U;
		if (register_count == 0U || (interleaved && vector_size == 8U && size == 3U))
			return std::nullopt;
		element_size = std::size_t{1} << size;
	} else {
		const unsigned extra_register = (word >> 21) & 1U;
		const unsigned opcode = (word >> 13) & 7U;
		const unsigned scale_bit = (word >> 12) & 1U;
		const unsigned size = (word >> 10) & 3U;
		const unsigned scale = opcode >> 1;
		if (scale == 3U) {
			if (!load || scale_bit != 0U)
				return std::nullopt;
			register_count =
				opcode == 6U ? 1U + extra_register : 3U + extra_register;
			element_size = std::size_t{1} << size;
		} else {
			register_count = (opcode & 1U) != 0U ? 3U + extra_register
							      : 1U + extra_register;
			if (scale == 0U) {
				element_size = 1U;
			} else if (scale == 1U) {
				if ((size & 1U) != 0U)
					return std::nullopt;
				element_size = 2U;
			} else {
				if ((size & 2U) != 0U ||
				    ((size & 1U) != 0U && scale_bit != 0U))
					return std::nullopt;
				element_size = (size & 1U) != 0U ? 8U : 4U;
			}
		}
	}
	const auto transfer = static_cast<std::uint8_t>(
		single ? element_size * register_count : vector_size * register_count);
	MemoryForm form;
	form.rt = static_cast<std::uint8_t>(word & 31U);
	form.rn = static_cast<std::uint8_t>((word >> 5) & 31U);
	form.rm = static_cast<std::uint8_t>(offset_register);
	form.load = load;
	form.vector = true;
	form.structure = true;
	form.span = transfer;
	form.bytes = transfer;
	form.mode = post_index ? Mode::post_index : Mode::offset;
	form.post_register = post_index && offset_register != 31U;
	form.displacement = post_index && offset_register == 31U ? transfer : 0;
	form.access = word & ~(0x0080'0000U | (31U << 16) | (31U << 5));
	return form;
}


/* LDAR, STLR, LDAPR, LDAPUR, STLUR, the LSE atomics and CAS: the legacy
 * decoder's classes and its cold action for each (jit_compiler_decode.cpp and
 * jit_compiler_memory.cpp), and its gate on the host's features. */
[[nodiscard]] std::optional<MemoryForm> decode_ordered(std::uint32_t word) noexcept
{
	using Ordering = MemoryForm::Ordering;
	const auto &host = ::uml::cpu::host_capabilities();
	MemoryForm form;
	form.rt = static_cast<std::uint8_t>(word & 31U);
	form.rn = static_cast<std::uint8_t>((word >> 5) & 31U);
	form.rm = static_cast<std::uint8_t>((word >> 16) & 31U);
	const unsigned size = word >> 30;
	form.bytes = static_cast<std::uint8_t>(1U << size);
	form.access = word;
	/* LDAR and STLR (LDLAR and STLLR need FEAT_LOR). */
	if ((word & 0x3fff'fc00U) == 0x08df'fc00U ||
	    (word & 0x3fff'fc00U) == 0x089f'fc00U) {
		form.load = (word & 0x0040'0000U) != 0U;
		form.ordering = form.load ? Ordering::load : Ordering::store;
		form.slow = Helper::ordered;
		return form;
	}
	/* LDAPR. */
	if ((word & 0x3fff'fc00U) == 0x38bf'c000U) {
		if (!host.has(::uml::cpu::ArmFeature::lrcpc))
			return std::nullopt;
		form.load = true;
		form.ordering = Ordering::load;
		form.slow = Helper::semantic;
		return form;
	}
	/* LDAPUR and STLUR (SIMD&FP registers are FEAT_LRCPC3's). */
	if ((word & 0x3f20'0c00U) == 0x1900'0000U) {
		const unsigned operation = (word >> 22) & 3U;
		if ((operation == 2U && size == 3U) || (operation == 3U && size >= 2U) ||
		    !host.has(::uml::cpu::ArmFeature::lrcpc2))
			return std::nullopt;
		form.load = operation != 0U;
		form.ordering = form.load ? Ordering::load : Ordering::store;
		form.displacement = static_cast<std::int32_t>(
			detail::sign_extend((word >> 12) & 0x1ffU, 9));
		form.slow = Helper::semantic;
		return form;
	}
	/* LDADD to LDUMIN and SWP; the cells of o3 other than SWP are the
	 * unallocated ones. */
	if ((word & 0x3f20'0c00U) == 0x3820'0000U) {
		if (((word >> 15) & 1U) != 0U && ((word >> 12) & 7U) != 0U)
			return std::nullopt;
		if (!host.has(::uml::cpu::ArmFeature::lse))
			return std::nullopt;
		form.ordering = Ordering::atomic;
		form.slow = Helper::exclusive;
		return form;
	}
	/* CAS, CASA, CASL, CASAL of one to eight bytes. */
	if ((word & 0x3fa0'0000U) == 0x08a0'0000U) {
		if (((word >> 10) & 31U) != 31U ||
		    !host.has(::uml::cpu::ArmFeature::lse))
			return std::nullopt;
		form.ordering = Ordering::compare_swap;
		form.slow = Helper::exclusive;
		return form;
	}
	return std::nullopt;
}

} // namespace

namespace probe {

/* The pieces of an access's lowering that the exclusive runs use as well
 * (v2_probe.hpp). */
bool is_virtual(unsigned guest) noexcept
{
	return v2::is_virtual(guest);
}

unsigned address_register(UnitBuilder &unit, unsigned guest,
			  unsigned scratch) noexcept
{
	return v2::address_register(unit, guest, scratch);
}

void emit_address(UnitBuilder &unit, unsigned base,
		  std::int64_t displacement) noexcept
{
	v2::emit_address(unit, base, displacement);
}

std::size_t emit_probe(UnitBuilder &unit, bool write, unsigned span,
		       bool whole) noexcept
{
	return v2::emit_probe(unit, write, span, whole);
}

std::size_t emit_sp_check(UnitBuilder &unit) noexcept
{
	return v2::emit_sp_check(unit);
}

} // namespace probe

std::optional<MemoryForm> decode_memory(std::uint32_t word) noexcept
{
	/* DC ZVA, Xt. */
	if ((word & 0xffff'ffe0U) == 0xd50b'7420U) {
		MemoryForm form;
		form.zero_block = true;
		form.rn = static_cast<std::uint8_t>(word & 31U);
		form.bytes = 64;
		return form;
	}
	const bool vector = (word & 0x0400'0000U) != 0U;
	if (!vector && ((word & 0x3f00'0000U) == 0x0800'0000U ||
			(word & 0x3f20'0c00U) == 0x1900'0000U ||
			(word & 0x3f20'0c00U) == 0x3820'0000U))
		return decode_ordered(word);
	if (vector) {
		if ((word & 0xbf20'0000U) == 0x0c00'0000U)
			return decode_structure(word, false);
		if ((word & 0xbf80'0000U) == 0x0d00'0000U ||
		    (word & 0xbf80'0000U) == 0x0d80'0000U)
			return decode_structure(word, true);
		if (!::uml::cpu::host_capabilities().floating_point)
			return std::nullopt;
	}
	using Mode = MemoryForm::Mode;
	MemoryForm form;
	form.vector = vector;
	form.rt = static_cast<std::uint8_t>(word & 31U);
	form.rn = static_cast<std::uint8_t>((word >> 5) & 31U);

	/* LDP, STP, LDNP, STNP, LDPSW. */
	if ((word & 0x3a00'0000U) == 0x2800'0000U) {
		const unsigned opc = word >> 30;
		const unsigned type = (word >> 23) & 3U;
		const bool load = (word & 0x0040'0000U) != 0U;
		const unsigned second = (word >> 10) & 31U;
		/* opc 11 is the FEAT_LSUI pairs; LDPSW has no store and no
		 * non-temporal form; a load of one register twice is
		 * unpredictable. */
		if (opc == 3U || (!vector && opc == 1U && (!load || type == 0U)) ||
		    (load && form.rt == second))
			return std::nullopt;
		form.pair = true;
		form.load = load;
		form.bytes = vector ? (opc == 2U ? 16U : 4U << opc)
				    : (opc == 2U ? 8U : 4U);
		form.rt2 = static_cast<std::uint8_t>(second);
		form.mode = type == 1U ? Mode::post_index
				       : type == 3U ? Mode::pre_index : Mode::offset;
		form.displacement = static_cast<std::int32_t>(
			detail::sign_extend((word >> 15) & 0x7fU, 7) * form.bytes);
		form.access = word & 0xc040'0000U;
		return form;
	}

	/* Literal loads; opc 11 is PRFM, and reserved for SIMD&FP. */
	if ((word & 0x3b00'0000U) == 0x1800'0000U) {
		const unsigned opc = word >> 30;
		if (opc == 3U)
			return std::nullopt;
		form.mode = Mode::literal;
		form.load = true;
		form.displacement = static_cast<std::int32_t>(
			detail::sign_extend((word >> 5) & 0x7ffffU, 19) * 4);
		if (vector) {
			/* LDR s, LDR d, LDR q as the register forms spell them. */
			form.bytes = static_cast<std::uint8_t>(4U << opc);
			form.access = opc == 0U   ? 0x8040'0000U
				      : opc == 1U ? 0xc040'0000U
						  : 0x00c0'0000U;
			return form;
		}
		form.bytes = opc == 1U ? 8U : 4U;
		/* LDR w, LDR x, LDRSW as the register forms spell them. */
		form.access = opc == 0U   ? 0x8040'0000U
			      : opc == 1U ? 0xc040'0000U
					  : 0x8080'0000U;
		return form;
	}

	/* The other forms: unsigned offset, unscaled, post-index,
	 * unprivileged, pre-index and register offset. */
	const bool unsigned_offset = (word & 0x3b00'0000U) == 0x3900'0000U;
	if (!unsigned_offset && (word & 0x3b00'0000U) != 0x3800'0000U)
		return std::nullopt;
	const unsigned size = word >> 30;
	const unsigned opc = (word >> 22) & 3U;
	unsigned shift = size;
	if (vector) {
		/* Only the 16-byte access has opc 1x, and size 0 spells it. */
		if (opc >= 2U && size != 0U)
			return std::nullopt;
		if (opc >= 2U)
			shift = 4U;
		form.load = (opc & 1U) != 0U;
	} else {
		/* PRFM, and the reserved size and opcode pairs. */
		if (size == 3U && opc >= 2U)
			return std::nullopt;
		if (size == 2U && opc == 3U)
			return std::nullopt;
		form.load = opc != 0U;
	}
	form.bytes = static_cast<std::uint8_t>(1U << shift);
	form.access = word & 0xc0c0'0000U;
	if (unsigned_offset) {
		form.displacement = static_cast<std::int32_t>(
			static_cast<std::uint64_t>((word >> 10) & 0xfffU) << shift);
		return form;
	}
	const unsigned mode = (word >> 10) & 3U;
	if ((word & 0x0020'0000U) != 0U) {
		/* Register offset: the other cells of bit 21 hold the atomics,
		 * LDAPR, and the authenticated and undefined loads. */
		const unsigned option = (word >> 13) & 7U;
		if (mode != 2U || (option & 2U) == 0U)
			return std::nullopt;
		form.mode = Mode::register_offset;
		form.rm = static_cast<std::uint8_t>((word >> 16) & 31U);
		form.option = static_cast<std::uint8_t>(option);
		form.amount = static_cast<std::uint8_t>(
			(word & 0x1000U) != 0U ? shift : 0U);
		return form;
	}
	/* The unprivileged cell has no SIMD&FP form. */
	if (vector && mode == 2U)
		return std::nullopt;
	form.displacement = static_cast<std::int32_t>(
		detail::sign_extend((word >> 12) & 0x1ffU, 9));
	form.mode = mode == 1U ? Mode::post_index
			       : mode == 3U ? Mode::pre_index : Mode::offset;
	return form;
}


/* The ordered and atomic accesses: the legacy backend's guard (SP's 16-byte
 * alignment, then the natural alignment of the access unless the address is
 * SP's own), the probe, and the host's own word on the translated address.
 * The guard is stricter than the architecture's single-copy rule and never
 * laxer; what it declines is the helper's, which applies the rule. */
void lower_ordered(UnitBuilder &unit, std::uint32_t word,
		   const MemoryForm &form, std::uint32_t index) noexcept
{
	using Ordering = MemoryForm::Ordering;
	const bool sp_base = form.rn == 31U;
	const bool atomic = form.ordering == Ordering::atomic ||
			    form.ordering == Ordering::compare_swap;
	const bool write = form.ordering != Ordering::load;
	std::uint16_t sp_branch = no_word;
	if (sp_base && !unit.sp_proven()) {
		sp_branch = static_cast<std::uint16_t>(emit_sp_check(unit));
		unit.prove_sp();
	}
	const auto base = address_register(unit, form.rn, t0);
	emit_address(unit, base, form.displacement);
	/* An atomic through SP has the SP check alone (SP is 16-byte aligned
	 * and so aligned to any access). */
	std::uint16_t align_branch = no_word;
	const bool natural = atomic ? !sp_base : (!sp_base || form.displacement != 0);
	if (natural && form.bytes > 1U) {
		unit.emit(encode::and_low_bits(t1, t0, std::countr_zero(
							unsigned{form.bytes})));
		align_branch = static_cast<std::uint16_t>(
			unit.emit_forward(encode::compare_nonzero(t1),
					  FixupKind::condition19));
	}
	/* The alignment is the proof that the access is in one page. */
	const auto miss_branch =
		static_cast<std::uint16_t>(emit_probe(unit, write, form.bytes, true));
	const auto resume = static_cast<std::uint16_t>(unit.here());
	unit.emit(encode::add_shifted(t0, t0, t2, 0));
	/* The guest's word with its base on the host address; LDAPUR's and
	 * STLUR's offset is in the address already. */
	const bool unscaled = (word & 0x3f20'0c00U) == 0x1900'0000U;
	auto native = (word & ~((31U << 5) | 31U |
				(unscaled ? 0x1ffU << 12 : 0U))) |
		      (t0 << 5U);
	switch (form.ordering) {
	case Ordering::load: {
		const unsigned destination = data_destination(form.rt, t1);
		unit.emit(native | destination);
		if (is_virtual(form.rt))
			unit.store_guest(t1, form.rt);
		break;
	}
	case Ordering::store:
		unit.emit(native | data_source(unit, form.rt, t1));
		break;
	case Ordering::atomic: {
		/* Rs is read before Rt is written, so one guest register may
		 * name both. */
		const unsigned source = data_source(unit, form.rm, t1);
		const unsigned destination = data_destination(form.rt, t2);
		unit.emit((native & ~(31U << 16)) | (source << 16U) | destination);
		if (is_virtual(form.rt))
			unit.store_guest(t2, form.rt);
		break;
	}
	case Ordering::compare_swap: {
		/* Rs is compared and receives the old value; Rt is stored. */
		const unsigned compare = data_source(unit, form.rm, t1);
		const unsigned replacement = data_source(unit, form.rt, t2);
		unit.emit((native & ~(31U << 16)) | (compare << 16U) | replacement);
		if (is_virtual(form.rm))
			unit.store_guest(t1, form.rm);
		break;
	}
	case Ordering::none:
		unit.fail();
		return;
	}
	SiteRecord site;
	site.resume_word = resume;
	site.instruction = word;
	site.index = static_cast<std::uint8_t>(index);
	site.helper = form.slow;
	site.write = write;
	site.sp_base = sp_base;
	site.span = form.bytes;
	site.align = atomic && sp_base ? std::uint8_t{1} : form.bytes;
	unit.add_site(miss_branch, sp_branch, site, align_branch);
	if (write)
		unit.note_store(index);
}

/* DC ZVA: the block at the address, 64 bytes aligned and so in one page, is
 * written with zeros by four pair stores through the probe's translation. A
 * translation that fails is the instruction's memory fault, at the block's
 * address (as the legacy backend reports it). */
void lower_zero_block(UnitBuilder &unit, std::uint32_t word,
		      const MemoryForm &form, std::uint32_t index) noexcept
{
	constexpr unsigned block = 64;
	unsigned source = data_source(unit, form.rn, t0);
	if (unit.tbi()) {
		unit.emit(encode::ubfx(t0, source, 0, 56));
		source = t0;
	}
	unit.emit(encode::and_clear_low_six(t0, source));
	const auto miss_branch =
		static_cast<std::uint16_t>(emit_probe(unit, true, block, true));
	const auto resume = static_cast<std::uint16_t>(unit.here());
	unit.emit(encode::add_shifted(t0, t0, t2, 0));
	for (unsigned offset = 0; offset < block; offset += 16)
		unit.emit(encode::store_zero_pair(t0, static_cast<int>(offset)));
	SiteRecord site;
	site.resume_word = resume;
	site.instruction = word;
	site.index = static_cast<std::uint8_t>(index);
	site.helper = Helper::fault;
	site.write = true;
	site.span = block;
	unit.add_site(miss_branch, no_word, site);
	unit.note_store(index);
}

void lower_memory(UnitBuilder &unit, std::uint32_t word,
		  const MemoryForm &form, std::uint32_t index) noexcept
{
	if (form.zero_block) {
		lower_zero_block(unit, word, form, index);
		return;
	}
	if (form.ordering != MemoryForm::Ordering::none) {
		lower_ordered(unit, word, form, index);
		return;
	}
	using Mode = MemoryForm::Mode;
	const std::uint64_t pc = unit.pc() + 4U * std::uint64_t{index};
	const bool literal = form.mode == Mode::literal;
	const bool sp_base = !literal && form.rn == 31U;
	const bool write = !form.load;
	const unsigned span = form.structure ? form.span
			      : form.pair    ? 2U * form.bytes
					     : form.bytes;
	if (form.vector)
		unit.note_vectors();

	/* SP is checked before anything else of the access is observed, once for
	 * the accesses through it that nothing has changed it between. */
	std::uint16_t sp_branch = no_word;
	if (sp_base && !unit.sp_proven()) {
		sp_branch = static_cast<std::uint16_t>(emit_sp_check(unit));
		unit.prove_sp();
	}

	/* scratch0 = the address. `whole` says that the address proof covers
	 * the whole transfer, so that the probe need not look at its last byte:
	 * one byte; a literal whose bytes the compiler sees in one page; and an
	 * SP base, which is 16-byte aligned here, with a displacement the
	 * encoding holds whose transfer stays in its 16-byte block. */
	bool whole = span == 1U;
	if (literal) {
		const auto address =
			pc + static_cast<std::uint64_t>(
				     static_cast<std::int64_t>(form.displacement));
		unit.load_constant(t0, address);
		whole = whole || (address & (page_bytes - 1U)) + span <= page_bytes;
	} else if (form.mode == Mode::register_offset) {
		const auto base = address_register(unit, form.rn, t0);
		const auto offset = data_source(unit, form.rm, t1);
		unit.emit(encode::add_extended(t0, base, offset, form.option,
					       form.amount));
		if (unit.tbi())
			unit.emit(encode::ubfx(t0, t0, 0, 56));
	} else {
		const std::int64_t displacement =
			form.mode == Mode::post_index ? 0 : form.displacement;
		const auto base = address_register(unit, form.rn, t0);
		emit_address(unit, base, displacement);
		whole = whole ||
			(sp_base &&
			 (static_cast<std::uint64_t>(displacement) & 15U) + span <= 16U);
	}

	const auto miss_branch =
		static_cast<std::uint16_t>(emit_probe(unit, write, span, whole));

	/* After a refill the unit goes on at this label, with scratch0 the address
	 * and scratch2 the host's less the guest's. A pair has no register-offset
	 * form, so it first makes scratch0 the host address. A stored register
	 * that lives in the frame is loaded after the label: it reads the frame
	 * and nothing a refill could have changed. */
	const auto resume = static_cast<std::uint16_t>(unit.here());
	if (form.structure) {
		/* The guest's own word, on the host address: its registers are
		 * the host's q0-q31 as they are. */
		unit.emit(encode::add_shifted(t0, t0, t2, 0));
		unit.emit(structure_access(form.access));
	} else if (form.pair) {
		unit.emit(encode::add_shifted(t0, t0, t2, 0));
		unsigned first = form.rt;
		unsigned second = form.rt2;
		if (!form.vector) {
			if (form.load) {
				first = data_destination(form.rt, t1);
				second = data_destination(form.rt2, t2);
			} else {
				first = data_source(unit, form.rt, t1);
				second = data_source(unit, form.rt2, t2);
			}
		}
		unit.emit(pair_access(form.access, first, second, form.vector));
		if (form.load && !form.vector) {
			if (is_virtual(form.rt))
				unit.store_guest(t1, form.rt);
			if (is_virtual(form.rt2))
				unit.store_guest(t2, form.rt2);
		}
	} else if (form.vector) {
		unit.emit(register_access(form.access, form.rt, true));
	} else if (form.load) {
		unit.emit(register_access(form.access,
					  data_destination(form.rt, t1), false));
		if (is_virtual(form.rt))
			unit.store_guest(t1, form.rt);
	} else {
		unit.emit(register_access(form.access,
					  data_source(unit, form.rt, t1), false));
	}
	/* Writeback runs once, after the access: the label is before it. A load
	 * into its own base keeps the loaded value. */
	if (form.mode == Mode::pre_index || form.mode == Mode::post_index) {
		const bool loaded_base =
			form.load && !form.vector && form.rn != 31U &&
			(form.rn == form.rt || (form.pair && form.rn == form.rt2));
		if (form.post_register)
			emit_register_writeback(unit, form.rn, form.rm);
		else if (!loaded_base && form.displacement != 0)
			emit_writeback(unit, form.rn, form.displacement);
	}

	SiteRecord site;
	site.resume_word = resume;
	site.instruction = word;
	site.index = static_cast<std::uint8_t>(index);
	site.helper = form.structure ? Helper::structure
		      : form.pair    ? Helper::pair
				     : Helper::memory;
	site.write = write;
	site.sp_base = sp_base;
	site.span = static_cast<std::uint16_t>(span);
	unit.add_site(miss_branch, sp_branch, site);
	if (write)
		unit.note_store(index);
}

namespace {

/* One access of a run, in the form a run holds: no writeback, no register
 * offset, no literal, none of the ordered or atomic or structure forms. */
[[nodiscard]] bool run_form(const MemoryForm &form) noexcept
{
	return form.mode == MemoryForm::Mode::offset && !form.zero_block &&
	       !form.structure && form.ordering == MemoryForm::Ordering::none;
}

[[nodiscard]] constexpr std::int64_t access_span(const MemoryForm &form) noexcept
{
	return form.pair ? 2 * std::int64_t{form.bytes} : std::int64_t{form.bytes};
}

/* Whether the host has a word for the access at `offset` from the address in
 * a register: a pair's immediate holds -64 to 63 of its register size, and a
 * single's the scaled offset up to 4095 of its size or the unscaled one up to
 * 255 (the offsets here are not negative). */
[[nodiscard]] constexpr bool run_offset_encodes(const MemoryForm &form,
						std::int64_t offset) noexcept
{
	const std::int64_t size = form.bytes;
	if (form.pair)
		return offset % size == 0 && offset / size <= 63;
	return (offset % size == 0 && offset / size <= 4095) || offset <= 255;
}

/* LDR/STR x[rt] at [x[scratch0], #offset] with the size and opcode of the
 * guest's word: the scaled form where the offset is a multiple of the size,
 * else the unscaled one. */
[[nodiscard]] constexpr std::uint32_t offset_access(std::uint32_t bits,
						    unsigned rt, bool vector,
						    std::int64_t offset,
						    unsigned size) noexcept
{
	const std::uint32_t common = (vector ? 0x0400'0000U : 0U) |
				     (bits & 0xc0c0'0000U) | (t0 << 5U) | rt;
	if (offset % size == 0 && offset / size <= 4095)
		return 0x3900'0000U | common |
		       (static_cast<std::uint32_t>(offset / size) << 10U);
	return 0x3800'0000U | common |
	       (static_cast<std::uint32_t>(offset) << 12U);
}

/* LDP/STP x[rt], x[rt2], [x[scratch0], #offset]. */
[[nodiscard]] constexpr std::uint32_t pair_offset_access(
	std::uint32_t bits, unsigned rt, unsigned rt2, bool vector,
	std::int64_t offset, unsigned size) noexcept
{
	return 0x2900'0000U | (vector ? 0x0400'0000U : 0U) |
	       (bits & 0xc040'0000U) |
	       ((static_cast<std::uint32_t>(offset / size) & 0x7fU) << 15U) |
	       (rt2 << 10U) | (t0 << 5U) | rt;
}

} // namespace

std::size_t run_length(std::span<const RunMember> members) noexcept
{
	if (members.size() < 2 || !run_form(members[0].form))
		return 1;
	const auto &first = members[0].form;
	const auto limit = std::min(members.size(), maximum_run);
	std::int64_t low = first.displacement;
	std::int64_t high = low + access_span(first);
	std::size_t count = 0;
	for (std::size_t index = 0; index < limit; ++index) {
		const auto &form = members[index].form;
		if (!run_form(form) || form.rn != first.rn || form.load != first.load)
			break;
		/* A load into the base would move the address of the accesses
		 * after it, which the run computes once. */
		if (form.load && !form.vector && form.rn != 31U &&
		    (form.rt == form.rn || (form.pair && form.rt2 == form.rn)))
			break;
		const std::int64_t begin = form.displacement;
		const auto new_low = std::min(low, begin);
		const auto new_high = std::max(high, begin + access_span(form));
		if (new_high - new_low > 4096)
			break;
		bool encodes = true;
		for (std::size_t other = 0; other <= index && encodes; ++other)
			encodes = run_offset_encodes(
				members[other].form,
				std::int64_t{members[other].form.displacement} - new_low);
		if (!encodes)
			break;
		low = new_low;
		high = new_high;
		count = index + 1;
	}
	return count;
}

void lower_run(UnitBuilder &unit, std::span<const RunMember> members) noexcept
{
	if (members.size() < 2 || members.size() > maximum_run) {
		unit.fail();
		return;
	}
	const auto &first = members[0].form;
	const bool sp_base = first.rn == 31U;
	const bool write = !first.load;
	std::int64_t low = first.displacement;
	std::int64_t high = low + access_span(first);
	for (const auto &member : members) {
		low = std::min<std::int64_t>(low, member.form.displacement);
		high = std::max<std::int64_t>(
			high, member.form.displacement + access_span(member.form));
		if (member.form.vector)
			unit.note_vectors();
	}
	const auto span = static_cast<unsigned>(high - low);
	std::uint16_t sp_branch = no_word;
	if (sp_base && !unit.sp_proven()) {
		sp_branch = static_cast<std::uint16_t>(emit_sp_check(unit));
		unit.prove_sp();
	}
	const auto base = address_register(unit, first.rn, t0);
	emit_address(unit, base, low);
	/* An SP base is 16-byte aligned here, so a span inside one of its
	 * 16-byte blocks is inside one page. */
	const bool whole =
		span == 1U ||
		(sp_base && (static_cast<std::uint64_t>(low) & 15U) + span <= 16U);
	const auto miss_branch =
		static_cast<std::uint16_t>(emit_probe(unit, write, span, whole));
	const auto resume = static_cast<std::uint16_t>(unit.here());
	unit.emit(encode::add_shifted(t0, t0, t2, 0));
	for (const auto &member : members) {
		const auto &form = member.form;
		const std::int64_t offset = std::int64_t{form.displacement} - low;
		if (!run_offset_encodes(form, offset)) {
			unit.fail();
			return;
		}
		if (form.pair) {
			unsigned one = form.rt;
			unsigned two = form.rt2;
			if (!form.vector) {
				if (form.load) {
					one = data_destination(form.rt, t1);
					two = data_destination(form.rt2, t2);
				} else {
					one = data_source(unit, form.rt, t1);
					two = data_source(unit, form.rt2, t2);
				}
			}
			unit.emit(pair_offset_access(form.access, one, two, form.vector,
						     offset, form.bytes));
			if (form.load && !form.vector) {
				if (is_virtual(form.rt))
					unit.store_guest(t1, form.rt);
				if (is_virtual(form.rt2))
					unit.store_guest(t2, form.rt2);
			}
		} else if (form.vector) {
			unit.emit(offset_access(form.access, form.rt, true, offset,
						form.bytes));
		} else if (form.load) {
			unit.emit(offset_access(form.access,
						data_destination(form.rt, t1), false,
						offset, form.bytes));
			if (is_virtual(form.rt))
				unit.store_guest(t1, form.rt);
		} else {
			unit.emit(offset_access(form.access,
						data_source(unit, form.rt, t1), false,
						offset, form.bytes));
		}
		if (write)
			unit.note_store(member.index);
	}
	/* What the helper runs is the first access alone, and the unit leaves
	 * after it: the others run in the unit that begins at the next. */
	SiteRecord site;
	site.resume_word = resume;
	site.instruction = members[0].word;
	site.index = static_cast<std::uint8_t>(members[0].index);
	site.helper = first.pair ? Helper::pair : Helper::memory;
	site.write = write;
	site.sp_base = sp_base;
	site.span = static_cast<std::uint16_t>(span);
	unit.add_site(miss_branch, sp_branch, site);
}

} // namespace uml::cpu::arm64::jit::v2

/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * Fused guest TST (ANDS with XZR/WZR destination) followed by B.EQ or B.NE.
 *
 * Appended into the run section behind same_base.inc so no established gadget
 * moves or changes its 64-byte phase. Removes the threaded dispatch and the
 * `msr nzcv, x27` round-trip between TST and B.EQ/B.NE while still writing
 * architectural NZCV to x27.
 *
 * - test_register_branch: left offset in bits 31:16, right offset in bits
 *   47:32, inline suffix count in bits 63:48.
 * - test_immediate_branch: source offset in bits 15:0, 32-bit zero-extended
 *   immediate in bits 47:16, inline suffix count in bits 63:48.
 */

	.pushsection GADGET_SECTION_RUNS

gadget test_branch_begin

.macro test_branch_follow_link link
	ldp x8, _stream, [\link, #UML_GADGET_LINK_PAIR]
	ldurb w11, [_stream, #UML_GADGET_LINK_HEADER_COUNT]
	add x29, x29, x11
	tbnz x29, #63, 98f
	ldur x9, [_stream, #UML_GADGET_LINK_HEADER_PC]
	str x9, [_vcpu, #UML_GADGET_CPU_PC]
	mov w0, wzr
	b uml_arm64_gadget_leave
98:
	br x8
.endm

.macro test_branch_select linked, condition
	.if \linked
	csel x8, x19, x20, \condition
	test_branch_follow_link x8
	.else
	csel x9, x19, x20, \condition
	str x9, [_vcpu, #UML_GADGET_CPU_PC]
	mov w0, wzr
	b uml_arm64_gadget_leave
	.endif
.endm

.macro test_branch_inline_tail condition
	b.\condition 99f
	next_gadget
99:
	sub x29, x29, x20
	test_branch_follow_link x19
.endm

.macro test_register_branch bits64, width, name, condition, linked
	.if \linked
gadget test_register_branch_\width\()_\name\()_linked
	.else
gadget test_register_branch_\width\()_\name
	.endif
	ldr x8, [_stream], #8
	ldr x19, [_stream], #8
	ldr x20, [_stream]
	ubfx x10, x8, #16, #16
	ldr x15, [_vcpu, x10]
	ubfx x11, x8, #32, #16
	ldr x16, [_vcpu, x11]
	.if \bits64
	ands xzr, x15, x16
	.else
	ands wzr, w15, w16
	.endif
	mrs x27, nzcv
	test_branch_select \linked, \condition
.endm

.macro test_register_branch_inline bits64, width, name, condition
gadget test_register_branch_\width\()_\name\()_inline
	ldr x8, [_stream], #8
	ldr x19, [_stream], #8
	lsr x20, x8, #48
	ubfx x10, x8, #16, #16
	ldr x15, [_vcpu, x10]
	ubfx x11, x8, #32, #16
	ldr x16, [_vcpu, x11]
	.if \bits64
	ands xzr, x15, x16
	.else
	ands wzr, w15, w16
	.endif
	mrs x27, nzcv
	test_branch_inline_tail \condition
.endm

.macro test_immediate_branch bits64, width, name, condition, linked
	.if \linked
gadget test_immediate_branch_\width\()_\name\()_linked
	.else
gadget test_immediate_branch_\width\()_\name
	.endif
	ldr x8, [_stream], #8
	ldr x19, [_stream], #8
	ldr x20, [_stream]
	and x10, x8, #0xffff
	ldr x15, [_vcpu, x10]
	ubfx x11, x8, #16, #32
	.if \bits64
	ands xzr, x15, x11
	.else
	ands wzr, w15, w11
	.endif
	mrs x27, nzcv
	test_branch_select \linked, \condition
.endm

.macro test_immediate_branch_inline bits64, width, name, condition
gadget test_immediate_branch_\width\()_\name\()_inline
	ldr x8, [_stream], #8
	ldr x19, [_stream], #8
	lsr x20, x8, #48
	and x10, x8, #0xffff
	ldr x15, [_vcpu, x10]
	ubfx x11, x8, #16, #32
	.if \bits64
	ands xzr, x15, x11
	.else
	ands wzr, w15, w11
	.endif
	mrs x27, nzcv
	test_branch_inline_tail \condition
.endm

.macro subs_immediate_inplace_branch bits64, width, name, condition, linked
	.if \linked
gadget subs_immediate_inplace_branch_\width\()_\name\()_linked
	.else
gadget subs_immediate_inplace_branch_\width\()_\name
	.endif
	ldr x8, [_stream], #8
	ldr x19, [_stream], #8
	ldr x20, [_stream]
	and x10, x8, #0xffff
	ldr x15, [_vcpu, x10]
	ubfx x11, x8, #16, #24
	.if \bits64
	subs x15, x15, x11
	.else
	subs w15, w15, w11
	.endif
	str x15, [_vcpu, x10]
	mrs x27, nzcv
	test_branch_select \linked, \condition
.endm

.macro subs_immediate_inplace_branch_inline bits64, width, name, condition
gadget subs_immediate_inplace_branch_\width\()_\name\()_inline
	ldr x8, [_stream], #8
	ldr x19, [_stream], #8
	lsr x20, x8, #40
	and x10, x8, #0xffff
	ldr x15, [_vcpu, x10]
	ubfx x11, x8, #16, #24
	.if \bits64
	subs x15, x15, x11
	.else
	subs w15, w15, w11
	.endif
	str x15, [_vcpu, x10]
	mrs x27, nzcv
	test_branch_inline_tail \condition
.endm

.macro test_branch_pair name, condition
test_register_branch 1, x, \name, \condition, 0
test_register_branch 0, w, \name, \condition, 0
test_register_branch 1, x, \name, \condition, 1
test_register_branch 0, w, \name, \condition, 1
test_register_branch_inline 1, x, \name, \condition
test_register_branch_inline 0, w, \name, \condition
test_immediate_branch 1, x, \name, \condition, 0
test_immediate_branch 0, w, \name, \condition, 0
test_immediate_branch 1, x, \name, \condition, 1
test_immediate_branch 0, w, \name, \condition, 1
test_immediate_branch_inline 1, x, \name, \condition
test_immediate_branch_inline 0, w, \name, \condition
subs_immediate_inplace_branch 1, x, \name, \condition, 0
subs_immediate_inplace_branch 0, w, \name, \condition, 0
subs_immediate_inplace_branch 1, x, \name, \condition, 1
subs_immediate_inplace_branch 0, w, \name, \condition, 1
subs_immediate_inplace_branch_inline 1, x, \name, \condition
subs_immediate_inplace_branch_inline 0, w, \name, \condition
.endm

test_branch_pair eq, eq
test_branch_pair ne, ne

.purgem test_branch_pair
.purgem subs_immediate_inplace_branch_inline
.purgem subs_immediate_inplace_branch
.purgem test_immediate_branch_inline
.purgem test_immediate_branch
.purgem test_register_branch_inline
.purgem test_register_branch
.purgem test_branch_select
.purgem test_branch_inline_tail
.purgem test_branch_follow_link

gadget test_branch_end

	.popsection

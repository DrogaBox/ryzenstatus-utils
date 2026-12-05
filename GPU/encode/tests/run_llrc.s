# run_llrc(entry, regs): calls the code at `entry` with rdi, rsi, rdx, rcx and rbx taken from regs[0..4]
# (rbx is the AppleGVA builder cave A reads); afterwards regs[5] = rax.
	.text
	.globl	_run_llrc
_run_llrc:
	pushq	%rbp
	movq	%rsp, %rbp
	pushq	%rbx
	pushq	%r12
	movq	%rsi, %r12
	movq	%rdi, %rax
	movq	0(%r12), %rdi
	movq	8(%r12), %rsi
	movq	16(%r12), %rdx
	movq	24(%r12), %rcx
	movq	32(%r12), %rbx
	callq	*%rax
	movq	%rax, 40(%r12)
	popq	%r12
	popq	%rbx
	popq	%rbp
	retq

// Context switch for c3oroutines. C3 inline asm can't save the FP registers, so it lives here.
//
// void coro_switch(void** save_sp, void* new_sp)
//   Pushes the callee-saved registers, stores sp in *save_sp, loads new_sp, pops and returns into it.
// coro_trampoline
//   First "return address" of a new coroutine: calls fn(arg) with fn and arg taken from the restored frame.
//   The called function must never return.
//
// Frame layouts must match coro.c3 (Coro.init).

#if defined(__APPLE__)
#define SYM(name) "_" #name
#else
#define SYM(name) #name
#endif

#if defined(__aarch64__)

// AAPCS64 callee-saved: x19-x28, x29 (fp), x30 (lr), d8-d15. 20 slots, 160 bytes.
// x18 is the platform register (reserved on Apple), so it is never touched.
__asm__(
	".text\n"
	".p2align 2\n"
	".globl " SYM(coro_switch) "\n"
	SYM(coro_switch) ":\n"
	"	sub sp, sp, #160\n"
	"	stp x19, x20, [sp, #0]\n"
	"	stp x21, x22, [sp, #16]\n"
	"	stp x23, x24, [sp, #32]\n"
	"	stp x25, x26, [sp, #48]\n"
	"	stp x27, x28, [sp, #64]\n"
	"	stp x29, x30, [sp, #80]\n"
	"	stp d8, d9, [sp, #96]\n"
	"	stp d10, d11, [sp, #112]\n"
	"	stp d12, d13, [sp, #128]\n"
	"	stp d14, d15, [sp, #144]\n"
	"	mov x9, sp\n"
	"	str x9, [x0]\n"
	"	mov sp, x1\n"
	"	ldp x19, x20, [sp, #0]\n"
	"	ldp x21, x22, [sp, #16]\n"
	"	ldp x23, x24, [sp, #32]\n"
	"	ldp x25, x26, [sp, #48]\n"
	"	ldp x27, x28, [sp, #64]\n"
	"	ldp x29, x30, [sp, #80]\n"
	"	ldp d8, d9, [sp, #96]\n"
	"	ldp d10, d11, [sp, #112]\n"
	"	ldp d12, d13, [sp, #128]\n"
	"	ldp d14, d15, [sp, #144]\n"
	"	add sp, sp, #160\n"
	"	ret\n"
	"\n"
	".p2align 2\n"
	".globl " SYM(coro_trampoline) "\n"
	SYM(coro_trampoline) ":\n"
	"	mov x0, x19\n"
	"	blr x20\n"
	"	brk #0\n"
);

#elif defined(__x86_64__) && !defined(_WIN32)

// System V callee-saved: rbx, rbp, r12-r15, plus the MXCSR and x87 control words. 8 slots, 64 bytes.
__asm__(
	".text\n"
	".p2align 4\n"
	".globl " SYM(coro_switch) "\n"
	SYM(coro_switch) ":\n"
	"	pushq %rbp\n"
	"	pushq %rbx\n"
	"	pushq %r12\n"
	"	pushq %r13\n"
	"	pushq %r14\n"
	"	pushq %r15\n"
	"	subq $8, %rsp\n"
	"	stmxcsr (%rsp)\n"
	"	fnstcw 4(%rsp)\n"
	"	movq %rsp, (%rdi)\n"
	"	movq %rsi, %rsp\n"
	"	ldmxcsr (%rsp)\n"
	"	fldcw 4(%rsp)\n"
	"	addq $8, %rsp\n"
	"	popq %r15\n"
	"	popq %r14\n"
	"	popq %r13\n"
	"	popq %r12\n"
	"	popq %rbx\n"
	"	popq %rbp\n"
	"	ret\n"
	"\n"
	".p2align 4\n"
	".globl " SYM(coro_trampoline) "\n"
	SYM(coro_trampoline) ":\n"
	"	movq %rbx, %rdi\n"
	"	callq *%r12\n"
	"	ud2\n"
);

#else
#error "c3oroutines: unsupported platform (needs aarch64 or x86_64 System V)"
#endif

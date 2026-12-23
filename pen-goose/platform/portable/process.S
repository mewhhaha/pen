// Place wtime's flat position-independent image in the text section and
// connect its external branch to bridge(number, arguments) in process.c or,
// for a compiled game (GUEST_LIBRARY), in library.c.
#include "entry.h"
#ifdef __APPLE__
#define SYM(name) _##name
#else
#define SYM(name) name
#endif

    .text
#ifdef GUEST_LIBRARY
    .globl SYM(guest_image)
#define IMAGE SYM(guest_image)
#else
    .globl SYM(guest_enter)
#define IMAGE image
#define GUEST_TEXT 0
#endif
#ifdef __aarch64__
// A macro, since ';' starts a comment for Apple's ARM64 assembler.
    .macro host_stack_address reg
#ifdef __APPLE__
    adrp \reg, _host_stack@PAGE
    add \reg, \reg, _host_stack@PAGEOFF
#else
    adrp \reg, host_stack
    add \reg, \reg, :lo12:host_stack
#endif
    .endm
    .p2align 2
// Every register except x0 survives a request, as after a Linux svc. The
// guest checks its depth against a small stack of its own. Run the host on
// the thread's stack, as the kernel would run on another.
requests:
    stp x16, x17, [sp, #-16]!
    mov x17, sp
#ifndef GUEST_LIBRARY
    host_stack_address x16
    ldr x16, [x16]
    mov sp, x16
#endif
    sub sp, sp, #720
    stp x0, x1, [sp]
    stp x2, x3, [sp, #16]
    stp x4, x5, [sp, #32]
    stp x6, x7, [sp, #48]
    stp x8, x9, [sp, #64]
    stp x10, x11, [sp, #80]
    stp x12, x13, [sp, #96]
    stp x14, x15, [sp, #112]
    str x17, [sp, #128]
    stp x29, x30, [sp, #144]
    add x9, sp, #192
    st1 {v0.16b, v1.16b, v2.16b, v3.16b}, [x9], #64
    st1 {v4.16b, v5.16b, v6.16b, v7.16b}, [x9], #64
    st1 {v8.16b, v9.16b, v10.16b, v11.16b}, [x9], #64
    st1 {v12.16b, v13.16b, v14.16b, v15.16b}, [x9], #64
    st1 {v16.16b, v17.16b, v18.16b, v19.16b}, [x9], #64
    st1 {v20.16b, v21.16b, v22.16b, v23.16b}, [x9], #64
    st1 {v24.16b, v25.16b, v26.16b, v27.16b}, [x9], #64
    st1 {v28.16b, v29.16b, v30.16b, v31.16b}, [x9], #64
    mov x0, x8
    mov x1, sp
    bl SYM(bridge)
    add x9, sp, #192
    ld1 {v0.16b, v1.16b, v2.16b, v3.16b}, [x9], #64
    ld1 {v4.16b, v5.16b, v6.16b, v7.16b}, [x9], #64
    ld1 {v8.16b, v9.16b, v10.16b, v11.16b}, [x9], #64
    ld1 {v12.16b, v13.16b, v14.16b, v15.16b}, [x9], #64
    ld1 {v16.16b, v17.16b, v18.16b, v19.16b}, [x9], #64
    ld1 {v20.16b, v21.16b, v22.16b, v23.16b}, [x9], #64
    ld1 {v24.16b, v25.16b, v26.16b, v27.16b}, [x9], #64
    ld1 {v28.16b, v29.16b, v30.16b, v31.16b}, [x9], #64
    ldr x1, [sp, #8]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldp x6, x7, [sp, #48]
    ldp x8, x9, [sp, #64]
    ldp x10, x11, [sp, #80]
    ldp x12, x13, [sp, #96]
    ldp x14, x15, [sp, #112]
    ldr x17, [sp, #128]
    ldp x29, x30, [sp, #144]
    mov sp, x17
    ldp x16, x17, [sp], #16
    ret
#ifndef GUEST_LIBRARY
// reserve_enter(state, array, bytes) calls back into the guest from inside
// an import. Its saved registers end the guest's stack, so continue there
// and keep nested requests below the host frames already in use.
    .globl SYM(reserve_enter)
SYM(reserve_enter):
    stp x29, x30, [sp, #-32]!
    host_stack_address x9
    ldr x10, [x9]
    str x10, [sp, #16]
    mov x10, sp
    str x10, [x9]
    mov sp, x0
    ldr x9, [x0, #80]
    blr x9
    host_stack_address x9
    ldr x10, [x9]
    mov sp, x10
    ldr x10, [sp, #16]
    str x10, [x9]
    ldp x29, x30, [sp], #32
    ret
// The image expects the initial Linux stack: one argument, no environment.
SYM(guest_enter):
    sub sp, sp, #32
    mov x0, #1
    str x0, [sp]
    adr x0, program
    stp x0, xzr, [sp, #8]
    str xzr, [sp, #24]
    // Startup makes requests before it moves to the guest's own stack.
    host_stack_address x9
    sub x10, sp, #256, lsl #12
    str x10, [x9]
    b image + GUEST_ENTRY
program:
    .asciz "pen"
#endif
    .p2align 12
IMAGE:
#ifdef GUEST_LIBRARY
    .incbin "guest.bin", 0, GUEST_TEXT
#endif
    b requests
    .incbin "guest.bin", GUEST_TEXT + 4
#else
    .p2align 4
// Every register except rax, rcx and r11 survives a Linux syscall. Keep
// all of them, and give the C code its shadow space and aligned stack.
requests:
    pushq %rbp
    movq %rsp, %rbp
    pushq %rcx
    pushq %rdx
    pushq %rsi
    pushq %rdi
    pushq %r8
    pushq %r9
    pushq %r10
    pushq %r11
    andq $-16, %rsp
    subq $336, %rsp
    movdqu %xmm0, 80(%rsp)
    movdqu %xmm1, 96(%rsp)
    movdqu %xmm2, 112(%rsp)
    movdqu %xmm3, 128(%rsp)
    movdqu %xmm4, 144(%rsp)
    movdqu %xmm5, 160(%rsp)
    movdqu %xmm6, 176(%rsp)
    movdqu %xmm7, 192(%rsp)
    movdqu %xmm8, 208(%rsp)
    movdqu %xmm9, 224(%rsp)
    movdqu %xmm10, 240(%rsp)
    movdqu %xmm11, 256(%rsp)
    movdqu %xmm12, 272(%rsp)
    movdqu %xmm13, 288(%rsp)
    movdqu %xmm14, 304(%rsp)
    movdqu %xmm15, 320(%rsp)
    movq %rdi, 32(%rsp)
    movq %rsi, 40(%rsp)
    movq %rdx, 48(%rsp)
    movq %r10, 56(%rsp)
    movq %r8, 64(%rsp)
    movq %r9, 72(%rsp)
#ifdef _WIN32
    movq %rax, %rcx
    leaq 32(%rsp), %rdx
#else
    movq %rax, %rdi
    leaq 32(%rsp), %rsi
#endif
    callq SYM(bridge)
    movdqu 80(%rsp), %xmm0
    movdqu 96(%rsp), %xmm1
    movdqu 112(%rsp), %xmm2
    movdqu 128(%rsp), %xmm3
    movdqu 144(%rsp), %xmm4
    movdqu 160(%rsp), %xmm5
    movdqu 176(%rsp), %xmm6
    movdqu 192(%rsp), %xmm7
    movdqu 208(%rsp), %xmm8
    movdqu 224(%rsp), %xmm9
    movdqu 240(%rsp), %xmm10
    movdqu 256(%rsp), %xmm11
    movdqu 272(%rsp), %xmm12
    movdqu 288(%rsp), %xmm13
    movdqu 304(%rsp), %xmm14
    movdqu 320(%rsp), %xmm15
    leaq -64(%rbp), %rsp
    popq %r11
    popq %r10
    popq %r9
    popq %r8
    popq %rdi
    popq %rsi
    popq %rdx
    popq %rcx
    popq %rbp
    retq
#ifndef GUEST_LIBRARY
// The image expects the initial Linux stack: one argument, no environment.
SYM(guest_enter):
#ifdef _WIN32
    // Generated frames can step over a guard page. Commit the stack first.
    movl $8192, %ecx
    movq %rsp, %rax
probe:
    subq $4096, %rax
    testb %al, (%rax)
    decl %ecx
    jnz probe
#endif
    andq $-16, %rsp
    subq $32, %rsp
    movq $1, (%rsp)
    leaq program(%rip), %rax
    movq %rax, 8(%rsp)
    movq $0, 16(%rsp)
    movq $0, 24(%rsp)
    jmp image + GUEST_ENTRY
program:
    .asciz "pen"
#endif
    .p2align 12
IMAGE:
#ifdef GUEST_LIBRARY
    .incbin "guest.bin", 0, GUEST_TEXT
#endif
    .byte 0xe9
    .long requests - . - 4
    .incbin "guest.bin", GUEST_TEXT + 5
#endif
#ifdef __linux__
    .section .note.GNU-stack,"",%progbits
#endif

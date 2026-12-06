/* Minimal raw-syscall launch trampolines. A vfork child must never touch
 * the parent's stack; clone3 can return to the child on a different stack. */
#include <asm/unistd.h>
.text
.globl raw_vfork_exec
.type raw_vfork_exec, @function
raw_vfork_exec:
    mov $__NR_vfork, %eax
    syscall
    test %rax, %rax
    jnz .Lvfork_return
    mov $__NR_execve, %eax
    syscall
    mov $127, %edi
    mov $__NR_exit, %eax
    syscall
    ud2
.Lvfork_return:
    ret
.size raw_vfork_exec, .-raw_vfork_exec

.globl raw_clone3_exec
.type raw_clone3_exec, @function
raw_clone3_exec:
    mov %rcx, %r9
    mov $__NR_clone3, %eax
    syscall
    test %rax, %rax
    jnz .Lclone_return
    mov %rdx, %rdi
    mov %r9, %rsi
    mov %r8, %rdx
    mov $__NR_execve, %eax
    syscall
    mov $127, %edi
    mov $__NR_exit, %eax
    syscall
    ud2
.Lclone_return:
    ret
.size raw_clone3_exec, .-raw_clone3_exec
.section .note.GNU-stack,"",@progbits

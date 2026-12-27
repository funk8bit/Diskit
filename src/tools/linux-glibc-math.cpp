// Linking the Swift libraries here binds these functions to this host's glibc
// (2.43 and 2.44), so the program would not start on a machine with an older
// one. Each is sent to the version every x86-64 glibc has. To see what a program
// needs: objdump -T <program> | grep GLIBC_
__asm__(R"(
.macro earliest names:vararg
.irp name, \names
    .symver earliest_\name, \name@GLIBC_2.2.5
    .globl \name
    .hidden \name
    .type \name, @function
\name:
    jmp *earliest_\name@GOTPCREL(%rip)
.endr
.endm
.text
earliest acosf, acoshf, asinf, atan2f, atanhf, cosh, coshf, lgammaf_r, log10f
earliest remainder, remainderf, sinh, sinhf, sqrtf, tgammaf
)");

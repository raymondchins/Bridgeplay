// arm64 instruction decoders
#ifndef NOTPROTON_UTIL_A64_H
#define NOTPROTON_UTIL_A64_H

#include <stdint.h>

#define A64_SP  31u

// LDR Wt/Xt,[Xn,#imm], unsigned offset, scaled to bytes.
static inline int a64_ldr_uimm(uint32_t w, int wide, uint32_t *rn, uint32_t *rt,
                               uint32_t *off) {
    uint32_t op = wide ? 0xF9400000u : 0xB9400000u;
    if ((w & 0xFFC00000u) != op) return 0;
    *rt  = w & 0x1Fu;
    *rn  = (w >> 5) & 0x1Fu;
    *off = ((w >> 10) & 0xFFFu) * (wide ? 8u : 4u);
    return 1;
}

// TBZ/TBNZ Rt,#bit.
static inline int a64_tbz(uint32_t w, uint32_t *rt, uint32_t *bit) {
    if ((w & 0x7E000000u) != 0x36000000u) return 0;
    *rt  = w & 0x1Fu;
    *bit = ((w >> 26) & 0x20u) | ((w >> 19) & 0x1Fu);
    return 1;
}

// x19-x28 keep their values across a call.
static inline int a64_callee_saved(uint32_t r) {
    return r >= 19 && r <= 28;
}

// CBZ/CBNZ Rt.
static inline int a64_cbz(uintptr_t pc, uint32_t w, uint32_t *rt, uintptr_t *target) {
    if ((w & 0x7E000000u) != 0x34000000u) return 0;
    int64_t imm = (int64_t)(((w >> 5) & 0x7FFFFu) ^ 0x40000u) - 0x40000;
    *rt = w & 0x1Fu;
    *target = pc + (uintptr_t)(imm * 4);
    return 1;
}

// TBZ/TBNZ branch target.
static inline uintptr_t a64_tbz_target(uintptr_t pc, uint32_t w) {
    int64_t imm = (int64_t)(((w >> 5) & 0x3FFFu) ^ 0x2000u) - 0x2000;
    return pc + (uintptr_t)(imm * 4);
}

// MOV Xd,Xm, which assembles as ORR Xd,XZR,Xm.
static inline int a64_mov(uint32_t w, uint32_t *rd, uint32_t *rm) {
    if ((w & 0xFFE0FFE0u) != 0xAA0003E0u) return 0;
    *rd = w & 0x1Fu;
    *rm = (w >> 16) & 0x1Fu;
    return 1;
}

// ADD Xd,Xn,#imm without the 12-bit shift.
static inline int a64_add_imm(uint32_t w, uint32_t *rd, uint32_t *rn, uint32_t *imm) {
    if ((w & 0xFFC00000u) != 0x91000000u) return 0;
    *rd  = w & 0x1Fu;
    *rn  = (w >> 5) & 0x1Fu;
    *imm = (w >> 10) & 0xFFFu;
    return 1;
}

// MOV Wd,#imm16.
static inline int a64_movz32(uint32_t w, uint32_t *rd, uint32_t *imm) {
    if ((w & 0xFFE00000u) != 0x52800000u) return 0;
    *rd  = w & 0x1Fu;
    *imm = (w >> 5) & 0xFFFFu;
    return 1;
}

// ADD Xd,Xn,Xm.
static inline int a64_add_reg(uint32_t w, uint32_t *rd, uint32_t *rn, uint32_t *rm) {
    if ((w & 0xFFE0FC00u) != 0x8B000000u) return 0;
    *rd = w & 0x1Fu;
    *rn = (w >> 5) & 0x1Fu;
    *rm = (w >> 16) & 0x1Fu;
    return 1;
}

// ADD Xd,Xn,Xm,LSL #imm.
static inline int a64_add_lsl(uint32_t w, uint32_t *rd, uint32_t *rn, uint32_t *shift) {
    if ((w & 0xFFE00000u) != 0x8B000000u) return 0;
    *rd    = w & 0x1Fu;
    *rn    = (w >> 5) & 0x1Fu;
    *shift = (w >> 10) & 0x3Fu;
    return 1;
}

static inline int a64_bl(uintptr_t pc, uint32_t w, uintptr_t *target) {
    if ((w & 0xFC000000u) != 0x94000000u) return 0;
    // Sign-extend 26 bits without signed left-shift overflow.
    int64_t imm = (int64_t)((w & 0x03FFFFFFu) ^ 0x2000000u) - 0x2000000;
    *target = pc + (uintptr_t)(imm * 4);
    return 1;
}

#endif // NOTPROTON_UTIL_A64_H

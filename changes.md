

# VMX/VSX Integration — lvx / stvx — Change Log

## Overview

This change set adds VMX (AltiVec) lvx and stvx instruction support to the
Microwatt Power ISA core, targeting Power ISA 3.1 Book I compliance. The
implementation routes VMX loads and stores through the existing loadstore1
unit using a two-cycle micro-op split, adds a 128-bit register file extension
(hi-lane bank), and wires MSR[VEC] gating for the Vector Unavailable exception.

---
# Modified files:   
              common.vhdl
              core.vhdl
        	    core_debug.vhdl
        	    decode1.vhdl
        	    decode2.vhdl
        	    decode_types.vhdl
        	    execute1.vhdl
        	    insn_helpers.vhdl
        	    loadstore1.vhdl
        	    predecode.vhdl
        	    register_file.vhdl
        	    writeback.vhdl
              
  ----

## ISA References

 VSX Register architecture (FPR / VR overlap)  Book I 7.2 — VSX Registers > 7.2.1.1 Floating-Point Registers, 7.2.1.2 *Vector Registers (pg no: 485 )
 Instruction encoding formats  Book I 1.6 — Instruction Formats (pg no: 10) 
 MSR[VEC] and Vector Unavailable interrupt  Book III 4.2.1 — Machine State Register (pg no: 1076 )
 lvx — Load Vector Indexed (pg no: 262) 
 stvx — Store Vector Indexed (pg no: 265 )

---

## Register File Architecture

```
Bank   Width   Indices   Architectural mapping
─────────────────────────────────────────────────────────────────
bank0  64-bit  0–63      GPR  0–63
bank1  64-bit  0–63      FPR  0–31 (= VSR  0–31 lo-lane)
                         VR   0–31 mapped at indices 32–63
                              (= VSR 32–63 lo-lane)
bank2  64-bit  0–63      VSR  0–63 hi-lane
                         VR   0–31 hi-lane at indices 32–63
```

Per Power ISA Book I 7.2 (p.485):
- VSR 0–31 share storage with FPR 0–31: lo-lane = FPR, hi-lane = bank2[0-31]
- VSR 32–63 share storage with VR 0–31: lo-lane = bank1[32-63], hi-lane = bank2[32-63]
- A 128-bit VR read returns { bank2[idx], bank1[idx] } (hi:lo)

---

## decode_types.vhdl

### New insn_code Layout

The enumeration now contains 768 entries with all block boundaries at
power-of-2 positions, enabling simple comparisons in decode logic.

```
Range      Size   Sub-group                Boundary constant
──────────────────────────────────────────────────────────────────────
  0–127    128    No-RB / no-FPR           —
128–247    120    RB operand               INSN_first_rb        = 128
248–255      8    RC operand (maddld…)     INSN_first_rc        = 248

256–271     16    VMX loads  (lvx + 15)    INSN_first_vmx       = 256
272–287     16    VMX stores (stvx + 15)   INSN_first_vmx_store = 272
288–319     32    VMX arith/logic          INSN_first_vmx_arith = 288
320–383     64    VMX reserved             —

384–391      8    FP MLS-prefixable        INSN_first_frs       = 384
                                           INSN_first_fp_mls    = 384
392–423     32    FP non-MLS + misc        INSN_first_fp_nonmls = 392
424–471     48    FP FRA / FRB             INSN_first_frab      = 424
472–511     40    FP FRA+FRB+FRC + rsvd    INSN_first_frabc     = 472

512–575     64    VSX logical (xxlor…)     INSN_first_vsx       = 512
                                           INSN_first_vsx_log   = 512
576–639     64    VSX FP arithmetic        INSN_first_vsx_fp    = 576
640–703     64    VSX integer              INSN_first_vsx_int   = 640
704–767     64    VSX permute / splat      INSN_first_vsx_perm  = 704
```

### Changes
- INSN_stvx moved from index 257 > 272 (start of VMX-store sub-group)
- VMX block expanded from 8 > 128 slots (256–383)
- FP block shifted from 264–363 > 384–511  (128 slots, same content)
- VSX block expanded from 1 entry > 256 slots (512–767) across four
  named 64-slot sub-groups
- All stale comment numbers corrected
- New constants added: INSN_first_vmx_arith, INSN_first_fp_mls,
  INSN_first_fp_nonmls, INSN_first_vsx_log, INSN_first_vsx_fp,
  INSN_first_vsx_int, INSN_first_vsx_perm

### Adding a future VMX / VSX instruction
Replace any INSN_pad_vmxl_NNN / INSN_pad_vmxa_NNN / INSN_pad_vsxl_NNN
etc. entry with the real instruction name. No renumbering, no constant
changes, as long as the target sub-group has free slots.

---

## register_file.vhdl

### Added
- Generics HAS_VEC and HAS_VSX
- bank2 — 64-entry × 64-bit array for VSR hi-lane storage
- Signals prev_write_data_hi, fwd_1_hi / fwd_2_hi / fwd_3_hi for hi-lane forwarding
- 128-bit data_1 / data_2 / data_3 read-data signals (lo = bits 63:0, hi = bits 127:64)
- d_out.read1_data_hi / read2_data_hi / read3_data_hi — hi-lane outputs to decode2
- w_in.write_data_hi and w_in.is_VEC — hi-lane write path

---

## decode1.vhdl

### Added
- INSN_lvx and INSN_stvx decode entries under opcode 31, XO 0x0CE / 0x1CE
- facility set to VMX for both instructions
- repeat set to DRSP (two-cycle micro-op split)
- input_reg_c set to VRS for stvx (source VR)
- output_reg_a set to VRT for lvx (destination VR)
- insn_lvx / insn_stvx report strings in decode log
- VMX/VSX facility guard on reg_3_addr(0) toggle in the DRSP second
  micro-op path — VMX uses the same logical VR index across both cycles

---

## decode2.vhdl

### Added
- Generics HAS_VEC and HAS_VSX
- VRA case in decode_input_reg_a
- VRB case in decode_input_reg_b
- VRS case in decode_input_reg_c
- VRT case in decode_output_reg — calls vr_to_gspr
- Hi-lane register read: r_in.read1/2/3_data_hi > v.e.read_data1/2/3_hi
  gated on facility = VMX or VSX and HAS_VSX or HAS_VEC
- r_out.fac driven from d_in.decode.facility to inform the register file
  which bank to read
- VMX/VSX facility guard on dec_c.reg(0) toggle in DRSP path — VMX uses
  the same logical VR index across both micro-op cycles; only the bank differs
- VMX/VSX facility guard on DRTP RA=RT and odd-register illegal-form checks
  to avoid false traps on lvx / stvx

---

## execute1.vhdl

### Added
- MSR[VEC] check: when fac = VMX and MSR[VEC] = 0, raises Vector
  Unavailable interrupt (intr_vec := 16#F20#) per Book III §4.2.1
- is_VEC flag forwarded to loadstore1 on the execute > load-store bus
- data_hi (hi-lane of source VR) forwarded to loadstore1 for stvx
- MSR_VEC constant: bit position (63 - 38)

---

## loadstore1.vhdl

### Added
- is_VEC flag in the load-store request record
- EA masking for lvx / stvx: addr(3 downto 0) := "0000"` on first
  micro-op only; second micro-op address is derived from saved masked
  addr0 + 8
- Store data mux: beat-2 of stvx selects l_in.data_hi (hi-lane of VRS)
- Load writeback: beat-1 of lvx buffers the dcache result into vec_lo_data
  and suppresses the register write; beat-2 writes both lo and hi lanes to
  the register file

---

## writeback.vhdl

### Added
- write_data_hi forwarded to register file for lvx writeback
- is_VEC set on the writeback bus when writing a VR result
- Two-beat writeback sequencing: beat-1 suppressed, beat-2 writes both lanes

---

## insn_helpers.vhdl

### Added
- insn_vrt — extract VRT field (bits 25:21) for VMX load destination
- insn_vra — extract VRA field (bits 20:16) for VMX EA base register
- insn_vrb — extract VRB field (bits 15:11) for VMX EA index register
- insn_vrs — extract VRS field (bits 25:21) for VMX store source

---

## common.vhdl

### Added
- MSR_VEC : integer := (63 - 38) — bit position of MSR[VEC]
- VMX and VSX facility enum values
- VRA, VRB, VRS, VRT input/output register type enum values
- vr_to_gspr — maps VR index (0–31) to GSPR index with bank bit set
- HAS_VEC / HAS_VSX generics propagated through LoadStore1ToWritebackType,
  WritebackToRegisterFileType, Execute1ToLoadStore1Type
- write_data_hi and is_VEC fields in writeback and loadstore bus records
- read1_data_hi / read2_data_hi / read3_data_hi in RegisterFileToDecode2Type
- read_data1_hi / read_data2_hi / read_data3_hi in Decode2ToExecute1Type

---

## predecode.vhdl

### Added
- Opcode 31 XO 0x0CE (lvx) and XO 0x1CE (stvx) recognized as valid
  two-cycle VMX instructions with repeat set to DRSP

---

## core.vhdl / core_debug.vhdl

### Added
- HAS_VEC and HAS_VSX generics threaded through core and debug module
- Hi-lane bus signals wired between register file, decode2, execute1,
  loadstore1, and writeback

---

## Test Specification — vsx.c

Four tests covering lvx and stvx correctness:
 1 Vector Unavailable exception
 2 Basic 128-bit round-trip
 3 EA alignment mask
 4 Independent round-trip on v2

### Result
```
test 01:PASS
test 02:PASS
test 03:PASS
test 04:PASS
ALL PASS
```
  

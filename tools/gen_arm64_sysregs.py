#!/usr/bin/env python3
"""Writes src/assembler/arm64_sysregs.sig from the register list of the compiler (MIT).

    python tools/gen_arm64_sysregs.py <sig>/src/codegen/aarch64/encoding.sig src/assembler/arm64_sysregs.sig
"""
import re
import sys

ROW = re.compile(r"pub const (@\"[^\"]+\"|\w+): System = \.\{ \.op0 = (\w+), \.op1 = (\w+), \.CRn = (\w+), \.CRm = (\w+), \.op2 = (\w+) \}")
found = {}
for name, *v in ROW.findall(open(sys.argv[1], encoding="utf-8").read()):
    found[name.replace('@"', "").strip('"').lower()] = tuple(int(x, 0) for x in v)
if len(found) < 200:
    sys.exit("only %d registers: has the format changed?" % len(found))
# What that list lacks.
more = {
    "gcspr_el0": (3, 3, 2, 5, 1), "gcspr_el1": (3, 0, 2, 5, 1), "gcscr_el1": (3, 0, 2, 5, 0), "gcscre0_el1": (3, 0, 2, 5, 2),
    "fpmr": (3, 3, 4, 4, 2), "tpidr2_el0": (3, 3, 13, 0, 5), "smcr_el1": (3, 0, 1, 2, 6), "zcr_el1": (3, 0, 1, 2, 0),
    "zcr_el2": (3, 4, 1, 2, 0), "zcr_el3": (3, 6, 1, 2, 0), "svcr": (3, 3, 4, 2, 2), "id_aa64zfr0_el1": (3, 0, 0, 4, 4),
    "id_aa64smfr0_el1": (3, 0, 0, 4, 5), "id_aa64fpfr0_el1": (3, 0, 0, 4, 7), "id_aa64isar2_el1": (3, 0, 0, 6, 2),
    "id_aa64isar3_el1": (3, 0, 0, 6, 3), "id_aa64mmfr3_el1": (3, 0, 0, 7, 3), "id_aa64mmfr4_el1": (3, 0, 0, 7, 4),
    "id_aa64pfr2_el1": (3, 0, 0, 4, 2), "cntfrq_el0": (3, 3, 14, 0, 0), "cntpct_el0": (3, 3, 14, 0, 1), "cntvct_el0": (3, 3, 14, 0, 2),
    "cntpctss_el0": (3, 3, 14, 0, 5), "cntvctss_el0": (3, 3, 14, 0, 6), "cntp_tval_el0": (3, 3, 14, 2, 0), "cntp_ctl_el0": (3, 3, 14, 2, 1),
    "cntp_cval_el0": (3, 3, 14, 2, 2), "cntv_tval_el0": (3, 3, 14, 3, 0), "cntv_ctl_el0": (3, 3, 14, 3, 1), "cntv_cval_el0": (3, 3, 14, 3, 2),
    "cntkctl_el1": (3, 0, 14, 1, 0), "cnthctl_el2": (3, 4, 14, 1, 0), "cntvoff_el2": (3, 4, 14, 0, 3), "cnthp_tval_el2": (3, 4, 14, 2, 0),
    "cnthp_ctl_el2": (3, 4, 14, 2, 1), "cnthp_cval_el2": (3, 4, 14, 2, 2), "cntps_tval_el1": (3, 7, 14, 2, 0), "cntps_ctl_el1": (3, 7, 14, 2, 1),
    "cntps_cval_el1": (3, 7, 14, 2, 2), "pmccntr_el0": (3, 3, 9, 13, 0), "pmcr_el0": (3, 3, 9, 12, 0), "pmcntenset_el0": (3, 3, 9, 12, 1),
    "pmcntenclr_el0": (3, 3, 9, 12, 2), "pmovsclr_el0": (3, 3, 9, 12, 3), "pmselr_el0": (3, 3, 9, 12, 5), "pmxevtyper_el0": (3, 3, 9, 13, 1),
    "pmxevcntr_el0": (3, 3, 9, 13, 2), "pmuserenr_el0": (3, 3, 9, 14, 0), "pmccfiltr_el0": (3, 3, 14, 15, 7), "pmintenset_el1": (3, 0, 9, 14, 1),
    "pmintenclr_el1": (3, 0, 9, 14, 2), "mdscr_el1": (2, 0, 0, 2, 2), "oslar_el1": (2, 0, 1, 0, 4), "oslsr_el1": (2, 0, 1, 1, 4),
    "osdlr_el1": (2, 0, 1, 3, 4), "mdccsr_el0": (2, 3, 0, 1, 0), "dbgdtr_el0": (2, 3, 0, 4, 0), "dbgdtrtx_el0": (2, 3, 0, 5, 0),
    "dbgdtrrx_el0": (2, 3, 0, 5, 0), "mdrar_el1": (2, 0, 1, 0, 0), "icc_iar1_el1": (3, 0, 12, 12, 0), "icc_eoir1_el1": (3, 0, 12, 12, 1),
    "icc_hppir1_el1": (3, 0, 12, 12, 2), "icc_bpr1_el1": (3, 0, 12, 12, 3), "icc_ctlr_el1": (3, 0, 12, 12, 4), "icc_sre_el1": (3, 0, 12, 12, 5),
    "icc_igrpen0_el1": (3, 0, 12, 12, 6), "icc_igrpen1_el1": (3, 0, 12, 12, 7), "icc_pmr_el1": (3, 0, 4, 6, 0), "icc_dir_el1": (3, 0, 12, 11, 1),
    "icc_rpr_el1": (3, 0, 12, 11, 3), "icc_sgi1r_el1": (3, 0, 12, 11, 5), "icc_sre_el2": (3, 4, 12, 9, 5), "icc_sre_el3": (3, 6, 12, 12, 5),
    "ich_hcr_el2": (3, 4, 12, 11, 0), "ich_vtr_el2": (3, 4, 12, 11, 1),
}
more.update({"nzcv": (3, 3, 4, 2, 0), "daif": (3, 3, 4, 2, 1), "dit": (3, 3, 4, 2, 5), "ssbs": (3, 3, 4, 2, 6), "tco": (3, 3, 4, 2, 7),
             "pan": (3, 0, 4, 2, 3), "uao": (3, 0, 4, 2, 4), "spsel": (3, 0, 4, 2, 0), "allint": (3, 0, 4, 3, 0), "fpsr": (3, 3, 4, 4, 1),
             "sp_el0": (3, 0, 4, 1, 0), "sp_el1": (3, 4, 4, 1, 0), "sp_el2": (3, 6, 4, 1, 0), "elr_el1": (3, 0, 4, 0, 1),
             "elr_el2": (3, 4, 4, 0, 1), "elr_el3": (3, 6, 4, 0, 1), "spsr_el1": (3, 0, 4, 0, 0), "spsr_el2": (3, 4, 4, 0, 0),
             "spsr_el3": (3, 6, 4, 0, 0), "dspsr_el0": (3, 3, 4, 5, 0), "dlr_el0": (3, 3, 4, 5, 1), "esr_el1": (3, 0, 5, 2, 0),
             "far_el1": (3, 0, 6, 0, 0), "par_el1": (3, 0, 7, 4, 0), "rndr": (3, 3, 2, 4, 0), "rndrrs": (3, 3, 2, 4, 1)})
for i in range(16):
    more["dbgbvr%d_el1" % i] = (2, 0, 0, i, 4)
    more["dbgbcr%d_el1" % i] = (2, 0, 0, i, 5)
    more["dbgwvr%d_el1" % i] = (2, 0, 0, i, 6)
    more["dbgwcr%d_el1" % i] = (2, 0, 0, i, 7)
for i in range(31):
    more["pmevcntr%d_el0" % i] = (3, 3, 14, 8 + i // 8, i % 8)
    more["pmevtyper%d_el0" % i] = (3, 3, 14, 12 + i // 8, i % 8)
for i in range(16):
    more["ich_lr%d_el2" % i] = (3, 4, 12, 12 + i // 8, i % 8)
for k, v in more.items():
    if k in found and found[k] != v:
        sys.exit("%s: %r here, %r in the list" % (k, v, found[k]))
    found[k] = v
out = ["//! The system registers of ARM64 by name.", "//!", "//! Made by tools/gen_arm64_sysregs.py; change the script, not this file.", "",
       "/// op0, op1, CRn, CRm and op2 as they stand in bits 5 to 20 of `mrs` and `msr`.",
       "pub const Register = struct { name: []const u8, bits: u16 };", "", "/// Sorted by name.", "pub const list = [_]Register{"]
for k in sorted(found):
    o0, o1, n, m, o2 = found[k]
    out.append('    .{ .name = "%s", .bits = 0x%04x },' % (k, o0 << 14 | o1 << 11 | n << 7 | m << 3 | o2))
out += ["};", ""]
open(sys.argv[2], "w", encoding="utf-8", newline="\n").write("\n".join(out))
print(len(found), "registers")

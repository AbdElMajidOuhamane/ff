const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const sandbox = @import("sandbox.zig");

// Deterministic fuzzer for seccomp BPF program evaluation and Landlock ABI negotiation.

pub const events_smoke: usize = 15_000;
pub const events_default: ?usize = null;

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = gpa;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();

    var arm_prog: [sandbox.MAX_BPF_INSNS]sandbox.SockFilter = undefined;
    const arm_len = try sandbox.buildSeccompProgram(.aarch64, &arm_prog);
    const arm = arm_prog[0..arm_len];

    var x64_prog: [sandbox.MAX_BPF_INSNS]sandbox.SockFilter = undefined;
    const x64_len = try sandbox.buildSeccompProgram(.x86_64, &x64_prog);
    const x64 = x64_prog[0..x64_len];

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const use_arm = rand.boolean();
        const prog = if (use_arm) arm else x64;
        const expected_arch = if (use_arm) sandbox.AUDIT_ARCH_AARCH64 else sandbox.AUDIT_ARCH_X86_64;
        const wrong_arch = if (use_arm) sandbox.AUDIT_ARCH_X86_64 else sandbox.AUDIT_ARCH_AARCH64;
        const nr = rand.intRangeLessThan(u32, 0, 500);
        const arg0: u32 = if (rand.boolean()) sandbox.CLONE_NEW_MASK else 0x003D_0F00;

        const res = sandbox.evalSeccompBpfWithArg0(prog, expected_arch, nr, arg0);
        assert(res == sandbox.SECCOMP_RET_ALLOW or
            res == sandbox.SECCOMP_RET_ERRNO_EPERM or
            res == sandbox.SECCOMP_RET_ERRNO_ENOSYS);
        assert(sandbox.evalSeccompBpfWithArg0(prog, wrong_arch, nr, arg0) == sandbox.SECCOMP_RET_KILL_PROCESS);

        const abi = rand.intRangeLessThan(u32, 0, 8);
        const mask = sandbox.landlockHandledMask(abi);
        if (abi == 0) assert(mask == 0);
        const write_restricted = rand.boolean();
        const ok = sandbox.landlockSupportsPolicy(abi, write_restricted);
        if (abi == 0) assert(!ok);
        if (write_restricted and abi < 3) assert(!ok);
    }
}

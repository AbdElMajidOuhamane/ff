//! Linux runtime sandbox: Landlock LSM filesystem restriction + seccomp-bpf
//! syscall filter, applied once at startup *after* libxev initializes the
//! io_uring instance so `io_uring_enter` stays at full speed while
//! `io_uring_setup`, `io_uring_register`, and process-spawn/kernel-tamper
//! syscalls are blocked by the kernel.
//!
//! Zero heap allocation; fail-closed whenever `--simple-sandbox` is requested.

const std = @import("std");
const builtin = @import("builtin");
const perm = @import("permissions.zig");
const limits = @import("../util/limits.zig");
const cli = @import("../util/cli.zig");

pub const SandboxError = error{
    SandboxUnsupportedOnOs,
    SandboxUnsupportedArch,
    NoNewPrivsFailed,
    LandlockFailed,
    SeccompFailed,
};

// ── Classic BPF / seccomp structures ──────────────────────────────

pub const SockFilter = extern struct {
    code: u16,
    jt: u8,
    jf: u8,
    k: u32,
};

pub const SockFprog = extern struct {
    len: u16,
    filter: [*]const SockFilter,
};

comptime {
    std.debug.assert(@sizeOf(SockFilter) == 8);
    std.debug.assert(@offsetOf(SockFilter, "code") == 0);
    std.debug.assert(@offsetOf(SockFilter, "jt") == 2);
    std.debug.assert(@offsetOf(SockFilter, "jf") == 3);
    std.debug.assert(@offsetOf(SockFilter, "k") == 4);
    std.debug.assert(@sizeOf(SockFprog) == 16);
}

// BPF instruction constants (Linux <linux/filter.h>)
const BPF_LD: u16 = 0x00;
const BPF_W: u16 = 0x00;
const BPF_ABS: u16 = 0x20;
const BPF_JMP: u16 = 0x05;
const BPF_JEQ: u16 = 0x10;
const BPF_K: u16 = 0x00;
const BPF_RET: u16 = 0x06;

const BPF_LD_W_ABS: u16 = BPF_LD | BPF_W | BPF_ABS;
const BPF_JMP_JEQ_K: u16 = BPF_JMP | BPF_JEQ | BPF_K;
const BPF_JMP_JSET_K: u16 = 0x45; // BPF_JMP | BPF_JSET | BPF_K
const BPF_RET_K: u16 = BPF_RET | BPF_K;

pub const SECCOMP_RET_KILL_PROCESS: u32 = 0x8000_0000;
pub const SECCOMP_RET_ERRNO_EPERM: u32 = 0x0005_0001; // SECCOMP_RET_ERRNO | EPERM(1)
pub const SECCOMP_RET_ERRNO_ENOSYS: u32 = 0x0005_0026; // SECCOMP_RET_ERRNO | ENOSYS(38)
pub const SECCOMP_RET_ALLOW: u32 = 0x7FFF_0000;

const SECCOMP_DATA_NR_OFFSET: u32 = 0;
const SECCOMP_DATA_ARCH_OFFSET: u32 = 4;
const SECCOMP_DATA_ARG0_LO_OFFSET: u32 = 16;

// Linux namespace flags rejected on SYS_clone:
// CLONE_NEWNS | NEWCGROUP | NEWUTS | NEWIPC | NEWUSER | NEWPID | NEWNET
pub const CLONE_NEW_MASK: u32 = 0x7E02_0000;

pub const AUDIT_ARCH_AARCH64: u32 = 0xC000_00B7;
pub const AUDIT_ARCH_X86_64: u32 = 0xC000_003E;

pub const MAX_BPF_INSNS: usize = 64;

fn blockedSyscallsForArch(comptime arch: std.Target.Cpu.Arch) ?[]const u32 {
    return switch (arch) {
        .aarch64 => &.{
            425, // io_uring_setup
            427, // io_uring_register
            221, // execve
            281, // execveat
            117, // ptrace
            40, // mount
            39, // umount2
            280, // bpf
            219, // keyctl
            104, // kexec_load
            105, // init_module
            273, // finit_module
            106, // delete_module
            97, // unshare
            268, // setns
            265, // open_by_handle_at
            270, // process_vm_readv
            271, // process_vm_writev
            434, // pidfd_open
            438, // pidfd_getfd
            282, // userfaultfd
            241, // perf_event_open
            41, // pivot_root
            51, // chroot
            294, // kexec_file_load
            142, // reboot
        },
        .x86_64 => &.{
            425, // io_uring_setup
            427, // io_uring_register
            59, // execve
            322, // execveat
            101, // ptrace
            165, // mount
            166, // umount2
            321, // bpf
            250, // keyctl
            246, // kexec_load
            175, // init_module
            313, // finit_module
            176, // delete_module
            272, // unshare
            308, // setns
            304, // open_by_handle_at
            310, // process_vm_readv
            311, // process_vm_writev
            434, // pidfd_open
            438, // pidfd_getfd
            323, // userfaultfd
            298, // perf_event_open
            155, // pivot_root
            161, // chroot
            320, // kexec_file_load
            169, // reboot
            57, // fork
            58, // vfork
        },
        else => null,
    };
}

fn auditArchFor(comptime arch: std.Target.Cpu.Arch) ?u32 {
    return switch (arch) {
        .aarch64 => AUDIT_ARCH_AARCH64,
        .x86_64 => AUDIT_ARCH_X86_64,
        else => null,
    };
}

fn cloneSyscallFor(comptime arch: std.Target.Cpu.Arch) ?u32 {
    return switch (arch) {
        .aarch64 => 220,
        .x86_64 => 56,
        else => null,
    };
}

const SYS_CLONE3: u32 = 435;

/// Builds a static seccomp-bpf program that blocks dangerous syscalls
/// (including `io_uring_setup` and `io_uring_register` after startup),
/// returns ENOSYS for `clone3`, rejects `clone` with namespace flags,
/// and keeps `io_uring_enter` (426) and normal I/O syscalls allowed.
pub fn buildSeccompProgram(
    comptime arch: std.Target.Cpu.Arch,
    out: *[MAX_BPF_INSNS]SockFilter,
) SandboxError!usize {
    const expected_arch = auditArchFor(arch) orelse return error.SandboxUnsupportedArch;
    const blocked = comptime blockedSyscallsForArch(arch) orelse return error.SandboxUnsupportedArch;
    const clone_nr = cloneSyscallFor(arch) orelse return error.SandboxUnsupportedArch;
    const m = blocked.len;
    // Layout:
    //   0..2:   arch check (kill on mismatch)
    //   3:      load nr
    //   4..4+m-1: blocked syscalls -> ret_deny
    //   4+m:    jeq clone3 -> ret_enosys
    //   4+m+1:  jeq clone -> clone_check (else ret_allow)
    //   4+m+2:  ret_allow
    //   4+m+3:  ret_deny (EPERM)
    //   4+m+4:  ret_enosys (ENOSYS)
    //   4+m+5:  ld args[0] lo
    //   4+m+6:  jset CLONE_NEW_MASK -> ret_deny (else ret_allow)
    //   4+m+7:  ret_allow
    //   4+m+8:  ret_deny (EPERM)
    const total_len = 4 + m + 9;
    comptime std.debug.assert(total_len <= MAX_BPF_INSNS);
    comptime std.debug.assert(m + 4 <= 255);

    // 0..2: validate seccomp_data.arch
    out[0] = .{ .code = BPF_LD_W_ABS, .jt = 0, .jf = 0, .k = SECCOMP_DATA_ARCH_OFFSET };
    out[1] = .{ .code = BPF_JMP_JEQ_K, .jt = 1, .jf = 0, .k = expected_arch };
    out[2] = .{ .code = BPF_RET_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_KILL_PROCESS };
    // 3: load syscall number
    out[3] = .{ .code = BPF_LD_W_ABS, .jt = 0, .jf = 0, .k = SECCOMP_DATA_NR_OFFSET };
    // 4..4+m-1: compare against each blocked syscall; match jumps to ret_deny (4 + m + 3)
    for (blocked, 0..) |nr, i| {
        const jump_to_deny: u8 = @intCast((4 + m + 3) - (4 + i + 1));
        out[4 + i] = .{ .code = BPF_JMP_JEQ_K, .jt = jump_to_deny, .jf = 0, .k = nr };
    }
    // 4+m: clone3 -> ENOSYS (4+m+4)
    out[4 + m] = .{ .code = BPF_JMP_JEQ_K, .jt = 3, .jf = 0, .k = SYS_CLONE3 };
    // 4+m+1: clone -> clone_check (4+m+5)
    out[4 + m + 1] = .{ .code = BPF_JMP_JEQ_K, .jt = 3, .jf = 0, .k = clone_nr };
    // 4+m+2: allow
    out[4 + m + 2] = .{ .code = BPF_RET_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_ALLOW };
    // 4+m+3: deny with EPERM
    out[4 + m + 3] = .{ .code = BPF_RET_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_ERRNO_EPERM };
    // 4+m+4: deny clone3 with ENOSYS
    out[4 + m + 4] = .{ .code = BPF_RET_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_ERRNO_ENOSYS };
    // 4+m+5..4+m+8: inspect clone flags (args[0] low 32 bits)
    out[4 + m + 5] = .{ .code = BPF_LD_W_ABS, .jt = 0, .jf = 0, .k = SECCOMP_DATA_ARG0_LO_OFFSET };
    out[4 + m + 6] = .{ .code = BPF_JMP_JSET_K, .jt = 1, .jf = 0, .k = CLONE_NEW_MASK };
    out[4 + m + 7] = .{ .code = BPF_RET_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_ALLOW };
    out[4 + m + 8] = .{ .code = BPF_RET_K, .jt = 0, .jf = 0, .k = SECCOMP_RET_ERRNO_EPERM };
    return total_len;
}

// ── Landlock LSM UAPI (Linux 5.13+, ABI v1) ───────────────────────

pub const LandlockRulesetAttr = extern struct {
    handled_access_fs: u64,
};

pub const LandlockRulesetAttrV4 = extern struct {
    handled_access_fs: u64,
    handled_access_net: u64,
};

pub const LandlockNetPortAttr = extern struct {
    allowed_access: u64 align(1),
    port: u64 align(1),
};

// Linux UAPI `struct landlock_path_beneath_attr` uses `__attribute__((packed))`
// (size 12, no trailing padding after parent_fd).
pub const LandlockPathBeneathAttr = extern struct {
    allowed_access: u64 align(1),
    parent_fd: i32 align(1),
};

comptime {
    std.debug.assert(@sizeOf(LandlockRulesetAttr) == 8);
    std.debug.assert(@sizeOf(LandlockRulesetAttrV4) == 16);
    std.debug.assert(@sizeOf(LandlockNetPortAttr) == 16);
    std.debug.assert(@sizeOf(LandlockPathBeneathAttr) == 12);
    std.debug.assert(@offsetOf(LandlockPathBeneathAttr, "allowed_access") == 0);
    std.debug.assert(@offsetOf(LandlockPathBeneathAttr, "parent_fd") == 8);
}

const LANDLOCK_CREATE_RULESET_VERSION: u32 = 1 << 0;
const LANDLOCK_RULE_PATH_BENEATH: usize = 1;
const LANDLOCK_RULE_NET_PORT: usize = 2;

const LANDLOCK_ACCESS_NET_BIND_TCP: u64 = 1 << 0;
const LANDLOCK_ACCESS_NET_CONNECT_TCP: u64 = 1 << 1;

const LANDLOCK_ACCESS_FS_EXECUTE: u64 = 1 << 0;
const LANDLOCK_ACCESS_FS_WRITE_FILE: u64 = 1 << 1;
const LANDLOCK_ACCESS_FS_READ_FILE: u64 = 1 << 2;
const LANDLOCK_ACCESS_FS_READ_DIR: u64 = 1 << 3;
const LANDLOCK_ACCESS_FS_REMOVE_DIR: u64 = 1 << 4;
const LANDLOCK_ACCESS_FS_REMOVE_FILE: u64 = 1 << 5;
const LANDLOCK_ACCESS_FS_MAKE_CHAR: u64 = 1 << 6;
const LANDLOCK_ACCESS_FS_MAKE_DIR: u64 = 1 << 7;
const LANDLOCK_ACCESS_FS_MAKE_REG: u64 = 1 << 8;
const LANDLOCK_ACCESS_FS_MAKE_SOCK: u64 = 1 << 9;
const LANDLOCK_ACCESS_FS_MAKE_FIFO: u64 = 1 << 10;
const LANDLOCK_ACCESS_FS_MAKE_BLOCK: u64 = 1 << 11;
const LANDLOCK_ACCESS_FS_MAKE_SYM: u64 = 1 << 12;
const LANDLOCK_ACCESS_FS_REFER: u64 = 1 << 13;
const LANDLOCK_ACCESS_FS_TRUNCATE: u64 = 1 << 14;

const LANDLOCK_FILE_ACCESS_MASK: u64 =
    LANDLOCK_ACCESS_FS_EXECUTE |
    LANDLOCK_ACCESS_FS_WRITE_FILE |
    LANDLOCK_ACCESS_FS_READ_FILE |
    LANDLOCK_ACCESS_FS_TRUNCATE;

const LANDLOCK_READ_FILE_ACCESS: u64 = LANDLOCK_ACCESS_FS_READ_FILE;
const LANDLOCK_READ_DIR_ACCESS: u64 =
    LANDLOCK_ACCESS_FS_READ_FILE |
    LANDLOCK_ACCESS_FS_READ_DIR;

const LANDLOCK_WRITE_FILE_ACCESS: u64 =
    LANDLOCK_ACCESS_FS_WRITE_FILE |
    LANDLOCK_ACCESS_FS_TRUNCATE;
const LANDLOCK_WRITE_DIR_ACCESS: u64 =
    LANDLOCK_ACCESS_FS_WRITE_FILE |
    LANDLOCK_ACCESS_FS_REMOVE_DIR |
    LANDLOCK_ACCESS_FS_REMOVE_FILE |
    LANDLOCK_ACCESS_FS_MAKE_DIR |
    LANDLOCK_ACCESS_FS_MAKE_REG |
    LANDLOCK_ACCESS_FS_MAKE_SYM |
    LANDLOCK_ACCESS_FS_REFER |
    LANDLOCK_ACCESS_FS_TRUNCATE;

const LANDLOCK_HANDLED_ALL_V1: u64 =
    LANDLOCK_ACCESS_FS_EXECUTE |
    LANDLOCK_ACCESS_FS_WRITE_FILE |
    LANDLOCK_ACCESS_FS_READ_FILE |
    LANDLOCK_ACCESS_FS_READ_DIR |
    LANDLOCK_ACCESS_FS_REMOVE_DIR |
    LANDLOCK_ACCESS_FS_REMOVE_FILE |
    LANDLOCK_ACCESS_FS_MAKE_CHAR |
    LANDLOCK_ACCESS_FS_MAKE_DIR |
    LANDLOCK_ACCESS_FS_MAKE_REG |
    LANDLOCK_ACCESS_FS_MAKE_SOCK |
    LANDLOCK_ACCESS_FS_MAKE_FIFO |
    LANDLOCK_ACCESS_FS_MAKE_BLOCK |
    LANDLOCK_ACCESS_FS_MAKE_SYM;

const LANDLOCK_HANDLED_ALL_V2: u64 = LANDLOCK_HANDLED_ALL_V1 | LANDLOCK_ACCESS_FS_REFER;
const LANDLOCK_HANDLED_ALL_V3: u64 = LANDLOCK_HANDLED_ALL_V2 | LANDLOCK_ACCESS_FS_TRUNCATE;

pub fn landlockHandledMask(abi: u32) u64 {
    return switch (abi) {
        0 => 0,
        1 => LANDLOCK_HANDLED_ALL_V1,
        2 => LANDLOCK_HANDLED_ALL_V2,
        else => LANDLOCK_HANDLED_ALL_V3,
    };
}

/// Write restrictions require LANDLOCK_ACCESS_FS_TRUNCATE (ABI v3+).
pub fn landlockSupportsPolicy(abi: u32, write_restricted: bool) bool {
    if (abi == 0) return false;
    if (write_restricted and abi < 3) return false;
    return true;
}

/// Landlock ABI v4+ can confine TCP ports when `--allow-net` is denied or
/// every scope names an explicit port.
pub fn canConfineNetPorts(cfg: *const perm.Config) bool {
    return switch (cfg.net) {
        .all => false,
        .denied => true,
        .scoped => |scopes| blk: {
            if (scopes.len == 0) break :blk true;
            for (scopes) |s| {
                if (s.port == null) break :blk false;
            }
            break :blk true;
        },
    };
}

fn addLandlockNetPort(ruleset_fd: i32, port: u16) void {
    if (comptime builtin.os.tag != .linux) return;
    const rule = LandlockNetPortAttr{
        .allowed_access = LANDLOCK_ACCESS_NET_BIND_TCP | LANDLOCK_ACCESS_NET_CONNECT_TCP,
        .port = @intCast(port),
    };
    _ = std.os.linux.syscall4(
        .landlock_add_rule,
        @as(usize, @bitCast(@as(isize, ruleset_fd))),
        LANDLOCK_RULE_NET_PORT,
        @intFromPtr(&rule),
        0,
    );
}

fn addLandlockPath(ruleset_fd: i32, path: []const u8, dir_access: u64, file_access: u64) void {
    if (comptime builtin.os.tag != .linux) return;
    if (path.len == 0 or path.len >= std.fs.max_path_bytes) return;

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(path_buf[0..path.len :0]);

    var is_dir = true;
    var fd_rc = std.os.linux.open(path_z, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0);
    if (std.os.linux.errno(fd_rc) != .SUCCESS) {
        is_dir = false;
        fd_rc = std.os.linux.open(path_z, .{ .PATH = true, .CLOEXEC = true, .NOFOLLOW = true }, 0);
        if (std.os.linux.errno(fd_rc) != .SUCCESS) return;
    }
    const fd: i32 = @intCast(fd_rc);
    defer _ = std.os.linux.close(fd);

    const access = if (is_dir) dir_access else (file_access & LANDLOCK_FILE_ACCESS_MASK);
    if (access == 0) return;

    const rule = LandlockPathBeneathAttr{
        .allowed_access = access,
        .parent_fd = fd,
    };
    _ = std.os.linux.syscall4(
        .landlock_add_rule,
        @as(usize, @bitCast(@as(isize, ruleset_fd))),
        LANDLOCK_RULE_PATH_BENEATH,
        @intFromPtr(&rule),
        0,
    );
}

fn applyLandlock(cfg: *const perm.Config) SandboxError!void {
    if (comptime builtin.os.tag != .linux) return error.SandboxUnsupportedOnOs;

    const abi_rc = std.os.linux.syscall3(.landlock_create_ruleset, 0, 0, LANDLOCK_CREATE_RULESET_VERSION);
    if (std.os.linux.errno(abi_rc) != .SUCCESS) return error.LandlockFailed;
    const abi: u32 = @intCast(abi_rc);
    if (!landlockSupportsPolicy(abi, cfg.write != .all)) return error.LandlockFailed;
    const abi_mask = landlockHandledMask(abi);
    if (abi_mask == 0) return error.LandlockFailed;

    var handled: u64 = 0;
    if (cfg.read != .all) handled |= LANDLOCK_READ_DIR_ACCESS | LANDLOCK_ACCESS_FS_EXECUTE;
    if (cfg.write != .all) handled |= LANDLOCK_WRITE_DIR_ACCESS;
    handled &= abi_mask;
    const confine_net = abi >= 4 and canConfineNetPorts(cfg);
    if (handled == 0 and !confine_net) return;

    const ruleset_fd: i32 = if (confine_net) blk: {
        const attr4 = LandlockRulesetAttrV4{
            .handled_access_fs = handled,
            .handled_access_net = LANDLOCK_ACCESS_NET_BIND_TCP | LANDLOCK_ACCESS_NET_CONNECT_TCP,
        };
        const rc = std.os.linux.syscall3(.landlock_create_ruleset, @intFromPtr(&attr4), @sizeOf(LandlockRulesetAttrV4), 0);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.LandlockFailed;
        break :blk @intCast(rc);
    } else blk: {
        const attr = LandlockRulesetAttr{ .handled_access_fs = handled };
        const rc = std.os.linux.syscall3(.landlock_create_ruleset, @intFromPtr(&attr), @sizeOf(LandlockRulesetAttr), 0);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.LandlockFailed;
        break :blk @intCast(rc);
    };
    defer _ = std.os.linux.close(ruleset_fd);

    if (confine_net) {
        switch (cfg.net) {
            .scoped => |scopes| {
                for (scopes) |s| {
                    if (s.port) |p| addLandlockNetPort(ruleset_fd, p);
                }
            },
            .denied, .all => {},
        }
    }

    switch (cfg.read) {
        .scoped => |scopes| {
            for (scopes) |s| {
                addLandlockPath(
                    ruleset_fd,
                    s.path,
                    LANDLOCK_READ_DIR_ACCESS & handled,
                    LANDLOCK_READ_FILE_ACCESS & handled,
                );
            }
        },
        .denied, .all => {},
    }

    switch (cfg.write) {
        .scoped => |scopes| {
            for (scopes) |s| {
                addLandlockPath(
                    ruleset_fd,
                    s.path,
                    LANDLOCK_WRITE_DIR_ACCESS & handled,
                    LANDLOCK_WRITE_FILE_ACCESS & handled,
                );
            }
        },
        .denied, .all => {},
    }

    // Outbound TLS/DNS resolution reads system certificates and resolver config.
    if (cfg.isAllowed(.net) and cfg.read != .all) {
        const net_sys_paths = [_][]const u8{
            "/etc/ssl",
            "/etc/ca-certificates",
            "/etc/resolv.conf",
            "/etc/hosts",
            "/etc/nsswitch.conf",
        };
        for (net_sys_paths) |p| {
            addLandlockPath(
                ruleset_fd,
                p,
                LANDLOCK_READ_DIR_ACCESS & handled,
                LANDLOCK_READ_FILE_ACCESS & handled,
            );
        }
    }

    const res_rc = std.os.linux.syscall2(.landlock_restrict_self, @as(usize, @bitCast(@as(isize, ruleset_fd))), 0);
    if (std.os.linux.errno(res_rc) != .SUCCESS) return error.LandlockFailed;
}

/// Locks down the current process using Linux PR_SET_NO_NEW_PRIVS, Landlock,
/// and a seccomp-bpf filter that keeps `io_uring_enter` enabled.
/// Fails closed on unsupported OSes or kernel errors.
pub fn apply(cfg: *const perm.Config) SandboxError!void {
    if (comptime builtin.os.tag != .linux) {
        return error.SandboxUnsupportedOnOs;
    } else {
        const nnp_rc = std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0);
        if (std.os.linux.errno(nnp_rc) != .SUCCESS) return error.NoNewPrivsFailed;

        try applyLandlock(cfg);

        var insns: [MAX_BPF_INSNS]SockFilter = undefined;
        const count = try buildSeccompProgram(builtin.cpu.arch, &insns);
        const prog = SockFprog{
            .len = @intCast(count),
            .filter = &insns,
        };
        const sec_rc = std.os.linux.prctl(
            @backingInt(std.os.linux.PR.SET_SECCOMP),
            std.os.linux.SECCOMP.MODE.FILTER,
            @intFromPtr(&prog),
            0,
            0,
        );
        if (std.os.linux.errno(sec_rc) != .SUCCESS) return error.SeccompFailed;
    }
}

pub fn applyIfRequested() void {
    if (!limits.get().sandbox) return;
    apply(perm.global()) catch |err| {
        cli.failWithHint(
            "sandbox initialization failed: {s}",
            .{@errorName(err)},
            "--simple-sandbox requires Linux 5.13+ with Landlock and seccomp",
            .{},
        );
    };
}

// ── Tests ──────────────────────────────────────────────────────────

pub fn evalSeccompBpf(program: []const SockFilter, arch: u32, nr: u32) u32 {
    return evalSeccompBpfWithArg0(program, arch, nr, 0);
}

pub fn evalSeccompBpfWithArg0(program: []const SockFilter, arch: u32, nr: u32, arg0: u32) u32 {
    var pc: usize = 0;
    var acc: u32 = 0;
    while (pc < program.len) {
        const insn = program[pc];
        switch (insn.code) {
            BPF_LD_W_ABS => {
                acc = switch (insn.k) {
                    SECCOMP_DATA_NR_OFFSET => nr,
                    SECCOMP_DATA_ARCH_OFFSET => arch,
                    SECCOMP_DATA_ARG0_LO_OFFSET => arg0,
                    else => 0,
                };
                pc += 1;
            },
            BPF_JMP_JEQ_K => {
                const jump: usize = if (acc == insn.k) insn.jt else insn.jf;
                pc += 1 + jump;
            },
            BPF_JMP_JSET_K => {
                const jump: usize = if ((acc & insn.k) != 0) insn.jt else insn.jf;
                pc += 1 + jump;
            },
            BPF_RET_K => return insn.k,
            else => unreachable,
        }
    }
    unreachable;
}

test "seccomp BPF filter blocks io_uring_setup/register and execve but allows io_uring_enter" {
    var arm_prog: [MAX_BPF_INSNS]SockFilter = undefined;
    const arm_len = try buildSeccompProgram(.aarch64, &arm_prog);
    const arm = arm_prog[0..arm_len];

    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 425)); // io_uring_setup
    try std.testing.expectEqual(SECCOMP_RET_ALLOW, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 426)); // io_uring_enter
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 427)); // io_uring_register
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 221)); // execve
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 97)); // unshare
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 268)); // setns
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 265)); // open_by_handle_at
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 270)); // process_vm_readv
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 271)); // process_vm_writev
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 434)); // pidfd_open
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 438)); // pidfd_getfd
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 282)); // userfaultfd
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 241)); // perf_event_open
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 41)); // pivot_root
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 51)); // chroot
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 294)); // kexec_file_load
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 142)); // reboot
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_ENOSYS, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, SYS_CLONE3)); // clone3 fallback
    try std.testing.expectEqual(SECCOMP_RET_ALLOW, evalSeccompBpfWithArg0(arm, AUDIT_ARCH_AARCH64, 220, 0x003D_0F00)); // normal thread clone
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpfWithArg0(arm, AUDIT_ARCH_AARCH64, 220, 0x1000_0000)); // CLONE_NEWUSER
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpfWithArg0(arm, AUDIT_ARCH_AARCH64, 220, 0x0002_0000)); // CLONE_NEWNS
    try std.testing.expectEqual(SECCOMP_RET_ALLOW, evalSeccompBpf(arm, AUDIT_ARCH_AARCH64, 63)); // read
    try std.testing.expectEqual(SECCOMP_RET_KILL_PROCESS, evalSeccompBpf(arm, AUDIT_ARCH_X86_64, 63)); // wrong arch

    // canConfineNetPorts checks
    const net_denied: perm.Config = .{ .net = .denied };
    try std.testing.expect(canConfineNetPorts(&net_denied));
    const net_all: perm.Config = .{ .net = .all };
    try std.testing.expect(!canConfineNetPorts(&net_all));
    const scoped_port = [_]perm.NetScope{.{ .host = "127.0.0.1", .port = 8080, .wildcard = false }};
    const net_port_ok: perm.Config = .{ .net = .{ .scoped = &scoped_port } };
    try std.testing.expect(canConfineNetPorts(&net_port_ok));
    const scoped_any_port = [_]perm.NetScope{.{ .host = "example.com", .port = null, .wildcard = false }};
    const net_any_port: perm.Config = .{ .net = .{ .scoped = &scoped_any_port } };
    try std.testing.expect(!canConfineNetPorts(&net_any_port));

    var x64_prog: [MAX_BPF_INSNS]SockFilter = undefined;
    const x64_len = try buildSeccompProgram(.x86_64, &x64_prog);
    const x64 = x64_prog[0..x64_len];

    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 425)); // io_uring_setup
    try std.testing.expectEqual(SECCOMP_RET_ALLOW, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 426)); // io_uring_enter
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 427)); // io_uring_register
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 59)); // execve
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 272)); // unshare
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 308)); // setns
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 304)); // open_by_handle_at
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 310)); // process_vm_readv
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 311)); // process_vm_writev
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 434)); // pidfd_open
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 438)); // pidfd_getfd
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 323)); // userfaultfd
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 298)); // perf_event_open
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 155)); // pivot_root
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 161)); // chroot
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 320)); // kexec_file_load
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 169)); // reboot
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 57)); // fork
    try std.testing.expectEqual(SECCOMP_RET_ERRNO_EPERM, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 58)); // vfork
    try std.testing.expectEqual(SECCOMP_RET_ALLOW, evalSeccompBpf(x64, AUDIT_ARCH_X86_64, 0)); // read
    try std.testing.expectEqual(SECCOMP_RET_KILL_PROCESS, evalSeccompBpf(x64, AUDIT_ARCH_AARCH64, 0)); // wrong arch
}

test "sandbox apply fails closed on non-Linux hosts" {
    if (comptime builtin.os.tag != .linux) {
        const cfg = perm.Config{};
        try std.testing.expectError(error.SandboxUnsupportedOnOs, apply(&cfg));
    }
}

test "landlockHandledMask negotiates ABI v1, v2 (REFER), and v3 (TRUNCATE)" {
    try std.testing.expectEqual(@as(u64, 0), landlockHandledMask(0));
    try std.testing.expectEqual(LANDLOCK_HANDLED_ALL_V1, landlockHandledMask(1));
    try std.testing.expectEqual(LANDLOCK_HANDLED_ALL_V2, landlockHandledMask(2));
    try std.testing.expectEqual(LANDLOCK_HANDLED_ALL_V3, landlockHandledMask(3));
    try std.testing.expectEqual(LANDLOCK_HANDLED_ALL_V3, landlockHandledMask(5));
    try std.testing.expect((landlockHandledMask(1) & LANDLOCK_ACCESS_FS_REFER) == 0);
    try std.testing.expect((landlockHandledMask(2) & LANDLOCK_ACCESS_FS_REFER) != 0);
    try std.testing.expect((landlockHandledMask(2) & LANDLOCK_ACCESS_FS_TRUNCATE) == 0);
    try std.testing.expect((landlockHandledMask(3) & LANDLOCK_ACCESS_FS_TRUNCATE) != 0);
}

test "landlockSupportsPolicy rejects write restrictions below ABI v3" {
    try std.testing.expect(!landlockSupportsPolicy(0, false));
    try std.testing.expect(!landlockSupportsPolicy(0, true));
    try std.testing.expect(landlockSupportsPolicy(1, false));
    try std.testing.expect(!landlockSupportsPolicy(1, true));
    try std.testing.expect(landlockSupportsPolicy(2, false));
    try std.testing.expect(!landlockSupportsPolicy(2, true));
    try std.testing.expect(landlockSupportsPolicy(3, false));
    try std.testing.expect(landlockSupportsPolicy(3, true));
}

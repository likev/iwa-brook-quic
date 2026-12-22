const std = @import("std");

const ngtcp2_sources = [_][]const u8{
    "deps/ngtcp2/lib/ngtcp2_acktr.c",
    "deps/ngtcp2/lib/ngtcp2_addr.c",
    "deps/ngtcp2/lib/ngtcp2_balloc.c",
    "deps/ngtcp2/lib/ngtcp2_bbr.c",
    "deps/ngtcp2/lib/ngtcp2_buf.c",
    "deps/ngtcp2/lib/ngtcp2_callbacks.c",
    "deps/ngtcp2/lib/ngtcp2_cc.c",
    "deps/ngtcp2/lib/ngtcp2_cid.c",
    "deps/ngtcp2/lib/ngtcp2_conn.c",
    "deps/ngtcp2/lib/ngtcp2_conn_info.c",
    "deps/ngtcp2/lib/ngtcp2_conv.c",
    "deps/ngtcp2/lib/ngtcp2_crypto.c",
    "deps/ngtcp2/lib/ngtcp2_dcidtr.c",
    "deps/ngtcp2/lib/ngtcp2_err.c",
    "deps/ngtcp2/lib/ngtcp2_fmt.c",
    "deps/ngtcp2/lib/ngtcp2_frame_chain.c",
    "deps/ngtcp2/lib/ngtcp2_gaptr.c",
    "deps/ngtcp2/lib/ngtcp2_idtr.c",
    "deps/ngtcp2/lib/ngtcp2_ksl.c",
    "deps/ngtcp2/lib/ngtcp2_log.c",
    "deps/ngtcp2/lib/ngtcp2_map.c",
    "deps/ngtcp2/lib/ngtcp2_mem.c",
    "deps/ngtcp2/lib/ngtcp2_objalloc.c",
    "deps/ngtcp2/lib/ngtcp2_opl.c",
    "deps/ngtcp2/lib/ngtcp2_path.c",
    "deps/ngtcp2/lib/ngtcp2_pcg.c",
    "deps/ngtcp2/lib/ngtcp2_pkt.c",
    "deps/ngtcp2/lib/ngtcp2_pmtud.c",
    "deps/ngtcp2/lib/ngtcp2_ppe.c",
    "deps/ngtcp2/lib/ngtcp2_pq.c",
    "deps/ngtcp2/lib/ngtcp2_pv.c",
    "deps/ngtcp2/lib/ngtcp2_qlog.c",
    "deps/ngtcp2/lib/ngtcp2_range.c",
    "deps/ngtcp2/lib/ngtcp2_ratelim.c",
    "deps/ngtcp2/lib/ngtcp2_ringbuf.c",
    "deps/ngtcp2/lib/ngtcp2_rob.c",
    "deps/ngtcp2/lib/ngtcp2_rst.c",
    "deps/ngtcp2/lib/ngtcp2_rtb.c",
    "deps/ngtcp2/lib/ngtcp2_settings.c",
    "deps/ngtcp2/lib/ngtcp2_str.c",
    "deps/ngtcp2/lib/ngtcp2_strm.c",
    "deps/ngtcp2/lib/ngtcp2_transport_params.c",
    "deps/ngtcp2/lib/ngtcp2_unreachable.c",
    "deps/ngtcp2/lib/ngtcp2_vec.c",
    "deps/ngtcp2/lib/ngtcp2_version.c",
    "deps/ngtcp2/lib/ngtcp2_wf.c",
    "deps/ngtcp2/crypto/shared.c",
    "deps/ngtcp2/crypto/wolfssl/wolfssl.c",
    "deps/config/quic_shim.c",
};

const wolfssl_sources = [_][]const u8{
    // SSL / TLS / QUIC layer
    "deps/wolfssl/src/internal.c",
    "deps/wolfssl/src/wolfio.c",
    "deps/wolfssl/src/keys.c",
    "deps/wolfssl/src/ssl.c",
    "deps/wolfssl/src/tls.c",
    "deps/wolfssl/src/tls13.c",
    "deps/wolfssl/src/quic.c",
    // wolfCrypt core
    "deps/wolfssl/wolfcrypt/src/aes.c",
    "deps/wolfssl/wolfcrypt/src/asn.c",
    "deps/wolfssl/wolfcrypt/src/chacha.c",
    "deps/wolfssl/wolfcrypt/src/chacha20_poly1305.c",
    "deps/wolfssl/wolfcrypt/src/cmac.c",
    "deps/wolfssl/wolfcrypt/src/coding.c",
    "deps/wolfssl/wolfcrypt/src/cpuid.c",
    "deps/wolfssl/wolfcrypt/src/curve25519.c",
    "deps/wolfssl/wolfcrypt/src/des3.c",
    "deps/wolfssl/wolfcrypt/src/dh.c",
    "deps/wolfssl/wolfcrypt/src/ecc.c",
    "deps/wolfssl/wolfcrypt/src/ed25519.c",
    "deps/wolfssl/wolfcrypt/src/error.c",
    "deps/wolfssl/wolfcrypt/src/evp.c",
    "deps/wolfssl/wolfcrypt/src/fe_operations.c",
    "deps/wolfssl/wolfcrypt/src/ge_operations.c",
    "deps/wolfssl/wolfcrypt/src/hash.c",
    "deps/wolfssl/wolfcrypt/src/hmac.c",
    "deps/wolfssl/wolfcrypt/src/kdf.c",
    "deps/wolfssl/wolfcrypt/src/logging.c",
    "deps/wolfssl/wolfcrypt/src/md5.c",
    "deps/wolfssl/wolfcrypt/src/memory.c",
    "deps/wolfssl/wolfcrypt/src/misc.c",
    "deps/wolfssl/wolfcrypt/src/pkcs12.c",
    "deps/wolfssl/wolfcrypt/src/poly1305.c",
    "deps/wolfssl/wolfcrypt/src/pwdbased.c",
    "deps/wolfssl/wolfcrypt/src/random.c",
    "deps/wolfssl/wolfcrypt/src/rsa.c",
    "deps/wolfssl/wolfcrypt/src/sha.c",
    "deps/wolfssl/wolfcrypt/src/sha256.c",
    "deps/wolfssl/wolfcrypt/src/sha3.c",
    "deps/wolfssl/wolfcrypt/src/sha512.c",
    "deps/wolfssl/wolfcrypt/src/signature.c",
    "deps/wolfssl/wolfcrypt/src/sp_int.c",
    "deps/wolfssl/wolfcrypt/src/wc_encrypt.c",
    "deps/wolfssl/wolfcrypt/src/wc_port.c",
    "deps/wolfssl/wolfcrypt/src/wolfmath.c",
};

fn buildQuicLibs(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    mod.addIncludePath(b.path("deps/config"));
    mod.addIncludePath(b.path("deps/wolfssl"));
    mod.addIncludePath(b.path("deps/ngtcp2/lib/includes"));
    mod.addIncludePath(b.path("deps/ngtcp2/lib"));
    mod.addIncludePath(b.path("deps/ngtcp2/crypto/includes"));
    mod.addIncludePath(b.path("deps/ngtcp2/crypto"));

    const is_windows = target.result.os.tag == .windows;

    const wolfssl_flags: []const []const u8 = if (is_windows) &.{
        "-std=gnu99",
        "-DWOLFSSL_USER_SETTINGS",
        "-DBUILDING_WOLFSSL",
        "-fno-sanitize=undefined",
        "-Wno-everything",
    } else &.{
        "-std=gnu99",
        "-DWOLFSSL_USER_SETTINGS",
        "-DBUILDING_WOLFSSL",
        "-fno-sanitize=undefined",
        "-Wno-everything",
    };

    const ngtcp2_flags: []const []const u8 = &.{
        "-std=gnu99",
        "-DBUILDING_NGTCP2",
        "-DNGTCP2_STATICLIB",
        "-DWOLFSSL_USER_SETTINGS",
        "-DHAVE_ARPA_INET_H",
        "-DHAVE_NETINET_IN_H",
        "-fno-sanitize=undefined",
        "-Wno-everything",
    };

    const ngtcp2_flags_win: []const []const u8 = &.{
        "-std=gnu99",
        "-DBUILDING_NGTCP2",
        "-DNGTCP2_STATICLIB",
        "-DWOLFSSL_USER_SETTINGS",
        "-DWIN32_LEAN_AND_MEAN",
        "-fno-sanitize=undefined",
        "-Wno-everything",
    };

    mod.addCSourceFiles(.{
        .files = &wolfssl_sources,
        .flags = wolfssl_flags,
    });
    mod.addCSourceFiles(.{
        .files = &ngtcp2_sources,
        .flags = if (is_windows) ngtcp2_flags_win else ngtcp2_flags,
    });

    const lib = b.addLibrary(.{
        .name = "quic_stack",
        .linkage = .static,
        .root_module = mod,
    });

    if (is_windows) {
        mod.linkSystemLibrary("ws2_32", .{});
        mod.linkSystemLibrary("crypt32", .{});
        mod.linkSystemLibrary("advapi32", .{});
        mod.linkSystemLibrary("bcrypt", .{});
    }

    return lib;
}

fn configureQuicModule(
    b: *std.Build,
    mod: *std.Build.Module,
    quic_lib: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
) void {
    mod.linkLibrary(quic_lib);
    mod.addIncludePath(b.path("deps/config"));
    mod.addIncludePath(b.path("deps/wolfssl"));
    mod.addIncludePath(b.path("deps/ngtcp2/lib/includes"));
    mod.addIncludePath(b.path("deps/ngtcp2/crypto/includes"));
    mod.addCMacro("NGTCP2_STATICLIB", "1");
    mod.addCMacro("WOLFSSL_USER_SETTINGS", "1");
    if (target.result.os.tag == .windows) {
        mod.linkSystemLibrary("ws2_32", .{});
        mod.linkSystemLibrary("crypt32", .{});
        mod.linkSystemLibrary("advapi32", .{});
        mod.linkSystemLibrary("bcrypt", .{});
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const quic_lib = buildQuicLibs(b, target, optimize);

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureQuicModule(b, root_mod, quic_lib, target);

    const exe = b.addExecutable(.{
        .name = "brook-zigquic",
        .root_module = root_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run brook-zigquic");
    run_step.dependOn(&run_cmd.step);

    // Cross-compile single static executables for Linux x86_64 (musl) and Windows 10 x86_64 (gnu)
    const release_step = b.step("release-all", "Build standalone static executables for Linux x86_64 and Windows 10 x86_64");

    const ReleaseTarget = struct {
        query: std.Target.Query,
        name: []const u8,
        out_name: []const u8,
    };

    const release_targets = [_]ReleaseTarget{
        .{
            .query = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .name = "brook-zigquic-linux-x86_64",
            .out_name = "brook-zigquic-linux-x86_64",
        },
        .{
            .query = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .gnu,
                .os_version_min = .{ .windows = .win10 },
            },
            .name = "brook-zigquic-windows-x86_64",
            .out_name = "brook-zigquic-windows-x86_64.exe",
        },
    };

    for (release_targets) |rt| {
        const resolved = b.resolveTargetQuery(rt.query);
        const rel_quic_lib = buildQuicLibs(b, resolved, .ReleaseFast);
        const mod = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = resolved,
            .optimize = .ReleaseFast,
            .strip = true,
            .link_libc = true,
        });
        configureQuicModule(b, mod, rel_quic_lib, resolved);

        const rel_exe = b.addExecutable(.{
            .name = rt.name,
            .root_module = mod,
        });
        const install = b.addInstallArtifact(rel_exe, .{
            .dest_dir = .{ .override = .{ .custom = "release" } },
            .dest_sub_path = rt.out_name,
        });
        release_step.dependOn(&install.step);
    }

    // Unit tests
    const unit_tests = b.addTest(.{
        .root_module = root_mod,
    });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run Zig unit tests");
    test_step.dependOn(&run_tests.step);
}

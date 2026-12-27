// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The library as a consumer gets it, for `-Dtarget`.
    const lib = libraryModules(b, target, optimize, .exported);
    const mod = lib.svg;
    const z2d = lib.z2d;

    // The same library again, for the machine running the build, which is
    // where the tools the build *runs* -- the fuzz loop and the oracle --
    // have to be compiled. A tool built for the host around a library built
    // for `-Dtarget` is one program with two targets in it: a standard
    // library for one kernel and code for another, which compiles into
    // something that fails far from the cause -- a compile error in
    // `std.c`'s FreeBSD half, or LLVM falling over on aarch64. When
    // `-Dtarget` is the host the two are the same set of dependencies.
    const host = libraryModules(b, b.graph.host, optimize, .private);

    const test_step = b.step("test", "Run the tests");
    const check_step = b.step("check", "Compile everything without running it");

    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names hold this") orelse &.{};
    const mod_tests = b.addTest(.{ .root_module = mod, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(mod_tests).step);
    check_step.dependOn(&mod_tests.step);

    // The fuzz targets: what the renderer must do with input nobody wrote.
    // They are ordinary tests as well, so `zig build test` exercises the same
    // properties on the corpus checked in beside them.
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("tests/fuzz.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "svg", .module = mod },
            .{ .name = "z2d", .module = z2d },
            .{ .name = "ztree", .module = lib.ztree },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fuzz_mod, .filters = test_filters })).step);

    // The loop that drives those targets with made-up input; `tools/fuzz.zig`
    // says why it is a loop of our own. Optimized, because
    // a fuzzer's whole job is how many inputs it gets through, and ReleaseSafe
    // keeps every check that makes a failure a failure.
    //
    // It runs here, so it is built for the host, and so are the targets it
    // drives and the library under them.
    const host_fuzz_mod = b.createModule(.{
        .root_source_file = b.path("tests/fuzz.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "svg", .module = host.svg },
            .{ .name = "z2d", .module = host.z2d },
            .{ .name = "ztree", .module = host.ztree },
        },
    });
    const fuzz_run = b.addExecutable(.{
        .name = "svg-fuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/fuzz.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "fuzz_targets", .module = host_fuzz_mod }},
        }),
    });
    const run_fuzz = b.addRunArtifact(fuzz_run);
    run_fuzz.stdio = .inherit;
    run_fuzz.addPassthruArgs();
    b.step("fuzz-run", "Fuzz the targets with a loop of our own")
        .dependOn(&run_fuzz.step);
    check_step.dependOn(&fuzz_run.step);

    // Renders one document to a PNG, so that the path parser can be looked at.
    // A wrong arc is a slightly wrong picture, which is not something a test
    // discovers by itself.
    //
    // Built for `-Dtarget`, like the library it imports, and not for the
    // host: it is installed, and a `svgdump --sandbox` built for FreeBSD is
    // how the Capsicum sandbox is tried on a real document there.
    const svgdump = b.addExecutable(.{
        .name = "svgdump",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/svgdump.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "svg", .module = mod },
                .{ .name = "z2d", .module = z2d },
            },
        }),
    });
    b.installArtifact(svgdump);
    const run_svgdump = b.addRunArtifact(svgdump);
    run_svgdump.stdio = .inherit;
    run_svgdump.addPassthruArgs();
    b.step("svgdump", "Render one document to a PNG").dependOn(&run_svgdump.step);

    // Sanitizes one document, and says what it took out.
    const svgsanitize = b.addExecutable(.{
        .name = "svgsanitize",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/svgsanitize.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "svg", .module = mod }},
        }),
    });
    b.installArtifact(svgsanitize);
    const run_svgsanitize = b.addRunArtifact(svgsanitize);
    run_svgsanitize.stdio = .inherit;
    run_svgsanitize.addPassthruArgs();
    b.step("svgsanitize", "Sanitize one document").dependOn(&run_svgsanitize.step);
    check_step.dependOn(&svgsanitize.step);

    // Every published attack against what it has to become, and every picture
    // of the oracle's corpus against itself sanitized.
    const check_sanitizer = b.addExecutable(.{
        .name = "check-sanitizer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_sanitizer.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{.{ .name = "svg", .module = host.svg }},
        }),
    });
    const run_check_sanitizer = b.addRunArtifact(check_sanitizer);
    run_check_sanitizer.stdio = .inherit;
    run_check_sanitizer.addDirectoryArg(b.path("tests/sanitize"));
    run_check_sanitizer.addDirectoryArg(b.path("tests/oracle"));
    run_check_sanitizer.addPassthruArgs();
    // It reads the font out of the environment, as the oracle does.
    run_check_sanitizer.has_side_effects = true;
    b.step("check-sanitizer", "Hold the sanitizer to its corpus")
        .dependOn(&run_check_sanitizer.step);
    check_step.dependOn(&check_sanitizer.step);

    // Renders every document in `tests/oracle` for `tools/check_oracle.py` to
    // hold against resvg. This is the one claim about the renderer that a Zig
    // test cannot make on its own: a test here can check this renderer against
    // itself, and does, but only an independent implementation of the same
    // specification disagrees where the specification was misread.
    const oracle = b.addExecutable(.{
        .name = "svg-oracle",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/oracle.zig"),
            // Run here, so built for here, library and all.
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "svg", .module = host.svg },
                .{ .name = "z2d", .module = host.z2d },
            },
        }),
    });
    const run_oracle = b.addRunArtifact(oracle);
    run_oracle.stdio = .inherit;
    run_oracle.addDirectoryArg(b.path("tests/oracle"));
    const oracle_out = run_oracle.addOutputDirectoryArg("oracle");
    // The font comes from the environment, which the build runner does not
    // track, so a cached result could be one drawn in a different face.
    run_oracle.has_side_effects = true;
    // The tool reads `SVG_TEST_FONT` out of its own environment, which the
    // devshell sets, so the font the text fixtures use needs no argument here
    // and no store path written into the build.

    const install_oracle = b.addInstallDirectory(.{
        .source_dir = oracle_out,
        .install_dir = .prefix,
        .install_subdir = "oracle",
    });
    b.step("oracle", "Render the oracle corpus into zig-out/oracle")
        .dependOn(&install_oracle.step);
    check_step.dependOn(&oracle.step);

    // -- the library, and its documentation -----------------------------------
    //
    // A consumer imports the module above and never links against a compiled
    // object, so this artifact exists for two other reasons. Zig emits the API
    // documentation as a side effect of compiling, and something has to do
    // that compiling; and `zig build` with nothing installed produces an empty
    // output directory, which a Nix build rejects as a derivation that built
    // nothing.
    const library = b.addLibrary(.{ .name = "svg", .root_module = mod });
    b.installArtifact(library);

    const install_docs = b.addInstallDirectory(.{
        .source_dir = library.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Build the API documentation into zig-out/docs")
        .dependOn(&install_docs.step);

    // That viewer fetches `sources.tar` and `main.wasm` at runtime, which a
    // browser refuses to do from a `file://` page, so reading the docs locally
    // means serving them. It is the same reason `zig std` runs a server rather
    // than opening a file.
    const docs_port = b.option(u16, "docs-port", "Port for `zig build docs-serve` (default 8000)") orelse 8000;

    const docs_server = b.addExecutable(.{
        .name = "docs-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/docs_server.zig"),
            // Always the machine running the build, never whatever -Dtarget
            // the library is being built for.
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });

    const run_docs_server = b.addRunArtifact(docs_server);
    run_docs_server.addDirectoryArg(library.getEmittedDocs());
    run_docs_server.addArg(b.fmt("{d}", .{docs_port}));
    // It runs until interrupted, so its output has to reach the terminal
    // rather than being captured by the build runner.
    run_docs_server.stdio = .inherit;
    b.step("docs-serve", "Serve the API documentation over HTTP")
        .dependOn(&run_docs_server.step);

    // The server has tests of its own, and nothing else builds it, so without
    // these two lines it could stop compiling and no test would notice.
    test_step.dependOn(&b.addRunArtifact(
        b.addTest(.{ .root_module = docs_server.root_module, .filters = test_filters }),
    ).step);
    check_step.dependOn(&docs_server.step);
    check_step.dependOn(&svgdump.step);
}

/// The `svg` module, the z2d it draws with and the ztree it reads with, for
/// one target.
const Library = struct {
    svg: *std.Build.Module,
    z2d: *std.Build.Module,
    ztree: *std.Build.Module,
};

/// Builds the library's module for `target`: `exported` is the one a
/// consumer imports as `svg`, and a `private` one is a second copy for a
/// different target, which nothing outside this build can name.
fn libraryModules(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    visibility: enum { exported, private },
) Library {
    const z2d = b.dependency("z2d", .{ .target = target, .optimize = optimize }).module("z2d");
    // ztree rather than zxml directly: the reader needs random access to
    // resolve a `#id` reference, which a pull parser cannot give it. See
    // src/document.zig.
    const ztree = b.dependency("ztree", .{ .target = target, .optimize = optimize }).module("ztree");
    // And zxml after all, for the sanitizer, which reads a document once
    // without keeping it to find out what keeping it would cost.
    const zxml = b.dependency("zxml", .{ .target = target, .optimize = optimize }).module("zxml");
    // SVG 1.1 §6 is CSS, and deciding which of several declarations of one
    // property applies to an element has nothing to do with drawing. It was
    // `src/css.zig` and `src/style.zig` here until it was lifted out.
    const css = b.dependency("css", .{ .target = target, .optimize = optimize }).module("css");
    // An `<image>` names its picture by URL, almost always a `data:` one, and
    // what that URL carries is a PNG or a JPEG. Reading the URL and decoding
    // the bytes are each a library of their own. z2dimg is built on the same
    // z2d as this, with the same options, so the two share one z2d and a
    // decoded image is a surface this can draw.
    const z2dimg = b.dependency("z2dimg", .{ .target = target, .optimize = optimize }).module("z2dimg");
    const uri = b.dependency("uri", .{ .target = target, .optimize = optimize }).module("uri");

    // One module. The reader, the path grammar, the rasterizer and the sandbox
    // live together because Zig only analyzes what is referenced: a program
    // that draws an icon and never mentions the sandbox does not compile the
    // sandbox, so splitting them would cost a dependency edge to save nothing.
    const options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "z2d", .module = z2d },
            .{ .name = "ztree", .module = ztree },
            .{ .name = "zxml", .module = zxml },
            .{ .name = "css", .module = css },
            .{ .name = "z2dimg", .module = z2dimg },
            .{ .name = "uri", .module = uri },
        },
    };
    return .{
        .svg = switch (visibility) {
            .exported => b.addModule("svg", options),
            .private => b.createModule(options),
        },
        .z2d = z2d,
        .ztree = ztree,
    };
}

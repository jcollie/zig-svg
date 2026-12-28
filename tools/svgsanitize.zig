// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Sanitizes one SVG document, and says what it took out.
//!
//! ```console
//! $ zig build svgsanitize -- upload.svg clean.svg
//! $ zig build svgsanitize -- upload.svg clean.svg --keep-web-links
//! ```
//!
//! `--sandbox` does it in a process that can do nothing else.

const std = @import("std");
const svg = @import("svg");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var args: std.process.Args.Iterator = try .initAllocator(init.minimal.args, gpa);
    defer args.deinit();
    _ = args.skip();

    var in_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var options: svg.sanitizer.Options = .{};
    var sandboxed = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--keep-web-links")) {
            options.links = .keep_web;
        } else if (std.mem.eql(u8, arg, "--sandbox")) {
            sandboxed = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return usage();
        } else if (in_path == null) {
            in_path = arg;
        } else if (out_path == null) {
            out_path = arg;
        } else return usage();
    }
    const input = in_path orelse return usage();
    const output = out_path orelse return usage();

    const src = try std.Io.Dir.cwd().readFileAlloc(io, input, gpa, .limited(options.limits.max_input_bytes));
    defer gpa.free(src);

    var buf: [256]svg.sanitizer.Removal = undefined;
    var report: svg.sanitizer.Report = .{ .buf = &buf };
    options.report = &report;
    const made = if (sandboxed)
        svg.sandbox.sanitize(gpa, src, .{ .sanitize = options })
    else
        svg.sanitize(gpa, src, options);
    const clean = made catch |err| {
        std.debug.print("svgsanitize: {s}: {t}\n", .{ input, err });
        std.process.exit(1);
    };
    defer gpa.free(clean);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = output, .data = clean });

    // The names are the document's, and a terminal is a thing that can be
    // written to in more ways than one.
    for (report.items()) |*r| {
        if (r.span) |span| {
            const at = std.zig.findLineColumn(src, span.start);
            std.debug.print("{s}:{d}:{d}: ", .{ input, at.line + 1, at.column + 1 });
        } else std.debug.print("{s}: ", .{input});
        std.debug.print("removed {t} {t} \"{f}\"", .{ r.kind, r.what, std.zig.fmtString(r.name.slice()) });
        if (r.element.len > 0) std.debug.print(" in <{f}>", .{std.zig.fmtString(r.element.slice())});
        if (r.id.len > 0) std.debug.print(" at #{f}", .{std.zig.fmtString(r.id.slice())});
        std.debug.print("\n", .{});
    }
    if (report.overflow > 0) std.debug.print("and {d} more\n", .{report.overflow});
}

fn usage() error{BadUsage} {
    std.debug.print("usage: svgsanitize <in.svg> <out.svg> [--keep-web-links] [--sandbox]\n", .{});
    return error.BadUsage;
}

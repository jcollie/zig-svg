// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Hold the sanitizer to two promises that need files to check.
//!
//! ```console
//! $ zig build check-sanitizer
//! $ zig build check-sanitizer -- --update
//! ```
//!
//! **Every attack comes out as it should.** `tests/sanitize` holds a document
//! for each way published of getting past a sanitizer, `NAME.svg`, beside
//! exactly what it has to become, `NAME.clean.svg`. `--update` writes the
//! second from what the sanitizer does now, and the difference is then for
//! somebody to read.
//!
//! **Every picture stays the same picture.** Each document of the oracle's
//! corpus is drawn as it is and drawn again sanitized, and the two have to
//! match in every byte. The few that cannot are named in `differs`.
//!
//! Both are sanitized a second time in the sandbox, where there is one, and
//! have to come out the same.
//!
//! `tools/check_browser.py` holds the same attacks to a third: that a real
//! browser opening what came out runs nothing and fetches nothing.

const std = @import("std");
const svg = @import("svg");

/// Large enough that a missing piece is a missing pixel, and no larger: this
/// draws the whole corpus twice.
const long_edge: f64 = 96;

/// Fixtures whose picture sanitizing changes, and why that is right.
const differs = [_]struct { []const u8, []const u8 }{
    // It is styled by a `data-` attribute, and those are taken out: they are
    // for a page's scripts, and can hold anything.
    .{ "css-attribute.svg", "styled by an attribute that is not kept" },
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    var args: std.process.Args.Iterator = try .initAllocator(init.minimal.args, gpa);
    defer args.deinit();
    _ = args.skip();
    const attacks_path = args.next() orelse return error.BadUsage;
    const pictures_path = args.next() orelse return error.BadUsage;
    const update = if (args.next()) |a| std.mem.eql(u8, a, "--update") else false;

    const font_path = init.environ_map.get("SVG_TEST_FONT") orelse "";
    const font: ?[]const u8 = if (font_path.len != 0)
        try std.Io.Dir.cwd().readFileAlloc(io, font_path, gpa, .limited(1 << 24))
    else
        null;
    defer if (font) |f| gpa.free(f);
    if (font == null) std.debug.print("no SVG_TEST_FONT: pictures with text in them are not compared\n", .{});

    const wrong = try checkAttacks(gpa, io, attacks_path, update) + try checkPictures(gpa, io, pictures_path, font);
    if (wrong > 0) {
        std.debug.print("{d} wrong\n", .{wrong});
        std.process.exit(1);
    }
}

/// In the sandbox and out of it.
fn sanitize(gpa: std.mem.Allocator, src: []const u8) ![]u8 {
    const outside = try svg.sanitize(gpa, src, .{});
    errdefer gpa.free(outside);
    if (svg.sandbox.available) {
        const inside = try svg.sandbox.sanitize(gpa, src, .{});
        defer gpa.free(inside);
        if (!std.mem.eql(u8, outside, inside)) return error.SandboxChangedTheDocument;
    }
    return outside;
}

fn checkAttacks(gpa: std.mem.Allocator, io: std.Io, path: []const u8, update: bool) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var wrong: usize = 0;
    var seen: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".svg") or std.mem.endsWith(u8, entry.name, ".clean.svg")) continue;
        seen += 1;
        const src = try dir.readFileAlloc(io, entry.name, gpa, .limited(1 << 22));
        defer gpa.free(src);
        const got = try sanitize(gpa, src);
        defer gpa.free(got);
        const stem = entry.name[0 .. entry.name.len - ".svg".len];
        const clean_name = try std.fmt.allocPrint(gpa, "{s}.clean.svg", .{stem});
        defer gpa.free(clean_name);
        if (update) {
            try dir.writeFile(io, .{ .sub_path = clean_name, .data = got });
            continue;
        }
        const want = dir.readFileAlloc(io, clean_name, gpa, .limited(1 << 22)) catch |err| {
            std.debug.print("{s}: {t}\n", .{ clean_name, err });
            wrong += 1;
            continue;
        };
        defer gpa.free(want);
        if (!std.mem.eql(u8, want, got)) {
            std.debug.print("{s}\n  should be {s}\n  and is    {s}\n", .{ stem, want, got });
            wrong += 1;
        }
    }
    std.debug.print("{d} attacks {s}\n", .{ seen, if (update) "written" else "checked" });
    if (seen == 0) return error.NothingChecked;
    return wrong;
}

fn anyFace(ctx: ?*anyopaque, _: svg.raster.FontRequest) ?[]const u8 {
    const font: *const []const u8 = @ptrCast(@alignCast(ctx.?));
    return font.*;
}

fn checkPictures(gpa: std.mem.Allocator, io: std.Io, path: []const u8, font: ?[]const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var wrong: usize = 0;
    var same: usize = 0;
    var undrawn: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".svg")) continue;
        const src = try dir.readFileAlloc(io, entry.name, gpa, .limited(1 << 22));
        defer gpa.free(src);
        var face = font orelse "";
        const fonts: ?svg.raster.FontResolver = if (font != null) .{ .ctx = @ptrCast(&face), .resolve = anyFace } else null;

        const before = draw(gpa, src, fonts) catch {
            undrawn += 1;
            continue;
        };
        defer gpa.free(before);
        const expected_to_differ = for (differs) |d| {
            if (std.mem.eql(u8, entry.name, d[0])) break true;
        } else false;

        const clean = try sanitize(gpa, src);
        defer gpa.free(clean);
        const is_same = if (draw(gpa, clean, fonts)) |after| blk: {
            defer gpa.free(after);
            break :blk std.mem.eql(u8, before, after);
        } else |err| blk: {
            if (!expected_to_differ) std.debug.print("{s}: {t} once sanitized\n", .{ entry.name, err });
            break :blk false;
        };
        if (is_same) same += 1;
        if (is_same == expected_to_differ) {
            std.debug.print("{s}: {s}\n", .{ entry.name, if (is_same) "is the same picture, and is said not to be" else "is another picture once sanitized" });
            wrong += 1;
        }
    }
    std.debug.print("{d} pictures the same, {d} not drawn to begin with\n", .{ same, undrawn });
    if (same == 0) return error.NothingChecked;
    return wrong;
}

fn draw(gpa: std.mem.Allocator, src: []const u8, fonts: ?svg.raster.FontResolver) ![]u8 {
    var doc = try svg.read(gpa, src);
    const scale = long_edge / @max(doc.width, doc.height);
    const width: u32 = @max(1, @as(u32, @intFromFloat(@ceil(doc.width * scale))));
    const height: u32 = @max(1, @as(u32, @intFromFloat(@ceil(doc.height * scale))));
    doc.deinit();
    var surface = try svg.render(gpa, src, .{ .width = width, .height = height, .fonts = fonts });
    defer surface.deinit(gpa);
    return gpa.dupe(u8, std.mem.sliceAsBytes(surface.image_surface_rgba.buf));
}

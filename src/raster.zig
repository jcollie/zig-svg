// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! From an SVG document to pixels: the reader, the path grammar and z2d's
//! rasterizer wired together.
//!
//! Two entry points. `render` makes a surface of its own and is what a program
//! wanting a picture calls. `draw` paints into a surface the caller already
//! has, at a position the caller chooses, and is what a program composing
//! several things into one image calls -- an icon above a label, say.
//!
//! Neither performs any I/O. The source is a byte slice, the result is memory,
//! and where either came from is the calling program's business. That is what
//! makes `sandbox` possible: rendering never needed a file, so a process that
//! cannot open one is still a perfectly capable renderer.

const std = @import("std");
const math = std.math;
const testing = std.testing;
const Allocator = std.mem.Allocator;

const z2d = @import("z2d");
const ztree = @import("ztree");

const bitmap = @import("bitmap.zig");
const color = @import("color.zig");
const css = @import("css");
const document = @import("document.zig");
const fe = @import("fe.zig");
const filter = @import("filter.zig");
const gradient = @import("gradient.zig");
const image = @import("image.zig");
const marker = @import("marker.zig");
const length = @import("length.zig");
const path = @import("path.zig");
const pattern = @import("pattern.zig");
const resample = @import("resample.zig");
const shapes = @import("shapes.zig");
const transform = @import("transform.zig");
const variables = @import("variables.zig");

/// How much a caller is willing to spend on a picture somebody else wrote.
///
/// Every number in an SVG is a number an attacker chose, and two of them --
/// the output size and the path length -- decide how much memory and how much
/// time the render takes. The defaults are sized for a program drawing icons
/// and illustrations for a person to look at: large enough that nothing real
/// is refused, small enough that a hostile file cannot ask for a terabyte.
pub const Limits = struct {
    /// The widest picture to rasterize.
    max_width: u32 = 1 << 14,

    /// The tallest picture to rasterize.
    max_height: u32 = 1 << 14,

    /// The most pixels to rasterize, however they are arranged. This is the
    /// bound that matters: width and height can each be modest while their
    /// product is not, and it is the product that is allocated. At four bytes
    /// a pixel the default is a quarter of a gigabyte.
    max_pixels: u64 = 1 << 26,

    /// The most `z2d.Path` nodes the document's shapes may produce between
    /// them.
    ///
    /// Nodes rather than bytes of source, because the two are not
    /// proportional: `a` with a large sweep produces four cubics from a dozen
    /// characters, and repeating it is the cheapest way to write an expensive
    /// path.
    ///
    /// A budget for the whole document rather than for each shape. Per shape
    /// it would bound nothing: ten thousand `<path>` elements, each just under
    /// the limit, is the same denial of service written out longhand.
    max_path_nodes: usize = 1 << 20,

    /// The most `<path>` elements to draw.
    ///
    /// The node budget does not cover this. An empty `d` produces no nodes and
    /// still costs a fill, and a fill allocates its plotted polygons and a
    /// scanline mask however little there is to plot -- so a document of a
    /// million empty paths is bounded by this and by nothing else.
    max_shapes: usize = 1 << 12,

    /// How deep a stack of composited layers to allow.
    ///
    /// A container with an `opacity` has to be drawn into a surface of its own
    /// and composited once, and each such surface is the size of the whole
    /// picture. So this multiplies the memory a render can take: the ceiling
    /// is `max_pixels` times four bytes times *this*, and a sandboxed render's
    /// `working_bytes` has to cover it. A clip or a mask is another such
    /// surface on top, and `max_mask_depth` says how many of those can be
    /// alive at once.
    ///
    /// Eight is far past any document that means something by its nesting.
    max_layers: usize = 8,

    /// The most tiles to draw for one `<pattern>`.
    ///
    /// Each is clipped to its own cell, because §13.3 hides what overflows a
    /// tile, and a clip is a surface -- so a pattern whose tile is a hundredth
    /// of a unit across on a shape a thousand units wide is a great many
    /// surfaces. The tiles are counted before any is drawn and the whole
    /// pattern is refused if there are too many, rather than a partial lattice
    /// being painted.
    max_pattern_tiles: usize = 1 << 14,

    /// How deep to follow a mask into another mask.
    ///
    /// A `<mask>` may carry a `mask` of its own and a `<clipPath>` a
    /// `clip-path` of its own, and each level is another surface the size of
    /// the picture plus a walk of its content. The recursion is bounded here
    /// rather than by the cycle check in the walk, because a mask naming
    /// itself is a cycle the *iterator* never sees -- each level starts a
    /// fresh walk that is perfectly finite on its own.
    max_mask_depth: usize = 4,

    /// The most source to buffer, for the callers that have to buffer it --
    /// `sandbox.render` copies the document into memory before it forks,
    /// because a sandboxed process that could still read its input would need
    /// a system call this library would rather not permit it.
    ///
    /// Unused by `render` and `draw`, which are handed a slice and never hold
    /// anything the caller did not already have.
    max_input_bytes: u64 = 1 << 24,

    /// The most pixels to decode for `<image>` elements, over all of them
    /// together, reductions included.
    ///
    /// The encoded picture is bounded already -- it is inside the document,
    /// and `max_input_bytes` bounds that -- but the decoded one is not: a PNG
    /// of a few hundred bytes can declare itself sixteen thousand pixels
    /// square and compress the lot to nothing. So this is the number that
    /// bounds what an `<image>` costs, and a sandboxed render reserves four
    /// bytes a pixel of it on top of `working_bytes`. The default is a picture
    /// of four thousand pixels square, sixty-four megabytes of RGBA.
    max_image_pixels: u64 = 1 << 24,

    /// The most distinct `<image>` elements to decode. A decode costs
    /// something however small the picture is, so this bounds a document of a
    /// thousand one-pixel images, which `max_image_pixels` would not.
    max_images: usize = 1 << 8,

    /// The most markers to draw, over the whole document.
    ///
    /// A marker is drawn at every vertex of every path that names one, and
    /// each is a walk of the `<marker>`'s content -- so a path of a few
    /// thousand short segments with a marker of a few hundred shapes is a
    /// great deal of drawing from a small file. The vertices of a path are
    /// counted before any of its markers is drawn, and the whole path is
    /// refused rather than drawn in part.
    max_markers: usize = 1 << 14,

    /// Nothing is refused. For a program drawing files it produced itself, on
    /// a machine it is not sharing.
    pub const unlimited: Limits = .{
        .max_width = math.maxInt(u32),
        .max_height = math.maxInt(u32),
        .max_pixels = math.maxInt(u64),
        .max_path_nodes = math.maxInt(usize),
        .max_shapes = math.maxInt(usize),
        .max_layers = 64,
        .max_input_bytes = math.maxInt(u64),
        .max_image_pixels = math.maxInt(u64),
        .max_images = math.maxInt(usize),
        .max_markers = math.maxInt(usize),
    };

    /// Refuses a picture this budget will not pay for.
    ///
    /// Zero in either dimension is refused as well: z2d surfaces start at 1×1,
    /// and a renderer that returned a zero-pixel one would hand every caller
    /// an edge case to discover for themselves.
    pub fn check(self: Limits, width: u64, height: u64) error{ ImageTooLarge, BadSize }!void {
        if (width == 0 or height == 0) return error.BadSize;
        if (width > self.max_width or height > self.max_height) return error.ImageTooLarge;
        // In u64 and so cannot overflow: both sides are already below 2^32.
        if (width * height > self.max_pixels) return error.ImageTooLarge;
    }
};

/// How to draw.
pub const Options = struct {
    /// The output size in pixels. Either left null takes that dimension from
    /// the `viewBox`, rounded up -- which is what `width` and `height` on the
    /// `<svg>` element would say if this reader read them.
    width: ?u32 = null,
    height: ?u32 = null,

    /// What to paint a shape that names no color of its own, and what
    /// `fill="currentColor"` resolves to.
    ///
    /// SVG's initial `fill` is black, and so is this -- but a shape whose
    /// document says nothing is painted in *this* color rather than in black,
    /// which is a deliberate difference. Not one of the 7,447 Material Design
    /// Icons carries a `fill`, so under the letter of the specification the
    /// set could only ever be drawn black; this is what lets a caller draw one
    /// in any color they like. A document that does name a color is drawn in
    /// the color it names.
    ///
    /// An `rgba` or `argb` pixel must be premultiplied, which z2d checks and
    /// refuses.
    fill: z2d.Pixel = .{ .rgba = .{ .r = 0, .g = 0, .b = 0, .a = 255 } },

    /// What to clear the surface to before drawing. Null leaves it at the
    /// pixel type's zero value, which for `rgba` is transparent and for `rgb`
    /// is black.
    ///
    /// Ignored by `draw`, which never clears a surface it did not make.
    background: ?z2d.Pixel = null,

    /// The surface to make. The default carries an alpha channel, because an
    /// icon that cannot be transparent is not much of an icon.
    ///
    /// Overridden by `background` when there is one: a surface cleared to a
    /// pixel takes its type from that pixel, so naming both and having them
    /// disagree would mean silently ignoring one of them.
    surface_type: z2d.surface.SurfaceType = .image_surface_rgba,

    /// The rule for a shape whose document names none. SVG's initial
    /// `fill-rule` is `nonzero`, and so is this.
    fill_rule: z2d.options.FillRule = .non_zero,

    /// What `stroke="currentColor"` resolves to when nothing named a `color`,
    /// which is the same color a fill would use.
    ///
    /// There is deliberately no "default stroke": SVG's initial `stroke` is
    /// `none`, so a shape whose document says nothing about stroking is not
    /// stroked. Doing otherwise would put lines in a picture that the document
    /// does not have -- which is the opposite of the `fill` case, where the
    /// document saying nothing is the *normal* case for an icon.
    stroke_width: f64 = 1.0,

    anti_aliasing_mode: z2d.options.AntiAliasMode = .default,
    tolerance: f64 = z2d.options.default_tolerance,

    limits: Limits = .{},

    /// Where the fonts come from, or null when the caller has none to give.
    ///
    /// A document with `<text>` in it and no resolver is refused rather than
    /// drawn without its text.
    fonts: ?FontResolver = null,

    /// Where a picture comes from when an `<image>` names it by anything
    /// other than a `data:` URL, or null when the caller has none to give.
    ///
    /// A `data:` URL needs no resolver: the picture is in the document. Any
    /// other `href` without one is refused, like `<text>` without a font.
    images: ?ImageResolver = null,

    /// The reader's languages, most preferred first, which a `<switch>` or a
    /// `systemLanguage` attribute is tested against. Borrowed for the render.
    /// See `document.ReadOptions.languages`.
    languages: []const []const u8 = document.ReadOptions.default_languages,

    /// Stylesheets from the caller, applied before the document's own. See
    /// `document.ReadOptions.stylesheets`: this is how a picture is recolored
    /// or outlined without editing it, since a stylesheet outweighs any
    /// presentation attribute the document wrote.
    stylesheets: []const []const u8 = &.{},

    /// Whether the picture is drawn for a dark color scheme or a light one,
    /// and for a reader who asked for less motion: what the document's media
    /// queries are asked, alongside the size it is drawn at.
    color_scheme: css.media.ColorScheme = .light,
    reduced_motion: css.media.ReducedMotion = .no_preference,

    /// Custom properties for a `var()` in the document to be substituted
    /// from, each named with its leading `--` and valued as CSS text.
    /// Borrowed for the render. See `variables.zig`.
    ///
    /// A `var()` naming one that is not here takes its fallback, so a
    /// document written as `fill="var(--color0, yellow)"` draws yellow
    /// when this is empty.
    variables: []const variables.Entry = &.{},
};

/// How the caller supplies a picture an `<image>` names by URL. See
/// `bitmap.Resolver`, which says what it is asked and where it runs.
pub const ImageResolver = bitmap.Resolver;

/// What a document asks for when it wants a font.
pub const FontRequest = struct {
    /// One name out of the `font-family` list, trimmed and unquoted. Empty
    /// when the resolver is being asked for its **default** face: that happens
    /// after every name in the list has been offered and none answered, and
    /// also when the document named no family at all.
    family: []const u8,
    /// §10.10's numeric weight: 400 for `normal`, 700 for `bold`.
    weight: u16 = 400,
    italic: bool = false,
};

/// How the caller supplies fonts.
///
/// A callback rather than a list, so that a caller with a font database can
/// answer out of it and one with a single embedded face can ignore the
/// question. The bytes are borrowed: the resolver keeps ownership and they
/// must outlive the render.
///
/// **It runs inside the sandboxed child.** `sandbox.render` forks and installs
/// a seccomp filter before the document is parsed, so a resolver that opens a
/// file or reaches the network dies of the filter and the render comes back as
/// `error.SandboxViolation`. That is a loud failure rather than a quiet one,
/// but it is still a failure: a resolver must answer out of memory it already
/// holds. Reading the font files is the caller's job, and doing it before the
/// render is the caller's job too.
pub const FontResolver = struct {
    /// Passed back to `resolve` untouched. Whatever the caller needs to find a
    /// face -- a database, a hash map, a single slice.
    ctx: ?*anyopaque = null,

    /// Answers with the bytes of a face, or null when it has none for this
    /// request. Called once per name in the `font-family` list, in order, and
    /// then once more with an empty `family` for the default.
    resolve: *const fn (ctx: ?*anyopaque, req: FontRequest) ?[]const u8,

    /// The face for a shape, or null when nothing answers.
    ///
    /// §10.10's `font-family` is a list in preference order, so each name is
    /// offered in turn. When none answers -- or the document named none --
    /// the resolver is asked for its default, which is what every other
    /// renderer does with a family it does not have. Refusing instead would
    /// refuse a great many real documents, since naming a font the machine
    /// lacks is the ordinary case rather than the exceptional one.
    pub fn faceFor(self: FontResolver, shape: document.Shape) ?[]const u8 {
        const req: FontRequest = .{
            .family = "",
            .weight = shape.font_weight orelse 400,
            .italic = shape.font_italic orelse false,
        };
        if (shape.font_family) |list| {
            var it = std.mem.splitScalar(u8, list, ',');
            while (it.next()) |raw| {
                const name = std.mem.trim(u8, raw, " \t\r\n'\"");
                if (name.len == 0) continue;
                var named = req;
                named.family = name;
                if (self.resolve(self.ctx, named)) |bytes| return bytes;
            }
        }
        return self.resolve(self.ctx, req);
    }
};

/// Everything a render can fail with.
pub const Error = document.Error || document.BuildError || path.BuildError || z2d.painter.FillError || error{
    /// The picture is larger than `Limits` permits.
    ImageTooLarge,
    /// A width or height of zero, whether asked for or taken from the viewBox.
    BadSize,
    /// The document has more `<path>` elements than `Limits.max_shapes`.
    TooManyShapes,
    /// A `stroke-dasharray` naming more than `max_dashes` lengths.
    TooManyDashes,
    /// A `fill` or `stroke` naming an element that is not a paint server at
    /// all.
    UnsupportedPaintServer,
    /// A `<pattern>` whose lattice would need more tiles than
    /// `Limits.max_pattern_tiles` to cover what it paints.
    TooManyPatternTiles,
    /// A document with `<text>` in it, and either no `Options.fonts` at all or
    /// a resolver that answered nothing -- not even a default. Refused rather
    /// than drawn with the text missing.
    NoFontSupplied,
    /// Bytes a resolver returned that are not a font this can read.
    BadFont,
    /// A `<textPath>` naming something with no geometry to follow.
    BadTextPath,
    /// Containers needing a layer of their own, nested more deeply than
    /// `Limits.max_layers`.
    TooManyLayers,
    /// A `clip-path` naming something that is not a `<clipPath>`.
    BadClipPath,
    /// A `mask` naming something that is not a `<mask>`.
    BadMask,
    /// A `clipPathUnits`, `maskUnits` or `maskContentUnits` that is neither
    /// `userSpaceOnUse` nor `objectBoundingBox`. Refused rather than taken as
    /// the default, because a document that misspells one means something by
    /// it and the two answers differ by the whole bounding box.
    UnsupportedClipUnits,
    /// Masks and clips nested more deeply than `Limits.max_mask_depth` -- a
    /// `<mask>` whose content is itself masked, or a `<clipPath>` carrying a
    /// `clip-path` of its own, repeated past any sense.
    TooManyMaskHops,
    /// More markers than `Limits.max_markers`.
    TooManyMarkers,
} || gradient.Error || pattern.Error || filter.Error || image.Error || bitmap.Error;

/// Where in a surface to draw, in pixels.
pub const Box = struct {
    x: f64 = 0,
    y: f64 = 0,
    width: f64,
    height: f64,
};

/// Render `src` into a surface of its own.
///
/// The caller owns the surface and releases it with `z2d.Surface.deinit`.
pub fn render(gpa: Allocator, src: []const u8, opts: Options) Error!z2d.Surface {
    var doc = try document.readWith(gpa, src, readOptions(opts, null));
    defer doc.deinit();

    // The document's own size, which is what `width` and `height` say when it
    // has them and the `viewBox`'s extent when it does not.
    const width = opts.width orelse fitDimension(doc.width);
    const height = opts.height orelse fitDimension(doc.height);
    try opts.limits.check(width, height);

    // Read at its own size, because the size it is drawn at was not known
    // until it had been read. A document whose styles asked a media query
    // about that is read again at the size it is actually drawn -- once, and
    // only then.
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    if (doc.media_dependent and (w != doc.width or h != doc.height)) {
        const again = try document.readWith(gpa, src, readOptions(opts, .{ .width = w, .height = h }));
        doc.deinit();
        doc = again;
    }

    var surface = if (opts.background) |px|
        try z2d.Surface.initPixel(px, gpa, @intCast(width), @intCast(height))
    else
        try z2d.Surface.init(opts.surface_type, gpa, @intCast(width), @intCast(height));
    errdefer surface.deinit(gpa);

    try drawDocument(gpa, &surface, &doc, .{
        .width = @floatFromInt(width),
        .height = @floatFromInt(height),
    }, opts);

    return surface;
}

/// Render `src` into a surface the caller already has, inside `box`.
///
/// The surface is not cleared: whatever is already there is drawn over, which
/// is the point -- this is how an icon goes on top of a background somebody
/// else painted.
pub fn draw(
    gpa: Allocator,
    surface: *z2d.Surface,
    src: []const u8,
    box: Box,
    opts: Options,
) Error!void {
    var doc = try document.readWith(gpa, src, readOptions(opts, box));
    defer doc.deinit();
    return drawDocument(gpa, surface, &doc, box, opts);
}

/// How a document is read for drawing under `opts`, at `size` when it is
/// known.
fn readOptions(opts: Options, size: ?Box) document.ReadOptions {
    return .{
        .languages = opts.languages,
        .stylesheets = opts.stylesheets,
        .variables = opts.variables,
        .max_shapes = opts.limits.max_shapes,
        .media = .{
            .width = if (size) |b| b.width else null,
            .height = if (size) |b| b.height else null,
            .color_scheme = opts.color_scheme,
            .reduced_motion = opts.reduced_motion,
        },
    };
}

/// The half of `draw` that has the document already, so that `render` does not
/// parse the XML twice to find out how large to make its surface.
///
/// Each `<path>` is built and filled on its own, in document order, which is
/// SVG's painting model: a shape is painted over whatever is already there.
///
/// Filling them separately is not the same as building them into one path and
/// filling that once, which would be cheaper. Two overlapping subpaths wound
/// in opposite directions leave a hole under the nonzero rule; painted as two
/// shapes the second simply covers the first. Merging them would quietly
/// choose the first answer for a document that means the second.
fn drawDocument(
    gpa: Allocator,
    destination: *z2d.Surface,
    doc: *document.Document,
    box: Box,
    opts: Options,
) Error!void {
    if (doc.shape_count > opts.limits.max_shapes) return error.TooManyShapes;
    return drawFrom(gpa, destination, doc, doc.paths(), doc.transformFor(box.x, box.y, box.width, box.height), opts);
}

/// Draw what `walk` yields onto `destination`, under `base`: the matrix
/// from the root's user space to the surface.
///
/// `drawDocument` with the walk chosen by the caller, which is how
/// `glyph` draws one element of a document rather than all of it. Everything
/// a render lends the walk -- the measurer, the custom properties -- is
/// installed here and taken back after.
pub fn drawFrom(
    gpa: Allocator,
    destination: *z2d.Surface,
    doc: *document.Document,
    walk: document.PathIterator,
    base: z2d.Transformation,
    opts: Options,
) Error!void {
    var lent: Lent = undefined;
    lent.install(gpa, doc, opts);
    defer lent.deinit(doc);
    drawWalk(gpa, destination, doc, walk, base, opts) catch |err| return lent.failure(err);
    if (lent.vars.failure) |err| return err;
}

/// The union of the boxes of what `walk` yields, in the root's user space,
/// or null when it yields nothing with any extent. With `with_stroke`, each
/// shape's box is grown by as far as its stroke can reach.
///
/// Each shape's own geometry, before any clip, mask, filter or marker: a
/// clip can only shrink what is drawn, so the box is never too small for
/// that, and the others are left out.
pub fn measureFrom(
    gpa: Allocator,
    doc: *document.Document,
    walk: document.PathIterator,
    with_stroke: bool,
    opts: Options,
) Error!?Box {
    var lent: Lent = undefined;
    lent.install(gpa, doc, opts);
    defer lent.deinit(doc);
    var it = walk;
    const box = extentOf(gpa, doc, &it, with_stroke, opts) catch |err| return lent.failure(err);
    if (lent.vars.failure) |err| return err;
    return box;
}

/// How many shapes and pictures `walk` yields, refused past
/// `Limits.max_shapes`, with the custom properties installed that the walk
/// reads its paints through.
pub fn countFrom(gpa: Allocator, doc: *document.Document, walk: document.PathIterator, opts: Options) Error!usize {
    var lent: Lent = undefined;
    lent.install(gpa, doc, opts);
    defer lent.deinit(doc);
    var it = walk;
    var count: usize = 0;
    while (it.next() catch |err| return lent.failure(err)) |item| {
        if (item != .shape and item != .image) continue;
        count += 1;
        if (count > opts.limits.max_shapes) return error.TooManyShapes;
    }
    if (lent.vars.failure) |err| return err;
    return count;
}

/// What a render lends a document for as long as it draws: the measurer for
/// `transform-box: fill-box`, and the custom properties for `var()`.
///
/// Installed in place, because the document is lent pointers into it.
const Lent = struct {
    measuring: Measuring,
    vars: variables.Variables,

    fn install(self: *Lent, gpa: Allocator, doc: *document.Document, opts: Options) void {
        self.* = .{
            .measuring = .{ .gpa = gpa, .doc = doc, .opts = opts },
            .vars = .init(gpa, opts.variables),
        };
        doc.measurer = self.measuring.measurer();
        doc.variables = &self.vars;
    }

    fn deinit(self: *Lent, doc: *document.Document) void {
        doc.measurer = null;
        doc.variables = null;
        self.measuring.deinit();
        self.vars.deinit();
    }

    /// The error the walk reported, or what really went wrong behind it.
    fn failure(self: *const Lent, err: Error) Error {
        // The measurer can only answer with the walk's own errors, so it
        // kept what really went wrong and said this instead.
        if (err == error.MeasureFailed) if (self.measuring.failure) |f| return f;
        // And a substitution that ran out of memory reads as an unset
        // property, which the walk may then have refused for other reasons.
        if (self.vars.failure) |f| return f;
        return err;
    }
};

/// Measures elements for `transform-box: fill-box`, on behalf of the walk:
/// see `document.Measurer`.
///
/// Each element is measured once however often it is asked about, so that a
/// box inside a box inside a box costs one walk apiece rather than one per
/// level above it. That makes the answer the element's own rather than the
/// answer for each place a `<use>` draws it, which differs only where what
/// it inherits changes its extent -- a font size, on text.
const Measuring = struct {
    gpa: Allocator,
    doc: *const document.Document,
    opts: Options,
    boxes: std.AutoHashMapUnmanaged(ztree.NodeId, ?document.Bounds) = .empty,
    /// The elements being measured, outermost first. One asked for again
    /// while it is being measured is a `<use>` that reaches back to where it
    /// is, which drawing it would never finish either.
    open: [max_depth]ztree.NodeId = undefined,
    depth: usize = 0,
    /// What went wrong, when measuring failed with an error the walk has no
    /// name for.
    failure: ?Error = null,

    /// How many measurements may be open inside one another. Each holds a
    /// walk on the stack, so this is what bounds the stack.
    const max_depth = 16;

    fn deinit(self: *Measuring) void {
        self.boxes.deinit(self.gpa);
    }

    fn measurer(self: *Measuring) document.Measurer {
        return .{ .context = self, .measure = measure };
    }

    fn measure(context: *anyopaque, node: ztree.NodeId) document.Error!?document.Bounds {
        const self: *Measuring = @ptrCast(@alignCast(context));
        if (self.boxes.get(node)) |known| return known;
        for (self.open[0..self.depth]) |n| if (n == node) return error.RecursiveUse;
        if (self.depth == max_depth) return error.TooDeeplyNested;
        self.open[self.depth] = node;
        self.depth += 1;
        defer self.depth -= 1;

        var it = try self.doc.boxWalk(node);
        const extent = extentOf(self.gpa, self.doc, &it, false, self.opts) catch |err| {
            // A failure further in has already been kept; keep the first.
            if (err != error.MeasureFailed or self.failure == null) self.failure = err;
            return error.MeasureFailed;
        };
        const bounds: ?document.Bounds = if (extent) |b|
            .{ .x = b.x, .y = b.y, .width = b.width, .height = b.height }
        else
            null;
        try self.boxes.put(self.gpa, node, bounds);
        return bounds;
    }
};

/// `drawDocument` once the measurer is in place, under `base`: the
/// document's `viewBox` mapped to where on the surface it goes.
fn drawWalk(
    gpa: Allocator,
    destination: *z2d.Surface,
    doc: *const document.Document,
    walk_from: document.PathIterator,
    base: z2d.Transformation,
    opts: Options,
) Error!void {
    // Spent down across the whole document rather than reset per shape. See
    // `Limits.max_path_nodes`.
    var nodes_left = opts.limits.max_path_nodes;

    // A container with an `opacity` is drawn into a surface of its own and
    // composited once, so the walk's groups become a stack of surfaces here.
    // `target` is whichever is on top, and the caller's surface at the bottom.
    var layers: Layers = .{ .bottom = destination };
    defer layers.deinit(gpa);

    // Every picture decoded once for the whole render, however many times it
    // is drawn, and paid for out of one budget.
    var images: bitmap.Cache = .init(.{
        .pixels = opts.limits.max_image_pixels,
        .images = opts.limits.max_images,
        .max_width = opts.limits.max_width,
        .max_height = opts.limits.max_height,
    });
    defer images.deinit(gpa);

    var markers_left = opts.limits.max_markers;

    var svgs: SvgImages = .{};
    defer svgs.deinit(gpa);

    var texts: TextLayouts = .{};
    defer texts.deinit(gpa);

    var walk = walk_from;
    return drawItems(gpa, &layers, doc, &walk, .{
        .base = base,
        .nodes_left = &nodes_left,
        .depth = 0,
        .images = &images,
        .markers_left = &markers_left,
        .svgs = &svgs,
        .texts = &texts,
    }, opts);
}

/// Every SVG a render has drawn as a picture, read once each.
///
/// Each document is on the heap, because the measurer is lent to one by
/// pointer and a map that grows moves its values. The bytes are kept beside
/// what was read from them, so that nothing read can outlive its source.
const SvgImages = struct {
    entries: std.AutoHashMapUnmanaged(bitmap.Key, Entry) = .empty,

    const Entry = struct {
        doc: *document.Document,
        bytes: []u8,
    };

    fn deinit(self: *SvgImages, gpa: Allocator) void {
        var it = self.entries.valueIterator();
        while (it.next()) |e| {
            e.doc.deinit();
            gpa.destroy(e.doc);
            gpa.free(e.bytes);
        }
        self.entries.deinit(gpa);
    }
};

/// What an `<image>` or an `feImage` draws: a decoded bitmap, or an SVG
/// document drawn as a picture.
const Picture = union(enum) {
    bitmap: *bitmap.Bitmap,
    svg: *document.Document,

    /// Its own size: a bitmap's in pixels, and an SVG's what it says it is.
    fn size(self: Picture) Size {
        return switch (self) {
            .bitmap => |b| .{ .width = @floatFromInt(b.width()), .height = @floatFromInt(b.height()) },
            .svg => |d| .{ .width = d.width, .height = d.height },
        };
    }
};

/// The resolver a document may ask for its pictures: the caller's, unless
/// the document is itself a picture, which gets `data:` URLs alone.
fn resolverFor(doc: *const document.Document, opts: Options) ?bitmap.Resolver {
    return if (doc.as_image) null else opts.images;
}

/// The picture that `node` of `doc` names, fetched and decoded -- or read,
/// for an SVG -- the first time it is asked for.
fn pictureFor(gpa: Allocator, doc: *const document.Document, node: ztree.NodeId, href: []const u8, pass: Pass, opts: Options) Error!Picture {
    const key: bitmap.Key = .{ .tree = doc.tree, .node = node };
    if (pass.svgs.entries.get(key)) |e| return .{ .svg = e.doc };
    if (pass.images.entries.getPtr(key)) |b| return .{ .bitmap = b };

    const resolver = resolverFor(doc, opts);
    {
        var fetched = try bitmap.fetch(gpa, href, resolver);
        defer fetched.deinit();
        if (fetched.isSvg()) {
            try pass.images.takeOne();
            const bytes = try gpa.dupe(u8, fetched.bytes);
            errdefer gpa.free(bytes);
            const nested = try gpa.create(document.Document);
            errdefer gpa.destroy(nested);
            // The caller's stylesheets are for the caller's document, and do
            // not reach into a picture that happens to be drawn in it.
            nested.* = try document.readWith(gpa, bytes, .{ .languages = opts.languages });
            errdefer nested.deinit();
            nested.as_image = true;
            try pass.svgs.entries.putNoClobber(gpa, key, .{ .doc = nested, .bytes = bytes });
            return .{ .svg = nested };
        }
    }
    return .{ .bitmap = try pass.images.get(gpa, key, href, resolver) };
}

/// Draw an SVG as a picture onto `target`, fitted into `rect` and cut to it.
///
/// resvg's reading, which is SVG 1.1 §5.7's: the document is drawn at the
/// size it says it is -- its own `viewBox` fitted to that by its own
/// `preserveAspectRatio` -- and that size is fitted into the rectangle by the
/// `<image>`'s. It is drawn as vectors, under the matrix that places it,
/// rather than as a bitmap resampled, so that it is as sharp as anything else
/// in the picture; into a surface of its own, cut to the rectangle, and
/// composited at `opacity`.
///
/// It shares the render's budgets -- nodes, markers, pictures -- so that a
/// document cannot buy more of them by drawing itself as a picture, and it is
/// a level of nesting as a mask or a pattern is, which is what bounds a
/// picture that is, one way or another, itself.
fn paintSvg(
    gpa: Allocator,
    target: *z2d.Surface,
    nested: *document.Document,
    im: document.Image,
    rect: Box,
    ctm: z2d.Transformation,
    opacity: f64,
    pass: Pass,
    opts: Options,
) Error!void {
    if (alphaByte(opacity) == 0) return;
    if (pass.depth >= opts.limits.max_mask_depth) return error.TooManyMaskHops;
    if (nested.shape_count > opts.limits.max_shapes) return error.TooManyShapes;
    if (!(nested.width > 0) or !(nested.height > 0)) return;

    const placement = document.viewBoxTransform(
        .{ .min_x = 0, .min_y = 0, .width = nested.width, .height = nested.height },
        im.preserve_aspect_ratio,
        rect.x,
        rect.y,
        rect.width,
        rect.height,
    );
    const placed: Box = .{
        .x = placement.tx,
        .y = placement.ty,
        .width = nested.width * placement.ax,
        .height = nested.height * placement.dy,
    };
    const visible = intersect(rect, placed) orelse return;
    const base = ctm.mul(placement).mul(nested.transformFor(0, 0, nested.width, nested.height));
    if (!transform.isFinite(base)) return error.NonFiniteTransform;

    var ink = try z2d.Surface.init(.image_surface_rgba, gpa, target.getWidth(), target.getHeight());
    defer ink.deinit(gpa);
    {
        var measuring: Measuring = .{ .gpa = gpa, .doc = nested, .opts = opts };
        defer measuring.deinit();
        nested.measurer = measuring.measurer();
        defer nested.measurer = null;

        var layers: Layers = .{ .bottom = &ink };
        defer layers.deinit(gpa);
        var walk = nested.paths();
        drawItems(gpa, &layers, nested, &walk, .{
            .base = base,
            .nodes_left = pass.nodes_left,
            .depth = pass.depth + 1,
            .images = pass.images,
            .markers_left = pass.markers_left,
            .svgs = pass.svgs,
            .texts = pass.texts,
        }, opts) catch |err| {
            if (err == error.MeasureFailed) if (measuring.failure) |f| return f;
            return err;
        };
    }

    // Cut to the rectangle, as a bitmap's overflow under `slice` is.
    var outline: z2d.Path = .empty;
    defer outline.deinit(gpa);
    try document.buildShape(&outline, gpa, .{ .rect = .{
        .x = visible.x,
        .y = visible.y,
        .width = visible.width,
        .height = visible.height,
        .rx = null,
        .ry = null,
    } }, ctm, .{ .max_nodes = 16 });
    if (outline.nodes.items.len == 0) return;
    var cut = try fillCoverage(gpa, &ink, outline.nodes.items, .{
        .anti_aliasing_mode = opts.anti_aliasing_mode,
        .tolerance = opts.tolerance,
    });
    defer cut.deinit(gpa);
    const precision: z2d.compositor.SurfaceCompositor.RunOptions = .{ .precision = .float };
    ink.composite(&cut, .dst_in, 0, 0, precision);
    if (opacity < 1.0) {
        const faded: z2d.Pixel = .{ .alpha8 = .{ .a = alphaByte(opacity) } };
        z2d.compositor.SurfaceCompositor.run(&ink, 0, 0, 1, .{
            .{ .operator = .dst_in, .src = .{ .pixel = faded } },
        }, precision);
    }
    target.composite(&ink, .src_over, 0, 0, precision);
}

/// Spend `used` nodes from the document's budget, or refuse when it has run
/// out.
///
/// Not a plain subtraction, and the difference is a panic. Several of the
/// builders produce a fixed number of nodes whatever `max_nodes` says -- a
/// `<rect>` is five and an `<ellipse>` rather more, because there is no
/// sensible half-drawn rectangle -- and text produces however many its glyphs
/// need. So the budget can be overshot, and subtracting past zero in a `usize`
/// is an integer overflow, which is a crash rather than an error.
///
/// Overshooting *is* the budget running out, so that is what it reports.
///
/// The fuzzer found this through a `<pattern>`, which is where it became easy
/// to reach: a pattern draws its content once per cell of the lattice and they
/// all spend from the one budget, so a document with a fine enough pattern
/// drains it to nearly nothing and then the next rectangle asks for five.
fn spendNodes(pass: Pass, used: usize) Error!void {
    if (used > pass.nodes_left.*) return error.PathTooComplex;
    pass.nodes_left.* -= used;
}

/// Everything a run of `drawItems` shares with the one that called it.
const Pass = struct {
    /// The matrix outside every shape's own: the viewBox-to-pixels mapping for
    /// the document itself, and the identity for a `<mask>`, whose content
    /// matrix is folded into its iterator instead.
    base: z2d.Transformation,
    /// The document's node budget, spent by every pass alike so that a
    /// document cannot buy itself more of it by drawing inside a mask.
    nodes_left: *usize,
    /// How many masks and clips deep this pass already is.
    depth: usize,
    /// The pictures decoded so far, shared by every pass for the same reason
    /// the node budget is: an `<image>` inside a mask or a pattern tile is
    /// the same picture as one outside it.
    images: *bitmap.Cache,
    /// The document's marker budget; see `Limits.max_markers`.
    markers_left: *usize,
    /// The SVGs drawn as pictures so far, read once each for the whole
    /// render as the bitmaps are decoded once.
    svgs: *SvgImages,
    /// The `<text>` elements laid out so far, each once for the whole render.
    texts: *TextLayouts,
    /// The markers this pass is drawing the content of, innermost first. A
    /// marker met again inside itself draws nothing, as resvg's does: its
    /// content inherits from the marker's ancestors, so a `marker` property
    /// on an enclosing group reaches the marker's own paths.
    drawing: ?*const MarkerLink = null,
};

const MarkerLink = struct {
    node: ztree.NodeId,
    outer: ?*const MarkerLink,
};

/// Draw whatever a walk yields onto the top of a layer stack.
///
/// The document itself and the content of a `<mask>` are drawn by the same
/// code, which is what makes a mask as expressive as the picture: a group
/// inside one gets its layer, a gradient inside one gets its bounding box, and
/// a clip inside one gets cut.
fn drawItems(
    gpa: Allocator,
    layers: *Layers,
    doc: *const document.Document,
    items: *document.PathIterator,
    pass: Pass,
    opts: Options,
) Error!void {
    const width = layers.bottom.getWidth();
    const height = layers.bottom.getHeight();
    const view_box = pass.base;

    // What the runs of a `<text>` share: its layout, and where the last one
    // went, for its decorations.
    var pen: Pen = .{ .layouts = pass.texts };

    while (try items.next()) |item| {
        const shape = switch (item) {
            .shape => |sh| sh,
            .open_group => |g| {
                const group_ctm = view_box.mul(g.transform);
                const cut = try clipToViewport(gpa, try buildCut(
                    gpa,
                    doc,
                    .{ .clip_path = g.clip_path, .mask = g.mask },
                    group_ctm,
                    .{ .container = g.node },
                    pass,
                    width,
                    height,
                    opts,
                ), g.viewport, group_ctm, width, height, opts);
                // `cut` is this caller's until `layers.open` takes it, and `open`
                // frees what it was handed when it fails -- so it is released here
                // only if the filter fails first, and never by an `errdefer` that
                // would free it a second time after a refused `open`.
                const filtered = buildFilter(
                    gpa,
                    doc,
                    g.filter,
                    group_ctm,
                    .{ .container = g.node },
                    currentOf(g.current_color, g.current_deferred, g.color_scheme, opts) orelse callerColor(opts),
                    g.color_scheme,
                    width,
                    height,
                    opts,
                    pass,
                ) catch |err| {
                    if (cut) |c| {
                        var owned = c;
                        owned.deinit(gpa);
                    }
                    return err;
                };
                try layers.open(gpa, g.opacity, cut, filtered, g.blend, opts.limits.max_layers);
                continue;
            },
            .close_group => {
                try layers.close(gpa);
                continue;
            },
            .image => |im| {
                if (im.visible) try drawImage(gpa, layers, doc, im, pass, opts);
                continue;
            },
        };
        const ctm = view_box.mul(shape.transform);

        // `visibility: hidden` paints nothing and still takes up room. For a
        // run of text that room is the pen's advance, which the next run
        // starts from, so the run is laid out as though it were drawn --
        // built and thrown away -- and nothing else happens.
        if (!shape.visible) {
            if (shape.geometry == .text) try advancePen(gpa, shape, ctm, pass, doc, &pen, opts);
            continue;
        }

        // A clip or a mask on a shape is the same layer a clip on a group
        // gets. It costs a surface the size of the picture for one shape,
        // which is the price of `dst_in` being a whole-surface operation --
        // documents clip groups far more often than single shapes.
        var shape_layer = false;
        {
            const cut = try buildCut(
                gpa,
                doc,
                .{ .clip_path = shape.clip_path, .mask = shape.mask },
                ctm,
                .{ .shape = shape },
                pass,
                width,
                height,
                opts,
            );
            // `cut` is this caller's until `layers.open` takes it, and `open`
            // frees what it was handed when it fails -- so it is released here
            // only if the filter fails first, and never by an `errdefer` that
            // would free it a second time after a refused `open`.
            const filtered = buildFilter(
                gpa,
                doc,
                shape.filter,
                ctm,
                .{ .shape = shape },
                currentOf(shape.current_color, shape.current_deferred, shape.color_scheme, opts) orelse callerColor(opts),
                shape.color_scheme,
                width,
                height,
                opts,
                pass,
            ) catch |err| {
                if (cut) |c| {
                    var owned = c;
                    owned.deinit(gpa);
                }
                return err;
            };
            if (cut != null or filtered != null or shape.blend != .normal) {
                try layers.open(gpa, 1.0, cut, filtered, shape.blend, opts.limits.max_layers);
                shape_layer = true;
            }
        }

        const surface = layers.target();
        const fill_paint = resolveFill(shape, opts);
        const stroke = try resolveStroke(shape, opts);

        // §11.3's painting order is fill, then stroke, then markers, per
        // element, and SVG 2's `paint-order` rearranges it. Every pass lays a
        // run of text out from where the pen was before any of them, since
        // all of them draw the same run; afterwards the pen is where that run
        // ends, which every pass agrees on.
        const pen_before = pen;
        // §10.12: an underline and an overline go beneath the glyphs, a
        // line-through over them, as resvg draws them. Where the run goes is
        // only known once it is laid out, so it is laid out first.
        var span: ?Pen = null;
        if (shape.geometry == .text and shape.decorations.any()) {
            var probe = pen_before;
            try advancePen(gpa, shape, ctm, pass, doc, &probe, opts);
            span = probe;
            try paintDecoration(gpa, surface, doc, shape, shape.decorations.underline, .underline, probe, ctm, pass, opts);
            try paintDecoration(gpa, surface, doc, shape, shape.decorations.overline, .overline, probe, ctm, pass, opts);
        }
        var pen_after: ?Pen = null;
        for (shape.paint_order) |layer| switch (layer) {
            .fill => if (fill_paint) |paint| {
                var fill_pen = pen_before;
                try paintFill(gpa, surface, doc, shape, paint, ctm, pass, &fill_pen, opts);
                pen_after = fill_pen;
            },
            .stroke => if (stroke) |*s| {
                var stroke_pen = pen_before;
                try paintStroke(gpa, surface, doc, shape, s, ctm, pass, &stroke_pen, opts);
                if (pen_after == null) pen_after = stroke_pen;
            },
            .markers => try paintMarkers(gpa, surface, doc, shape, ctm, pass, opts),
        };
        if (span) |probe| {
            try paintDecoration(gpa, surface, doc, shape, shape.decorations.line_through, .line_through, probe, ctm, pass, opts);
        }
        // Text that is neither filled nor stroked still takes up its room.
        if (pen_after) |after| {
            pen = after;
        } else if (shape.geometry == .text) {
            try advancePen(gpa, shape, ctm, pass, doc, &pen, opts);
        }

        // Closed here rather than from a `defer`, because closing a layer can
        // now fail: a filter allocates. The failure path does not need it --
        // `drawDocument` unwinds the whole stack when a draw gives up.
        if (shape_layer) try layers.close(gpa);
    }
}

/// One text decoration across the run `span` laid out: a band as thick as
/// the face's underline, centered where the face puts it -- its underline
/// position, its ascent for an overline, its strikeout position for a line
/// through -- as resvg draws each. Filled and stroked in the paint of the
/// element that declared it, in the run's own `paint-order`.
fn paintDecoration(
    gpa: Allocator,
    surface: *z2d.Surface,
    doc: *const document.Document,
    shape: document.Shape,
    declared: ?document.DecorationPaint,
    comptime kind: enum { underline, overline, line_through },
    span: Pen,
    ctm: z2d.Transformation,
    pass: Pass,
    opts: Options,
) Error!void {
    const paint = declared orelse return;
    if (span.run_glyphs.len == 0 and !(span.run_x1 > span.run_x0)) return;
    const size = shape.font_size orelse 16;
    if (!(size > 0)) return;
    const font = try faceFor(shape, opts);
    const m = metricsOf(&font, size);
    const center = switch (kind) {
        .underline => m.underline_position,
        .overline => m.ascent,
        .line_through => m.strikeout_position,
    };
    const t = m.underline_thickness;
    var band = shape;
    band.geometry = .{ .rect = .{
        .x = span.run_x0,
        .y = span.run_baseline - center - t / 2,
        .width = span.run_x1 - span.run_x0,
        .height = t,
        .rx = null,
        .ry = null,
    } };
    // Glyphs placed one by one each carry a piece of it, across their own
    // advance and turned and moved with them, as resvg and Chrome draw it:
    // one path of a quadrilateral per glyph, filled and stroked as one.
    var pieces: std.ArrayList(u8) = .empty;
    defer pieces.deinit(gpa);
    if (span.run_glyphs.len > 0) {
        var w: std.Io.Writer.Allocating = .init(gpa);
        errdefer w.deinit();
        for (span.run_glyphs) |g| {
            if (g.hidden) continue;
            var frame = z2d.Transformation.identity.translate(g.x, g.y);
            if (g.rotate != 0) frame = frame.rotate(g.rotate * std.math.pi / 180.0);
            if (g.scale != 1) frame = frame.scale(g.scale, 1);
            const top = -center - t / 2;
            const corners = [4][2]f64{ .{ 0, top }, .{ g.advance / g.scale, top }, .{ g.advance / g.scale, top + t }, .{ 0, top + t } };
            for (corners, 0..) |c, i| {
                const x = frame.ax * c[0] + frame.by * c[1] + frame.tx;
                const y = frame.cx * c[0] + frame.dy * c[1] + frame.ty;
                w.writer.print("{s}{d} {d}", .{ if (i == 0) "M" else "L", x, y }) catch return error.OutOfMemory;
            }
            w.writer.writeAll("Z") catch return error.OutOfMemory;
        }
        pieces = w.toArrayList();
        band.geometry = .{ .path = pieces.items };
    }
    band.fill = paint.fill;
    band.fill_opacity = paint.fill_opacity;
    band.stroke = paint.stroke;
    band.stroke_width = paint.stroke_width;
    band.stroke_opacity = paint.stroke_opacity;
    band.current_color = paint.current_color;
    band.decorations = .{};
    band.marker_start = null;
    band.marker_mid = null;
    band.marker_end = null;
    const fill = resolveFill(band, opts);
    const stroke = try resolveStroke(band, opts);
    var unused: Pen = .{};
    for (band.paint_order) |layer| switch (layer) {
        .fill => if (fill) |f| try paintFill(gpa, surface, doc, band, f, ctm, pass, &unused, opts),
        .stroke => if (stroke) |*s| try paintStroke(gpa, surface, doc, band, s, ctm, pass, &unused, opts),
        .markers => {},
    };
}

/// The anti-aliasing a shape is painted with: none where
/// `shape-rendering` or `text-rendering` asks for crisp edges, the caller's
/// otherwise. As resvg, a clip path or a mask keeps its anti-aliasing.
fn antiAliasing(shape: document.Shape, opts: Options) z2d.options.AntiAliasMode {
    return if (shape.crisp) .none else opts.anti_aliasing_mode;
}

/// Fills one shape onto `surface`: SVG 1.1 §11.3's first painting pass.
///
/// `pen` is where a run of text starts, and is left where it ends.
fn paintFill(
    gpa: Allocator,
    surface: *z2d.Surface,
    doc: *const document.Document,
    shape: document.Shape,
    paint: Paint,
    ctm: z2d.Transformation,
    pass: Pass,
    pen: *Pen,
    opts: Options,
) Error!void {
    var p: z2d.Path = .empty;
    defer p.deinit(gpa);

    // The viewBox mapping outside, the shape's own `transform` chain
    // inside, so that a `transform` is in user units like the path
    // data it applies to.
    try buildGeometry(gpa, &p, shape, ctm, .{
        .max_nodes = pass.nodes_left.*,
    }, doc, pen, opts);
    try spendNodes(pass, p.nodes.items.len);

    // A shape with no geometry draws nothing, which is not an error;
    // `painter.fill` would take it too, but this says so on purpose.
    if (p.nodes.items.len != 0) {
        const space = paintSpace(shape, shape.fill_origin, ctm, pass);
        var built: Source = try makeSource(gpa, doc, paint, space.ctm, space.subject, opts);
        defer built.deinit(gpa);
        const fill_rule = shape.fill_rule orelse opts.fill_rule;
        switch (built) {
            // A `<pattern>` is drawn rather than sampled, so what it
            // needs is the region rather than a source: the same fill,
            // into an alpha mask, which then cuts the lattice.
            .tiled => |t| {
                var region = try fillCoverage(gpa, surface, p.nodes.items, .{
                    .fill_rule = fill_rule,
                    .anti_aliasing_mode = antiAliasing(shape, opts),
                    .tolerance = opts.tolerance,
                });
                defer region.deinit(gpa);
                try paintTiled(
                    gpa,
                    doc,
                    surface,
                    t,
                    &region,
                    pathBox(p.nodes.items),
                    space.subject,
                    space.ctm,
                    pass,
                    opts,
                );
            },
            else => if (built.pattern()) |source| {
                try z2d.painter.fill(gpa, surface, &source, p.nodes.items, .{
                    .fill_rule = fill_rule,
                    .anti_aliasing_mode = antiAliasing(shape, opts),
                    .tolerance = opts.tolerance,
                });
            },
        }
    }
}

/// Strokes one shape onto `surface`: SVG 1.1 §11.3's second painting pass.
///
/// `pen` is where a run of text starts, and is left where it ends.
fn paintStroke(
    gpa: Allocator,
    surface: *z2d.Surface,
    doc: *const document.Document,
    shape: document.Shape,
    s: *const Stroke,
    ctm: z2d.Transformation,
    pass: Pass,
    pen: *Pen,
    opts: Options,
) Error!void {
    // Built a second time, because the subpaths have to be left as
    // the document wrote them: a stroked open subpath is capped at its
    // ends rather than joined back to its start.
    //
    // The points are transformed exactly as the fill's are. z2d takes
    // the matrix *as well*, and uses it only to shape the pen -- which
    // is Cairo's model, and is what makes the pen warp under a
    // non-uniform scale as SVG says it must. Passing untransformed
    // points and relying on the matrix to place them draws the whole
    // document in the top-left corner at user-space coordinates.
    var p: z2d.Path = .empty;
    defer p.deinit(gpa);

    try buildGeometry(gpa, &p, shape, ctm, .{
        .max_nodes = pass.nodes_left.*,
        // Glyph outlines are closed contours whatever this says, so a
        // stroked `<text>` is outlined rather than having its letters
        // capped at their ends.
        .close_subpaths = false,
    }, doc, pen, opts);
    try spendNodes(pass, p.nodes.items.len);

    if (p.nodes.items.len != 0) {
        // Where the matrix is a similarity, the pen is scaled here and
        // z2d is handed the identity; where it is not, z2d is handed
        // the matrix and shapes the pen itself. `uniformScale` says
        // why the two are not interchangeable in practice even though
        // they are in geometry.
        //
        // A `vector-effect: non-scaling-stroke` shapes the pen in SVG 2's
        // host coordinate space instead, which for a picture drawn here is
        // the surface's own pixels: no transform reaches it, the viewBox's
        // included, so a stroke one wide is one pixel wide at any size --
        // as Inkscape draws it, and as Chrome draws an `<img>` of it. Its
        // points are placed exactly as any other's. A mask, a marker and a
        // pattern cell are all drawn at the picture's own resolution, so
        // they need nothing different.
        const pen_space: z2d.Transformation = if (shape.non_scaling_stroke) .identity else ctm;
        var nib = s.*;
        var pen_ctm: z2d.Transformation = pen_space;
        if (uniformScale(pen_space)) |factor| {
            nib.scaleBy(factor);
            pen_ctm = .identity;
        }

        const space = paintSpace(shape, shape.stroke_origin, ctm, pass);
        var built: Source = try makeSource(gpa, doc, nib.paint, space.ctm, space.subject, opts);
        defer built.deinit(gpa);
        const stroke_opts: z2d.painter.StrokeOptions = .{
            .line_width = nib.width,
            .line_cap_mode = nib.cap,
            .line_join_mode = nib.join,
            .miter_limit = nib.miter_limit,
            .dashes = nib.dashes(),
            .dash_offset = nib.dash_offset,
            .transformation = pen_ctm,
            .anti_aliasing_mode = antiAliasing(shape, opts),
            .tolerance = opts.tolerance,
        };
        // A pattern on a `stroke` covers the stroked outline rather
        // than the filled one, and that outline is the only thing that
        // differs from the fill case -- so the mask is stroked and
        // everything after it is the same.
        if (built == .tiled) {
            var region = try strokeCoverage(gpa, surface, p.nodes.items, stroke_opts);
            defer region.deinit(gpa);
            try paintTiled(
                gpa,
                doc,
                surface,
                built.tiled,
                &region,
                strokeBox(pathBox(p.nodes.items), nib.width, pen_ctm),
                space.subject,
                space.ctm,
                pass,
                opts,
            );
            return;
        }
        const source = built.pattern() orelse return;
        z2d.painter.stroke(gpa, surface, &source, p.nodes.items, stroke_opts) catch |err| switch (err) {
            // A `transform` that collapses the plane -- `scale(0)` --
            // has nothing to stroke through. Filling it draws nothing
            // and stroking it should too, rather than failing.
            error.InvalidMatrix => {},
            else => |e| return e,
        };
    }
}

/// Draws a shape's markers onto `surface`: SVG 1.1 §11.6, the third
/// painting pass.
///
/// The shape is built again in its own user space, with a note of where each
/// of the document's commands ended, because a marker goes at every vertex
/// the document wrote and faces the path's direction there -- `marker.zig`
/// works that out. Each vertex's marker is then drawn from the `<marker>`'s
/// content, under a matrix that puts its reference point on the vertex.
fn paintMarkers(
    gpa: Allocator,
    surface: *z2d.Surface,
    doc: *const document.Document,
    shape: document.Shape,
    ctm: z2d.Transformation,
    pass: Pass,
    opts: Options,
) Error!void {
    if (shape.marker_start == null and shape.marker_mid == null and shape.marker_end == null) return;

    var p: z2d.Path = .empty;
    defer p.deinit(gpa);
    var ends: std.ArrayList(usize) = .empty;
    defer ends.deinit(gpa);
    switch (shape.geometry) {
        .path => |d| try path.build(&p, gpa, d, .{
            .max_nodes = pass.nodes_left.*,
            .close_subpaths = false,
            .command_ends = &ends,
        }),
        // A rectangle's and an ellipse's equivalent paths say where their
        // commands end, as a `d` does.
        .rect, .ellipse => try document.buildShape(&p, gpa, shape.geometry, .identity, .{
            .max_nodes = pass.nodes_left.*,
            .close_subpaths = false,
            .command_ends = &ends,
        }),
        .line, .poly => {
            try document.buildShape(&p, gpa, shape.geometry, .identity, .{
                .max_nodes = pass.nodes_left.*,
                .close_subpaths = false,
            });
            // Every node of a line or a polyline is a vertex of its own,
            // except that a close is two nodes -- the close and the move
            // back to the start -- and one vertex.
            var i: usize = 0;
            while (i < p.nodes.items.len) : (i += 1) {
                if (p.nodes.items[i] == .close_path) i += 1;
                try ends.append(gpa, @min(i + 1, p.nodes.items.len));
            }
        },
        else => return,
    }
    try spendNodes(pass, p.nodes.items.len);

    var vertices: std.ArrayList(marker.Vertex) = .empty;
    defer vertices.deinit(gpa);
    try marker.vertices(gpa, p.nodes.items, ends.items, &vertices);

    // Counted before anything is drawn, so that a path past the budget is
    // refused whole.
    var count: usize = 0;
    for (vertices.items) |v| {
        if (v.start and shape.marker_start != null) count += 1;
        if (v.end and shape.marker_end != null) count += 1;
        if (!v.start and !v.end and shape.marker_mid != null) count += 1;
    }
    if (count > pass.markers_left.*) return error.TooManyMarkers;
    pass.markers_left.* -= count;

    // `strokeWidth` units are the stroke's width whether or not the shape is
    // stroked: §11.6.2 scales by the computed `stroke-width`.
    const stroke_width = shape.stroke_width orelse opts.stroke_width;
    // SVG 2: a marker's `context-fill` and `context-stroke` are the paints
    // of the shape it is drawn on, a `currentColor` there being the shape's
    // own color.
    const pin = struct {
        fn f(given: ?color.Paint, current: ?color.Color, scheme: color.Scheme) ?color.Paint {
            const paint = given orelse return null;
            return switch (paint) {
                .current => if (current) |c| .{ .color = c } else null,
                .deferred => |d| if (current) |c| .{ .color = d.resolve(c, scheme) } else paint,
                else => paint,
            };
        }
    }.f;
    const own = currentOf(shape.current_color, shape.current_deferred, shape.color_scheme, opts);
    const context: document.Context = .{
        .fill = pin(shape.fill, own, shape.color_scheme),
        .stroke = pin(shape.stroke, own, shape.color_scheme),
        // The shape's whole matrix, the viewBox mapping included: the
        // marker's content is drawn in a pass with no base of its own.
        .origin = .{ .subject = .{ .shape = &shape }, .transform = ctm },
    };
    for (vertices.items) |v| {
        if (v.start) if (shape.marker_start) |id| try drawMarker(gpa, surface, doc, id, v, true, ctm, stroke_width, context, pass, opts);
        if (!v.start and !v.end) if (shape.marker_mid) |id| try drawMarker(gpa, surface, doc, id, v, false, ctm, stroke_width, context, pass, opts);
        if (v.end) if (shape.marker_end) |id| try drawMarker(gpa, surface, doc, id, v, false, ctm, stroke_width, context, pass, opts);
    }
}

/// Draws one marker at one vertex.
///
/// The marker's viewport is `markerWidth` by `markerHeight`, scaled by the
/// stroke's width in `strokeWidth` units, turned by `orient`, and placed so
/// that `refX`, `refY` -- in the `viewBox`'s coordinates -- is on the vertex.
/// Its content is fitted into that viewport by the `viewBox`, as a nested
/// `<svg>`'s is, and clipped to it unless `overflow` is visible: into a
/// surface the size of its footprint and composited down, as a pattern cell
/// is.
fn drawMarker(
    gpa: Allocator,
    target: *z2d.Surface,
    doc: *const document.Document,
    id: []const u8,
    v: marker.Vertex,
    is_start: bool,
    ctm: z2d.Transformation,
    stroke_width: f64,
    context: document.Context,
    pass: Pass,
    opts: Options,
) Error!void {
    // A marker's content can carry markers of its own, and so on: bounded
    // like a mask inside a mask.
    if (pass.depth >= opts.limits.max_mask_depth) return error.TooManyMaskHops;
    const node = doc.ids.get(id) orelse return error.UnknownReference;
    if (!std.mem.eql(u8, doc.tree.node(node).name.local, "marker")) return error.BadMarker;
    var outer = pass.drawing;
    while (outer) |link| : (outer = link.outer) if (link.node == node) return;
    const spec = try doc.markerSpec(node);
    if (!(spec.width > 0) or !(spec.height > 0)) return;

    const angle = switch (spec.orient) {
        .auto => v.angle,
        .auto_start_reverse => if (is_start) v.angle + std.math.pi else v.angle,
        .angle => |degrees| std.math.degreesToRadians(degrees),
    };
    const scale = if (spec.stroke_width_units) stroke_width else 1.0;
    const fit: z2d.Transformation = if (spec.view_box) |vb|
        document.viewBoxTransform(vb, spec.preserve_aspect_ratio, 0, 0, spec.width, spec.height)
    else
        .identity;
    var ref_x = spec.ref_x;
    var ref_y = spec.ref_y;
    fit.userToDevice(&ref_x, &ref_y);
    // Where the viewport goes: its reference point on the vertex, turned and
    // scaled about it.
    const place = ctm.translate(v.x, v.y).rotate(angle).scale(scale, scale).translate(-ref_x, -ref_y);
    const content = place.mul(fit);
    if (!transform.isFinite(content)) return;

    const link: MarkerLink = .{ .node = node, .outer = pass.drawing };
    const deeper: Pass = .{
        .base = .identity,
        .nodes_left = pass.nodes_left,
        .depth = pass.depth + 1,
        .images = pass.images,
        .markers_left = pass.markers_left,
        .svgs = pass.svgs,
        .texts = pass.texts,
        .drawing = &link,
    };

    if (!spec.clips) {
        var layers: Layers = .{ .bottom = target };
        defer layers.deinit(gpa);
        var it = try doc.contentOf(node, content, context);
        return drawItems(gpa, &layers, doc, &it, deeper, opts);
    }

    const viewport: Box = .{ .width = spec.width, .height = spec.height };
    const canvas: Box = .{
        .width = @floatFromInt(target.getWidth()),
        .height = @floatFromInt(target.getHeight()),
    };
    const footprint = intersect(mappedBounds(place, viewport), canvas) orelse return;
    const fx: i32 = @intFromFloat(@floor(footprint.x));
    const fy: i32 = @intFromFloat(@floor(footprint.y));
    const fw: i32 = @intFromFloat(@ceil(footprint.x + footprint.width) - @floor(footprint.x));
    const fh: i32 = @intFromFloat(@ceil(footprint.y + footprint.height) - @floor(footprint.y));
    if (fw <= 0 or fh <= 0) return;
    const to_cell = z2d.Transformation.identity
        .translate(-@as(f64, @floatFromInt(fx)), -@as(f64, @floatFromInt(fy)));

    var ink = try z2d.Surface.init(.image_surface_rgba, gpa, fw, fh);
    defer ink.deinit(gpa);
    {
        var layers: Layers = .{ .bottom = &ink };
        defer layers.deinit(gpa);
        // Drawn into a surface of its own, offset by `to_cell`, so a paint
        // laid out in the marked shape's space is offset with it.
        var shifted = context;
        if (shifted.origin) |*origin| origin.transform = to_cell.mul(origin.transform);
        var it = try doc.contentOf(node, to_cell.mul(content), shifted);
        try drawItems(gpa, &layers, doc, &it, deeper, opts);
    }
    var cut = (try clipToViewport(gpa, null, .{
        .x = 0,
        .y = 0,
        .width = spec.width,
        .height = spec.height,
    }, to_cell.mul(place), fw, fh, opts)).?;
    defer cut.deinit(gpa);
    const precision: z2d.compositor.SurfaceCompositor.RunOptions = .{ .precision = .float };
    ink.composite(&cut, .dst_in, 0, 0, precision);
    target.composite(&ink, .src_over, fx, fy, precision);
}

/// Lays a run of text out without painting it, so that the run after it
/// starts where it would have: what a hidden run, or one with neither fill nor
/// stroke, still has to do.
fn advancePen(
    gpa: Allocator,
    shape: document.Shape,
    ctm: z2d.Transformation,
    pass: Pass,
    doc: *const document.Document,
    pen: *Pen,
    opts: Options,
) Error!void {
    var p: z2d.Path = .empty;
    defer p.deinit(gpa);
    try buildGeometry(gpa, &p, shape, ctm, .{
        .max_nodes = pass.nodes_left.*,
    }, doc, pen, opts);
    try spendNodes(pass, p.nodes.items.len);
}

// -- images ------------------------------------------------------------------

/// A picture's own size, in its pixels.
const Size = struct {
    width: f64,
    height: f64,
};

/// Draw an `<image>`: SVG 1.1 §5.7.
///
/// The picture is fitted into the element's rectangle by §7.8's rule, its own
/// pixel size standing in for a `viewBox`, and cut to that rectangle -- which
/// only cuts anything under `slice`, where the picture overflows it by design.
///
/// A clip, a mask or a filter opens a layer exactly as it does for a shape,
/// and then the element's `opacity` goes on that layer rather than on the
/// picture, so that it applies after the filter as §15 says it must.
fn drawImage(
    gpa: Allocator,
    layers: *Layers,
    doc: *const document.Document,
    im: document.Image,
    pass: Pass,
    opts: Options,
) Error!void {
    const picture = try pictureFor(gpa, doc, im.node, im.href, pass, opts);
    const size = picture.size();
    const rect = imageRect(im, size);
    const ctm = pass.base.mul(im.transform);
    const width = layers.bottom.getWidth();
    const height = layers.bottom.getHeight();

    var own_layer = false;
    {
        const cut = try buildCut(
            gpa,
            doc,
            .{ .clip_path = im.clip_path, .mask = im.mask },
            ctm,
            .{ .image = rect },
            pass,
            width,
            height,
            opts,
        );
        // `cut` is this caller's until `layers.open` takes it, and `open`
        // frees what it was handed when it fails -- so it is released here
        // only if the filter fails first, and never by an `errdefer` that
        // would free it a second time after a refused `open`.
        const filtered = buildFilter(
            gpa,
            doc,
            im.filter,
            ctm,
            .{ .image = rect },
            currentOf(im.current_color, im.current_deferred, im.color_scheme, opts) orelse callerColor(opts),
            im.color_scheme,
            width,
            height,
            opts,
            pass,
        ) catch |err| {
            if (cut) |c| {
                var owned = c;
                owned.deinit(gpa);
            }
            return err;
        };
        if (cut != null or filtered != null or im.blend != .normal) {
            try layers.open(gpa, im.opacity, cut, filtered, im.blend, opts.limits.max_layers);
            own_layer = true;
        }
    }

    const opacity = if (own_layer) 1.0 else im.opacity;
    switch (picture) {
        .bitmap => |b| try paintImage(gpa, layers.target(), pass.images, b, im, rect, size, ctm, opacity, opts),
        .svg => |d| try paintSvg(gpa, layers.target(), d, im, rect, ctm, opacity, pass, opts),
    }
    if (own_layer) try layers.close(gpa);
}

/// Paint a decoded picture onto `target`, placed and cut.
///
/// Only the device footprint of what shows is worked on: the coverage mask
/// and the sampled picture are both that size and composited at its corner,
/// the way `paintTiled` works one cell at a time. A picture on a large canvas
/// costs its own area, not the canvas's.
fn paintImage(
    gpa: Allocator,
    target: *z2d.Surface,
    images: *bitmap.Cache,
    picture: *bitmap.Bitmap,
    im: document.Image,
    rect: Box,
    size: Size,
    ctm: z2d.Transformation,
    opacity: f64,
    opts: Options,
) Error!void {
    if (alphaByte(opacity) == 0) return;
    const placement = document.viewBoxTransform(
        .{ .min_x = 0, .min_y = 0, .width = size.width, .height = size.height },
        im.preserve_aspect_ratio,
        rect.x,
        rect.y,
        rect.width,
        rect.height,
    );
    const placed: Box = .{
        .x = placement.tx,
        .y = placement.ty,
        .width = size.width * placement.ax,
        .height = size.height * placement.dy,
    };
    const visible = intersect(rect, placed) orelse return;

    const canvas: Box = .{
        .width = @floatFromInt(target.getWidth()),
        .height = @floatFromInt(target.getHeight()),
    };
    const footprint = intersect(mappedBounds(ctm, visible), canvas) orelse return;
    const fx: i32 = @intFromFloat(@floor(footprint.x));
    const fy: i32 = @intFromFloat(@floor(footprint.y));
    const fw: i32 = @intFromFloat(@ceil(footprint.x + footprint.width) - @floor(footprint.x));
    const fh: i32 = @intFromFloat(@ceil(footprint.y + footprint.height) - @floor(footprint.y));
    if (fw <= 0 or fh <= 0) return;
    const to_footprint = z2d.Transformation.identity
        .translate(-@as(f64, @floatFromInt(fx)), -@as(f64, @floatFromInt(fy)))
        .mul(ctm);

    // A matrix that collapses the plane has nowhere to put the picture, and
    // draws nothing, as it would for a shape.
    const to_picture = to_footprint.mul(placement).inverse() catch return;

    // Reduced first when it is being drawn small, so that the filter does
    // not skip pixels. Level `k` is the picture at `1 / 2^k` of its size.
    const k = resample.levelFor(to_picture, im.sampling);
    const source = try images.level(gpa, picture, k);
    const grow = std.math.pow(f64, 2.0, @floatFromInt(k));

    // The picture as paint: z2d samples it through the matrix that places
    // it, with Mitchell's cubic unless the document asked for hard edges.
    // `pad` rather than `none`, because where the picture ends is the
    // rectangle's business, not the sampling's -- the fill below gives that
    // edge the same anti-aliased coverage any shape's gets, where fading
    // into transparency over the filter's reach would give every picture a
    // soft border no other renderer draws.
    var paint: z2d.SurfacePattern = .{
        .surface = source,
        .extend = .pad,
        .filter = switch (im.sampling) {
            .smooth => .bicubic,
            .nearest => .nearest,
        },
    };
    paint.setTransformation(to_footprint.mul(placement).scale(grow, grow)) catch return;
    const pattern_ = paint.asPattern();

    var ink = try z2d.Surface.init(.image_surface_rgba, gpa, fw, fh);
    defer ink.deinit(gpa);
    {
        var outline: z2d.Path = .empty;
        defer outline.deinit(gpa);
        try document.buildShape(&outline, gpa, .{ .rect = .{
            .x = visible.x,
            .y = visible.y,
            .width = visible.width,
            .height = visible.height,
            .rx = null,
            .ry = null,
        } }, to_footprint, .{ .max_nodes = 16 });
        if (outline.nodes.items.len == 0) return;
        try z2d.painter.fill(gpa, &ink, &pattern_, outline.nodes.items, .{
            .anti_aliasing_mode = opts.anti_aliasing_mode,
            .tolerance = opts.tolerance,
        });
    }

    const precision: z2d.compositor.SurfaceCompositor.RunOptions = .{ .precision = .float };
    if (opacity < 1.0) {
        const faded: z2d.Pixel = .{ .alpha8 = .{ .a = alphaByte(opacity) } };
        z2d.compositor.SurfaceCompositor.run(&ink, 0, 0, 1, .{
            .{ .operator = .dst_in, .src = .{ .pixel = faded } },
        }, precision);
    }
    target.composite(&ink, .src_over, fx, fy, precision);
}

/// The rectangle an `<image>` is fitted into, in its own user space.
///
/// SVG 2's `auto`: a missing `width` or `height` is the picture's own, and
/// when only one of the two is missing it is the one the other implies at the
/// picture's own proportions -- so `width="100"` on a picture twice as wide as
/// it is tall is fifty high.
fn imageRect(im: document.Image, size: Size) Box {
    const ratio = size.width / size.height;
    return .{
        .x = im.x,
        .y = im.y,
        .width = im.width orelse if (im.height) |h| h * ratio else size.width,
        .height = im.height orelse if (im.width) |w| w / ratio else size.height,
    };
}

/// An `<image>`'s rectangle for measuring, which needs the picture's own size
/// only when a `width` or a `height` is `auto` -- and then reads it from the
/// picture's header rather than decoding the whole thing.
fn measureImage(gpa: Allocator, doc: *const document.Document, im: document.Image, opts: Options) Error!Box {
    if (im.width != null and im.height != null) return imageRect(im, .{ .width = 1, .height = 1 });
    const resolver = resolverFor(doc, opts);
    {
        // An SVG's own size is what it says it is, which takes reading it.
        var fetched = try bitmap.fetch(gpa, im.href, resolver);
        defer fetched.deinit();
        if (fetched.isSvg()) {
            var nested = try document.readWith(gpa, fetched.bytes, .{ .languages = opts.languages });
            defer nested.deinit();
            return imageRect(im, .{ .width = nested.width, .height = nested.height });
        }
    }
    const w, const h = try bitmap.intrinsicSize(gpa, im.href, resolver, .{
        .pixels = opts.limits.max_image_pixels,
        .images = opts.limits.max_images,
        .max_width = opts.limits.max_width,
        .max_height = opts.limits.max_height,
    });
    return imageRect(im, .{ .width = @floatFromInt(w), .height = @floatFromInt(h) });
}

// -- filters -----------------------------------------------------------------

/// A `<filter>` read, measured and reduced to canvas pixels, waiting for the
/// layer it applies to to be finished.
///
/// Prepared when the layer is *opened* rather than when it is closed, because
/// everything it needs -- the element's bounding box, the matrix in force, the
/// `color` for a `currentColor` -- is known there and gone by the time the
/// layer comes off the stack.
const Filtered = struct {
    spec: filter.Filter,
    /// §15.7.5's region, in whole canvas pixels and already cut to the canvas.
    /// Everything the filter produces is confined to it.
    region: image.PixelBox,
    /// How much of a device pixel one user unit is, per axis. A filter runs on
    /// the canvas, so this is what turns a `stdDeviation` into a number of
    /// pixels. Rotation is deliberately not carried: see `filter.zig`.
    scale_x: f64,
    scale_y: f64,
    /// The matrix in force on the filtered element, for mapping a primitive's
    /// own subregion.
    ctm: z2d.Transformation,
    /// §7.11's bounding box of the filtered element, in its user space. Only
    /// meaningful when some units in the filter are `objectBoundingBox`.
    bbox: Box,
    /// What a `currentColor` in an `feFlood` resolves to.
    current: color.Color,
    /// The region in the filtered element's user space, before it was
    /// rounded out to pixels: what an `feImage`'s picture is fitted into by
    /// default.
    region_user: Box,
    /// What an `feImage` needs to draw with, since it is the one primitive
    /// that draws: the document, the budgets of the pass the filtered
    /// element is in, and the options.
    doc: *const document.Document,
    pass: Pass,
    opts: Options,
    /// The filters after this one in a `filter` list, run in turn on what
    /// this one produced. Owned, and each owns its own `rest`, which is
    /// always empty.
    rest: []Filtered = &.{},

    fn deinit(self: *Filtered, gpa: Allocator) void {
        self.spec.deinit(gpa);
        for (self.rest) |*r| r.deinit(gpa);
        gpa.free(self.rest);
    }
};

/// Read the `<filter>` an element names and work out what it comes to on this
/// canvas, or null when the element names none.
///
/// §15.7.1: a `filter` naming something that is not a `<filter>`, or naming
/// nothing at all, means the element **is not rendered** -- not that the
/// filter is skipped. That is one of the few places in SVG where a dangling
/// reference is defined rather than an error, and resvg agrees. It arrives
/// here as a filter with no primitives, which produces transparent black,
/// which is the same answer by a shorter road.
fn buildFilter(
    gpa: Allocator,
    doc: *const document.Document,
    value: ?document.FilterValue,
    ctm: z2d.Transformation,
    subject: Subject,
    current: color.Color,
    scheme: color.Scheme,
    width: i32,
    height: i32,
    opts: Options,
    pass: Pass,
) Error!?Filtered {
    const v = value orelse return null;
    const schemes: color.SchemeContext = .{ .preferred = doc.preferred_scheme, .used = scheme };
    // Measured only when something actually asks in bounding-box units, which
    // is the common case for the region and the rare one for the primitives,
    // and then once for every filter in a list.
    var measure: Measure = .{ .subject = subject };
    const common: FilterContext = .{
        .doc = doc,
        .ctm = ctm,
        .current = current,
        .width = width,
        .height = height,
        .opts = opts,
        .pass = pass,
    };
    switch (v) {
        .reference => |name| {
            const spec: filter.Filter = blk: {
                const node = doc.ids.get(name) orelse break :blk .{};
                break :blk try filter.read(gpa, doc.tree, &doc.ids, &doc.stylesheet, node, doc.viewport(), schemes) orelse .{};
            };
            // `filterStage` owns `spec` from here, failing or not.
            return try filterStage(gpa, spec, &measure, common);
        },
        .functions => |raw| {
            const specs = try filter.parseFunctions(gpa, raw, doc.tree, &doc.ids, &doc.stylesheet, doc.viewport(), schemes);
            // Each spec passes to `filterStage` as it is handed over, which
            // frees it if it fails; what has not been handed over yet is
            // freed here. So the count moves *before* each call.
            var handed: usize = 0;
            defer gpa.free(specs);
            errdefer for (specs[handed..]) |*s| s.deinit(gpa);
            if (specs.len == 0) return null;
            handed = 1;
            var first = try filterStage(gpa, specs[0], &measure, common);
            errdefer first.deinit(gpa);
            const rest = try gpa.alloc(Filtered, specs.len - 1);
            var built: usize = 0;
            errdefer {
                for (rest[0..built]) |*r| r.deinit(gpa);
                gpa.free(rest);
            }
            for (specs[1..], rest) |spec, *slot| {
                handed += 1;
                slot.* = try filterStage(gpa, spec, &measure, common);
                built += 1;
            }
            first.rest = rest;
            return first;
        },
    }
}

/// What every filter in one element's `filter` shares.
const FilterContext = struct {
    doc: *const document.Document,
    ctm: z2d.Transformation,
    current: color.Color,
    width: i32,
    height: i32,
    opts: Options,
    pass: Pass,
};

/// One filter worked out for this canvas. Takes `spec` whether it succeeds
/// or not.
fn filterStage(gpa: Allocator, spec_in: filter.Filter, measure: *Measure, c: FilterContext) Error!Filtered {
    var spec = spec_in;
    errdefer spec.deinit(gpa);
    const doc = c.doc;
    const ctm = c.ctm;
    const opts = c.opts;
    const width = c.width;
    const height = c.height;
    const bbox: Box = if (spec.units == .object_bounding_box or
        spec.primitive_units == .object_bounding_box)
        try measure.get(gpa, doc, opts)
    else
        .{ .width = 0, .height = 0 };

    const canvas: image.PixelBox = .{ .x0 = 0, .y0 = 0, .x1 = width, .y1 = height };
    const region_user: Box = switch (spec.units) {
        .user_space => .{ .x = spec.x, .y = spec.y, .width = spec.width, .height = spec.height },
        .object_bounding_box => .{
            .x = bbox.x + spec.x * bbox.width,
            .y = bbox.y + spec.y * bbox.height,
            .width = spec.width * bbox.width,
            .height = spec.height * bbox.height,
        },
    };

    return .{
        .spec = spec,
        .region = pixelBoxOf(mappedBounds(ctm, region_user)).intersect(canvas),
        .region_user = region_user,
        .doc = doc,
        .pass = c.pass,
        .opts = opts,
        .scale_x = std.math.hypot(ctm.ax, ctm.cx),
        .scale_y = std.math.hypot(ctm.by, ctm.dy),
        .ctm = ctm,
        .bbox = bbox,
        .current = c.current,
    };
}

/// A device-space box, rounded outwards to whole pixels.
///
/// Outwards rather than to nearest, so that a region is never narrower than
/// the document asked for: losing the outermost row of a blur is visible and
/// gaining a transparent one is not.
fn pixelBoxOf(b: Box) image.PixelBox {
    const lo_x = @floor(b.x);
    const lo_y = @floor(b.y);
    const hi_x = @ceil(b.x + b.width);
    const hi_y = @ceil(b.y + b.height);
    const limit = @as(f64, @floatFromInt(std.math.maxInt(i32)));
    return .{
        .x0 = @intFromFloat(std.math.clamp(lo_x, -limit, limit)),
        .y0 = @intFromFloat(std.math.clamp(lo_y, -limit, limit)),
        .x1 = @intFromFloat(std.math.clamp(hi_x, -limit, limit)),
        .y1 = @intFromFloat(std.math.clamp(hi_y, -limit, limit)),
    };
}

fn pixelBoxToUser(b: image.PixelBox) Box {
    return .{
        .x = @floatFromInt(b.x0),
        .y = @floatFromInt(b.y0),
        .width = @floatFromInt(b.x1 - b.x0),
        .height = @floatFromInt(b.y1 - b.y0),
    };
}

/// Run a filter chain over the layer it applies to, replacing the layer's
/// content with what came out -- and then each filter after it in a
/// `filter` list, over what the one before made.
fn runFilter(gpa: Allocator, target: *z2d.Surface, f: Filtered) Error!void {
    try runOne(gpa, target, f);
    for (f.rest) |r| try runOne(gpa, target, r);
}

fn runOne(gpa: Allocator, target: *z2d.Surface, f: Filtered) Error!void {
    const clear: z2d.pixel.RGBA = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    const n = f.spec.primitives.len;

    // §15.7.1's empty filter, and a region with no pixels in it, come to the
    // same thing: the element draws nothing.
    if (n == 0 or f.region.isEmpty()) {
        @memset(image.pixels(target), clear);
        return;
    }

    var chain: Chain = try .init(gpa, target, f);
    defer chain.deinit();

    for (f.spec.primitives, 0..) |p, i| {
        try chain.step(i, p);
        chain.release(i);
    }

    // The last primitive is the filter's output, whatever its `result` said.
    const out = &chain.results[n - 1].?;
    if (chain.spaces[n - 1] != .srgb) image.toSrgb(out);
    image.clipTo(out, f.region);
    @memcpy(image.pixels(target), image.pixels(out));
}

/// One input, resolved: a surface somebody else owns and the subregion its
/// content is confined to.
const Ref = struct {
    sfc: *z2d.Surface,
    box: image.PixelBox,
};

/// The state of one run of a filter chain.
const Chain = struct {
    gpa: Allocator,
    f: Filtered,
    width: i32,
    height: i32,
    /// `SourceGraphic`: the layer as the element painted it, cut to the region.
    source: z2d.Surface,
    source_space: filter.ColorSpace,
    /// `SourceAlpha`, built the first time something asks for it. Black has the
    /// same value in either color space, so this one never needs converting.
    source_alpha: ?z2d.Surface,
    results: []?z2d.Surface,
    boxes: []image.PixelBox,
    spaces: []filter.ColorSpace,
    /// The last primitive that reads each result, so a buffer can be given back
    /// the moment nothing can refer to it again. Without this a chain of
    /// thirty primitives would hold thirty copies of the canvas.
    last_use: []usize,

    fn init(gpa: Allocator, target: *z2d.Surface, f: Filtered) Error!Chain {
        const n = f.spec.primitives.len;
        var source = try target.clone(gpa);
        errdefer source.deinit(gpa);
        image.clipTo(&source, f.region);

        const results = try gpa.alloc(?z2d.Surface, n);
        errdefer gpa.free(results);
        @memset(results, null);
        const boxes = try gpa.alloc(image.PixelBox, n);
        errdefer gpa.free(boxes);
        const spaces = try gpa.alloc(filter.ColorSpace, n);
        errdefer gpa.free(spaces);
        const last_use = try gpa.alloc(usize, n);
        errdefer gpa.free(last_use);

        var self: Chain = .{
            .gpa = gpa,
            .f = f,
            .width = target.getWidth(),
            .height = target.getHeight(),
            .source = source,
            .source_space = .srgb,
            .source_alpha = null,
            .results = results,
            .boxes = boxes,
            .spaces = spaces,
            .last_use = last_use,
        };
        self.planLifetimes();
        return self;
    }

    fn deinit(self: *Chain) void {
        self.source.deinit(self.gpa);
        if (self.source_alpha) |*s| s.deinit(self.gpa);
        for (self.results) |*r| {
            if (r.*) |*s| s.deinit(self.gpa);
        }
        self.gpa.free(self.results);
        self.gpa.free(self.boxes);
        self.gpa.free(self.spaces);
        self.gpa.free(self.last_use);
    }

    /// Which primitive last reads each earlier one's result.
    fn planLifetimes(self: *Chain) void {
        const prims = self.f.spec.primitives;
        for (self.last_use, 0..) |*slot, i| slot.* = i;
        // The last primitive is the filter's answer, so it outlives the loop.
        self.last_use[prims.len - 1] = prims.len;

        for (prims, 0..) |p, i| {
            switch (p.kind) {
                .gaussian_blur => |g| self.noteUse(i, g.in),
                .offset => |o| self.noteUse(i, o.in),
                .flood => {},
                .merge => |m| for (self.f.spec.merge_nodes[m.first..][0..m.count]) |in| {
                    self.noteUse(i, in);
                },
                .color_matrix => |c| self.noteUse(i, c.in),
                .component_transfer => |c| self.noteUse(i, c.in),
                .composite => |c| {
                    self.noteUse(i, c.in);
                    self.noteUse(i, c.in2);
                },
                .blend => |b| {
                    self.noteUse(i, b.in);
                    self.noteUse(i, b.in2);
                },
                .tile => |t| self.noteUse(i, t.in),
                .morphology => |m| self.noteUse(i, m.in),
                .convolve_matrix => |c| self.noteUse(i, c.in),
                .displacement_map => |d| {
                    self.noteUse(i, d.in);
                    self.noteUse(i, d.in2);
                },
                .turbulence => {},
                .lighting => |l| self.noteUse(i, l.in),
                .drop_shadow => |d| self.noteUse(i, d.in),
                .image => {},
            }
        }
    }

    fn noteUse(self: *Chain, reader: usize, in: filter.Input) void {
        const j = self.slotOf(reader, in) orelse return;
        self.last_use[j] = @max(self.last_use[j], reader);
    }

    /// The primitive whose result `in` names, as seen from `reader`, or null
    /// when it names a source rather than a result.
    fn slotOf(self: *const Chain, reader: usize, in: filter.Input) ?usize {
        switch (in) {
            .source_graphic, .source_alpha => return null,
            // §15.7.2: at the head of a chain "the one before" means the
            // source, and after it, it means the one before.
            .previous => return if (reader == 0) null else reader - 1,
            .named => |want| {
                // Backwards, so that two primitives sharing a `result` name
                // resolve to the nearer one -- which is what a chain written
                // that way means.
                var i = reader;
                while (i > 0) {
                    i -= 1;
                    const r = self.f.spec.primitives[i].result orelse continue;
                    if (std.mem.eql(u8, r, want)) return i;
                }
                return null;
            },
        }
    }

    /// Give back every buffer that nothing after `i` can refer to.
    fn release(self: *Chain, i: usize) void {
        for (self.results[0 .. i + 1], 0..) |*r, j| {
            if (self.last_use[j] > i) continue;
            if (r.*) |*s| {
                s.deinit(self.gpa);
                r.* = null;
            }
        }
    }

    /// Hand back the surface an `in` names, converted into `want` if it is not
    /// already there.
    ///
    /// The conversion is in place, which is how resvg does it and is why a
    /// chain that alternates color spaces loses a little precision each time:
    /// eight bits of linear light is a coarse thing to keep a picture in.
    fn resolve(self: *Chain, reader: usize, in: filter.Input, want: filter.ColorSpace) Error!Ref {
        // A named input nothing produced is an error rather than a silent
        // transparent black: the document meant a buffer that is not there.
        if (in == .named and self.slotOf(reader, in) == null) return error.BadFilterInput;

        if (in == .source_alpha) {
            if (self.source_alpha == null) {
                var a = try self.source.clone(self.gpa);
                image.alphaOnly(&a);
                self.source_alpha = a;
            }
            return .{ .sfc = &self.source_alpha.?, .box = self.f.region };
        }
        if (self.slotOf(reader, in)) |j| {
            const sfc = &self.results[j].?;
            if (self.spaces[j] != want) {
                convert(sfc, want);
                self.spaces[j] = want;
            }
            return .{ .sfc = sfc, .box = self.boxes[j] };
        }
        if (self.source_space != want) {
            convert(&self.source, want);
            self.source_space = want;
        }
        return .{ .sfc = &self.source, .box = self.f.region };
    }

    /// The subregion a primitive's output is confined to. §15.7.6.
    ///
    /// The default is the union of what its inputs covered, which for a chain
    /// that sets no subregions anywhere is the filter region throughout. An
    /// attribute overrides one edge of that at a time, so a primitive may set
    /// `x` alone and inherit the other three.
    fn subregion(self: *Chain, reader: usize, p: filter.Primitive, default: image.PixelBox) image.PixelBox {
        if (p.x == null and p.y == null and p.width == null and p.height == null) {
            return default.intersect(self.f.region);
        }
        _ = reader;
        // The defaults are in canvas pixels and the attributes are in user
        // units, so the two are met in user space: the default box is taken
        // back through the matrix, the attributes replace the edges they name,
        // and the result comes forward again.
        const inv = self.f.ctm.inverse() catch return default.intersect(self.f.region);
        const du = mappedBounds(inv, pixelBoxToUser(default));

        const bbox = self.f.bbox;
        const bbox_units = self.f.spec.primitive_units == .object_bounding_box;
        const x = if (p.x) |v| (if (bbox_units) bbox.x + v * bbox.width else v) else du.x;
        const y = if (p.y) |v| (if (bbox_units) bbox.y + v * bbox.height else v) else du.y;
        const w = if (p.width) |v| (if (bbox_units) v * bbox.width else v) else du.width;
        const h = if (p.height) |v| (if (bbox_units) v * bbox.height else v) else du.height;

        const dev = mappedBounds(self.f.ctm, .{ .x = x, .y = y, .width = w, .height = h });
        return pixelBoxOf(dev).intersect(self.f.region);
    }

    /// A length written in `primitiveUnits`, in canvas pixels.
    fn lengthX(self: *const Chain, v: f64) f64 {
        const user = if (self.f.spec.primitive_units == .object_bounding_box)
            v * self.f.bbox.width
        else
            v;
        return user * self.f.scale_x;
    }

    fn lengthY(self: *const Chain, v: f64) f64 {
        const user = if (self.f.spec.primitive_units == .object_bounding_box)
            v * self.f.bbox.height
        else
            v;
        return user * self.f.scale_y;
    }

    fn blank(self: *Chain) Error!z2d.Surface {
        return z2d.Surface.init(.image_surface_rgba, self.gpa, self.width, self.height);
    }

    /// Run one primitive and leave its output in `results[i]`.
    fn step(self: *Chain, i: usize, p: filter.Primitive) Error!void {
        const space = p.color_space;
        switch (p.kind) {
            .gaussian_blur => |g| {
                const in = try self.resolve(i, g.in, space);
                var out = try in.sfc.clone(self.gpa);
                errdefer out.deinit(self.gpa);
                try image.gaussianBlur(
                    self.gpa,
                    &out,
                    self.f.region,
                    self.lengthX(g.std_dev_x),
                    self.lengthY(g.std_dev_y),
                );
                self.finish(i, out, self.subregion(i, p, in.box), space);
            },
            .offset => |o| {
                const in = try self.resolve(i, o.in, space);
                var out = try self.blank();
                errdefer out.deinit(self.gpa);
                const dx = roundToPixel(self.lengthX(o.dx));
                const dy = roundToPixel(self.lengthY(o.dy));
                image.offset(&out, in.sfc, dx, dy);
                // §15.7.6 defaults a subregion to the union of its *inputs'*
                // subregions, and does not move it: a shadow offset past the
                // edge of what its input covered is cut off there, which is
                // why a drop shadow needs a region wide enough to hold it.
                self.finish(i, out, self.subregion(i, p, in.box), space);
            },
            .flood => |fl| {
                var out = try self.blank();
                errdefer out.deinit(self.gpa);
                // A flood covers its subregion and nothing else, so the
                // subregion is worked out first and then filled.
                const box = self.subregion(i, p, self.f.region);
                image.flood(&out, floodPixel(fl.color orelse self.f.current, fl.opacity, space), box);
                self.finish(i, out, box, space);
            },
            .merge => |m| {
                var out = try self.blank();
                errdefer out.deinit(self.gpa);
                var covered: image.PixelBox = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
                for (self.f.spec.merge_nodes[m.first..][0..m.count]) |node| {
                    const in = try self.resolve(i, node, space);
                    // Document order, first at the bottom: §15.19.
                    out.composite(in.sfc, .src_over, 0, 0, .{ .precision = .float });
                    covered = covered.unite(in.box);
                }
                self.finish(i, out, self.subregion(i, p, covered), space);
            },
            .color_matrix => |c| {
                const in = try self.resolve(i, c.in, space);
                var out = try in.sfc.clone(self.gpa);
                errdefer out.deinit(self.gpa);
                // The whole subregion and not only what the input covered: a
                // matrix with a constant in its alpha row lights up pixels
                // that were transparent.
                const box = self.subregion(i, p, in.box);
                fe.colorMatrix(&out, box, &c.matrix);
                self.finish(i, out, box, space);
            },
            .component_transfer => |c| {
                const in = try self.resolve(i, c.in, space);
                var out = try in.sfc.clone(self.gpa);
                errdefer out.deinit(self.gpa);
                const box = self.subregion(i, p, in.box);
                fe.componentTransfer(&out, box, &c.funcs, self.f.spec.numbers);
                self.finish(i, out, box, space);
            },
            .composite => |c| {
                const a = try self.resolve(i, c.in, space);
                const b = try self.resolve(i, c.in2, space);
                var out = try self.blank();
                errdefer out.deinit(self.gpa);
                const box = self.subregion(i, p, a.box.unite(b.box));
                fe.composite(&out, a.sfc, b.sfc, box, c.operator, c.k);
                self.finish(i, out, box, space);
            },
            .blend => |bl| {
                const a = try self.resolve(i, bl.in, space);
                const b = try self.resolve(i, bl.in2, space);
                var out = try self.blank();
                errdefer out.deinit(self.gpa);
                const box = self.subregion(i, p, a.box.unite(b.box));
                fe.blend(&out, a.sfc, b.sfc, box, bl.mode);
                self.finish(i, out, box, space);
            },
            .tile => |t| {
                const in = try self.resolve(i, t.in, space);
                var out = try self.blank();
                errdefer out.deinit(self.gpa);
                // §15.7.6 makes feTile the exception to "the union of the
                // inputs": replicating is the point of it, so by default it
                // fills the whole filter region.
                const box = self.subregion(i, p, self.f.region);
                fe.tile(&out, in.sfc, in.box.intersect(self.f.region), box);
                self.finish(i, out, box, space);
            },
            .morphology => |m| {
                const in = try self.resolve(i, m.in, space);
                var out = try in.sfc.clone(self.gpa);
                errdefer out.deinit(self.gpa);
                // Whole pixels either side, rounded: the window is 2r+1
                // wide and centered, as Skia's is.
                const rx = self.lengthX(m.radius_x);
                const ry = self.lengthY(m.radius_y);
                if (rx > 0 and ry > 0) {
                    try fe.morphology(self.gpa, &out, in.sfc, m.dilate, radiusPixels(rx), radiusPixels(ry));
                }
                self.finish(i, out, self.subregion(i, p, in.box), space);
            },
            .convolve_matrix => |c| {
                const in = try self.resolve(i, c.in, space);
                var out = try in.sfc.clone(self.gpa);
                errdefer out.deinit(self.gpa);
                const box = self.subregion(i, p, in.box);
                // No kernel, or one the wrong length for its order, is a
                // pass-through (Filter Effects 1). The edge the edge modes
                // speak of is the filter region's: it is the image the
                // primitive is given.
                if (c.kernel) |k| {
                    fe.convolve(&out, in.sfc, self.f.region, box, c, self.f.spec.numbers[k.first..][0..k.count]);
                }
                self.finish(i, out, box, space);
            },
            .displacement_map => |d| {
                // Filter Effects 1 converts only `in2` into the primitive's
                // color space and leaves `in` as it is. Both are converted
                // here, which comes to the same picture: a displacement moves
                // pixels and does not mix them, so it commutes with a
                // conversion done pixel by pixel.
                const in = try self.resolve(i, d.in, space);
                const map = try self.resolve(i, d.in2, space);
                var out = try self.blank();
                errdefer out.deinit(self.gpa);
                const box = self.subregion(i, p, in.box.unite(map.box));
                fe.displace(&out, in.sfc, map.sfc, self.f.region, box, .{
                    self.lengthX(d.scale),
                    self.lengthY(d.scale),
                }, d.x_channel, d.y_channel);
                self.finish(i, out, box, space);
            },
            .turbulence => |t| {
                var out = try self.blank();
                errdefer out.deinit(self.gpa);
                // Reads nothing, so by §15.7.6 it fills the filter region.
                const box = self.subregion(i, p, self.f.region);
                // The noise is a function of user space: each pixel is taken
                // back through the scale and translation of the matrix in
                // force, not its rotation, as resvg does.
                fe.turbulence(&out, box, t, .{
                    .origin_x = self.f.ctm.tx,
                    .origin_y = self.f.ctm.ty,
                    .scale_x = self.f.scale_x,
                    .scale_y = self.f.scale_y,
                });
                self.finish(i, out, box, space);
            },
            .lighting => |l| {
                const in = try self.resolve(i, l.in, space);
                var out = try self.blank();
                errdefer out.deinit(self.gpa);
                const box = self.subregion(i, p, in.box);
                fe.light(&out, in.sfc, self.f.region, box, .{
                    .specular = l.specular,
                    .surface_scale = l.surface_scale,
                    .constant = l.constant,
                    .exponent = l.exponent,
                    .color = colorIn(l.color orelse self.f.current, space),
                    .light = self.lightOnCanvas(l.light),
                });
                self.finish(i, out, box, space);
            },
            .drop_shadow => |d| {
                // Filter Effects 1 defines it as the chain it abbreviates:
                // blur the input's alpha, offset it, flood it with the
                // shadow's color through that alpha, and merge the input
                // over the top. So it is run as that chain.
                const in = try self.resolve(i, d.in, space);
                var shadow = try in.sfc.clone(self.gpa);
                defer shadow.deinit(self.gpa);
                image.alphaOnly(&shadow);
                const sx = self.lengthX(d.std_dev_x);
                const sy = self.lengthY(d.std_dev_y);
                if (sx > 0 or sy > 0) try image.gaussianBlur(self.gpa, &shadow, self.f.region, sx, sy);
                var out = try self.blank();
                errdefer out.deinit(self.gpa);
                image.offset(&out, &shadow, roundToPixel(self.lengthX(d.dx)), roundToPixel(self.lengthY(d.dy)));
                // The offset shadow stays inside what the input covered, as
                // feOffset's does.
                const box = self.subregion(i, p, in.box);
                fe.tint(&out, box, floodPixel(d.color orelse self.f.current, d.opacity, space));
                out.composite(in.sfc, .src_over, 0, 0, .{ .precision = .float });
                self.finish(i, out, box, space);
            },
            .image => |im| {
                var out = try self.blank();
                errdefer out.deinit(self.gpa);
                const box = self.subregion(i, p, self.f.region);
                try self.drawImage(&out, p, im);
                // Drawn, so sRGB, as `SourceGraphic` is: the chain converts
                // it wherever it is read.
                self.finish(i, out, box, .srgb);
            },
        }
    }

    /// What an `feImage` draws, into `out`.
    ///
    /// An element is drawn as a `<use>` of it would be, in the filtered
    /// element's user space -- or its bounding box, under `objectBoundingBox`
    /// primitive units -- as Filter Effects 1 says; the subregion only cuts
    /// it. A picture is fitted into the subregion as an `<image>` is into its
    /// rectangle, by `preserveAspectRatio`, fetched and decoded under the same
    /// budgets and the same resolver.
    fn drawImage(self: *Chain, out: *z2d.Surface, p: filter.Primitive, im: anytype) Error!void {
        const href = im.href orelse return;
        const f = self.f;
        if (href.len > 0 and href[0] == '#') {
            // Naming nothing is an empty picture, which Filter Effects 1
            // makes transparent black.
            const target = f.doc.ids.get(href[1..]) orelse return;
            if (f.pass.depth >= f.opts.limits.max_mask_depth) return error.TooManyMaskHops;
            const space: z2d.Transformation = if (f.spec.primitive_units == .object_bounding_box)
                f.ctm.translate(f.bbox.x, f.bbox.y).scale(f.bbox.width, f.bbox.height)
            else
                f.ctm;
            var layers: Layers = .{ .bottom = out };
            defer layers.deinit(self.gpa);
            var it = try f.doc.elementOf(target, space);
            var deeper = f.pass;
            deeper.base = .identity;
            deeper.depth += 1;
            return drawItems(self.gpa, &layers, f.doc, &it, deeper, f.opts);
        }

        const picture = try pictureFor(self.gpa, f.doc, im.node, href, f.pass, f.opts);
        const size = picture.size();
        const rect = self.subregionUser(p, f.region_user);
        if (!(rect.width > 0) or !(rect.height > 0)) return;
        const as_image: document.Image = .{
            .node = im.node,
            .href = href,
            .x = rect.x,
            .y = rect.y,
            .width = rect.width,
            .height = rect.height,
            .preserve_aspect_ratio = im.preserve_aspect_ratio,
            .sampling = im.sampling,
            .opacity = 1,
            .clip_path = null,
            .mask = null,
            .filter = null,
            .current_color = null,
            .visible = true,
            .transform = f.ctm,
        };
        switch (picture) {
            .bitmap => |b| try paintImage(self.gpa, out, f.pass.images, b, as_image, rect, size, f.ctm, 1.0, f.opts),
            .svg => |d| try paintSvg(self.gpa, out, d, as_image, rect, f.ctm, 1.0, f.pass, f.opts),
        }
    }

    /// A primitive's subregion in user space: `default` with each edge the
    /// primitive names replaced, in its `primitiveUnits`.
    fn subregionUser(self: *const Chain, p: filter.Primitive, default: Box) Box {
        const bbox = self.f.bbox;
        const bbox_units = self.f.spec.primitive_units == .object_bounding_box;
        return .{
            .x = if (p.x) |v| (if (bbox_units) bbox.x + v * bbox.width else v) else default.x,
            .y = if (p.y) |v| (if (bbox_units) bbox.y + v * bbox.height else v) else default.y,
            .width = if (p.width) |v| (if (bbox_units) v * bbox.width else v) else default.width,
            .height = if (p.height) |v| (if (bbox_units) v * bbox.height else v) else default.height,
        };
    }

    /// A light source in canvas pixels: a position through the matrix in
    /// force, after `objectBoundingBox` units where those are in force, and
    /// a height scaled as Filter Effects 1 scales one -- by the diagonal
    /// over the square root of two, of the box and of the matrix.
    fn lightOnCanvas(self: *const Chain, light: filter.Light) fe.Light {
        const bbox = self.f.bbox;
        const bbox_units = self.f.spec.primitive_units == .object_bounding_box;
        const z_scale = @sqrt(self.f.scale_x * self.f.scale_x + self.f.scale_y * self.f.scale_y) / std.math.sqrt2 *
            (if (bbox_units) @sqrt(bbox.width * bbox.width + bbox.height * bbox.height) / std.math.sqrt2 else 1);
        const place = struct {
            fn f(chain: *const Chain, p: [3]f64, zs: f64) [3]f64 {
                var x = p[0];
                var y = p[1];
                if (chain.f.spec.primitive_units == .object_bounding_box) {
                    x = chain.f.bbox.x + x * chain.f.bbox.width;
                    y = chain.f.bbox.y + y * chain.f.bbox.height;
                }
                chain.f.ctm.userToDevice(&x, &y);
                return .{ x, y, p[2] * zs };
            }
        }.f;
        return switch (light) {
            .distant => |d| .{ .distant = .{ d.azimuth, d.elevation } },
            .point => |pt| .{ .point = place(self, pt, z_scale) },
            .spot => |s| .{ .spot = .{
                .at = place(self, s.at, z_scale),
                .points_at = place(self, s.points_at, z_scale),
                .exponent = s.exponent,
                .cone = s.cone,
            } },
        };
    }

    fn finish(
        self: *Chain,
        i: usize,
        out: z2d.Surface,
        box: image.PixelBox,
        space: filter.ColorSpace,
    ) void {
        var owned = out;
        image.clipTo(&owned, box);
        self.results[i] = owned;
        self.boxes[i] = box;
        self.spaces[i] = space;
    }
};

fn convert(sfc: *z2d.Surface, want: filter.ColorSpace) void {
    switch (want) {
        .linear_rgb => image.toLinear(sfc),
        .srgb => image.toSrgb(sfc),
    }
}

/// A morphology radius in whole pixels. No wider than a canvas can be, so
/// that an absurd radius costs what a canvas-wide one does.
fn radiusPixels(v: f64) u32 {
    if (!std.math.isFinite(v)) return 1 << 16;
    return @intFromFloat(@round(std.math.clamp(v, 0, 1 << 16)));
}

/// `feOffset` moves by whole pixels. The fractional part is rounded away
/// rather than resampled, which is what resvg does and what keeps an offset
/// from softening the thing it moves.
fn roundToPixel(v: f64) i32 {
    if (!std.math.isFinite(v)) return 0;
    const limit = @as(f64, @floatFromInt(std.math.maxInt(i32) / 2));
    return @intFromFloat(@round(std.math.clamp(v, -limit, limit)));
}

/// A color's channels, as fractions, in the space a primitive runs in; its
/// alpha is left behind. `lighting-color`'s, which §15.14 converts as it
/// does `flood-color`.
fn colorIn(c: color.Color, space: filter.ColorSpace) [3]f32 {
    const bytes: [3]u8 = switch (space) {
        .srgb => .{ c.r, c.g, c.b },
        .linear_rgb => .{ image.linearize(c.r), image.linearize(c.g), image.linearize(c.b) },
    };
    return .{
        @as(f32, @floatFromInt(bytes[0])) / 255,
        @as(f32, @floatFromInt(bytes[1])) / 255,
        @as(f32, @floatFromInt(bytes[2])) / 255,
    };
}

/// `flood-color` and `flood-opacity`, premultiplied and in the space the
/// primitive runs in.
fn floodPixel(c: color.Color, opacity: f64, space: filter.ColorSpace) z2d.pixel.RGBA {
    const alpha = std.math.clamp(c.alpha * opacity, 0, 1);
    const in_space: [3]u8 = switch (space) {
        .srgb => .{ c.r, c.g, c.b },
        .linear_rgb => .{ image.linearize(c.r), image.linearize(c.g), image.linearize(c.b) },
    };
    return z2d.pixel.RGBA.fromClamped(
        @floatCast(@as(f64, @floatFromInt(in_space[0])) / 255.0),
        @floatCast(@as(f64, @floatFromInt(in_space[1])) / 255.0),
        @floatCast(@as(f64, @floatFromInt(in_space[2])) / 255.0),
        @floatCast(alpha),
    );
}

/// What a shape is painted with: one color, or a gradient to be built.
const Paint = union(enum) {
    pixel: z2d.Pixel,
    /// The id of a paint server, and the alpha to fade it by. The gradient
    /// itself is built at the point of painting, because it needs the shape's
    /// bounding box and that is not known until the path is.
    reference: struct { id: []const u8, alpha: f64 },
};

/// What one shape's `fill` comes to, or null when it is not painted at all.
///
/// Three alphas multiply together: the color's own, from `#rrggbbaa` or
/// `rgba()`; `fill-opacity`; and `opacity`. For a shape that has a fill and
/// nothing else, multiplying `opacity` in like this is exactly what
/// compositing the shape as its own layer would produce -- which is why
/// `opacity` on a shape is implemented and `opacity` on a container, where
/// shapes could overlap, is refused by the reader instead.
fn resolveFill(shape: document.Shape, opts: Options) ?Paint {
    const alpha = (shape.fill_opacity orelse 1.0) * shape.opacity;
    if (alpha <= 0) return null;

    // A shape that named no `fill` is treated as though it had named
    // `currentColor`, which lands on the caller's color by the same route --
    // `color`'s initial value is the caller's choice. The two spellings are
    // the same picture, and the icon sets in the world use one or the other.
    const named: ?color.Color = switch (shape.fill orelse .current) {
        .none => return null,
        .color => |c| c,
        .current => currentOf(shape.current_color, shape.current_deferred, shape.color_scheme, opts),
        .deferred => |d| d.resolve(currentOf(shape.current_color, shape.current_deferred, shape.color_scheme, opts) orelse callerColor(opts), shape.color_scheme),
        .reference => |id| return .{ .reference = .{ .id = id, .alpha = alpha } },
        // Resolved by the walk; one that reaches here had no context.
        .context_fill, .context_stroke => return null,
    };

    const pixel = (if (named) |c| fadeColor(c, alpha) else fadePixel(opts.fill, alpha)) orelse
        return null;
    return .{ .pixel = pixel };
}

/// A parsed color as a premultiplied pixel, faded by `alpha`.
fn fadeColor(c: color.Color, alpha: f64) ?z2d.Pixel {
    const a = c.alpha * alpha;
    if (a <= 0) return null;
    return .{ .rgba = .fromClamped(
        @floatCast(@as(f64, @floatFromInt(c.r)) / 255.0),
        @floatCast(@as(f64, @floatFromInt(c.g)) / 255.0),
        @floatCast(@as(f64, @floatFromInt(c.b)) / 255.0),
        @floatCast(a),
    ) };
}

/// The line style a stroke is drawn with, which is the same whether it is
/// painted in a color or with a gradient.
fn strokeStyle(shape: document.Shape, width: f64, paint: Paint) Error!Stroke {
    return .{
        .paint = paint,
        .width = width,
        .cap = shape.stroke_linecap orelse .butt,
        .join = shape.stroke_linejoin orelse .miter,
        // SVG's initial `stroke-miterlimit` is **4**. z2d's is 10, which would
        // miter every corner sharper than about 11 degrees that should have
        // been bevelled -- a difference that shows on any spike and on nothing
        // else, so it is exactly the kind of wrong nobody notices. resvg was
        // asked, and it is 4.
        .miter_limit = shape.stroke_miterlimit orelse 4.0,
        .dash_offset = shape.stroke_dashoffset orelse 0,
    };
}

/// A z2d paint source, and whatever it had to build to exist.
///
/// A gradient owns its stops, so it cannot simply be returned by value and
/// pointed at -- `z2d.Pattern` holds a `*Gradient`. This keeps the gradient
/// beside the pattern so both live exactly as long as the draw that uses them.
const Source = union(enum) {
    pixel: z2d.Pixel,
    gradient: z2d.Gradient,
    /// A `<pattern>`, which is not a z2d pattern at all: it is a picture drawn
    /// once per tile and cut to the shape afterwards, so it carries what is
    /// needed to do that rather than anything z2d can paint with. `pattern()`
    /// returns null for it and `paintTiled` is what draws it.
    tiled: Tiled,
    /// A reference that resolves to nothing paintable -- a gradient with no
    /// stops. resvg draws nothing for one, and so does this.
    nothing,

    fn deinit(self: *Source, gpa: Allocator) void {
        switch (self.*) {
            // The stops are in a buffer the caller owns, so there is nothing
            // of z2d's to release.
            .gradient => |*g| g.deinit(gpa),
            else => {},
        }
    }

    fn pattern(self: *Source) ?z2d.Pattern {
        return switch (self.*) {
            .pixel => |p| .{ .opaque_pattern = .{ .pixel = p } },
            .gradient => |*g| g.asPattern(),
            .tiled, .nothing => null,
        };
    }
};

/// A `<pattern>` resolved far enough to draw.
const Tiled = struct {
    spec: pattern.Pattern,
    /// `fill-opacity` and `opacity` folded together, applied to the finished
    /// lattice once rather than to each tile.
    alpha: f64,
};

/// The stack of surfaces a document with composited groups is drawn onto.
///
/// The caller's surface is the bottom and is never owned. Each layer above it
/// is a transparent surface the size of the picture, drawn into as though it
/// were the real one and then composited down in two steps: its alpha is
/// multiplied by the group's `opacity`, and the result is painted over what is
/// below. That is what makes a group's opacity apply to the group *once*
/// rather than to each shape in it -- two overlapping shapes at half opacity
/// show only the upper one through the group, where halving each separately
/// would show both.
/// The z2d compositor operator for a blend mode: source-over for `normal`,
/// and for every other mode z2d's operator of the same name.
fn blendOperator(mode: filter.BlendMode) z2d.compositor.Operator {
    return switch (mode) {
        .normal => .src_over,
        inline else => |m| @field(z2d.compositor.Operator, @tagName(m)),
    };
}

const Layers = struct {
    bottom: *z2d.Surface,
    stack: [max_stack]Entry = undefined,
    depth: usize = 0,

    /// Room for any `Limits.max_layers` a caller can sensibly ask for. The
    /// limit itself is checked against the caller's value, not this.
    const max_stack = 64;

    const Entry = struct {
        surface: z2d.Surface,
        opacity: f64,
        /// The alpha mask this layer is cut to, or null. Owned by the entry.
        clip: ?z2d.Surface = null,
        /// The filter this layer's finished picture is put through before any
        /// of that, or null. Owned by the entry.
        filter: ?Filtered = null,
        /// `mix-blend-mode`: the operator the finished layer is composited
        /// down with, in place of plain source-over.
        blend: filter.BlendMode = .normal,
    };

    fn target(self: *Layers) *z2d.Surface {
        if (self.depth == 0) return self.bottom;
        return &self.stack[self.depth - 1].surface;
    }

    fn open(
        self: *Layers,
        gpa: Allocator,
        opacity: f64,
        clip: ?z2d.Surface,
        filtered: ?Filtered,
        blend: filter.BlendMode,
        limit: usize,
    ) Error!void {
        errdefer if (clip) |c| {
            var owned = c;
            owned.deinit(gpa);
        };
        errdefer if (filtered) |f| {
            var owned = f;
            owned.deinit(gpa);
        };
        if (self.depth >= @min(limit, max_stack)) return error.TooManyLayers;
        const below = self.target();
        // Transparent and with an alpha channel whatever the destination is,
        // because the whole point is to know afterwards which of its pixels
        // were painted.
        const sfc = try z2d.Surface.init(
            .image_surface_rgba,
            gpa,
            below.getWidth(),
            below.getHeight(),
        );
        self.stack[self.depth] = .{
            .surface = sfc,
            .opacity = opacity,
            .clip = clip,
            .filter = filtered,
            .blend = blend,
        };
        self.depth += 1;
    }

    fn close(self: *Layers, gpa: Allocator) Error!void {
        if (self.depth == 0) return;
        self.depth -= 1;
        var entry = self.stack[self.depth];
        defer entry.surface.deinit(gpa);

        defer if (entry.clip) |*c| c.deinit(gpa);
        defer if (entry.filter) |*f| f.deinit(gpa);

        // §15 first, and it is first for a reason: a filter reads the layer as
        // the element painted it, and the clip, the mask and the opacity all
        // apply to what the filter produced rather than to what it read.
        if (entry.filter) |f| try runFilter(gpa, &entry.surface, f);

        const below = self.target();
        // A clip is the same `dst_in` as the opacity, with a mask surface in
        // place of a uniform alpha: where the clip path covered nothing the
        // mask is zero, and the layer's alpha goes with it.
        if (entry.clip) |*c| {
            entry.surface.composite(c, .dst_in, 0, 0, .{ .precision = .float });
        }
        // `dst_in` against a uniform alpha multiplies the layer's own alpha by
        // it, which is the group opacity; then `src_over` paints the result
        // down. Two operations in one batch, so the intermediate never has to
        // be written anywhere.
        // In float precision rather than z2d's default of integer. Each
        // nested layer is another multiply rounded back into a byte, and two
        // of them put every pixel of a nested group about two levels away from
        // what resvg draws -- a uniform haze rather than a wrong picture, but
        // one that compounds with depth and costs nothing to avoid.
        const precision: z2d.compositor.SurfaceCompositor.RunOptions = .{ .precision = .float };
        const faded: z2d.Pixel = .{ .alpha8 = .{ .a = alphaByte(entry.opacity) } };
        z2d.compositor.SurfaceCompositor.run(&entry.surface, 0, 0, 1, .{
            .{ .operator = .dst_in, .src = .{ .pixel = faded } },
        }, precision);
        // Blended onto everything already painted beneath it in the layer
        // below -- which, for a layer the size of the canvas, is exactly the
        // backdrop Compositing and Blending means, and what resvg blends
        // onto.
        below.composite(&entry.surface, blendOperator(entry.blend), 0, 0, precision);
    }

    fn deinit(self: *Layers, gpa: Allocator) void {
        // Only reached when a draw failed part way through; the layers a
        // successful one opened have all been closed.
        while (self.depth > 0) {
            self.depth -= 1;
            self.stack[self.depth].surface.deinit(gpa);
            if (self.stack[self.depth].clip) |*c| c.deinit(gpa);
            if (self.stack[self.depth].filter) |*f| f.deinit(gpa);
        }
    }
};

/// Which coordinate system a `clipPathUnits`, `maskUnits` or
/// `maskContentUnits` names.
const Units = enum {
    /// The user space in force on the element being clipped or masked -- not
    /// on the `<clipPath>` or `<mask>`, which have none of their own.
    user_space,
    /// Fractions of §7.11's object bounding box: the extent of the clipped
    /// element's own geometry, before its own `transform` and without its
    /// stroke.
    object_bounding_box,

    fn of(
        doc: *const document.Document,
        node: ztree.NodeId,
        name: []const u8,
        default: Units,
    ) Error!Units {
        const raw = doc.tree.attributeValue(node, "", name) orelse return default;
        const t = std.mem.trim(u8, raw, " \t\r\n");
        if (t.len == 0) return default;
        if (std.mem.eql(u8, t, "userSpaceOnUse")) return .user_space;
        if (std.mem.eql(u8, t, "objectBoundingBox")) return .object_bounding_box;
        return error.UnsupportedClipUnits;
    }

    /// The matrix that takes a coordinate written in these units into the user
    /// space of the element being clipped.
    fn placement(self: Units, box: Box) z2d.Transformation {
        return switch (self) {
            .user_space => .identity,
            .object_bounding_box => .{
                .ax = box.width,
                .by = 0,
                .cx = 0,
                .dy = box.height,
                .tx = box.x,
                .ty = box.y,
            },
        };
    }
};

/// What has to be measured when something asks for `objectBoundingBox` units.
///
/// Held rather than measured up front because measuring costs a walk and a
/// rebuild of every path in it, and most documents' clips are in user space
/// and never ask.
const Subject = union(enum) {
    /// One element, measured from its own geometry.
    shape: document.Shape,
    /// A container, measured as the union of everything inside it.
    container: ztree.NodeId,
    /// An `<image>`, whose box is its rectangle and is already known.
    image: Box,
};

/// The cached answer to "what is this element's bounding box", so that an
/// element with both a clip and a mask in `objectBoundingBox` units is walked
/// once rather than twice.
const Measure = struct {
    subject: Subject,
    box: ?Box = null,

    fn get(
        self: *Measure,
        gpa: Allocator,
        doc: *const document.Document,
        opts: Options,
    ) Error!Box {
        if (self.box) |b| return b;
        const b = switch (self.subject) {
            .shape => |sh| try boundingBox(gpa, doc, sh, opts),
            .container => |node| try contentBox(gpa, doc, node, opts),
            .image => |b| b,
        };
        self.box = b;
        return b;
    }
};

/// The ids an element's `clip-path` and `mask` name.
const Cut = struct {
    clip_path: ?[]const u8,
    mask: ?[]const u8,
};

/// The alpha mask an element is cut to, or null when it names neither a clip
/// nor a mask.
///
/// An element may carry both, and §14.4 makes the result the intersection:
/// multiplying the two masks together with `dst_in` is that intersection, and
/// it means the layer machinery still sees one mask however many produced it.
fn buildCut(
    gpa: Allocator,
    doc: *const document.Document,
    cut: Cut,
    ctm: z2d.Transformation,
    subject: Subject,
    pass: Pass,
    width: i32,
    height: i32,
    opts: Options,
) Error!?z2d.Surface {
    if (cut.clip_path == null and cut.mask == null) return null;
    var measure: Measure = .{ .subject = subject };

    var result: ?z2d.Surface = null;
    errdefer if (result) |*r| r.deinit(gpa);

    if (cut.clip_path) |id| {
        result = try buildClip(gpa, doc, id, ctm, &measure, pass, width, height, opts);
    }
    if (cut.mask) |id| {
        var m = try buildMask(gpa, doc, id, ctm, &measure, pass, width, height, opts);
        if (result) |*r| {
            defer m.deinit(gpa);
            r.composite(&m, .dst_in, 0, 0, .{ .precision = .float });
        } else {
            result = m;
        }
    }
    return result;
}

/// Render a `<clipPath>` into an alpha mask the size of the picture.
///
/// The mask is opaque wherever the clip path's shapes cover and transparent
/// everywhere else, which is what `dst_in` wants: §14.3 makes the clip the
/// *union* of its children's fill regions, so they are simply all filled into
/// the same surface.
///
/// The shapes are drawn under the matrix in force on the clipped element, not
/// on the `<clipPath>` -- `clipPathUnits="userSpaceOnUse"` means the user space
/// of the thing being clipped, and `objectBoundingBox` means fractions of that
/// element's own box. Each may carry its own `transform`, and a `clip-rule`
/// decides its winding; and §14.3 gives the `<clipPath>` element itself a
/// `transform` that applies to all of them together.
///
/// A `<clipPath>` may itself carry a `clip-path`, and then the clip is the
/// intersection of the two. That is a second surface and a second walk, which
/// is why `Limits.max_mask_depth` bounds how far it goes.
fn buildClip(
    gpa: Allocator,
    doc: *const document.Document,
    id: []const u8,
    ctm: z2d.Transformation,
    measure: *Measure,
    pass: Pass,
    width: i32,
    height: i32,
    opts: Options,
) Error!z2d.Surface {
    if (pass.depth >= opts.limits.max_mask_depth) return error.TooManyMaskHops;
    const node = doc.ids.get(id) orelse return error.UnknownReference;
    if (!std.mem.eql(u8, doc.tree.node(node).name.local, "clipPath")) return error.BadClipPath;

    const units = try Units.of(doc, node, "clipPathUnits", .user_space);
    const box = if (units == .object_bounding_box) try measure.get(gpa, doc, opts) else Box{
        .width = 0,
        .height = 0,
    };
    // A shape with no extent in one direction has no box to be fractions of,
    // and a clip that is fractions of nothing covers nothing. `or`, not `and`:
    // a box of some width and no height is just as degenerate, and letting it
    // through hands z2d a matrix that collapses the plane.
    if (units == .object_bounding_box and (!(box.width > 0) or !(box.height > 0))) {
        return z2d.Surface.init(.image_surface_alpha8, gpa, width, height);
    }
    // §14.3: a `transform` on the `<clipPath>` itself applies, inside the
    // units mapping. `subtree` leaves the root's attributes alone, so it is
    // folded in here -- and nowhere else, since a `transform` on a `<mask>`
    // does not apply at all.
    const placed = ctm.mul(units.placement(box)).mul(try doc.transformOf(node));
    if (!transform.isFinite(placed)) return error.NonFiniteTransform;

    var mask = try z2d.Surface.init(.image_surface_alpha8, gpa, width, height);
    errdefer mask.deinit(gpa);

    const white: z2d.Pattern = .{ .opaque_pattern = .{ .pixel = .{ .alpha8 = .{ .a = 255 } } } };

    var clip_pen: Pen = .{ .layouts = pass.texts };
    var it = doc.subtree(node, placed);
    while (try it.next()) |item| {
        const shape = switch (item) {
            .shape => |sh| sh,
            // A `<g>` inside a `<clipPath>` contributes its children and
            // nothing else; there is no layer to composite inside a mask.
            else => continue,
        };
        var p: z2d.Path = .empty;
        defer p.deinit(gpa);
        // Through the text-aware builder: §14.3 lets a `<clipPath>` hold a
        // `<text>`, and cutting a shape to the letters of a word is a thing
        // documents actually do.
        try buildGeometry(gpa, &p, shape, shape.transform, .{
            .max_nodes = pass.nodes_left.*,
        }, doc, &clip_pen, opts);
        try spendNodes(pass, p.nodes.items.len);
        if (p.nodes.items.len == 0) continue;
        // §14.3.5: a hidden child contributes nothing to the clip. Built all
        // the same, so that a hidden run of text still moves the pen the run
        // after it starts from.
        if (!shape.visible) continue;

        try z2d.painter.fill(gpa, &mask, &white, p.nodes.items, .{
            // §14.3's `clip-rule`, which is a property of its own: a document
            // can fill nonzero and clip even-odd, so reading `fill-rule` here
            // would cut the wrong hole.
            .fill_rule = shape.clip_rule orelse .non_zero,
            .anti_aliasing_mode = opts.anti_aliasing_mode,
            .tolerance = opts.tolerance,
        });
    }

    // §14.3.5: a `clip-path` on the `<clipPath>` itself intersects what its
    // children came to. Measured against the same element, because the units
    // of a clip on a clip are still the clipped element's.
    if (try clipOnClip(doc, node)) |outer| {
        var deeper = pass;
        deeper.depth += 1;
        var second = try buildClip(gpa, doc, outer, ctm, measure, deeper, width, height, opts);
        defer second.deinit(gpa);
        mask.composite(&second, .dst_in, 0, 0, .{ .precision = .float });
    }
    return mask;
}

/// Render a `<mask>` into the alpha mask that `dst_in` cuts a layer with.
///
/// §14.4. The content is drawn as an ordinary picture -- gradients, groups,
/// opacity and all -- and then each pixel's *luminance* becomes its alpha.
/// That is the whole difference from a clip: a clip asks where its shapes are,
/// a mask asks how bright they are, so a white shape masks nothing away and a
/// gray one halves what is under it. `mask-type="alpha"` asks how opaque they
/// are instead, and then the color does not matter.
///
/// Two accidents make the luminance pass exact rather than approximate. The
/// surface holds premultiplied color, and luminance is linear, so the
/// luminance of the premultiplied channels is already the luminance times the
/// alpha -- which is the product §14.4 asks for, with no demultiply to round
/// through. And the coefficients are applied to the bytes as stored: resvg
/// does not linearize first, and measuring it says so plainly, because `#808080`
/// yields an alpha of 128 where a linearized one would yield 55.
fn buildMask(
    gpa: Allocator,
    doc: *const document.Document,
    id: []const u8,
    ctm: z2d.Transformation,
    measure: *Measure,
    pass: Pass,
    width: i32,
    height: i32,
    opts: Options,
) Error!z2d.Surface {
    if (pass.depth >= opts.limits.max_mask_depth) return error.TooManyMaskHops;
    const node = doc.ids.get(id) orelse return error.UnknownReference;
    if (!std.mem.eql(u8, doc.tree.node(node).name.local, "mask")) return error.BadMask;

    const region_units = try Units.of(doc, node, "maskUnits", .object_bounding_box);
    const content_units = try Units.of(doc, node, "maskContentUnits", .user_space);
    const kind = try MaskType.of(doc, node);

    // §14.4's defaults are a tenth of the box outside it on every side, which
    // leaves room for a mask whose content is blurred or stroked past the edge
    // of what it masks.
    const region = try maskRegion(doc, node, region_units);

    var out = try z2d.Surface.init(.image_surface_alpha8, gpa, width, height);
    errdefer out.deinit(gpa);
    // A region with no extent masks everything away, and so does a mask in
    // bounding-box units on a shape that has no box. Both leave `out`
    // transparent, which is that answer.
    if (!(region.width > 0) or !(region.height > 0)) return out;

    const box = if (region_units == .object_bounding_box or
        content_units == .object_bounding_box)
        try measure.get(gpa, doc, opts)
    else
        Box{ .width = 0, .height = 0 };
    if ((region_units == .object_bounding_box or content_units == .object_bounding_box) and
        (!(box.width > 0) or !(box.height > 0)))
    {
        return out;
    }

    // The mask's content is drawn into a color surface, because luminance
    // needs color; the alpha surface above is what it is turned into.
    var canvas = try z2d.Surface.init(.image_surface_rgba, gpa, width, height);
    defer canvas.deinit(gpa);

    const content = ctm.mul(content_units.placement(box));
    if (!transform.isFinite(content)) return error.NonFiniteTransform;

    {
        var layers: Layers = .{ .bottom = &canvas };
        defer layers.deinit(gpa);
        var it = doc.subtree(node, content);
        // The content matrix rides in the iterator rather than in `base`, so
        // that `<g transform>` inside the mask composes on top of it exactly
        // as it would in the document.
        //
        // A deeper `Pass`, because the content may reach back out: a `<use>`
        // inside a mask can name the very element the mask is on, and then the
        // recursion is through the *drawing* rather than through a `mask`
        // attribute. Counting it here is what bounds that too.
        try drawItems(gpa, &layers, doc, &it, .{
            .base = .identity,
            .nodes_left = pass.nodes_left,
            .depth = pass.depth + 1,
            .images = pass.images,
            .markers_left = pass.markers_left,
            .svgs = pass.svgs,
            .texts = pass.texts,
            .drawing = pass.drawing,
        }, opts);
    }

    try coverage(kind, &canvas, &out, ctm.mul(region_units.placement(box)), region);

    // §14.4: a `mask` on the `<mask>` itself masks the mask.
    if (try maskOnMask(doc, node)) |outer| {
        var deeper = pass;
        deeper.depth += 1;
        var second = try buildMask(gpa, doc, outer, ctm, measure, deeper, width, height, opts);
        defer second.deinit(gpa);
        out.composite(&second, .dst_in, 0, 0, .{ .precision = .float });
    }
    return out;
}

/// A `<mask>`'s `x`, `y`, `width` and `height`, in whatever units it named.
///
/// The defaults are §14.4's: `-10%`, `-10%`, `120%`, `120%`. In bounding-box
/// units a percentage is just the number over a hundred, so both spellings of
/// the default come out the same; in user space they are percentages of the
/// viewport like any other length.
fn maskRegion(
    doc: *const document.Document,
    node: ztree.NodeId,
    units: Units,
) Error!Box {
    const viewport = doc.viewport();
    const read = struct {
        fn f(
            d: *const document.Document,
            n: ztree.NodeId,
            name: []const u8,
            axis: length.Axis,
            u: Units,
            vp: length.Viewport,
            default: f64,
        ) Error!f64 {
            // The default is a percentage, so in user space it is of the
            // viewport like any other; taking the fraction as user units
            // would put the region a tenth of a unit from the origin.
            const fallback = if (u == .user_space)
                default * (if (axis == .y) vp.height else vp.width)
            else
                default;
            const raw = d.tree.attributeValue(n, "", name) orelse return fallback;
            const t = std.mem.trim(u8, raw, " \t\r\n");
            if (t.len == 0) return fallback;
            if (u == .user_space) return length.parse(t, axis, vp);
            // A fraction of the box, so there is no viewport in it: a bare
            // number is the fraction and a percentage is that over a hundred.
            if (std.mem.endsWith(u8, t, "%")) {
                const v = std.fmt.parseFloat(f64, t[0 .. t.len - 1]) catch
                    return error.BadLength;
                return v / 100.0;
            }
            return std.fmt.parseFloat(f64, t) catch error.BadLength;
        }
    }.f;
    return .{
        .x = try read(doc, node, "x", .x, units, viewport, -0.1),
        .y = try read(doc, node, "y", .y, units, viewport, -0.1),
        .width = try read(doc, node, "width", .x, units, viewport, 1.2),
        .height = try read(doc, node, "height", .y, units, viewport, 1.2),
    };
}

/// A `clip-path` on a `<clipPath>` element itself, or null.
fn clipOnClip(doc: *const document.Document, node: ztree.NodeId) Error!?[]const u8 {
    return referenceAttribute(doc, node, "clip-path");
}

/// A `mask` on a `<mask>` element itself, or null.
fn maskOnMask(doc: *const document.Document, node: ztree.NodeId) Error!?[]const u8 {
    return referenceAttribute(doc, node, "mask");
}

/// The id a `url(#...)` attribute names, read straight off the tree.
///
/// The walk reads these for the elements it yields, but a `<clipPath>` and a
/// `<mask>` are roots the walk never visits as a child, so their own are read
/// here instead. Ignoring them would draw a clip wider than the document asked
/// for, which is the kind of quiet difference this library exists to avoid.
fn referenceAttribute(
    doc: *const document.Document,
    node: ztree.NodeId,
    name: []const u8,
) Error!?[]const u8 {
    const raw = doc.tree.attributeValue(node, "", name) orelse return null;
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0 or std.mem.eql(u8, t, "none")) return null;
    const open = std.mem.find(u8, t, "#") orelse return error.BadReference;
    if (!std.mem.startsWith(u8, t, "url(")) return error.BadReference;
    const close = std.mem.lastIndexOfScalar(u8, t, ')') orelse return error.BadReference;
    if (close <= open + 1) return error.BadReference;
    return std.mem.trim(u8, t[open + 1 .. close], " \t\r\n\"\'");
}

/// What a `<mask>` takes from its content: how bright it is, or how opaque.
const MaskType = enum {
    /// The default, and the one §14.4 defines.
    luminance,
    /// SVG 2's `mask-type: alpha`, which takes the content's alpha and ignores
    /// its color. resvg implements it, so this does too -- and refuses a
    /// spelling it does not know rather than falling back to luminance, which
    /// would draw a mask the document did not ask for.
    ///
    alpha,

    fn of(doc: *const document.Document, node: ztree.NodeId) Error!MaskType {
        // A presentation property like any other, so it comes through the
        // cascade: `style="mask-type:alpha"` and a `mask-type` rule both work.
        const raw = css.property(&doc.stylesheet, doc.tree, node, "mask-type") orelse
            return .luminance;
        const t = std.mem.trim(u8, raw, " \t\r\n");
        if (t.len == 0 or std.mem.eql(u8, t, "luminance")) return .luminance;
        if (std.mem.eql(u8, t, "alpha")) return .alpha;
        return error.BadMask;
    }
};

/// Turn a drawn mask into the alpha mask it stands for, clipped to its region.
///
/// `region` is in the space `placement` maps into pixels, and everything
/// outside it is left at zero -- which is §14.4's statement that a mask does
/// not extend past its own `x`, `y`, `width` and `height`. The rectangle is
/// mapped rather than intersected, so a rotated element's mask region rotates
/// with it, and the corners are taken as the axis-aligned span of the four
/// mapped ones. That is exact for the similarity transforms a mask region is
/// written under and generous for the rest, which errs towards drawing what
/// the document asked for.
fn coverage(
    kind: MaskType,
    canvas: *const z2d.Surface,
    out: *z2d.Surface,
    placement: z2d.Transformation,
    region: Box,
) Error!void {
    const bounds = mappedBounds(placement, region);
    const width = out.getWidth();
    const height = out.getHeight();

    // Clamped at both ends before the cast, not just at the end that would
    // read outside the surface. `@intFromFloat` into an `i32` is a *panic* for
    // anything the type cannot hold, and a mask region is four numbers the
    // document chose -- `width="1e300"` is a crash rather than a large
    // rectangle if only the near end is bounded.
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const lo_x: i32 = @intFromFloat(std.math.clamp(@floor(bounds.x), 0.0, w));
    const lo_y: i32 = @intFromFloat(std.math.clamp(@floor(bounds.y), 0.0, h));
    const hi_x: i32 = @intFromFloat(std.math.clamp(@ceil(bounds.x + bounds.width), 0.0, w));
    const hi_y: i32 = @intFromFloat(std.math.clamp(@ceil(bounds.y + bounds.height), 0.0, h));

    var y = lo_y;
    while (y < hi_y) : (y += 1) {
        var x = lo_x;
        while (x < hi_x) : (x += 1) {
            const px = canvas.getPixel(x, y) orelse continue;
            const rgba = z2d.pixel.RGBA.fromPixel(px);
            const a: u8 = switch (kind) {
                // §14.4's coefficients, on the bytes as stored. They sum to
                // one, so a premultiplied channel set can never exceed its own
                // alpha and the result is always a valid alpha.
                .luminance => @intFromFloat(@round(std.math.clamp(
                    0.2125 * @as(f64, @floatFromInt(rgba.r)) +
                        0.7154 * @as(f64, @floatFromInt(rgba.g)) +
                        0.0721 * @as(f64, @floatFromInt(rgba.b)),
                    0.0,
                    255.0,
                ))),
                .alpha => rgba.a,
            };
            out.putPixel(x, y, .{ .alpha8 = .{ .a = a } });
        }
    }
}

/// The axis-aligned span of a rectangle after a matrix.
fn mappedBounds(m: z2d.Transformation, box: Box) Box {
    var min_x = std.math.inf(f64);
    var min_y = std.math.inf(f64);
    var max_x = -std.math.inf(f64);
    var max_y = -std.math.inf(f64);
    const xs = [2]f64{ box.x, box.x + box.width };
    const ys = [2]f64{ box.y, box.y + box.height };
    for (xs) |x| for (ys) |y| {
        // z2d's own, rather than the arithmetic written out here. Its matrix
        // is `[ax by tx; cx dy ty]`, so `by` and `cx` are not where a reader
        // coming from SVG's `matrix(a b c d e f)` expects them, and writing
        // the multiply by hand got them the wrong way round once already --
        // which a rotated mask region showed and nothing else would have.
        var px = x;
        var py = y;
        m.userToDevice(&px, &py);
        min_x = @min(min_x, px);
        min_y = @min(min_y, py);
        max_x = @max(max_x, px);
        max_y = @max(max_y, py);
    };
    // All four, because a NaN coordinate leaves the others perfectly finite
    // and would be carried into a cast that cannot take it.
    if (!std.math.isFinite(min_x) or !std.math.isFinite(min_y) or
        !std.math.isFinite(max_x) or !std.math.isFinite(max_y))
    {
        return .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    }
    return .{ .x = min_x, .y = min_y, .width = max_x - min_x, .height = max_y - min_y };
}

/// Paint a shape with a `<pattern>`.
///
/// §13.3. The tile is drawn once per cell of the lattice, each clipped to its
/// own cell, and the whole lattice is then cut to the shape by the coverage
/// mask the caller has already painted. Three properties force that shape:
///
/// * `overflow` on a `<pattern>` is `hidden`, so content running past a tile's
///   edge is cut off rather than appearing in the neighbor. A pattern of
///   overlapping circles is a completely different picture without it, and
///   resvg honors it -- so every tile needs a clip, and drawing one tile and
///   stamping it is not enough.
/// * `patternTransform`, and any rotation on the shape itself, turn the
///   lattice. Stamping an axis-aligned tile cannot place a rotated one, so the
///   content is redrawn per cell under the full matrix instead.
/// * The tile's contents are an arbitrary picture -- groups, gradients, clips,
///   masks -- so drawing them means the same `drawItems` that draws the
///   document, which is also what makes a pattern inside a mask work.
///
/// Each cell's scratch surfaces are the size of that cell's *device
/// footprint*, not of the picture, so the total cost is proportional to the
/// area painted rather than to the area times the number of tiles.
fn paintTiled(
    gpa: Allocator,
    doc: *const document.Document,
    target: *z2d.Surface,
    tiled: Tiled,
    mask: *z2d.Surface,
    device_box: Box,
    subject: Subject,
    ctm: z2d.Transformation,
    pass: Pass,
    opts: Options,
) Error!void {
    if (pass.depth >= opts.limits.max_mask_depth) return error.TooManyMaskHops;
    const spec = tiled.spec;
    const content = spec.content orelse return;

    var measure: Measure = .{ .subject = subject };

    // The tile is converted into user space *first*, rather than the units
    // mapping being left in the matrix. `patternUnits` says where the tile is
    // and `patternContentUnits` says where its contents are, and the two
    // default to opposite systems -- so leaving a bounding-box scale in the
    // matrix would put the contents through it as well, and a `<rect
    // width="4">` inside a tile that is a quarter of a 32-unit shape would
    // come out 128 units across instead of 4.
    var tile: Box = .{
        .x = spec.x,
        .y = spec.y,
        .width = spec.width,
        .height = spec.height,
    };
    if (spec.units == .object_bounding_box) {
        const box = try measure.get(gpa, doc, opts);
        if (!(box.width > 0) or !(box.height > 0)) return;
        tile = .{
            .x = box.x + spec.x * box.width,
            .y = box.y + spec.y * box.height,
            .width = spec.width * box.width,
            .height = spec.height * box.height,
        };
    }
    if (!(tile.width > 0) or !(tile.height > 0)) return;

    // What is left is the shape's own transform with `patternTransform`
    // inside it, which is the order a gradient's `gradientTransform` takes.
    const place = ctm.mul(spec.transform);
    if (!transform.isFinite(place)) return error.NonFiniteTransform;

    // What maps the tile's contents into the tile, with the tile's own corner
    // as the origin -- confirmed against resvg, which draws a pattern's
    // content relative to its `x` and `y` rather than to the user origin.
    // §13.3: a `viewBox` replaces `patternContentUnits` outright, fitting the
    // contents into the tile by §7.8 exactly as the root `<svg>` is fitted
    // into its viewport.
    const tile_content: z2d.Transformation = if (spec.view_box) |vb|
        document.viewBoxTransform(vb, spec.preserve_aspect_ratio, 0, 0, tile.width, tile.height)
    else if (spec.content_units == .object_bounding_box) content_box: {
        const box = try measure.get(gpa, doc, opts);
        if (!(box.width > 0) or !(box.height > 0)) return;
        break :content_box .{
            .ax = box.width,
            .by = 0,
            .cx = 0,
            .dy = box.height,
            .tx = 0,
            .ty = 0,
        };
    } else .identity;

    // Whether the tile has to be clipped at all.
    //
    // §13.3 hides what overflows a tile, but clipping content that was never
    // going to overflow is not free: the clip's edge and the content's edge
    // are then the *same* edge, anti-aliased twice, and multiplying one
    // coverage by the other squares it. A half-covered pixel along the tile
    // boundary comes out a quarter covered, which is a visibly thin, pale
    // fringe everywhere the content reaches its tile's edge -- which, for the
    // usual tile whose content fills it, is every edge in the picture.
    //
    // So the contents are measured once, strokes included, and the clip is
    // only built for a tile they actually leave.
    const extent = mappedBounds(
        tile_content,
        try contentExtent(gpa, doc, content, true, opts),
    );
    const needs_clip = extent.x < -0.001 or extent.y < -0.001 or
        extent.x + extent.width > tile.width + 0.001 or
        extent.y + extent.height > tile.height + 0.001;

    // Which cells are needed: take the device area actually being painted back
    // into pattern space, and cover its extent.
    const inverse = place.inverse() catch return;
    const painted = intersect(device_box, .{
        .width = @floatFromInt(target.getWidth()),
        .height = @floatFromInt(target.getHeight()),
    }) orelse return;
    const in_pattern = mappedBounds(inverse, painted);

    const first_i = @floor((in_pattern.x - tile.x) / tile.width);
    const last_i = @ceil((in_pattern.x + in_pattern.width - tile.x) / tile.width);
    const first_j = @floor((in_pattern.y - tile.y) / tile.height);
    const last_j = @ceil((in_pattern.y + in_pattern.height - tile.y) / tile.height);
    if (!std.math.isFinite(first_i) or !std.math.isFinite(last_i) or
        !std.math.isFinite(first_j) or !std.math.isFinite(last_j)) return;

    const columns = last_i - first_i;
    const rows = last_j - first_j;
    if (!(columns > 0) or !(rows > 0)) return;
    const budget: f64 = @floatFromInt(opts.limits.max_pattern_tiles);
    if (columns * rows > budget) return error.TooManyPatternTiles;

    // The whole lattice is assembled here first, so that the shape's coverage
    // cuts it once rather than each tile being cut twice.
    var plane = try z2d.Surface.init(
        .image_surface_rgba,
        gpa,
        target.getWidth(),
        target.getHeight(),
    );
    defer plane.deinit(gpa);

    const precision: z2d.compositor.SurfaceCompositor.RunOptions = .{ .precision = .float };
    const white: z2d.Pattern = .{ .opaque_pattern = .{ .pixel = .{ .alpha8 = .{ .a = 255 } } } };

    var j = first_j;
    while (j < last_j) : (j += 1) {
        var i = first_i;
        while (i < last_i) : (i += 1) {
            const cell: Box = .{
                .x = tile.x + i * tile.width,
                .y = tile.y + j * tile.height,
                .width = tile.width,
                .height = tile.height,
            };
            const footprint = intersect(mappedBounds(place, cell), painted) orelse continue;
            const fx: i32 = @intFromFloat(@floor(footprint.x));
            const fy: i32 = @intFromFloat(@floor(footprint.y));
            const fw: i32 = @intFromFloat(@ceil(footprint.x + footprint.width) - @floor(footprint.x));
            const fh: i32 = @intFromFloat(@ceil(footprint.y + footprint.height) - @floor(footprint.y));
            if (fw <= 0 or fh <= 0) continue;

            // Everything for this cell is drawn as though the footprint's
            // corner were the origin, so the surfaces are the size of one tile
            // rather than of the picture.
            const to_cell: z2d.Transformation = z2d.Transformation.identity
                .translate(-@as(f64, @floatFromInt(fx)), -@as(f64, @floatFromInt(fy)))
                .mul(place);

            var ink = try z2d.Surface.init(.image_surface_rgba, gpa, fw, fh);
            defer ink.deinit(gpa);
            var cut: ?z2d.Surface = if (needs_clip)
                try z2d.Surface.init(.image_surface_alpha8, gpa, fw, fh)
            else
                null;
            defer if (cut) |*c| c.deinit(gpa);

            // The cell's own rectangle, which is what `overflow: hidden` cuts
            // the content to.
            if (cut) |*cut_surface| {
                var rect: z2d.Path = .empty;
                defer rect.deinit(gpa);
                try document.buildShape(&rect, gpa, .{ .rect = .{
                    .x = cell.x,
                    .y = cell.y,
                    .width = cell.width,
                    .height = cell.height,
                } }, to_cell, .{ .max_nodes = pass.nodes_left.* });
                if (rect.nodes.items.len == 0) continue;
                // Anti-aliased, and the cells are summed rather than painted
                // over each other -- see the `plus` below. A hard edge here
                // would avoid the seam too, but at the cost of cutting the
                // *content's* own anti-aliasing wherever it reaches the tile
                // boundary, which for a tile whose content fills it is every
                // edge in the picture.
                try z2d.painter.fill(gpa, cut_surface, &white, rect.nodes.items, .{
                    .anti_aliasing_mode = opts.anti_aliasing_mode,
                    .tolerance = opts.tolerance,
                });
            }

            {
                var layers: Layers = .{ .bottom = &ink };
                defer layers.deinit(gpa);
                var it = doc.subtree(content, to_cell
                    .translate(cell.x, cell.y)
                    .mul(tile_content));
                try drawItems(gpa, &layers, doc, &it, .{
                    .base = .identity,
                    .nodes_left = pass.nodes_left,
                    .depth = pass.depth + 1,
                    .images = pass.images,
                    .markers_left = pass.markers_left,
                    .svgs = pass.svgs,
                    .texts = pass.texts,
                    .drawing = pass.drawing,
                }, opts);
            }

            if (cut) |*c| ink.composite(c, .dst_in, 0, 0, precision);
            // `plus`, not `src_over`. Neighboring cells share an edge, and
            // the anti-aliased clip gives each of them part of the pixels
            // along it. Painting one over the other leaves about three
            // quarters coverage where there should be one -- a seam along
            // every tile boundary. Adding them gives exactly one, because the
            // cells partition the plane and the two parts are the whole.
            plane.composite(&ink, .plus, fx, fy, precision);
        }
    }

    // `fill-opacity` and `opacity` apply to the finished lattice, not to each
    // tile: fading them one at a time would show the seams where neighbors
    // overlap.
    if (tiled.alpha < 1.0) {
        const faded: z2d.Pixel = .{ .alpha8 = .{ .a = alphaByte(tiled.alpha) } };
        z2d.compositor.SurfaceCompositor.run(&plane, 0, 0, 1, .{
            .{ .operator = .dst_in, .src = .{ .pixel = faded } },
        }, precision);
    }
    plane.composite(mask, .dst_in, 0, 0, precision);
    target.composite(&plane, .src_over, 0, 0, precision);
}

/// `cut` further cut to a viewport's rectangle, when there is one.
///
/// A nested `<svg>` or a `<symbol>` clips its content to its viewport unless
/// its `overflow` is visible. That is an alpha mask like any clip path's, and
/// it goes through the same `dst_in` as one: intersected with a `clip-path`
/// or a `mask` on the same element when there is one of those as well, and
/// the whole of the cut when there is not. `cut` is consumed either way.
fn clipToViewport(
    gpa: Allocator,
    cut: ?z2d.Surface,
    viewport: ?document.ViewportClip,
    ctm: z2d.Transformation,
    width: i32,
    height: i32,
    opts: Options,
) Error!?z2d.Surface {
    const rect = viewport orelse return cut;
    var owned = cut;
    errdefer if (owned) |*c| c.deinit(gpa);

    var mask = try z2d.Surface.init(.image_surface_alpha8, gpa, width, height);
    errdefer mask.deinit(gpa);
    {
        var outline: z2d.Path = .empty;
        defer outline.deinit(gpa);
        try document.buildShape(&outline, gpa, .{ .rect = .{
            .x = rect.x,
            .y = rect.y,
            .width = rect.width,
            .height = rect.height,
            .rx = null,
            .ry = null,
        } }, ctm, .{ .max_nodes = 16 });
        if (outline.nodes.items.len != 0) {
            const white: z2d.Pattern = .{ .opaque_pattern = .{ .pixel = .{ .alpha8 = .{ .a = 255 } } } };
            try z2d.painter.fill(gpa, &mask, &white, outline.nodes.items, .{
                .anti_aliasing_mode = opts.anti_aliasing_mode,
                .tolerance = opts.tolerance,
            });
        }
    }
    if (owned) |*c| {
        c.composite(&mask, .dst_in, 0, 0, .{ .precision = .float });
        mask.deinit(gpa);
        return c.*;
    }
    return mask;
}

/// The region a fill would cover, as an alpha mask the size of the picture.
fn fillCoverage(
    gpa: Allocator,
    like: *const z2d.Surface,
    nodes: []const PathNode,
    fill_opts: z2d.painter.FillOptions,
) Error!z2d.Surface {
    var mask = try z2d.Surface.init(
        .image_surface_alpha8,
        gpa,
        like.getWidth(),
        like.getHeight(),
    );
    errdefer mask.deinit(gpa);
    const white: z2d.Pattern = .{ .opaque_pattern = .{ .pixel = .{ .alpha8 = .{ .a = 255 } } } };
    try z2d.painter.fill(gpa, &mask, &white, nodes, fill_opts);
    return mask;
}

/// The region a stroke would cover, as an alpha mask the size of the picture.
fn strokeCoverage(
    gpa: Allocator,
    like: *const z2d.Surface,
    nodes: []const PathNode,
    stroke_opts: z2d.painter.StrokeOptions,
) Error!z2d.Surface {
    var mask = try z2d.Surface.init(
        .image_surface_alpha8,
        gpa,
        like.getWidth(),
        like.getHeight(),
    );
    errdefer mask.deinit(gpa);
    const white: z2d.Pattern = .{ .opaque_pattern = .{ .pixel = .{ .alpha8 = .{ .a = 255 } } } };
    z2d.painter.stroke(gpa, &mask, &white, nodes, stroke_opts) catch |err| switch (err) {
        // As in the ordinary stroke: a matrix that collapses the plane has
        // nothing to stroke through, and covers nothing.
        error.InvalidMatrix => {},
        else => |e| return e,
    };
    return mask;
}

/// A stroked path's device extent: the path's own, grown by half the pen.
///
/// Generous rather than exact -- a join can reach a miter limit past this, and
/// it costs a few tiles that turn out to be empty rather than a wrong picture.
fn strokeBox(box: Box, width: f64, ctm: z2d.Transformation) Box {
    const scale = @sqrt(@abs(ctm.determinant()));
    const pad = @abs(width) * 0.5 * (if (std.math.isFinite(scale) and scale > 0) scale else 1.0) + 1.0;
    return .{
        .x = box.x - pad,
        .y = box.y - pad,
        .width = box.width + 2 * pad,
        .height = box.height + 2 * pad,
    };
}

/// Build a shape's geometry into `p`, whichever kind it is.
///
/// `document.buildShape` covers every geometry but text, which needs a font it
/// has no way to reach. This is where the two meet, so that everything after
/// it -- filling, stroking, clipping, measuring -- sees one path and does not
/// care which kind of element made it.
fn buildGeometry(
    gpa: Allocator,
    p: *z2d.Path,
    shape: document.Shape,
    ctm: z2d.Transformation,
    build_opts: path.Options,
    doc: *const document.Document,
    pen: ?*Pen,
    opts: Options,
) Error!void {
    var scratch: Pen = .{};
    return switch (shape.geometry) {
        .text => |run| buildText(gpa, p, run, shape, ctm, pen orelse &scratch, doc, build_opts, opts),
        else => document.buildShape(p, gpa, shape.geometry, ctm, build_opts),
    };
}

/// What the runs of a `<text>` carry from one drawing call to the next: where
/// the layouts of the render's `<text>` elements are kept, and where the last
/// run laid out began and ended, which is what a decoration is drawn across.
const Pen = struct {
    /// The render's laid-out `<text>` elements, or null for a caller that
    /// lays one out afresh each time it asks.
    layouts: ?*TextLayouts = null,
    /// Where the last run laid out began and ended along its line, and its
    /// baseline with any shift.
    run_x0: f64 = 0,
    run_x1: f64 = 0,
    run_baseline: f64 = 0,
    /// Its glyphs, when they were placed one by one -- turned, or moved by
    /// positions of their own -- so that a decoration can follow each; empty
    /// when one band across the run is the decoration.
    run_glyphs: []const TextLayout.GlyphPlace = &.{},
};

/// Every `<text>` a render has laid out, by the document and element.
///
/// A layout is in the text's own user space, so it holds however the text is
/// drawn -- through a `<use>`, in a clip, measured for a box -- and is made
/// once. Each is on the heap so that the map can grow under a pointer to one.
const TextLayouts = struct {
    entries: std.AutoHashMapUnmanaged(bitmap.Key, *TextLayout) = .empty,

    fn deinit(self: *TextLayouts, gpa: Allocator) void {
        var it = self.entries.valueIterator();
        while (it.next()) |l| {
            l.*.deinit(gpa);
            gpa.destroy(l.*);
        }
        self.entries.deinit(gpa);
    }

    fn get(self: *TextLayouts, gpa: Allocator, doc: *const document.Document, owner: ztree.NodeId, opts: Options) Error!*TextLayout {
        const key: bitmap.Key = .{ .tree = doc.tree, .node = owner };
        if (self.entries.get(key)) |l| return l;
        const l = try gpa.create(TextLayout);
        errdefer gpa.destroy(l);
        l.* = try layoutText(gpa, doc, owner, opts);
        errdefer l.deinit(gpa);
        try self.entries.putNoClobber(gpa, key, l);
        return l;
    }
};

/// A `<text>` laid out: where every glyph of every run goes.
///
/// SVG 1.1 §10.4 and SVG 2's text layout algorithm, for horizontal text:
/// each character's `x`, `y`, `dx`, `dy` and `rotate` come from the innermost
/// element whose list reaches it, counting the characters of the whole
/// `<text>` in order; an absolute `x` starts a chunk; `textLength` is applied
/// innermost element first; and then each chunk is moved by its
/// `text-anchor`. Characters are the ones drawn, after whitespace is
/// collapsed, which is why the walk that finds them is the one that draws.
const TextLayout = struct {
    runs: std.ArrayList(RunPlace) = .empty,
    glyphs: std.ArrayList(GlyphPlace) = .empty,
    /// Which run is which, by where its characters are in the tree's arena
    /// -- which is what a run drawn through a `<use>` still points at -- and
    /// the element they are drawn in, since two `<tref>`s may draw the same
    /// characters in one `<text>`.
    by_run: std.AutoHashMapUnmanaged(RunKey, usize) = .empty,

    const RunKey = struct { chars: usize, element: ztree.NodeId };

    fn keyOf(run: shapes.Text) RunKey {
        return .{ .chars = @intFromPtr(run.utf8.ptr), .element = run.element };
    }

    const RunPlace = struct {
        first: usize,
        count: usize,
        /// Nothing moved one of its glyphs on its own, so it is drawn as one
        /// string from its first glyph -- as exactly as before there were
        /// lists, and kerned by the font.
        whole: bool = true,
        /// Something inside the run moved the pen by itself -- a position of
        /// its own for a character after the first -- which a single
        /// decoration across the run cannot follow.
        broken: bool = false,
        x0: f64 = 0,
        x1: f64 = 0,
        baseline: f64 = 0,
    };

    const GlyphPlace = struct {
        /// Its origin, on its baseline with any shift.
        x: f64,
        y: f64,
        /// To the next glyph: the advance, the kerning with the next
        /// character of its run, and any spacing after it.
        advance: f64,
        /// The letter-spacing inside `advance`, which the end of a chunk does
        /// not count.
        trail: f64,
        rotate: f64 = 0,
        /// `lengthAdjust="spacingAndGlyphs"`'s stretch.
        scale: f64 = 1,
        /// Starts a chunk: an `x` of its own, or the first of the text.
        chunk: bool = false,
        anchor: document.TextAnchor = .start,
        /// Where it is in its run's collapsed characters.
        start: usize,
        end: usize,
        /// Laid along a `<textPath>`'s shape, which chunks and `textLength`
        /// leave alone.
        on_path: bool = false,
        /// Off either end of that shape, and so not drawn at all.
        hidden: bool = false,
    };

    fn deinit(self: *TextLayout, gpa: Allocator) void {
        self.runs.deinit(gpa);
        self.glyphs.deinit(gpa);
        self.by_run.deinit(gpa);
    }

    fn runFor(self: *const TextLayout, run: shapes.Text) ?RunPlace {
        const i = self.by_run.get(keyOf(run)) orelse return null;
        return self.runs.items[i];
    }
};

/// The position lists on one element of a `<text>`, read.
const PositionLists = struct {
    x: []f64 = &.{},
    y: []f64 = &.{},
    dx: []f64 = &.{},
    dy: []f64 = &.{},
    rotate: []f64 = &.{},
    text_length: ?f64 = null,
    glyphs_too: bool = false,

    fn deinit(self: *PositionLists, gpa: Allocator) void {
        gpa.free(self.x);
        gpa.free(self.y);
        gpa.free(self.dx);
        gpa.free(self.dy);
        gpa.free(self.rotate);
    }
};

fn readLengths(gpa: Allocator, raw: ?[]const u8, axis: length.Axis, vp: length.Viewport) Error![]f64 {
    const text = raw orelse return &.{};
    var out: std.ArrayList(f64) = .empty;
    errdefer out.deinit(gpa);
    var entries = length.list(text, axis, vp);
    while (try entries.next()) |v| try out.append(gpa, v);
    return out.toOwnedSlice(gpa);
}

fn readPositionLists(gpa: Allocator, doc: *const document.Document, node: ztree.NodeId, vp_width: f64, vp_height: f64) Error!PositionLists {
    const tree = doc.tree;
    const vp: length.Viewport = .{ .width = vp_width, .height = vp_height, .font_size = try doc.fontSizeAt(node) };
    var lists: PositionLists = .{};
    errdefer lists.deinit(gpa);
    lists.x = try readLengths(gpa, tree.attributeValue(node, "", "x"), .x, vp);
    lists.y = try readLengths(gpa, tree.attributeValue(node, "", "y"), .y, vp);
    lists.dx = try readLengths(gpa, tree.attributeValue(node, "", "dx"), .x, vp);
    lists.dy = try readLengths(gpa, tree.attributeValue(node, "", "dy"), .y, vp);
    if (tree.attributeValue(node, "", "rotate")) |raw| {
        var out: std.ArrayList(f64) = .empty;
        errdefer out.deinit(gpa);
        var entries = std.mem.tokenizeAny(u8, raw, " \t\r\n,");
        while (entries.next()) |entry| {
            const v = std.fmt.parseFloat(f64, entry) catch return error.BadLength;
            if (!std.math.isFinite(v)) return error.BadLength;
            try out.append(gpa, v);
        }
        lists.rotate = try out.toOwnedSlice(gpa);
    }
    if (tree.attributeValue(node, "", "textLength")) |raw| {
        lists.text_length = try length.parse(raw, .x, vp);
        if (tree.attributeValue(node, "", "lengthAdjust")) |adjust| {
            lists.glyphs_too = std.mem.eql(u8, std.mem.trim(u8, adjust, " \t\r\n"), "spacingAndGlyphs");
        }
    }
    return lists;
}

/// Lay out the whole of the `<text>` at `owner`. See `TextLayout`.
fn layoutText(gpa: Allocator, doc: *const document.Document, owner: ztree.NodeId, opts: Options) Error!TextLayout {
    const tree = doc.tree;
    var out: TextLayout = .{};
    errdefer out.deinit(gpa);

    const Run = struct {
        shape: document.Shape,
        run: shapes.Text,
        text: []u8,
        bounds: []usize,
        font: ?z2d.font.Font,
        size: f64,
        /// Its first character's place among the whole text's.
        index: usize,
    };
    var runs: std.ArrayList(Run) = .empty;
    defer {
        for (runs.items) |r| {
            gpa.free(r.text);
            gpa.free(r.bounds);
        }
        runs.deinit(gpa);
    }
    // Where each element's characters begin and end, among the text's.
    var starts: std.AutoHashMapUnmanaged(ztree.NodeId, usize) = .empty;
    defer starts.deinit(gpa);
    var ends: std.AutoHashMapUnmanaged(ztree.NodeId, usize) = .empty;
    defer ends.deinit(gpa);
    var lists: std.AutoHashMapUnmanaged(ztree.NodeId, PositionLists) = .empty;
    defer {
        var li = lists.valueIterator();
        while (li.next()) |l| l.deinit(gpa);
        lists.deinit(gpa);
    }

    // The walk that draws, rooted at the `<text>` and inheriting what it
    // inherits where it is written, so that every run has the font it is
    // drawn in and every character counted is one that is drawn.
    var total: usize = 0;
    var it = try doc.elementOf(owner, .identity);
    while (try it.next()) |item| {
        const shape = switch (item) {
            .shape => |sh| sh,
            else => continue,
        };
        const run = switch (shape.geometry) {
            .text => |t| t,
            else => continue,
        };
        const text = try runText(gpa, run);
        var text_owned = true;
        defer if (text_owned) gpa.free(text);
        var bounds_list: std.ArrayListUnmanaged(usize) = .empty;
        defer bounds_list.deinit(gpa);
        try splitCodepoints(gpa, text, &bounds_list);
        const bounds = try bounds_list.toOwnedSlice(gpa);
        var bounds_owned = true;
        defer if (bounds_owned) gpa.free(bounds);
        const n = bounds.len - 1;
        const size = shape.font_size orelse 16;
        const font: ?z2d.font.Font = if (n > 0 and size > 0) try faceFor(shape, opts) else null;

        var node = run.element;
        while (true) {
            const gop = try starts.getOrPut(gpa, node);
            if (!gop.found_existing) gop.value_ptr.* = total;
            try ends.put(gpa, node, total + n);
            if (!lists.contains(node)) {
                var read = try readPositionLists(gpa, doc, node, run.viewport_width, run.viewport_height);
                errdefer read.deinit(gpa);
                try lists.put(gpa, node, read);
            }
            if (node == owner) break;
            node = tree.node(node).parent orelse break;
        }
        try runs.append(gpa, .{ .shape = shape, .run = run, .text = text, .bounds = bounds, .font = font, .size = size, .index = total });
        text_owned = false;
        bounds_owned = false;
        total += n;
    }

    // Which glyph each character became; null for one laid along a path.
    const glyph_of = try gpa.alloc(?usize, total);
    defer gpa.free(glyph_of);
    @memset(glyph_of, null);

    const pick = struct {
        const Which = enum { x, y, dx, dy };
        fn value(l: *const std.AutoHashMapUnmanaged(ztree.NodeId, PositionLists), s: *const std.AutoHashMapUnmanaged(ztree.NodeId, usize), t: *const ztree.Document, from: ztree.NodeId, top: ztree.NodeId, g: usize, which: Which) ?f64 {
            var node = from;
            while (true) {
                if (l.getPtr(node)) |p| {
                    const list = switch (which) {
                        .x => p.x,
                        .y => p.y,
                        .dx => p.dx,
                        .dy => p.dy,
                    };
                    const k = g - s.get(node).?;
                    if (k < list.len) return list[k];
                }
                if (node == top) return null;
                node = t.node(node).parent orelse return null;
            }
        }
        // The innermost `rotate` reaching the character decides, its last
        // angle standing for every character past the end of its list.
        fn rotation(l: *const std.AutoHashMapUnmanaged(ztree.NodeId, PositionLists), s: *const std.AutoHashMapUnmanaged(ztree.NodeId, usize), t: *const ztree.Document, from: ztree.NodeId, top: ztree.NodeId, g: usize) f64 {
            var node = from;
            while (true) {
                if (l.getPtr(node)) |p| if (p.rotate.len > 0) {
                    const k = g - s.get(node).?;
                    return p.rotate[@min(k, p.rotate.len - 1)];
                };
                if (node == top) return 0;
                node = t.node(node).parent orelse return 0;
            }
        }
    };

    var pen_x: f64 = 0;
    var pen_y: f64 = 0;
    for (runs.items) |*r| {
        var place: TextLayout.RunPlace = .{ .first = out.glyphs.items.len, .count = 0 };
        const n = r.bounds.len - 1;
        // With no characters, or no font to lay them out in, it takes no
        // room at all.
        if (r.font == null) {
            place.x0 = pen_x;
            place.x1 = pen_x;
            place.baseline = pen_y;
            try out.by_run.put(gpa, TextLayout.keyOf(r.run), out.runs.items.len);
            try out.runs.append(gpa, place);
            continue;
        }
        var font = r.font.?;
        const shift = baselineShift(r.run, &font, r.size);
        const text_opts: z2d.text.ShowTextOptions = .{ .size = r.size };
        if (r.run.on_path) |on_path| {
            try placeOnPath(gpa, doc, &out, r.run, on_path, &font, text_opts, r.text, r.bounds, shift, opts);
            // It takes a character's place in the count and none of the
            // line: what follows carries on from where the line had got to.
            place.count = n;
            place.whole = false;
            place.broken = true;
            place.x0 = pen_x;
            place.x1 = pen_x;
            place.baseline = pen_y;
            try out.by_run.put(gpa, TextLayout.keyOf(r.run), out.runs.items.len);
            try out.runs.append(gpa, place);
            continue;
        }
        for (0..n) |i| {
            const g = r.index + i;
            const abs_x = pick.value(&lists, &starts, tree, r.run.element, owner, g, .x);
            const abs_y = pick.value(&lists, &starts, tree, r.run.element, owner, g, .y);
            const dx = pick.value(&lists, &starts, tree, r.run.element, owner, g, .dx) orelse 0;
            const dy = pick.value(&lists, &starts, tree, r.run.element, owner, g, .dy) orelse 0;
            const rotate = pick.rotation(&lists, &starts, tree, r.run.element, owner, g);
            if (abs_x) |x| pen_x = x;
            if (abs_y) |y| pen_y = y;
            pen_x += dx;
            pen_y += dy;
            if (i > 0 and (abs_x != null or abs_y != null or dx != 0 or dy != 0)) {
                place.whole = false;
                place.broken = true;
            }
            // A turned glyph is drawn on its own, and a decoration cannot
            // follow it any more than it follows a jump.
            if (rotate != 0) {
                place.whole = false;
                place.broken = true;
            }
            const glyph = r.text[r.bounds[i]..r.bounds[i + 1]];
            const spacing = spacingAfter(r.run, glyph);
            if (spacing != 0) place.whole = false;
            const step = try glyphStep(gpa, &font, r.text, r.bounds, i, n, text_opts) + spacing;
            glyph_of[g] = out.glyphs.items.len;
            try out.glyphs.append(gpa, .{
                .x = pen_x,
                .y = pen_y - shift,
                .advance = step,
                .trail = r.run.letter_spacing,
                .rotate = rotate,
                .chunk = out.glyphs.items.len == 0 or abs_x != null,
                .anchor = r.shape.text_anchor orelse .start,
                .start = r.bounds[i],
                .end = r.bounds[i + 1],
            });
            pen_x += step;
        }
        place.count = n;
        place.x0 = pen_x;
        place.x1 = pen_x;
        place.baseline = pen_y - shift;
        try out.by_run.put(gpa, TextLayout.keyOf(r.run), out.runs.items.len);
        try out.runs.append(gpa, place);
    }
    const glyphs = out.glyphs.items;

    // §10.4's `textLength`, innermost element first, so that an outer one
    // adjusts what the inner ones already came to.
    const Adjust = struct { node: ztree.NodeId, depth: usize };
    var adjusts: std.ArrayList(Adjust) = .empty;
    defer adjusts.deinit(gpa);
    {
        var li = lists.iterator();
        while (li.next()) |e| if (e.value_ptr.text_length != null) {
            var depth: usize = 0;
            var n = e.key_ptr.*;
            while (n != owner) : (depth += 1) n = tree.node(n).parent orelse break;
            try adjusts.append(gpa, .{ .node = e.key_ptr.*, .depth = depth });
        };
    }
    std.mem.sort(Adjust, adjusts.items, {}, struct {
        fn deeper(_: void, a: Adjust, b: Adjust) bool {
            return a.depth > b.depth;
        }
    }.deeper);
    // SVG 2's "resolve text length": the extent of the element's characters
    // is made its `textLength`, the last character moving by the whole
    // difference and the ones before it by their share. An element inside
    // it that has already been adjusted is one character in this, so that
    // what it was made to fit, it keeps; and what follows in the same chunk
    // moves along by the difference, so that the text carries on after it.
    var resolved: std.AutoHashMapUnmanaged(ztree.NodeId, void) = .empty;
    defer resolved.deinit(gpa);
    for (adjusts.items) |a| {
        const l = lists.get(a.node).?;
        const want = l.text_length.?;
        if (!(want > 0)) continue;
        const from = starts.get(a.node).?;
        const to = ends.get(a.node).?;
        // The already-adjusted elements inside this one that are not inside
        // another of them, by the characters they hold.
        var units: std.ArrayList([2]usize) = .empty;
        defer units.deinit(gpa);
        {
            var ri = resolved.keyIterator();
            while (ri.next()) |node| {
                const ns = starts.get(node.*).?;
                const ne = ends.get(node.*).?;
                if (ns < from or ne > to or node.* == a.node) continue;
                try units.append(gpa, .{ ns, ne });
            }
        }
        // Keep only the outermost: one inside another is part of it.
        var outer: std.ArrayList([2]usize) = .empty;
        defer outer.deinit(gpa);
        for (units.items) |u| {
            var inside = false;
            for (units.items) |v| {
                if ((v[0] < u[0] and u[1] <= v[1]) or (v[0] <= u[0] and u[1] < v[1])) inside = true;
            }
            if (!inside) try outer.append(gpa, u);
        }

        var lo: f64 = std.math.inf(f64);
        var hi: f64 = -std.math.inf(f64);
        var first: ?usize = null;
        var last: usize = 0;
        var n_units: usize = 0;
        var g = from;
        while (g < to) : (g += 1) {
            const k = glyph_of[g] orelse continue;
            lo = @min(lo, @min(glyphs[k].x, glyphs[k].x + glyphs[k].advance));
            hi = @max(hi, @max(glyphs[k].x, glyphs[k].x + glyphs[k].advance));
            if (first == null) first = k;
            last = k;
            var in_unit = false;
            for (outer.items) |u| if (g >= u[0] and g < u[1]) {
                in_unit = true;
                if (g == u[0]) n_units += 1;
            };
            if (!in_unit) n_units += 1;
        }
        const k0 = first orelse continue;
        const natural = hi - lo;
        if (!(natural > 0)) continue;
        const delta = want - natural;
        if (l.glyphs_too) {
            const s = want / natural;
            g = from;
            while (g < to) : (g += 1) {
                const k = glyph_of[g] orelse continue;
                glyphs[k].x = lo + (glyphs[k].x - lo) * s;
                glyphs[k].advance *= s;
                glyphs[k].scale *= s;
            }
        } else {
            // With one character there is no gap to put the difference in.
            if (n_units < 2) continue;
            const share = delta / @as(f64, @floatFromInt(n_units - 1));
            var shift: f64 = 0;
            g = from;
            while (g < to) : (g += 1) {
                const k = glyph_of[g] orelse continue;
                glyphs[k].x += shift;
                // Past a character, the next is a share further along --
                // unless it is inside an adjusted element that goes on.
                var goes_on = false;
                for (outer.items) |u| if (g >= u[0] and g + 1 < u[1]) {
                    goes_on = true;
                };
                if (!goes_on) shift += share;
            }
        }
        try resolved.put(gpa, a.node, {});
        // The length now fixes the width, and the letter-spacing inside it is
        // part of that width.
        glyphs[last].trail = 0;
        var j = last + 1;
        while (j < glyphs.len and !glyphs[j].chunk) : (j += 1) glyphs[j].x += delta;
        for (out.runs.items) |*rp| {
            if (rp.count > 0 and rp.first <= last and rp.first + rp.count > k0) rp.whole = false;
        }
    }

    // §10.9: each chunk is moved by its anchor, measured from its first
    // glyph to the end of its last, less the letter-spacing after that.
    // Glyphs on a path are placed by it, and have no part in this.
    var c: usize = 0;
    while (c < glyphs.len) {
        var e = c + 1;
        while (e < glyphs.len and !glyphs[e].chunk) : (e += 1) {}
        var first: ?usize = null;
        var last: usize = c;
        for (c..e) |k| if (!glyphs[k].on_path) {
            if (first == null) first = k;
            last = k;
        };
        if (first) |f| {
            const end = glyphs[last].x + glyphs[last].advance - glyphs[last].trail;
            const width = end - glyphs[f].x;
            const move: f64 = switch (glyphs[f].anchor) {
                .start => 0,
                .middle => -width / 2,
                .end => -width,
            };
            if (move != 0) for (glyphs[c..e]) |*gl| {
                if (!gl.on_path) gl.x += move;
            };
        }
        c = e;
    }

    // What a decoration is drawn across.
    for (out.runs.items) |*rp| {
        if (rp.count == 0) continue;
        const a = glyphs[rp.first];
        const z = glyphs[rp.first + rp.count - 1];
        rp.x0 = a.x;
        rp.x1 = z.x + z.advance;
        rp.baseline = a.y;
    }
    return out;
}

/// Lay a run along a `<textPath>`'s shape, appending a place for each glyph.
///
/// §10.13. Each glyph is placed so that the **middle of its advance** sits on
/// the path at the right distance, turned to the tangent there -- the middle
/// rather than the start, because a glyph turned about its own left edge on a
/// tight curve leans away from the line it is meant to sit on -- and moved off
/// the curve along its normal by any baseline shift.
///
/// A glyph whose midpoint falls off either end of the path is not drawn, which
/// is what the specification says to do and is why a string longer than its
/// path simply stops.
fn placeOnPath(
    gpa: Allocator,
    doc: *const document.Document,
    out: *TextLayout,
    run: shapes.Text,
    on_path: shapes.OnPath,
    font: *z2d.font.Font,
    text_opts: z2d.text.ShowTextOptions,
    text: []const u8,
    bounds: []const usize,
    shift: f64,
    opts: Options,
) Error!void {
    var arc: Arc = .{};
    defer arc.deinit(gpa);
    try measurePath(gpa, doc, on_path.node, &arc, opts);
    const start = switch (on_path.offset) {
        .absolute => |v| v,
        .fraction => |f| f * arc.total(),
    };
    const n = bounds.len - 1;
    var along = start;
    for (0..n) |i| {
        const glyph = text[bounds[i]..bounds[i + 1]];
        const step = try glyphStep(gpa, font, text, bounds, i, n, text_opts);
        // The point that sits on the curve is the middle of the glyph
        // itself -- its own width, not the step to the next, which carries
        // the kerning with its neighbor and the spacing after it -- and the
        // glyph is turned about it. That is resvg's placement, and it keeps a
        // kerned pair from pushing a glyph off its own midpoint.
        const width = try measureText(gpa, font, glyph, text_opts);
        const advance = step + spacingAfter(run, glyph);
        var place: TextLayout.GlyphPlace = .{
            .x = 0,
            .y = 0,
            .advance = advance,
            .trail = run.letter_spacing,
            .start = bounds[i],
            .end = bounds[i + 1],
            .on_path = true,
            .hidden = true,
        };
        if (arc.total() > 0) if (arc.at(along + width / 2)) |spot| {
            // The glyph's origin: back half its width along the tangent, and
            // off the curve by the shift, from the point on it.
            const cos = @cos(spot.angle);
            const sin = @sin(spot.angle);
            place.x = spot.x + cos * (-width / 2) - sin * (-shift);
            place.y = spot.y + sin * (-width / 2) + cos * (-shift);
            place.rotate = spot.angle * 180.0 / std.math.pi;
            place.hidden = false;
        };
        try out.glyphs.append(gpa, place);
        along += advance;
    }
}

/// Build a `<text>` run's glyph outlines into `p`, under `ctm`.
///
/// Everything after this treats the result as an ordinary path, which is the
/// whole point of doing it this way: text is filled, stroked, clipped, masked
/// and pattern-filled by the same code as every other shape, rather than by a
/// second set of routines that would drift from it.
///
/// Where each glyph goes is the business of the whole `<text>`, which is laid
/// out once -- see `TextLayout` -- and this draws the run's part of it.
///
/// The caller's `FontResolver` runs here. A document with text and no resolver
/// is refused -- `error.NoFontSupplied` -- rather than drawn with the text
/// quietly missing.
fn buildText(
    gpa: Allocator,
    p: *z2d.Path,
    run: shapes.Text,
    shape: document.Shape,
    ctm: z2d.Transformation,
    pen: *Pen,
    doc: *const document.Document,
    build_opts: path.Options,
    opts: Options,
) Error!void {
    var own: TextLayouts = .{};
    defer own.deinit(gpa);
    const layout = try (pen.layouts orelse &own).get(gpa, doc, run.owner, opts);
    const place = layout.runFor(run) orelse return;
    pen.run_x0 = place.x0;
    pen.run_x1 = place.x1;
    pen.run_baseline = place.baseline;
    // Only from the render's own layouts, which outlive this call; one made
    // here for the occasion does not.
    pen.run_glyphs = if (place.broken and pen.layouts != null)
        layout.glyphs.items[place.first..][0..place.count]
    else
        &.{};

    const size = shape.font_size orelse 16;
    if (!(size > 0)) return;
    const collapsed = try runText(gpa, run);
    defer gpa.free(collapsed);
    if (collapsed.len == 0) return;
    var font = try faceFor(shape, opts);

    if (place.count == 0) return;

    const glyphs = layout.glyphs.items[place.first..][0..place.count];
    if (place.whole) {
        // §10.4: a `<text>`'s `y` is the **baseline**, so z2d is asked to
        // put its origin there. Left to its default it places a run by the
        // top of the ascender, which puts every line most of a font-size down
        // the page, and that looks like a plausible picture and is the wrong
        // one.
        var shaped = z2d.text.shape(gpa, &font, collapsed, glyphs[0].x, glyphs[0].y, .{
            .mode = .path_only,
            .size = size,
            .transformation = ctm,
            .glyph_orientation = .baseline,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Every other way this fails is the font or the string being
            // something the shaper cannot read.
            else => return error.BadFont,
        };
        defer shaped.deinit(gpa);
        const all = shaped.path();
        // A run of text is as many nodes as its glyphs need, and a document
        // can always write more text. Without this the budget would be the
        // one thing text did not answer to.
        try withinBudget(p, all.nodes.items.len, build_opts);
        try document.checkInRange(all.nodes.items);
        try p.nodes.appendSlice(gpa, all.nodes.items);
        return;
    }
    for (glyphs) |g| {
        if (g.hidden) continue;
        // Each glyph is turned about its own origin, which is where it sits
        // on the baseline rather than the corner of its ink, and stretched
        // along the line from there.
        var placement = ctm.translate(g.x, g.y);
        if (g.rotate != 0) placement = placement.rotate(g.rotate * std.math.pi / 180.0);
        if (g.scale != 1) placement = placement.scale(g.scale, 1);
        var shaped = z2d.text.shape(gpa, &font, collapsed[g.start..g.end], 0, 0, .{
            .mode = .path_only,
            .size = size,
            .transformation = placement,
            .glyph_orientation = .baseline,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadFont,
        };
        defer shaped.deinit(gpa);
        const one = shaped.path();
        try withinBudget(p, one.nodes.items.len, build_opts);
        try document.checkInRange(one.nodes.items);
        try p.nodes.appendSlice(gpa, one.nodes.items);
    }
}

/// Refuse when adding `adding` nodes would put `p` past what `opts` allows.
///
/// The same ceiling `shapes.build` keeps, and for the same reason: the budget
/// exists so that a document cannot ask for unbounded work, and a builder that
/// does not consult it is a hole in that.
fn withinBudget(p: *const z2d.Path, adding: usize, opts: path.Options) Error!void {
    const ceiling = std.math.add(usize, p.nodes.items.len, opts.max_nodes) catch
        std.math.maxInt(usize);
    const after = std.math.add(usize, p.nodes.items.len, adding) catch
        std.math.maxInt(usize);
    if (after > ceiling) return error.PathTooComplex;
}

/// The shape a `<textPath>` names, flattened and measured.
///
/// Built in the *user* space of the referencing element rather than in device
/// space: the distances §10.13 talks about are user units, and the whole run
/// is put through `ctm` afterwards like any other geometry.
fn measurePath(
    gpa: Allocator,
    doc: *const document.Document,
    node: ztree.NodeId,
    out: *Arc,
    opts: Options,
) Error!void {
    // The element's *own* geometry, not its children's: a `<path>` has no
    // children, so walking its subtree would find nothing at all.
    const geometry = (try doc.geometryOf(node)) orelse return error.BadTextPath;
    // Text is not a shape to lay text along, and following it would be a
    // recursion with no bottom.
    if (geometry == .text) return error.BadTextPath;

    var built: z2d.Path = .empty;
    defer built.deinit(gpa);
    try document.buildShape(&built, gpa, geometry, try doc.transformOf(node), .{
        .max_nodes = opts.limits.max_path_nodes,
        // Left open: a closed subpath would add a segment back to the start
        // that the document did not draw, and text would run along it.
        .close_subpaths = false,
    });
    try flatten(gpa, built.nodes.items, out);
}

/// Where each character of `utf8` begins, and where the last one ends.
fn splitCodepoints(
    gpa: Allocator,
    utf8: []const u8,
    out: *std.ArrayListUnmanaged(usize),
) Error!void {
    var i: usize = 0;
    while (i < utf8.len) {
        try out.append(gpa, i);
        // Each character whole and well formed, or none: a sequence the
        // text ends part way through, or one whose continuation bytes are
        // not, is refused as z2d's shaper refuses it. Letting one through
        // hands the decoders a slice whose length disagrees with its first
        // byte, and they assert rather than answer.
        const len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch return error.BadFont;
        if (len > utf8.len - i) return error.BadFont;
        _ = std.unicode.utf8Decode(utf8[i..][0..len]) catch return error.BadFont;
        i += len;
    }
    try out.append(gpa, utf8.len);
}

/// How far a run's `baseline-shift` raises it, in user units: its lengths,
/// and its `super`s and `sub`s at the offsets the run's own font gives, as
/// resvg reads them.
///
/// A baseline other than the alphabetic one is part of the same shift: the
/// glyphs move so that the baseline named sits where the alphabetic one
/// would, by resvg's table of distances from the font's ascent, descent and
/// x-height.
fn baselineShift(run: shapes.Text, font: *const z2d.font.Font, size: f64) f64 {
    if (run.supers == 0 and run.subs == 0 and run.baseline == .alphabetic) return run.baseline_shift;
    const m = metricsOf(font, size);
    const aligned: f64 = switch (run.baseline) {
        .alphabetic => 0,
        .before_edge => m.ascent,
        .after_edge => m.descent,
        .middle => m.x_height / 2,
        .central => m.ascent - (m.ascent - m.descent) / 2,
        .hanging => 0.8 * m.ascent,
        .mathematical => 0.5 * m.ascent,
    };
    return run.baseline_shift - aligned +
        @as(f64, @floatFromInt(run.supers)) * m.superscript -
        @as(f64, @floatFromInt(run.subs)) * m.subscript;
}

/// What `letter-spacing` and `word-spacing` add after one character of a
/// run: the first after every character, the second after each word
/// separator -- CSS Text 3's list, the space and no-break space among them,
/// which is resvg's too.
fn spacingAfter(run: shapes.Text, glyph: []const u8) f64 {
    var gap = run.letter_spacing;
    if (run.word_spacing != 0) {
        const c = std.unicode.utf8Decode(glyph) catch return gap;
        switch (c) {
            0x20, 0xA0, 0x1361, 0x10100, 0x10101, 0x1039F, 0x1091F => gap += run.word_spacing,
            else => {},
        }
    }
    return gap;
}

/// How far `utf8` advances in `font`: z2d's measurement, with running out of
/// memory reported as that. Everything else it can say is the font or the
/// string being something it cannot read.
fn measureText(gpa: Allocator, font: *z2d.font.Font, utf8: []const u8, opts: z2d.text.ShowTextOptions) Error!f64 {
    var shaped = z2d.text.shape(gpa, font, utf8, 0, 0, .{
        .mode = .extents_only,
        .size = opts.size,
        .transformation = opts.transformation,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadFont,
    };
    defer shaped.deinit(gpa);
    return shaped.extents().advance;
}

/// The step from one glyph's origin to the next, kerning included.
///
/// A glyph's advance and its kerning pair with what follows, which z2d exposes
/// neither of on its own: measuring the two characters together and taking
/// away the second's own width leaves exactly the step. Without it the kerning
/// would be lost the moment glyphs were placed by hand, and text without
/// kerning still looks like text.
fn glyphStep(
    gpa: Allocator,
    font: *z2d.font.Font,
    utf8: []const u8,
    bounds: []const usize,
    i: usize,
    count: usize,
    opts: z2d.text.ShowTextOptions,
) Error!f64 {
    if (i + 1 < count) {
        const both = utf8[bounds[i]..bounds[i + 2]];
        const next = utf8[bounds[i + 1]..bounds[i + 2]];
        const whole = try measureText(gpa, font, both, opts);
        const tail = try measureText(gpa, font, next, opts);
        return whole - tail;
    }
    const here = utf8[bounds[i]..bounds[i + 1]];
    return measureText(gpa, font, here, opts);
}

/// A path flattened to a polyline, with how far along each vertex sits.
///
/// §10.13 places a glyph at a *distance* along a shape, which a Bezier does
/// not answer directly: there is no closed form for the arc length of a cubic.
/// Flattening it to short straight pieces and adding them up is what every
/// renderer does instead, and the error is bounded by how short the pieces
/// are.
const Arc = struct {
    xs: std.ArrayListUnmanaged(f64) = .empty,
    ys: std.ArrayListUnmanaged(f64) = .empty,
    /// Cumulative length at each vertex, so `at` can binary-search it.
    lengths: std.ArrayListUnmanaged(f64) = .empty,

    /// How finely a curve is chopped. Sixteen pieces per cubic is well past
    /// what a glyph's placement can show at any size this draws at.
    const per_curve = 256;

    fn deinit(self: *Arc, gpa: Allocator) void {
        self.xs.deinit(gpa);
        self.ys.deinit(gpa);
        self.lengths.deinit(gpa);
    }

    fn total(self: Arc) f64 {
        return if (self.lengths.items.len == 0) 0 else self.lengths.items[self.lengths.items.len - 1];
    }

    fn add(self: *Arc, gpa: Allocator, x: f64, y: f64) Error!void {
        if (self.xs.items.len == 0) {
            try self.xs.append(gpa, x);
            try self.ys.append(gpa, y);
            try self.lengths.append(gpa, 0);
            return;
        }
        const last = self.xs.items.len - 1;
        const dx = x - self.xs.items[last];
        const dy = y - self.ys.items[last];
        const step = @sqrt(dx * dx + dy * dy);
        // A repeated point adds nothing and would make a zero-length segment
        // with no direction to take a tangent from.
        if (!(step > 0)) return;
        try self.xs.append(gpa, x);
        try self.ys.append(gpa, y);
        try self.lengths.append(gpa, self.lengths.items[last] + step);
    }

    /// The point at `distance` along, and the direction the path is going
    /// there. Null when the distance falls off either end, which §10.13 says
    /// is a glyph that is not rendered.
    fn at(self: Arc, distance: f64) ?struct { x: f64, y: f64, angle: f64 } {
        if (self.xs.items.len < 2) return null;
        if (distance < 0 or distance > self.total()) return null;

        // The first vertex at or past the distance.
        var lo: usize = 1;
        var hi: usize = self.lengths.items.len - 1;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.lengths.items[mid] < distance) lo = mid + 1 else hi = mid;
        }
        const i = lo;
        const span = self.lengths.items[i] - self.lengths.items[i - 1];
        const t = if (span > 0) (distance - self.lengths.items[i - 1]) / span else 0;
        const x0 = self.xs.items[i - 1];
        const y0 = self.ys.items[i - 1];
        const x1 = self.xs.items[i];
        const y1 = self.ys.items[i];
        return .{
            .x = x0 + (x1 - x0) * t,
            .y = y0 + (y1 - y0) * t,
            .angle = std.math.atan2(y1 - y0, x1 - x0),
        };
    }
};

/// Flatten a built path into an `Arc`.
fn flatten(gpa: Allocator, nodes: []const PathNode, out: *Arc) Error!void {
    var cx: f64 = 0;
    var cy: f64 = 0;
    var start_x: f64 = 0;
    var start_y: f64 = 0;
    for (nodes) |node| switch (node) {
        .move_to => |n| {
            // §10.13 lays text along *the* path; a second subpath would need
            // a rule for where one ends and the next begins that the
            // specification does not give, so the first is what is followed.
            if (out.xs.items.len != 0) return;
            cx = n.point.x;
            cy = n.point.y;
            start_x = cx;
            start_y = cy;
            try out.add(gpa, cx, cy);
        },
        .line_to => |n| {
            cx = n.point.x;
            cy = n.point.y;
            try out.add(gpa, cx, cy);
        },
        .curve_to => |n| {
            var step: usize = 1;
            while (step <= Arc.per_curve) : (step += 1) {
                const t = @as(f64, @floatFromInt(step)) / @as(f64, @floatFromInt(Arc.per_curve));
                const u = 1 - t;
                // de Casteljau, written out: the cubic at `t`.
                const bx = u * u * u * cx + 3 * u * u * t * n.p1.x +
                    3 * u * t * t * n.p2.x + t * t * t * n.p3.x;
                const by = u * u * u * cy + 3 * u * u * t * n.p1.y +
                    3 * u * t * t * n.p2.y + t * t * t * n.p3.y;
                try out.add(gpa, bx, by);
            }
            cx = n.p3.x;
            cy = n.p3.y;
        },
        .close_path => {
            cx = start_x;
            cy = start_y;
            try out.add(gpa, cx, cy);
        },
    };
}

/// The face a shape's text is drawn in.
/// A face's measurements at one size, in user units, positive upward from the
/// baseline: what decorations and shifted text are placed by.
const TextMetrics = struct {
    ascent: f64,
    /// Negative: how far the face reaches below the baseline.
    descent: f64,
    /// The top of the underline stroke; negative, below the baseline.
    underline_position: f64,
    underline_thickness: f64,
    /// The top of the strikeout stroke.
    strikeout_position: f64,
    strikeout_thickness: f64,
    /// How far `baseline-shift: sub` drops text and `super` raises it.
    subscript: f64,
    superscript: f64,
    x_height: f64,
};

/// `textMetrics` for a loaded face.
fn metricsOf(font: *const z2d.font.Font, size: f64) TextMetrics {
    const reach = hheaReach(font);
    return textMetrics(font.metrics(), font.meta.units_per_em, reach.ascender, reach.descender, size);
}

/// How far a face says it reaches above and below the baseline, in font
/// units, as its `hhea` table records it.
///
/// Read here rather than taken from z2d, which prefers the `OS/2` table's
/// typographic ascender and descender when a face has one. Those are a
/// different pair of numbers in most faces, and `hhea` is the pair resvg
/// places baselines and decorations by, so it is the pair that keeps
/// `dominant-baseline` and `text-decoration` where the oracle draws them.
/// A face too short to hold the two numbers falls back to z2d's.
fn hheaReach(font: *const z2d.font.Font) struct { ascender: i16, descender: i16 } {
    const bytes = font.file.buffer;
    const at: usize = @as(usize, font.dir.hhea) + 4;
    if (font.dir.hhea == 0 or at > bytes.len or bytes.len - at < 4) return .{
        .ascender = font.meta.vertical_metrics.ascender,
        .descender = font.meta.vertical_metrics.descender,
    };
    return .{
        .ascender = std.mem.readInt(i16, bytes[at..][0..2], .big),
        .descender = std.mem.readInt(i16, bytes[at + 2 ..][0..2], .big),
    };
}

/// A face's metrics scaled to `size`, with a default for each one the face
/// does not record -- `OS/2` and `post` are optional tables, and plenty of
/// fonts leave one out.
///
/// The defaults are resvg's where resvg has a sensible one: an underline
/// a ninth of an em below the baseline and a twelfth thick, an x-height of
/// 0.45 of the face's full height, a strikeout at half the x-height. Not for
/// the sub- and superscript offsets, where resvg's fallback comes to five and
/// two and a half ems; these are a fifth and two fifths of one, which is what
/// faces that do record them tend to say.
fn textMetrics(m: z2d.font.Font.Metrics, units_per_em: u16, ascender: i16, descender: i16, size: f64) TextMetrics {
    const upem: f64 = @floatFromInt(@max(units_per_em, 1));
    const scale = size / upem;
    const units = struct {
        fn of(v: ?i16, default: f64) f64 {
            return if (v) |n| @floatFromInt(n) else default;
        }
    }.of;
    const ascent: f64 = @floatFromInt(ascender);
    const descent: f64 = @floatFromInt(descender);
    const x_height = units(m.x_height, 0.45 * (ascent - descent));
    const thickness = units(m.underline_thickness, upem / 12);
    return .{
        .ascent = ascent * scale,
        .descent = descent * scale,
        .underline_position = units(m.underline_position, -upem / 9) * scale,
        .underline_thickness = thickness * scale,
        .strikeout_position = units(m.strikeout_position, x_height / 2) * scale,
        .strikeout_thickness = units(m.strikeout_size, thickness) * scale,
        .subscript = units(m.subscript_y_offset, upem / 5) * scale,
        .superscript = units(m.superscript_y_offset, upem * 2 / 5) * scale,
        .x_height = x_height * scale,
    };
}

fn faceFor(shape: document.Shape, opts: Options) Error!z2d.font.Font {
    const resolver = opts.fonts orelse return error.NoFontSupplied;
    const bytes = resolver.faceFor(shape) orelse return error.NoFontSupplied;
    // The first face of a collection, which is the only one a resolver
    // handing back bytes has any way to mean.
    const file = z2d.font.File.loadBuffer(bytes) catch return error.BadFont;
    return file.loadFontIndex(0) catch error.BadFont;
}

/// XML whitespace collapsed the way SVG's default `xml:space` asks.
///
/// Every tab, newline and carriage return becomes a space, runs of spaces
/// become one, and the leading and trailing ones go. That is what makes text
/// indented across several lines in the source draw as one line here, which is
/// how documents are actually written -- and getting it wrong shows up as the
/// text being in the wrong place rather than as anything that looks like a
/// whitespace bug.
///
/// `xml:space="preserve"` asks for the other treatment: see `runText`.
///
/// The edges are the whole `<text>`'s business rather than the run's, so
/// `lead` and `trail` say whether this run begins and ends with a space --
/// `shapes.Text.lead_space` says how the walk decides.
/// A run's characters as they are drawn: collapsed, or under
/// `xml:space="preserve"` every space kept and each newline and tab turned
/// into one more, which is §10.15's treatment.
fn runText(gpa: Allocator, run: shapes.Text) Error![]u8 {
    if (!run.preserve_space) return collapseWhitespace(gpa, run.utf8, run.lead_space, run.trail_space);
    const out = try gpa.dupe(u8, run.utf8);
    for (out) |*c| switch (c.*) {
        '\t', '\r', '\n' => c.* = ' ',
        else => {},
    };
    return out;
}

fn collapseWhitespace(gpa: Allocator, raw: []const u8, lead: bool, trail: bool) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    if (lead) try out.append(gpa, ' ');
    var pending_space = false;
    var any = false;
    for (raw) |c| {
        switch (c) {
            ' ', '\t', '\r', '\n' => {
                if (any) pending_space = true;
            },
            else => {
                if (pending_space) try out.append(gpa, ' ');
                pending_space = false;
                any = true;
                try out.append(gpa, c);
            },
        }
    }
    if (trail and any) try out.append(gpa, ' ');
    return out.toOwnedSlice(gpa);
}

/// The overlap of two boxes, or null when they do not meet.
fn intersect(a: Box, b: Box) ?Box {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.width, b.x + b.width);
    const y1 = @min(a.y + a.height, b.y + b.height);
    if (!(x1 > x0) or !(y1 > y0)) return null;
    return .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
}

/// An opacity as the byte an alpha mask wants.
fn alphaByte(opacity: f64) u8 {
    return @intFromFloat(@round(std.math.clamp(opacity, 0.0, 1.0) * 255.0));
}

/// Turn a resolved paint into something z2d can draw with.
///
/// A color is a pattern on its own. A reference has to be found, read, and
/// placed: a gradient's numbers are in a space of their own, and the matrix
/// that says where that space is depends on the shape being painted.
/// Where a shape's paint server is laid out: its own box and space, or, for
/// a paint that came from `context-fill` or `context-stroke`, those of the
/// element it came from, as SVG 2 has it and resvg draws it.
fn paintSpace(shape: document.Shape, origin: ?document.PaintOrigin, ctm: z2d.Transformation, pass: Pass) struct { subject: Subject, ctm: z2d.Transformation } {
    const o = origin orelse return .{ .subject = .{ .shape = shape }, .ctm = ctm };
    return .{
        .subject = switch (o.subject) {
            .node => |n| .{ .container = n },
            .shape => |s| .{ .shape = s.* },
        },
        .ctm = pass.base.mul(o.transform),
    };
}

fn makeSource(
    gpa: Allocator,
    doc: *const document.Document,
    paint: Paint,
    ctm: z2d.Transformation,
    subject: Subject,
    opts: Options,
) Error!Source {
    const ref = switch (paint) {
        .pixel => |p| return .{ .pixel = p },
        .reference => |r| r,
    };

    const node = doc.ids.get(ref.id) orelse return error.UnknownReference;

    // A `<pattern>` is a paint server too, and the only one that is not a z2d
    // pattern: it is drawn rather than sampled. `paintTiled` does that; this
    // only resolves it.
    if (try pattern.read(doc.tree, &doc.ids, node, doc.viewport())) |spec| {
        // §13.3 makes a pattern with no tile, or with nothing in it, paint
        // nothing at all -- which is what resvg draws, and is not an error.
        if (!spec.isDrawable()) return .nothing;
        return .{ .tiled = .{ .spec = spec, .alpha = ref.alpha } };
    }

    const spec = (try gradient.read(
        doc.tree,
        &doc.ids,
        &doc.stylesheet,
        doc.variables,
        node,
        doc.viewport(),
        // A stop's `currentColor` is its own, through the gradient's
        // ancestors; this is only what it is where none of them names one.
        callerColor(opts),
        doc.preferred_scheme,
    )) orelse return error.UnsupportedPaintServer;

    // A gradient with no stops paints nothing, which is what resvg draws and
    // is not an error: the gradient exists, it just has no colors in it.
    if (spec.stop_count == 0) return .nothing;

    // Where the gradient's own space sits: the shape's transform, then the
    // units mapping, then `gradientTransform` inside that.
    var placement = ctm;
    if (spec.units == .object_bounding_box) {
        var measure: Measure = .{ .subject = subject };
        const box = try measure.get(gpa, doc, opts);
        // A shape with no extent in one direction has no box to be fractions
        // of, and §7.11 says such a gradient is not rendered.
        if (!(box.width > 0) or !(box.height > 0)) return .nothing;
        placement = placement.mul(.{
            .ax = box.width,
            .by = 0,
            .cx = 0,
            .dy = box.height,
            .tx = box.x,
            .ty = box.y,
        });
    }
    placement = placement.mul(spec.transform);
    if (!transform.isFinite(placement)) return error.NonFiniteTransform;

    var g: z2d.Gradient = .init(.{
        .type = switch (spec.kind) {
            .linear => |l| .{ .linear = .{ .x0 = l.x1, .y0 = l.y1, .x1 = l.x2, .y1 = l.y2 } },
            // SVG's focal point is z2d's inner circle, with a radius of zero:
            // the two-circle form is exactly what §13.2.3 describes, so the
            // focus needs no special case.
            .radial => |r| .{ .radial = .{
                .inner_x = r.fx orelse r.cx,
                .inner_y = r.fy orelse r.cy,
                .inner_radius = 0,
                .outer_x = r.cx,
                .outer_y = r.cy,
                .outer_radius = r.r,
            } },
        },
        // `.linear_rgb` is the one that gives SVG's sRGB interpolation, and
        // the name is the opposite of what it sounds like.
        //
        // z2d's `LinearRGB` is the space an 8-bit pixel's bytes are already
        // in, so interpolating in it blends the encoded values -- which is
        // what SVG's `color-interpolation: sRGB` asks for. Its `SRGB` applies
        // a gamma transform on top, so `.srgb` blends *decoded* values and
        // comes out dark. Measured: the midpoint of red to blue is 126,0,129
        // under `.linear_rgb` and 54,0,57 under `.srgb`, and resvg draws
        // 127,0,128.
        //
        // The same inversion decides the stops below, which is why they go in
        // as `.rgba` rather than `.srgba`.
        .method = .linear_rgb,
        // §13.2.2's `spreadMethod`, whose three values are z2d's three extend
        // modes under the same meanings.
        .extend = spec.spread,
        // Stops are interpolated as they are, not multiplied by their alpha
        // first. SVG says only "linear interpolation per channel", and every
        // SVG renderer reads that straight: Chromium, Gecko and WebKit each
        // interpolate an SVG gradient's stops straight and keep premultiplied
        // for CSS gradients alone, the SVG working group left it that way in
        // 2016 (w3c/svgwg#180), and resvg agrees. The two differ only where a
        // stop is translucent -- there a translucent stop's color reaches
        // across towards the opaque one, where premultiplied it would not.
        .alpha = .straight,
    });
    errdefer g.deinit(gpa);

    for (spec.slice()) |stop| {
        const a = stop.value.alpha * ref.alpha;
        // `.rgba`, for the reason above: it is the space the bytes are
        // already in, so this hands z2d the color the document wrote.
        // `.srgba` would decode them and paint mediumseagreen as 11,117,43.
        try g.addStop(gpa, @floatCast(stop.offset), .{ .rgba = .{
            @as(f32, @floatFromInt(stop.value.r)) / 255.0,
            @as(f32, @floatFromInt(stop.value.g)) / 255.0,
            @as(f32, @floatFromInt(stop.value.b)) / 255.0,
            @floatCast(a),
        } });
    }
    g.setTransformation(placement) catch |err| switch (err) {
        // A placement that collapses the plane has nothing to sample through.
        // Returning is not an error, so the `errdefer` above does not free
        // the stops; this has to.
        error.InvalidMatrix => {
            g.deinit(gpa);
            return .nothing;
        },
        else => |e| return e,
    };
    return .{ .gradient = g };
}

/// What `currentColor` is on an element: its `color`, or one that was waiting
/// on the caller's color resolved against it -- or null, when neither is and
/// the caller's pixel itself is what is painted.
fn currentOf(named: ?color.Color, waiting: ?color.Deferred, scheme: color.Scheme, opts: Options) ?color.Color {
    if (named) |c| return c;
    const d = waiting orelse return null;
    return d.resolve(callerColor(opts), scheme);
}

/// The caller's own fill as a color, for a `stop-color="currentColor"` in a
/// document that names no `color` of its own.
fn callerColor(opts: Options) color.Color {
    const straight = z2d.pixel.RGBA.fromPixel(opts.fill).demultiply();
    return .{
        .r = straight.r,
        .g = straight.g,
        .b = straight.b,
        .alpha = @as(f64, @floatFromInt(straight.a)) / 255.0,
    };
}

/// A shape's bounding box in its **own** user space -- before its transform,
/// which is what §7.11 means by the object bounding box.
///
/// It costs a third build of the same geometry, and there is no way round
/// that: the fill's path is already in device space and the stroke's is too,
/// and the bounding box of a rotated shape is not the rotation of its bounding
/// box. Only a gradient in `objectBoundingBox` units asks for one.
fn boundingBox(
    gpa: Allocator,
    doc: *const document.Document,
    shape: document.Shape,
    opts: Options,
) Error!Box {
    var p: z2d.Path = .empty;
    defer p.deinit(gpa);
    try buildGeometry(gpa, &p, shape, .identity, .{
        .max_nodes = opts.limits.max_path_nodes,
    }, doc, null, opts);
    return pathBox(p.nodes.items);
}

/// A container's bounding box, in the container's own user space.
///
/// The union of the boxes of everything inside it, each under its own
/// transform relative to the container -- which is what walking the subtree
/// from the identity yields, since the walk composes every `transform` it
/// meets on top of the matrix it started with and the container's own is not
/// among them.
///
/// It costs a walk and a rebuild of every path under the container, so it is
/// asked for only when a `clipPathUnits` or a `maskUnits` actually says
/// `objectBoundingBox`, and asked for once per element however many of them
/// say it.
fn contentBox(
    gpa: Allocator,
    doc: *const document.Document,
    node: ztree.NodeId,
    opts: Options,
) Error!Box {
    return contentExtent(gpa, doc, node, false, opts);
}

/// `contentBox`, optionally grown by what each shape's stroke reaches.
///
/// §7.11's bounding box is the fill geometry alone, which is what a gradient
/// and a clip in `objectBoundingBox` units want. A `<pattern>` asking whether
/// its contents stay inside their tile wants the opposite: a stroke that
/// crosses the tile edge has to be cut like anything else, so it has to be
/// measured like anything else.
fn contentExtent(
    gpa: Allocator,
    doc: *const document.Document,
    node: ztree.NodeId,
    with_stroke: bool,
    opts: Options,
) Error!Box {
    var it = doc.subtree(node, .identity);
    return (try extentOf(gpa, doc, &it, with_stroke, opts)) orelse
        .{ .x = 0, .y = 0, .width = 0, .height = 0 };
}

/// The most `m` stretches a length in any direction: the larger singular
/// value of its linear part.
fn maxStretch(m: z2d.Transformation) f64 {
    // The singular values of [a c; b d] are the square roots of the
    // eigenvalues of its Gram matrix, whose trace and determinant these are.
    const sum = m.ax * m.ax + m.by * m.by + m.cx * m.cx + m.dy * m.dy;
    const det = m.ax * m.dy - m.by * m.cx;
    const disc = @max(0, sum * sum - 4 * det * det);
    const largest = @sqrt(@max(0, (sum + @sqrt(disc)) / 2));
    return if (math.isFinite(largest)) largest else 1;
}

test maxStretch {
    try testing.expectApproxEqAbs(@as(f64, 1), maxStretch(.identity), 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 3), maxStretch(.{ .ax = 2, .by = 0, .cx = 0, .dy = 3, .tx = 5, .ty = 5 }), 1e-12);
    // A rotation stretches nothing.
    const r = std.math.sqrt1_2;
    try testing.expectApproxEqAbs(@as(f64, 1), maxStretch(.{ .ax = r, .by = r, .cx = -r, .dy = r, .tx = 0, .ty = 0 }), 1e-12);
}

/// The union of the boxes of everything a walk yields, each under the matrix
/// it carries, or null when it yields nothing with any extent.
fn extentOf(
    gpa: Allocator,
    doc: *const document.Document,
    it: *document.PathIterator,
    with_stroke: bool,
    opts: Options,
) Error!?Box {
    var min_x: f64 = std.math.inf(f64);
    var min_y: f64 = std.math.inf(f64);
    var max_x: f64 = -std.math.inf(f64);
    var max_y: f64 = -std.math.inf(f64);

    var texts: TextLayouts = .{};
    defer texts.deinit(gpa);
    var measure_pen: Pen = .{ .layouts = &texts };
    while (try it.next()) |item| {
        const shape = switch (item) {
            .shape => |sh| sh,
            // A picture's box is its rectangle, under its transform. There is
            // no stroke to grow it by.
            .image => |im| {
                const box = mappedBounds(im.transform, try measureImage(gpa, doc, im, opts));
                min_x = @min(min_x, box.x);
                min_y = @min(min_y, box.y);
                max_x = @max(max_x, box.x + box.width);
                max_y = @max(max_y, box.y + box.height);
                continue;
            },
            // A group inside contributes its shapes, which the walk yields in
            // their own right; the group itself has no geometry to measure.
            else => continue,
        };
        var p: z2d.Path = .empty;
        defer p.deinit(gpa);
        try buildGeometry(gpa, &p, shape, shape.transform, .{
            .max_nodes = opts.limits.max_path_nodes,
        }, doc, &measure_pen, opts);
        if (p.nodes.items.len == 0) continue;
        var box = pathBox(p.nodes.items);
        if (with_stroke) {
            if (try resolveStroke(shape, opts)) |pen| {
                // Half the pen on each side, and the miter limit on top: a
                // join can reach further than the pen alone, and over-reaching
                // here only costs a clip that turns out to have been
                // unnecessary.
                //
                // The pen is in the shape's own user space, and the box is in
                // the walk's, so it is scaled by as much as the shape's matrix
                // stretches anything; and never by less than the half-diagonal
                // a square cap reaches.
                const reach = @abs(pen.width) * 0.5 * @max(math.sqrt2, pen.miter_limit) *
                    maxStretch(shape.transform);
                box = .{
                    .x = box.x - reach,
                    .y = box.y - reach,
                    .width = box.width + 2 * reach,
                    .height = box.height + 2 * reach,
                };
            }
        }
        min_x = @min(min_x, box.x);
        min_y = @min(min_y, box.y);
        max_x = @max(max_x, box.x + box.width);
        max_y = @max(max_y, box.y + box.height);
    }
    if (!std.math.isFinite(min_x) or !std.math.isFinite(min_y)) return null;
    return .{ .x = min_x, .y = min_y, .width = max_x - min_x, .height = max_y - min_y };
}

/// One node of a built path. z2d does not re-export the type from its root,
/// so it is named through the field that holds them.
const PathNode = std.meta.Elem(@FieldType(z2d.Path, "nodes").Slice);

/// The axis-aligned extent of a built path.
fn pathBox(nodes: []const PathNode) Box {
    var min_x: f64 = std.math.inf(f64);
    var min_y: f64 = std.math.inf(f64);
    var max_x: f64 = -std.math.inf(f64);
    var max_y: f64 = -std.math.inf(f64);
    const see = struct {
        fn f(pt: anytype, lo_x: *f64, lo_y: *f64, hi_x: *f64, hi_y: *f64) void {
            lo_x.* = @min(lo_x.*, pt.x);
            lo_y.* = @min(lo_y.*, pt.y);
            hi_x.* = @max(hi_x.*, pt.x);
            hi_y.* = @max(hi_y.*, pt.y);
        }
    }.f;
    for (nodes) |node| switch (node) {
        .move_to => |n| see(n.point, &min_x, &min_y, &max_x, &max_y),
        .line_to => |n| see(n.point, &min_x, &min_y, &max_x, &max_y),
        // The control points, not the curve. A hull is larger than the curve
        // it bounds, so a gradient over a curved shape can start a little
        // outside it -- the specification wants the tight box, and getting it
        // means solving each cubic for its extrema. Worth doing when a fixture
        // shows the difference; the hull is what most renderers used for
        // years.
        .curve_to => |n| {
            see(n.p1, &min_x, &min_y, &max_x, &max_y);
            see(n.p2, &min_x, &min_y, &max_x, &max_y);
            see(n.p3, &min_x, &min_y, &max_x, &max_y);
        },
        .close_path => {},
    };
    if (!std.math.isFinite(min_x) or !std.math.isFinite(min_y)) {
        return .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    }
    return .{ .x = min_x, .y = min_y, .width = max_x - min_x, .height = max_y - min_y };
}

/// The most dashes a `stroke-dasharray` may name.
///
/// The list is read into the caller's frame rather than allocated, so it needs
/// a ceiling; and a dash pattern with more than this many phases in it is a
/// pattern nobody can see. A longer list is refused rather than truncated,
/// because truncating one would change where every dash after it falls.
pub const max_dashes = 64;

/// Everything `z2d.painter.stroke` needs, resolved from a shape.
///
/// The dash lengths are held as an array and a count rather than as a slice,
/// and `dashes()` makes the slice from whichever copy you are holding. A
/// `dashes: []const f64` field pointing into a `storage` field beside it would
/// be a slice into *this* struct -- and this struct is returned by value, so
/// every copy's slice would point at the dead frame of the function that built
/// it. It would read the right numbers for a while, too.
const Stroke = struct {
    paint: Paint,
    width: f64,
    cap: z2d.options.CapMode,
    join: z2d.options.JoinMode,
    miter_limit: f64,
    dash_offset: f64,
    dash_count: usize = 0,
    dash_storage: [max_dashes]f64 = undefined,

    fn dashes(self: *const Stroke) []const f64 {
        return self.dash_storage[0..self.dash_count];
    }

    /// Rescales the pen for stroking in device space. See `uniformScale`.
    fn scaleBy(self: *Stroke, s: f64) void {
        self.width *= s;
        self.dash_offset *= s;
        for (self.dash_storage[0..self.dash_count]) |*d| d.* *= s;
    }
};

/// The scale factor of `t` if it is a similarity, and null otherwise.
///
/// A similarity -- a uniform scale, with any rotation and translation -- maps
/// a circle to a circle, so a round pen of radius `r` under it is exactly a
/// round pen of radius `r * s`. That makes two ways of stroking *equivalent*
/// rather than merely close, and the choice between them matters for a reason
/// that has nothing to do with geometry:
///
/// z2d reverts `line_cap_mode`, `line_join_mode` and `miter_limit` to their
/// defaults for a thin line, to keep it from showing artifacts. That guard
/// used to be decided by the *user-space* width, which meant a
/// `stroke-width="1"` -- the initial value, so much the commonest one --
/// silently lost its round caps however large the picture was drawn. Strokings
/// in device space, with the pen scaled here, was how this library got them
/// back, and a thin stroke under a genuinely warped transform lost them
/// anyway, because there this has to hand z2d the matrix and let it shape an
/// elliptical pen.
///
/// The z2d this builds against decides that guard by the device width now, so
/// both branches are right and the warped case is no longer the exception it
/// was. What remains here is the equivalence itself, which costs nothing and
/// keeps the similarity case exact rather than leaving it to a pen z2d derives
/// from a matrix.
///
/// The columns of the linear part have to be the same length and at right
/// angles, which is the definition, tested proportionally so that it holds for
/// a matrix scaled by a millionth as well as by a million.
fn uniformScale(t: z2d.Transformation) ?f64 {
    const len_x = @sqrt(t.ax * t.ax + t.cx * t.cx);
    const len_y = @sqrt(t.by * t.by + t.dy * t.dy);
    if (!(len_x > 0) or !(len_y > 0)) return null;

    const tolerance = 1e-9;
    if (@abs(len_x - len_y) > tolerance * @max(len_x, len_y)) return null;
    const dot = t.ax * t.by + t.cx * t.dy;
    if (@abs(dot) > tolerance * len_x * len_y) return null;
    return len_x;
}

/// How to stroke one shape, or null when it is not stroked.
///
/// SVG's initial `stroke` is `none`, so a shape whose document says nothing
/// about stroking is not stroked. That is the opposite of `fill`, where saying
/// nothing means the caller's color -- and deliberately so: an icon with no
/// `fill` is the normal case, while a shape stroked without asking would put
/// lines in a picture the document does not have.
fn resolveStroke(shape: document.Shape, opts: Options) Error!?Stroke {
    const paint = shape.stroke orelse return null;

    // §11.4: a width of zero, or less, disables the stroke.
    const width = shape.stroke_width orelse opts.stroke_width;
    if (!(width > 0)) return null;

    const alpha = (shape.stroke_opacity orelse 1.0) * shape.opacity;
    const named: ?color.Color = switch (paint) {
        .none, .context_fill, .context_stroke => return null,
        .color => |c| c,
        .current => currentOf(shape.current_color, shape.current_deferred, shape.color_scheme, opts),
        .deferred => |d| d.resolve(currentOf(shape.current_color, shape.current_deferred, shape.color_scheme, opts) orelse callerColor(opts), shape.color_scheme),
        .reference => |id| {
            var ref: Stroke = try strokeStyle(shape, width, .{
                .reference = .{ .id = id, .alpha = alpha },
            });
            if (shape.stroke_dasharray) |dashes| {
                ref.dash_count = try readDashes(dashes.raw, dashes.viewport, &ref.dash_storage);
            }
            return ref;
        },
    };
    const pixel = (if (named) |c| fadeColor(c, alpha) else fadePixel(opts.fill, alpha)) orelse
        return null;

    var result: Stroke = try strokeStyle(shape, width, .{ .pixel = pixel });
    if (shape.stroke_dasharray) |dashes| {
        result.dash_count = try readDashes(dashes.raw, dashes.viewport, &result.dash_storage);
    }
    return result;
}

/// Reads a `stroke-dasharray` into `out`, and says how much of it was used.
///
/// §11.4, and what resvg actually does, which is not quite the same: reading
/// stops at the first value that is not a length and the lengths before it are
/// used, the way a `points` list truncates. A list that is empty, says `none`,
/// is all zeroes, or holds a negative number is not a dash pattern at all and
/// leaves the stroke solid -- the negative case because §11.4 calls it an
/// error, and an erroneous value falls back to the initial one.
///
/// An odd count is repeated, so `4` dashes four on and four off. That is the
/// specification rather than a convenience, and z2d does not do it for us.
///
/// Each entry is a length: a unit is read, and a percentage is of `viewport`'s
/// normalized diagonal, as for any length along no one axis. They used to be
/// read as bare numbers, which took `10%` for ten user units and `5mm` for
/// five, and said nothing.
fn readDashes(raw: []const u8, viewport: length.Viewport, out: *[max_dashes]f64) Error!usize {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "none")) return 0;

    var entries = std.mem.tokenizeAny(u8, trimmed, " \t\r\n,");
    var n: usize = 0;
    var total: f64 = 0;
    while (entries.next()) |entry| {
        const v = length.parse(entry, .other, viewport) catch break;
        if (v < 0) return 0; // §11.4: an error, so the initial value stands
        // Doubling below needs room for two of everything.
        if (n >= max_dashes / 2) return error.TooManyDashes;
        out[n] = v;
        n += 1;
        total += v;
    }
    if (n == 0 or total <= 0) return 0;

    if (n % 2 == 1) {
        @memcpy(out[n..][0..n], out[0..n]);
        n *= 2;
    }
    return n;
}

/// The caller's own pixel, faded by `alpha`.
///
/// Returned exactly as given when there is nothing to fade, so that a caller
/// who named an `rgb` pixel keeps it: widening every fill to `rgba` would make
/// z2d composite where it could have copied, for no visible difference.
fn fadePixel(px: z2d.Pixel, alpha: f64) ?z2d.Pixel {
    if (alpha >= 1.0) return px;
    if (alpha <= 0) return null;
    const straight = z2d.pixel.RGBA.fromPixel(px).demultiply();
    return .{ .rgba = .fromClamped(
        @floatCast(@as(f64, @floatFromInt(straight.r)) / 255.0),
        @floatCast(@as(f64, @floatFromInt(straight.g)) / 255.0),
        @floatCast(@as(f64, @floatFromInt(straight.b)) / 255.0),
        @floatCast(@as(f64, @floatFromInt(straight.a)) / 255.0 * alpha),
    ) };
}

/// The document's own size as a pixel count.
///
/// Rounded to nearest, which is what resvg does with an explicit `width`: a
/// `4cm` document comes out 151 pixels rather than 152, and `1.4` comes out 1.
/// Clamped as well -- the size has already been checked to be positive and
/// finite, and anything past `u32` is refused by `Limits.check` a moment later
/// with an error that says which limit it broke.
fn fitDimension(v: f64) u32 {
    const rounded = @round(v);
    if (rounded >= @as(f64, math.maxInt(u32))) return math.maxInt(u32);
    return @intFromFloat(rounded);
}

// -- tests -------------------------------------------------------------------

const icon =
    \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path d="M2,2H22V22H2V2Z" /></svg>
;

test "the viewBox is the default size" {
    var surface = try render(testing.allocator, icon, .{});
    defer surface.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 24), surface.getWidth());
    try testing.expectEqual(@as(i32, 24), surface.getHeight());
}

test "a square drawn across the middle of the viewBox lands in the middle" {
    var surface = try render(testing.allocator, icon, .{
        .width = 48,
        .height = 48,
        .fill = .{ .rgba = .{ .r = 255, .g = 0, .b = 0, .a = 255 } },
    });
    defer surface.deinit(testing.allocator);

    // Inside the square, which runs from 4 to 44 at this scale.
    try testing.expectEqual(@as(u8, 255), surface.getPixel(24, 24).?.rgba.r);
    // And outside it, which nothing painted, so it is still transparent.
    try testing.expectEqual(@as(u8, 0), surface.getPixel(1, 1).?.rgba.a);
}

test "a background fills the surface before the path is drawn" {
    var surface = try render(testing.allocator, icon, .{
        .background = .{ .rgb = .{ .r = 0, .g = 0, .b = 255 } },
        .fill = .{ .rgb = .{ .r = 255, .g = 255, .b = 0 } },
    });
    defer surface.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 255), surface.getPixel(0, 0).?.rgb.b);
    try testing.expectEqual(@as(u8, 255), surface.getPixel(12, 12).?.rgb.r);
}

test "a picture larger than the limits allow is refused" {
    try testing.expectError(error.ImageTooLarge, render(testing.allocator, icon, .{
        .width = 4096,
        .height = 4096,
        .limits = .{ .max_pixels = 1024 },
    }));
}

test "a zero dimension is refused rather than made into a surface" {
    try testing.expectError(error.BadSize, render(testing.allocator, icon, .{ .width = 0 }));
}

test "every shape in the document is painted" {
    const gpa = testing.allocator;
    // Two squares side by side, neither covering the other.
    const src =
        \\<svg viewBox="0 0 4 2"><path d="M0 0H2V2H0Z"/><path d="M2 0H4V2H2Z"/></svg>
    ;
    var surface = try render(gpa, src, .{
        .width = 40,
        .height = 20,
        .fill = .{ .rgba = .{ .r = 255, .g = 0, .b = 0, .a = 255 } },
    });
    defer surface.deinit(gpa);

    try testing.expectEqual(@as(u8, 255), surface.getPixel(10, 10).?.rgba.a);
    try testing.expectEqual(@as(u8, 255), surface.getPixel(30, 10).?.rgba.a);
}

test "shapes are painted in document order, the later over the earlier" {
    const gpa = testing.allocator;
    // A big square, then a smaller one on top of it. With `src_over` and an
    // opaque fill the picture is the same either way -- what this pins is that
    // both were drawn at all, and that the second did not erase the first.
    const src =
        \\<svg viewBox="0 0 8 8"><path d="M0 0H8V8H0Z"/><path d="M2 2H6V6H2Z"/></svg>
    ;
    var surface = try render(gpa, src, .{
        .width = 80,
        .height = 80,
        .fill = .{ .rgba = .{ .r = 0, .g = 0, .b = 255, .a = 255 } },
    });
    defer surface.deinit(gpa);

    // Inside the inner square, and inside the outer one but outside the inner.
    try testing.expectEqual(@as(u8, 255), surface.getPixel(40, 40).?.rgba.b);
    try testing.expectEqual(@as(u8, 255), surface.getPixel(5, 40).?.rgba.b);
}

test "overlapping shapes are not merged into one fill" {
    const gpa = testing.allocator;
    // One subpath clockwise, the next counterclockwise, overlapping. Built
    // into a single path and filled once under the nonzero rule, the second
    // would punch a hole in the first. Painted as two shapes it does not --
    // which is what SVG means and what resvg draws.
    const merged =
        \\<svg viewBox="0 0 8 8"><path d="M0 0H8V8H0ZM2 2V6H6V2Z"/></svg>
    ;
    const separate =
        \\<svg viewBox="0 0 8 8"><path d="M0 0H8V8H0Z"/><path d="M2 2V6H6V2Z"/></svg>
    ;

    var holed = try render(gpa, merged, .{ .width = 80, .height = 80 });
    defer holed.deinit(gpa);
    var solid = try render(gpa, separate, .{ .width = 80, .height = 80 });
    defer solid.deinit(gpa);

    // The middle of the merged one is a hole; the middle of the other is not.
    try testing.expectEqual(@as(u8, 0), holed.getPixel(40, 40).?.rgba.a);
    try testing.expectEqual(@as(u8, 255), solid.getPixel(40, 40).?.rgba.a);
}

test "the node budget is spent across the document, not per shape" {
    const gpa = testing.allocator;
    // Three shapes of five nodes each. A per-shape budget of eight would take
    // all three; a document-wide one runs out during the second.
    const src =
        \\<svg viewBox="0 0 8 8"><path d="M0 0H2V2H0Z"/><path d="M3 3H5V5H3Z"/><path d="M6 6H8V8H6Z"/></svg>
    ;
    try testing.expectError(error.PathTooComplex, render(gpa, src, .{
        .width = 16,
        .height = 16,
        .limits = .{ .max_path_nodes = 8 },
    }));
    // And with room for all three it draws.
    var surface = try render(gpa, src, .{
        .width = 16,
        .height = 16,
        .limits = .{ .max_path_nodes = 64 },
    });
    defer surface.deinit(gpa);
}

test "a document with more shapes than the limit allows is refused" {
    const gpa = testing.allocator;
    const src =
        \\<svg viewBox="0 0 8 8"><path d="M0 0H2V2H0Z"/><path d="M3 3H5V5H3Z"/><path d="M6 6H8V8H6Z"/></svg>
    ;
    try testing.expectError(error.TooManyShapes, render(gpa, src, .{
        .width = 16,
        .height = 16,
        .limits = .{ .max_shapes = 2 },
    }));
}

/// The pixel at the middle of a 20x20 render of a full-viewBox square.
fn middleOf(gpa: Allocator, src: []const u8, opts: Options) !z2d.pixel.RGBA {
    var o = opts;
    o.width = 20;
    o.height = 20;
    var surface = try render(gpa, src, o);
    defer surface.deinit(gpa);
    return z2d.pixel.RGBA.fromPixel(surface.getPixel(10, 10).?).demultiply();
}

fn square(comptime attrs: []const u8) []const u8 {
    return "<svg viewBox=\"0 0 8 8\"><path d=\"M0 0H8V8H0Z\" " ++ attrs ++ "/></svg>";
}

test "a shape is painted the color its document names" {
    const gpa = testing.allocator;
    for ([_][]const u8{
        square("fill=\"red\""),
        square("fill=\"#f00\""),
        square("fill=\"#ff0000\""),
        square("fill=\"rgb(255,0,0)\""),
        square("fill=\"RED\""),
    }) |src| {
        const px = try middleOf(gpa, src, .{});
        try testing.expectEqual(@as(u8, 255), px.r);
        try testing.expectEqual(@as(u8, 0), px.g);
        try testing.expectEqual(@as(u8, 255), px.a);
    }
}

test "a shape that names no color is painted the caller's" {
    // The whole reason a Material Design Icon can be drawn in any color: not
    // one of the 7,447 carries a `fill`.
    const gpa = testing.allocator;
    const px = try middleOf(gpa, square(""), .{
        .fill = .{ .rgba = .{ .r = 0, .g = 255, .b = 0, .a = 255 } },
    });
    try testing.expectEqual(@as(u8, 255), px.g);
    try testing.expectEqual(@as(u8, 0), px.r);
}

test "currentColor is the caller's color, or the color property when there is one" {
    const gpa = testing.allocator;
    const callers: Options = .{ .fill = .{ .rgba = .{ .r = 0, .g = 0, .b = 255, .a = 255 } } };

    const from_caller = try middleOf(gpa, square("fill=\"currentColor\""), callers);
    try testing.expectEqual(@as(u8, 255), from_caller.b);

    // `color` on the root is inherited and is what `currentColor` resolves to.
    const from_color = try middleOf(
        gpa,
        "<svg viewBox=\"0 0 8 8\" color=\"red\"><path d=\"M0 0H8V8H0Z\" fill=\"currentColor\"/></svg>",
        callers,
    );
    try testing.expectEqual(@as(u8, 255), from_color.r);
    try testing.expectEqual(@as(u8, 0), from_color.b);

    // `fill` on the root is *not* what it resolves to -- that is the trap, and
    // resvg agrees: a `fill` ancestor leaves `color` at its initial value.
    const not_fill = try middleOf(
        gpa,
        "<svg viewBox=\"0 0 8 8\" fill=\"red\"><path d=\"M0 0H8V8H0Z\" fill=\"currentColor\"/></svg>",
        callers,
    );
    try testing.expectEqual(@as(u8, 255), not_fill.b);
}

test "fill and fill-opacity are inherited from the root, and overridden by the shape" {
    const gpa = testing.allocator;
    const inherited = try middleOf(
        gpa,
        "<svg viewBox=\"0 0 8 8\" fill=\"red\"><path d=\"M0 0H8V8H0Z\"/></svg>",
        .{},
    );
    try testing.expectEqual(@as(u8, 255), inherited.r);

    const overridden = try middleOf(
        gpa,
        "<svg viewBox=\"0 0 8 8\" fill=\"red\"><path d=\"M0 0H8V8H0Z\" fill=\"blue\"/></svg>",
        .{},
    );
    try testing.expectEqual(@as(u8, 255), overridden.b);
    try testing.expectEqual(@as(u8, 0), overridden.r);

    const faded = try middleOf(
        gpa,
        "<svg viewBox=\"0 0 8 8\" fill-opacity=\"0.5\"><path d=\"M0 0H8V8H0Z\" fill=\"red\"/></svg>",
        .{},
    );
    try testing.expectApproxEqAbs(@as(f64, 128), @as(f64, @floatFromInt(faded.a)), 1.0);
}

test "the three alphas multiply together" {
    const gpa = testing.allocator;
    // The color's own alpha, then fill-opacity, then opacity.
    const px = try middleOf(gpa, square("fill=\"#ff000080\" fill-opacity=\"0.5\" opacity=\"0.5\""), .{});
    // 0.5 * 0.5 * 0.5 = 0.125, which is 32 of 255.
    try testing.expectApproxEqAbs(@as(f64, 32), @as(f64, @floatFromInt(px.a)), 1.5);
}

test "a shape that would paint nothing is skipped" {
    const gpa = testing.allocator;
    for ([_][]const u8{
        square("fill=\"none\""),
        square("fill=\"transparent\""),
        square("fill-opacity=\"0\""),
        square("opacity=\"0\""),
        square("fill=\"#ff000000\""),
    }) |src| {
        const px = try middleOf(gpa, src, .{});
        try testing.expectEqual(@as(u8, 0), px.a);
    }
}

test "shapes in one document can be different colors" {
    const gpa = testing.allocator;
    const src =
        \\<svg viewBox="0 0 4 2"><path d="M0 0H2V2H0Z" fill="red"/><path d="M2 0H4V2H2Z" fill="blue"/></svg>
    ;
    var surface = try render(gpa, src, .{ .width = 40, .height = 20 });
    defer surface.deinit(gpa);
    const left = z2d.pixel.RGBA.fromPixel(surface.getPixel(10, 10).?).demultiply();
    const right = z2d.pixel.RGBA.fromPixel(surface.getPixel(30, 10).?).demultiply();
    try testing.expectEqual(@as(u8, 255), left.r);
    try testing.expectEqual(@as(u8, 0), left.b);
    try testing.expectEqual(@as(u8, 255), right.b);
    try testing.expectEqual(@as(u8, 0), right.r);
}

test "fill-rule is read from the document, and is case-sensitive" {
    const gpa = testing.allocator;
    // Both subpaths wound the same way: nonzero fills the middle, evenodd
    // leaves a hole.
    const both = "M0 0H8V8H0ZM2 2H6V6H2Z";
    const nonzero = "<svg viewBox=\"0 0 8 8\"><path d=\"" ++ both ++ "\"/></svg>";
    const evenodd = "<svg viewBox=\"0 0 8 8\"><path d=\"" ++ both ++ "\" fill-rule=\"evenodd\"/></svg>";

    try testing.expectEqual(@as(u8, 255), (try middleOf(gpa, nonzero, .{})).a);
    try testing.expectEqual(@as(u8, 0), (try middleOf(gpa, evenodd, .{})).a);

    // `EVENODD` is not `evenodd`: this is an XML attribute value, not a CSS
    // keyword, so it is not matched without regard to case. resvg reads it the
    // same way -- but it falls back to nonzero where this refuses.
    try testing.expectError(error.BadFillRule, render(gpa, "<svg viewBox=\"0 0 8 8\"><path d=\"" ++
        both ++ "\" fill-rule=\"EVENODD\"/></svg>", .{}));
}

test "a value that cannot be read is refused rather than defaulted" {
    const gpa = testing.allocator;
    try testing.expectError(error.BadColor, render(gpa, square("fill=\"notacolor\""), .{}));
    try testing.expectError(error.BadColor, render(gpa, square("fill=\"#12345\""), .{}));
    try testing.expectError(error.BadOpacity, render(gpa, square("opacity=\"half\""), .{}));
    try testing.expectError(error.BadOpacity, render(gpa, square("fill-opacity=\"\""), .{}));
}

test "a group's opacity applies to the group once, not to each shape" {
    const gpa = testing.allocator;
    // Two overlapping opaque squares at half opacity. Composited as a group
    // the overlap shows only the upper one at half; multiplied into each shape
    // it would show both, and come out more opaque where they meet.
    const grouped = "<svg viewBox=\"0 0 16 16\"><g opacity=\"0.5\">" ++
        "<rect x=\"0\" y=\"0\" width=\"10\" height=\"16\" fill=\"red\"/>" ++
        "<rect x=\"6\" y=\"0\" width=\"10\" height=\"16\" fill=\"red\"/></g></svg>";
    const each = "<svg viewBox=\"0 0 16 16\">" ++
        "<rect x=\"0\" y=\"0\" width=\"10\" height=\"16\" fill=\"red\" opacity=\"0.5\"/>" ++
        "<rect x=\"6\" y=\"0\" width=\"10\" height=\"16\" fill=\"red\" opacity=\"0.5\"/></svg>";

    var a = try render(gpa, grouped, .{ .width = 16, .height = 16 });
    defer a.deinit(gpa);
    var b = try render(gpa, each, .{ .width = 16, .height = 16 });
    defer b.deinit(gpa);

    // Away from the overlap the two agree.
    try testing.expectEqual(a.getPixel(2, 8).?.rgba.a, b.getPixel(2, 8).?.rgba.a);
    // In it they must not: the group stays half, the other pair stacks up.
    const group_overlap = a.getPixel(8, 8).?.rgba.a;
    const each_overlap = b.getPixel(8, 8).?.rgba.a;
    try testing.expectApproxEqAbs(@as(f64, 128), @as(f64, @floatFromInt(group_overlap)), 2);
    try testing.expect(each_overlap > group_overlap + 30);
}

test "opacity on the root is a group opacity too" {
    const gpa = testing.allocator;
    var surface = try render(
        gpa,
        "<svg viewBox=\"0 0 8 8\" opacity=\"0.5\"><rect width=\"8\" height=\"8\" fill=\"red\"/></svg>",
        .{ .width = 8, .height = 8 },
    );
    defer surface.deinit(gpa);
    try testing.expectApproxEqAbs(
        @as(f64, 128),
        @as(f64, @floatFromInt(surface.getPixel(4, 4).?.rgba.a)),
        2,
    );
}

test "a clip cuts a shape to the union of the clip path's shapes" {
    const gpa = testing.allocator;
    const src = "<svg viewBox=\"0 0 16 16\"><defs><clipPath id=\"c\">" ++
        "<rect x=\"0\" y=\"0\" width=\"8\" height=\"16\"/>" ++
        "<rect x=\"8\" y=\"8\" width=\"8\" height=\"8\"/></clipPath></defs>" ++
        "<rect width=\"16\" height=\"16\" fill=\"red\" clip-path=\"url(#c)\"/></svg>";
    var surface = try render(gpa, src, .{ .width = 16, .height = 16 });
    defer surface.deinit(gpa);

    // Inside the left bar, and inside the bottom-right square.
    try testing.expectEqual(@as(u8, 255), surface.getPixel(4, 4).?.rgba.a);
    try testing.expectEqual(@as(u8, 255), surface.getPixel(12, 12).?.rgba.a);
    // And the quadrant neither covers.
    try testing.expectEqual(@as(u8, 0), surface.getPixel(12, 4).?.rgba.a);
}

test "clip-rule is read separately from fill-rule" {
    const gpa = testing.allocator;
    // The shape fills nonzero and clips even-odd, so the hole belongs to the
    // clip and not to the fill. Reading one for the other cuts the wrong one.
    const both = "M0 0H16V16H0ZM4 4H12V12H4Z";
    const src = "<svg viewBox=\"0 0 16 16\"><defs><clipPath id=\"c\">" ++
        "<path d=\"" ++ both ++ "\" clip-rule=\"evenodd\"/></clipPath></defs>" ++
        "<rect width=\"16\" height=\"16\" fill=\"red\" clip-path=\"url(#c)\"/></svg>";
    var surface = try render(gpa, src, .{ .width = 16, .height = 16 });
    defer surface.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), surface.getPixel(2, 8).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), surface.getPixel(8, 8).?.rgba.a);
}

test "a clip that names the wrong thing is refused" {
    const gpa = testing.allocator;
    try testing.expectError(error.UnknownReference, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><rect width=\"8\" height=\"8\" clip-path=\"url(#nothing)\"/></svg>",
        .{},
    ));
    try testing.expectError(error.BadClipPath, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><defs><rect id=\"r\" width=\"4\" height=\"4\"/></defs>" ++
            "<rect width=\"8\" height=\"8\" clip-path=\"url(#r)\"/></svg>",
        .{},
    ));
    // Neither of the two units the specification defines, so it is refused
    // rather than taken as the default: the two answers differ by the whole
    // bounding box, and a document that misspells one means something by it.
    try testing.expectError(error.UnsupportedClipUnits, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><defs><clipPath id=\"c\" clipPathUnits=\"fractionOfTheMoon\">" ++
            "<rect width=\"1\" height=\"1\"/></clipPath></defs>" ++
            "<rect width=\"8\" height=\"8\" clip-path=\"url(#c)\"/></svg>",
        .{},
    ));
}

test "a clip in objectBoundingBox units is fractions of what it clips" {
    const gpa = testing.allocator;
    const head = "<svg viewBox=\"0 0 8 8\"><clipPath id=\"c\" clipPathUnits=\"objectBoundingBox\">" ++
        "<rect width=\"0.5\" height=\"1\"/></clipPath>";
    // The clip is the left half of the box, and the box is what it clips. On
    // the shape that is its own geometry, 0..8, so the cut falls at x=4. On
    // the group it is the union of the two halves, 0..8 again, so the same
    // `<clipPath>` cuts the group in the same place -- which is the whole
    // point of the units, and is what needed measuring a container to do.
    for ([_][]const u8{
        head ++ "<rect width=\"8\" height=\"8\" fill=\"black\" clip-path=\"url(#c)\"/></svg>",
        head ++ "<g clip-path=\"url(#c)\"><rect width=\"4\" height=\"8\" fill=\"black\"/>" ++
            "<rect x=\"4\" width=\"4\" height=\"8\" fill=\"black\"/></g></svg>",
    }) |src| {
        var surface = try render(gpa, src, .{ .width = 8, .height = 8 });
        defer surface.deinit(gpa);
        try testing.expectEqual(@as(u8, 255), surface.getPixel(2, 4).?.rgba.a);
        try testing.expectEqual(@as(u8, 0), surface.getPixel(6, 4).?.rgba.a);
    }
}

test "the object bounding box is measured before the element's own transform" {
    const gpa = testing.allocator;
    // §7.11's box is the geometry in the element's own coordinate system, so
    // the `translate` is outside it: the rect measures 0..8 and the clip cuts
    // it at its own midpoint, which lands at x=6 once it is moved.
    var surface = try render(
        gpa,
        "<svg viewBox=\"0 0 16 8\"><clipPath id=\"c\" clipPathUnits=\"objectBoundingBox\">" ++
            "<rect width=\"0.5\" height=\"1\"/></clipPath>" ++
            "<rect width=\"8\" height=\"8\" fill=\"black\" transform=\"translate(2,0)\"" ++
            " clip-path=\"url(#c)\"/></svg>",
        .{ .width = 16, .height = 8 },
    );
    defer surface.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), surface.getPixel(4, 4).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), surface.getPixel(8, 4).?.rgba.a);
}

test "a filter naming nothing draws nothing at all" {
    const gpa = testing.allocator;
    // §15.7.1, and one of the few places in SVG where a dangling reference is
    // *defined* rather than an error: the element is not rendered. resvg
    // agrees, and a document relying on it looks completely different if the
    // filter is merely skipped.
    for ([_][]const u8{
        "<svg viewBox=\"0 0 8 8\"><rect width=\"8\" height=\"8\" filter=\"url(#nope)\"/></svg>",
        // Names something real that is not a filter.
        "<svg viewBox=\"0 0 8 8\"><g id=\"g\"/><rect width=\"8\" height=\"8\" filter=\"url(#g)\"/></svg>",
        // A filter with no primitives produces transparent black.
        "<svg viewBox=\"0 0 8 8\"><filter id=\"f\"/><rect width=\"8\" height=\"8\" filter=\"url(#f)\"/></svg>",
    }) |src| {
        var surface = try render(gpa, src, .{ .width = 8, .height = 8 });
        defer surface.deinit(gpa);
        for (image.pixels(&surface)) |px| try testing.expectEqual(@as(u8, 0), px.a);
    }

    // `none` asks for no filter at all, which is not the same as asking for
    // one that is not there: the element draws normally.
    var surface = try render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><rect width=\"8\" height=\"8\" mask=\"none\" filter=\"none\"/></svg>",
        .{ .width = 8, .height = 8 },
    );
    defer surface.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), image.pixels(&surface)[0].a);
}

test "a primitive this does not implement is refused" {
    const gpa = testing.allocator;
    // The rule the rest of the library follows: a chain with a link missing
    // is not the picture the document asked for, so it is refused rather than
    // run with the link left out.
    try testing.expectError(error.UnsupportedFilterPrimitive, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><filter id=\"f\"><feSparkle/></filter>" ++
            "<rect width=\"8\" height=\"8\" filter=\"url(#f)\"/></svg>",
        .{ .width = 8, .height = 8 },
    ));
    // An `in` naming a result nothing produced is the document meaning a
    // buffer that is not there, rather than meaning transparent black.
    try testing.expectError(error.BadFilterInput, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><filter id=\"f\"><feOffset in=\"absent\" dx=\"1\"/></filter>" ++
            "<rect width=\"8\" height=\"8\" filter=\"url(#f)\"/></svg>",
        .{ .width = 8, .height = 8 },
    ));
    try testing.expectError(error.BadStdDeviation, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><filter id=\"f\"><feGaussianBlur stdDeviation=\"-1\"/></filter>" ++
            "<rect width=\"8\" height=\"8\" filter=\"url(#f)\"/></svg>",
        .{ .width = 8, .height = 8 },
    ));
}

test "a blur spreads a shape and the filter region cuts it off" {
    const gpa = testing.allocator;
    // The default region is §15.7.5's -10%,-10%,120%,120% of the bounding
    // box, which is room for a small blur and not for a large one. A document
    // that wants more says so; one that does not gets a hard edge, and that
    // is the document's answer rather than this renderer's mistake.
    var surface = try render(
        gpa,
        "<svg viewBox=\"0 0 40 40\"><filter id=\"f\"><feGaussianBlur stdDeviation=\"2\"/></filter>" ++
            "<rect x=\"10\" y=\"10\" width=\"20\" height=\"20\" fill=\"#000\" filter=\"url(#f)\"/></svg>",
        .{ .width = 40, .height = 40 },
    );
    defer surface.deinit(gpa);

    const at = struct {
        fn f(sfc: *z2d.Surface, x: i32, y: i32) u8 {
            return image.pixels(sfc)[@intCast(y * sfc.getWidth() + x)].a;
        }
    }.f;

    // Soft where the edge was, solid in the middle, and nothing at all
    // outside the region -- which runs from 8 to 32.
    try testing.expectEqual(@as(u8, 255), at(&surface, 20, 20));
    try testing.expect(at(&surface, 10, 20) > 60);
    try testing.expect(at(&surface, 10, 20) < 200);
    try testing.expect(at(&surface, 8, 20) > 0);
    try testing.expectEqual(@as(u8, 0), at(&surface, 7, 20));
    try testing.expectEqual(@as(u8, 0), at(&surface, 32, 20));
}

test "a drop shadow is an offset flood cut to the blurred alpha, merged under the source" {
    const gpa = testing.allocator;
    // The canonical five-primitive chain, which is what `<filter>` is for in
    // practice and what exercises `result` names, `SourceAlpha` and the merge
    // order all at once.
    var surface = try render(
        gpa,
        "<svg viewBox=\"0 0 40 40\">" ++
            "<filter id=\"f\" x=\"-50%\" y=\"-50%\" width=\"200%\" height=\"200%\">" ++
            "<feGaussianBlur in=\"SourceAlpha\" stdDeviation=\"1\" result=\"b\"/>" ++
            "<feOffset in=\"b\" dx=\"4\" dy=\"4\" result=\"o\"/>" ++
            "<feMerge><feMergeNode in=\"o\"/><feMergeNode in=\"SourceGraphic\"/></feMerge>" ++
            "</filter>" ++
            "<rect x=\"10\" y=\"10\" width=\"16\" height=\"16\" fill=\"red\" filter=\"url(#f)\"/></svg>",
        .{ .width = 40, .height = 40 },
    );
    defer surface.deinit(gpa);

    const px = struct {
        fn f(sfc: *z2d.Surface, x: i32, y: i32) z2d.pixel.RGBA {
            return image.pixels(sfc)[@intCast(y * sfc.getWidth() + x)];
        }
    }.f;

    // The rectangle itself is still red and still on top of its own shadow.
    try testing.expectEqual(@as(u8, 255), px(&surface, 18, 18).r);
    try testing.expectEqual(@as(u8, 255), px(&surface, 18, 18).a);
    // Below and right of it, black with nothing red in it: the shadow came
    // from `SourceAlpha`, which throws the color away.
    const shadow = px(&surface, 28, 28);
    try testing.expect(shadow.a > 128);
    try testing.expectEqual(@as(u8, 0), shadow.r);
    // Above and left there is neither shape nor shadow.
    try testing.expectEqual(@as(u8, 0), px(&surface, 6, 6).a);
}

test "a filter runs in linearRGB unless the document says otherwise" {
    const gpa = testing.allocator;
    // §15.3, and the surprise in the whole of `<filter>`: the midpoint of a
    // blurred black-and-white boundary is a long way from the midpoint of the
    // numbers, because the average is taken of the light.
    const doc =
        "<svg viewBox=\"0 0 32 16\"><filter id=\"f\" x=\"0\" y=\"0\" width=\"1\" height=\"1\"{s}>" ++
        "<feGaussianBlur stdDeviation=\"3\"/></filter>" ++
        "<g filter=\"url(#f)\"><rect width=\"16\" height=\"16\" fill=\"#fff\"/>" ++
        "<rect x=\"16\" width=\"16\" height=\"16\" fill=\"#000\"/></g></svg>";

    var linear_src: [512]u8 = undefined;
    var srgb_src: [512]u8 = undefined;
    const linear = try std.fmt.bufPrint(&linear_src, doc, .{""});
    const srgb = try std.fmt.bufPrint(&srgb_src, doc, .{" color-interpolation-filters=\"sRGB\""});

    var a = try render(gpa, linear, .{ .width = 32, .height = 16 });
    defer a.deinit(gpa);
    var b = try render(gpa, srgb, .{ .width = 32, .height = 16 });
    defer b.deinit(gpa);

    const mid = struct {
        fn f(sfc: *z2d.Surface) u8 {
            return image.pixels(sfc)[@intCast(8 * sfc.getWidth() + 16)].r;
        }
    }.f;
    // In sRGB the boundary lands near half of 255; in linearRGB it lands far
    // brighter, because half the light is about 188.
    try testing.expect(mid(&b) < 140);
    try testing.expect(mid(&a) > 165);
}

test "a pattern draws its tile once per cell, and refuses an absurd lattice" {
    const gpa = testing.allocator;
    // Four 4-unit tiles over an 8-unit square, each with a 2-unit mark in its
    // corner: the mark repeats, which is the whole of what a pattern is.
    var surface = try render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><pattern id=\"p\" width=\"4\" height=\"4\"" ++
            " patternUnits=\"userSpaceOnUse\"><rect width=\"2\" height=\"2\"" ++
            " fill=\"black\"/></pattern>" ++
            "<rect width=\"8\" height=\"8\" fill=\"url(#p)\"/></svg>",
        .{ .width = 8, .height = 8 },
    );
    defer surface.deinit(gpa);
    for ([_][2]i32{ .{ 1, 1 }, .{ 5, 1 }, .{ 1, 5 }, .{ 5, 5 } }) |at| {
        try testing.expectEqual(@as(u8, 255), surface.getPixel(at[0], at[1]).?.rgba.a);
    }
    for ([_][2]i32{ .{ 3, 3 }, .{ 7, 3 }, .{ 3, 7 } }) |at| {
        try testing.expectEqual(@as(u8, 0), surface.getPixel(at[0], at[1]).?.rgba.a);
    }

    // A tile small enough that the lattice would need more cells than the
    // budget allows. Refused whole rather than drawn part way.
    try testing.expectError(error.TooManyPatternTiles, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><pattern id=\"p\" width=\"0.001\" height=\"0.001\"" ++
            " patternUnits=\"userSpaceOnUse\"><rect width=\"1\" height=\"1\"/></pattern>" ++
            "<rect width=\"8\" height=\"8\" fill=\"url(#p)\"/></svg>",
        .{ .width = 8, .height = 8 },
    ));

    // A pattern that paints itself. The walk sees no cycle -- each level is a
    // finite document drawing a finite tile -- so only the pass depth catches
    // it, the same bound a mask inside a mask runs into.
    try testing.expectError(error.TooManyMaskHops, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><pattern id=\"p\" width=\"4\" height=\"4\"" ++
            " patternUnits=\"userSpaceOnUse\"><rect width=\"4\" height=\"4\"" ++
            " fill=\"url(#p)\"/></pattern>" ++
            "<rect width=\"8\" height=\"8\" fill=\"url(#p)\"/></svg>",
        .{ .width = 8, .height = 8 },
    ));

    // A pattern with no tile, and one with nothing in it, paint nothing --
    // which is what resvg draws, and is not an error.
    for ([_][]const u8{
        "<svg viewBox=\"0 0 8 8\"><pattern id=\"p\" width=\"0\" height=\"4\"" ++
            " patternUnits=\"userSpaceOnUse\"><rect width=\"2\" height=\"2\"/></pattern>" ++
            "<rect width=\"8\" height=\"8\" fill=\"url(#p)\"/></svg>",
        "<svg viewBox=\"0 0 8 8\"><pattern id=\"p\" width=\"4\" height=\"4\"" ++
            " patternUnits=\"userSpaceOnUse\"/>" ++
            "<rect width=\"8\" height=\"8\" fill=\"url(#p)\"/></svg>",
    }) |src| {
        var blank = try render(gpa, src, .{ .width = 8, .height = 8 });
        defer blank.deinit(gpa);
        try testing.expectEqual(@as(u8, 0), blank.getPixel(4, 4).?.rgba.a);
    }
}

test "a mask turns its content's luminance into coverage" {
    const gpa = testing.allocator;
    // White masks nothing away, mid-gray halves what is under it, and black
    // masks everything. The grays are the whole difference between a mask and
    // a clip, which only ever answers "covered" or "not".
    //
    // Mid-gray coming out at 128 rather than at 55 is also the evidence that
    // the coefficients go on the bytes as stored: linearizing first would more
    // than halve it. resvg draws 128, and so does this.
    for ([_]struct { src: []const u8, alpha: u8 }{
        .{ .src = "<svg viewBox=\"0 0 8 8\"><mask id=\"m\"><rect width=\"8\" height=\"8\"" ++
            " fill=\"#ffffff\"/></mask><rect width=\"8\" height=\"8\" fill=\"black\"" ++
            " mask=\"url(#m)\"/></svg>", .alpha = 255 },
        .{ .src = "<svg viewBox=\"0 0 8 8\"><mask id=\"m\"><rect width=\"8\" height=\"8\"" ++
            " fill=\"#808080\"/></mask><rect width=\"8\" height=\"8\" fill=\"black\"" ++
            " mask=\"url(#m)\"/></svg>", .alpha = 128 },
        .{ .src = "<svg viewBox=\"0 0 8 8\"><mask id=\"m\"><rect width=\"8\" height=\"8\"" ++
            " fill=\"#000000\"/></mask><rect width=\"8\" height=\"8\" fill=\"black\"" ++
            " mask=\"url(#m)\"/></svg>", .alpha = 0 },
    }) |case| {
        var surface = try render(gpa, case.src, .{ .width = 8, .height = 8 });
        defer surface.deinit(gpa);
        // Within one of the answer: the coefficients are applied in floating
        // point and rounded once.
        const got = surface.getPixel(4, 4).?.rgba.a;
        try testing.expect(@abs(@as(i32, got) - @as(i32, case.alpha)) <= 1);
    }
}

test "a mask's region clips it, and a mask that names the wrong thing is refused" {
    const gpa = testing.allocator;
    // The content covers everything; the region is the top half, in the user
    // space of the masked element.
    var surface = try render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><mask id=\"m\" maskUnits=\"userSpaceOnUse\"" ++
            " x=\"0\" y=\"0\" width=\"8\" height=\"4\">" ++
            "<rect width=\"8\" height=\"8\" fill=\"white\"/></mask>" ++
            "<rect width=\"8\" height=\"8\" fill=\"black\" mask=\"url(#m)\"/></svg>",
        .{ .width = 8, .height = 8 },
    );
    defer surface.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), surface.getPixel(4, 2).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), surface.getPixel(4, 6).?.rgba.a);

    try testing.expectError(error.UnknownReference, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><rect width=\"8\" height=\"8\" mask=\"url(#nothing)\"/></svg>",
        .{},
    ));
    try testing.expectError(error.BadMask, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><clipPath id=\"c\"><rect width=\"8\" height=\"8\"/></clipPath>" ++
            "<rect width=\"8\" height=\"8\" mask=\"url(#c)\"/></svg>",
        .{},
    ));
}

test "mask-type=alpha takes the content's opacity and not its color" {
    const gpa = testing.allocator;
    // Red and green have wildly different luminances and the same alpha, so a
    // mask that cannot tell them apart is reading alpha.
    for ([_][]const u8{
        "<svg viewBox=\"0 0 8 8\"><mask id=\"m\" mask-type=\"alpha\"><rect width=\"8\"" ++
            " height=\"8\" fill=\"#ff0000\" fill-opacity=\"0.5\"/></mask>" ++
            "<rect width=\"8\" height=\"8\" fill=\"black\" mask=\"url(#m)\"/></svg>",
        "<svg viewBox=\"0 0 8 8\"><mask id=\"m\" mask-type=\"alpha\"><rect width=\"8\"" ++
            " height=\"8\" fill=\"#00ff00\" fill-opacity=\"0.5\"/></mask>" ++
            "<rect width=\"8\" height=\"8\" fill=\"black\" mask=\"url(#m)\"/></svg>",
    }) |src| {
        var surface = try render(gpa, src, .{ .width = 8, .height = 8 });
        defer surface.deinit(gpa);
        try testing.expectEqual(@as(u8, 128), surface.getPixel(4, 4).?.rgba.a);
    }
    // A spelling neither this nor the specification knows is refused rather
    // than taken as luminance.
    try testing.expectError(error.BadMask, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><mask id=\"m\" mask-type=\"lightness\">" ++
            "<rect width=\"8\" height=\"8\" fill=\"white\"/></mask>" ++
            "<rect width=\"8\" height=\"8\" mask=\"url(#m)\"/></svg>",
        .{},
    ));
}

test "an absurd mask region is bounded rather than a crash" {
    const gpa = testing.allocator;
    // The region's four numbers are the document's, and turning a float into
    // the surface's `i32` is a panic for anything the type cannot hold.
    for ([_][]const u8{
        "<svg viewBox=\"0 0 8 8\"><mask id=\"m\" maskUnits=\"userSpaceOnUse\" x=\"-1e300\"" ++
            " y=\"-1e300\" width=\"1e300\" height=\"1e300\"><rect width=\"8\" height=\"8\"" ++
            " fill=\"white\"/></mask><rect width=\"8\" height=\"8\" mask=\"url(#m)\"/></svg>",
        "<svg viewBox=\"0 0 8 8\"><mask id=\"m\" x=\"1e300\" y=\"1e300\" width=\"1e300\"" ++
            " height=\"1e300\"><rect width=\"8\" height=\"8\" fill=\"white\"/></mask>" ++
            "<rect width=\"8\" height=\"8\" mask=\"url(#m)\"/></svg>",
    }) |src| {
        var surface = render(gpa, src, .{ .width = 8, .height = 8 }) catch continue;
        defer surface.deinit(gpa);
    }
}

test "a mask that masks itself is bounded rather than endless" {
    const gpa = testing.allocator;
    // Through the `mask` attribute on the `<mask>` itself.
    try testing.expectError(error.TooManyMaskHops, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><mask id=\"m\" mask=\"url(#m)\">" ++
            "<rect width=\"8\" height=\"8\" fill=\"white\"/></mask>" ++
            "<rect width=\"8\" height=\"8\" fill=\"black\" mask=\"url(#m)\"/></svg>",
        .{},
    ));
    // And through what the mask *draws*: a `<use>` inside it naming the very
    // element the mask is on. The walk sees no cycle here -- each level is a
    // finite document of its own -- so only the pass depth catches it.
    try testing.expectError(error.TooManyMaskHops, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><mask id=\"m\"><use href=\"#r\"/></mask>" ++
            "<rect id=\"r\" width=\"8\" height=\"8\" fill=\"white\" mask=\"url(#m)\"/></svg>",
        .{},
    ));
}

test "a definition is not drawn where it stands" {
    const gpa = testing.allocator;
    // Written straight into the body rather than into `<defs>`, which §5.5
    // allows and which used to be `error.UnsupportedElement`.
    var surface = try render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><linearGradient id=\"g\"><stop offset=\"0\" stop-color=\"red\"/>" ++
            "</linearGradient><clipPath id=\"c\"><rect width=\"4\" height=\"8\"/></clipPath>" ++
            "<rect width=\"8\" height=\"8\" fill=\"url(#g)\" clip-path=\"url(#c)\"/></svg>",
        .{ .width = 8, .height = 8 },
    );
    defer surface.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), surface.getPixel(2, 4).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), surface.getPixel(6, 4).?.rgba.a);
}

test "groups nested past the layer limit are refused" {
    const gpa = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "<svg viewBox=\"0 0 8 8\">");
    for (0..6) |_| try src.appendSlice(gpa, "<g opacity=\"0.9\">");
    try src.appendSlice(gpa, "<rect width=\"8\" height=\"8\"/>");
    for (0..6) |_| try src.appendSlice(gpa, "</g>");
    try src.appendSlice(gpa, "</svg>");

    try testing.expectError(error.TooManyLayers, render(gpa, src.items, .{
        .width = 8,
        .height = 8,
        .limits = .{ .max_layers = 3 },
    }));
}

test "a transform moves a shape" {
    const gpa = testing.allocator;
    // A 4x4 square at the origin of an 8x8 viewBox, rendered at 8 pixels: the
    // square covers the top-left quadrant, and translate(4,4) puts it in the
    // bottom-right.
    const plain = "<svg viewBox=\"0 0 8 8\"><path d=\"M0 0H4V4H0Z\" fill=\"red\"/></svg>";
    const moved = "<svg viewBox=\"0 0 8 8\"><path d=\"M0 0H4V4H0Z\" fill=\"red\" transform=\"translate(4,4)\"/></svg>";

    var a = try render(gpa, plain, .{ .width = 8, .height = 8 });
    defer a.deinit(gpa);
    var b = try render(gpa, moved, .{ .width = 8, .height = 8 });
    defer b.deinit(gpa);

    try testing.expectEqual(@as(u8, 255), a.getPixel(1, 1).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), a.getPixel(6, 6).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), b.getPixel(1, 1).?.rgba.a);
    try testing.expectEqual(@as(u8, 255), b.getPixel(6, 6).?.rgba.a);
}

test "a group's transform applies to what is inside it, and composes" {
    const gpa = testing.allocator;
    // Two ways of putting the square in the bottom-right: on the group, or
    // split between the group and the shape. Both must land in the same place.
    const on_group = "<svg viewBox=\"0 0 8 8\"><g transform=\"translate(4,4)\">" ++
        "<path d=\"M0 0H4V4H0Z\" fill=\"red\"/></g></svg>";
    const split = "<svg viewBox=\"0 0 8 8\"><g transform=\"translate(4,0)\">" ++
        "<path d=\"M0 0H4V4H0Z\" fill=\"red\" transform=\"translate(0,4)\"/></g></svg>";
    const nested = "<svg viewBox=\"0 0 8 8\"><g transform=\"translate(4,0)\">" ++
        "<g transform=\"translate(0,4)\"><path d=\"M0 0H4V4H0Z\" fill=\"red\"/></g></g></svg>";

    for ([_][]const u8{ on_group, split, nested }) |src| {
        var surface = try render(gpa, src, .{ .width = 8, .height = 8 });
        defer surface.deinit(gpa);
        try testing.expectEqual(@as(u8, 255), surface.getPixel(6, 6).?.rgba.a);
        try testing.expectEqual(@as(u8, 0), surface.getPixel(1, 1).?.rgba.a);
    }
}

test "a group's transform is undone when the group closes" {
    const gpa = testing.allocator;
    // The second shape is a sibling of the group, not a child, so the
    // translate must not still be in force when it is drawn. A stack that
    // never pops would put both squares in the bottom-right.
    const src = "<svg viewBox=\"0 0 8 8\">" ++
        "<g transform=\"translate(4,4)\"><path d=\"M0 0H4V4H0Z\" fill=\"red\"/></g>" ++
        "<path d=\"M0 0H4V4H0Z\" fill=\"blue\"/></svg>";
    var surface = try render(gpa, src, .{ .width = 8, .height = 8 });
    defer surface.deinit(gpa);
    const top_left = z2d.pixel.RGBA.fromPixel(surface.getPixel(1, 1).?).demultiply();
    const bottom_right = z2d.pixel.RGBA.fromPixel(surface.getPixel(6, 6).?).demultiply();
    try testing.expectEqual(@as(u8, 255), top_left.b);
    try testing.expectEqual(@as(u8, 255), bottom_right.r);
}

test "a group's presentation attributes are inherited and overridden" {
    const gpa = testing.allocator;
    const inherited = try middleOf(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><g fill=\"red\"><path d=\"M0 0H8V8H0Z\"/></g></svg>",
        .{},
    );
    try testing.expectEqual(@as(u8, 255), inherited.r);

    const overridden = try middleOf(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><g fill=\"red\"><path d=\"M0 0H8V8H0Z\" fill=\"blue\"/></g></svg>",
        .{},
    );
    try testing.expectEqual(@as(u8, 255), overridden.b);

    // Three levels: the root, a group, and the shape, each overriding the last.
    const deep = try middleOf(
        gpa,
        "<svg viewBox=\"0 0 8 8\" fill=\"red\"><g fill=\"blue\">" ++
            "<g><path d=\"M0 0H8V8H0Z\" fill=\"lime\"/></g></g></svg>",
        .{},
    );
    try testing.expectEqual(@as(u8, 255), deep.g);
    try testing.expectEqual(@as(u8, 0), deep.r);
    try testing.expectEqual(@as(u8, 0), deep.b);

    // And a group that names nothing passes its parent's value straight down.
    const through = try middleOf(
        gpa,
        "<svg viewBox=\"0 0 8 8\" fill=\"red\"><g><path d=\"M0 0H8V8H0Z\"/></g></svg>",
        .{},
    );
    try testing.expectEqual(@as(u8, 255), through.r);
}

test "a transform on the root applies in user units" {
    const gpa = testing.allocator;
    // viewBox 8 units wide rendered at 32 pixels, so the scale is 4. A root
    // translate of 2 *user* units moves the shape 8 pixels, not 2 -- the
    // viewBox mapping is outside the document's own transforms.
    const src = "<svg viewBox=\"0 0 8 8\" transform=\"translate(2,0)\">" ++
        "<path d=\"M0 0H2V2H0Z\" fill=\"red\"/></svg>";
    var surface = try render(gpa, src, .{ .width = 32, .height = 32 });
    defer surface.deinit(gpa);
    try testing.expectEqual(@as(u8, 0), surface.getPixel(4, 4).?.rgba.a);
    try testing.expectEqual(@as(u8, 255), surface.getPixel(12, 4).?.rgba.a);
}

test "a malformed transform is refused, and an empty one is the identity" {
    const gpa = testing.allocator;
    try testing.expectError(error.BadTransform, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><path d=\"M0 0H8V8H0Z\" transform=\"bogus(1)\"/></svg>",
        .{},
    ));
    try testing.expectError(error.BadTransform, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><g transform=\"translate(\"><path d=\"M0 0H8V8H0Z\"/></g></svg>",
        .{},
    ));
    const identity = try middleOf(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><path d=\"M0 0H8V8H0Z\" transform=\"\"/></svg>",
        .{},
    );
    try testing.expectEqual(@as(u8, 255), identity.a);
}

test "groups nested past the limit are refused rather than overflowing" {
    const gpa = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "<svg viewBox=\"0 0 8 8\">");
    for (0..document.max_container_depth + 2) |_| try src.appendSlice(gpa, "<g>");
    try src.appendSlice(gpa, "<path d=\"M0 0H8V8H0Z\"/>");
    for (0..document.max_container_depth + 2) |_| try src.appendSlice(gpa, "</g>");
    try src.appendSlice(gpa, "</svg>");

    try testing.expectError(error.TooDeeplyNested, render(gpa, src.items, .{}));
}

test "a transform that puts a point past the rasterizer's reach is refused" {
    // Found by the fuzzer, and it was a *panic* rather than an error: z2d
    // reduces a polygon's extent to an i32, so a four-unit square scaled by
    // 1e300 is `@intFromFloat` on a value out of range. The matrix itself is
    // perfectly finite, which is why checking the matrix is not enough.
    const gpa = testing.allocator;
    try testing.expectError(error.CoordinateOutOfRange, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><path d=\"M0 0H4V4H0Z\" transform=\"scale(1e300)\"/></svg>",
        .{},
    ));
    // The same number written in the path data is *not* an error, because
    // z2d clamps a coordinate as it is added -- `H1e300` becomes 8388607. The
    // clamp is on the wrong side of the transform, which is the whole reason
    // the check above has to exist; see `document.max_coordinate`.
    //
    // Moving that clamp after the matrix looks like it would settle this, and
    // does not: it leaves a corner at the origin where it is and snaps the
    // rest to the bound, so `scale(1e10)` on a small square stops being far
    // away and covers the viewport instead. It was tried in the z2d fork and
    // reverted. Refusing here keeps the geometry honest.
    var clamped = try render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><path d=\"M0 0H1e300V1e300H0Z\"/></svg>",
        .{ .width = 8, .height = 8 },
    );
    defer clamped.deinit(gpa);
}
test "a transform that overflows to infinity is refused" {
    const gpa = testing.allocator;
    try testing.expectError(error.NonFiniteTransform, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><g transform=\"scale(1e300)\">" ++
            "<path d=\"M0 0H8V8H0Z\" transform=\"scale(1e300)\"/></g></svg>",
        .{},
    ));
}

test "a similarity transform is recognized, and a warped one is not" {
    try testing.expect(uniformScale(.identity).? == 1.0);
    try testing.expectApproxEqAbs(@as(f64, 3), uniformScale(try transform.parse("scale(3)")).?, 1e-12);
    // Rotation and translation do not change the scale.
    try testing.expectApproxEqAbs(
        @as(f64, 2),
        uniformScale(try transform.parse("translate(5,7) rotate(37) scale(2)")).?,
        1e-9,
    );
    // A reflection is still a similarity: it maps a circle to a circle.
    try testing.expectApproxEqAbs(@as(f64, 2), uniformScale(try transform.parse("scale(2,-2)")).?, 1e-12);
    // These are not.
    try testing.expectEqual(@as(?f64, null), uniformScale(try transform.parse("scale(3,1)")));
    try testing.expectEqual(@as(?f64, null), uniformScale(try transform.parse("skewX(20)")));
    try testing.expectEqual(@as(?f64, null), uniformScale(try transform.parse("scale(0)")));
}

fn dashesOf(raw: []const u8) ![]const f64 {
    const S = struct {
        var storage: [max_dashes]f64 = undefined;
    };
    // A square viewport of 40, whose normalized diagonal is 40 too; and a
    // font size of 10.
    const n = try readDashes(raw, .{ .width = 40, .height = 40, .font_size = 10 }, &S.storage);
    return S.storage[0..n];
}

test "a dash array is read, and an odd one is repeated" {
    try testing.expectEqualSlices(f64, &.{ 4, 2 }, try dashesOf("4 2"));
    try testing.expectEqualSlices(f64, &.{ 4, 2 }, try dashesOf("4,2"));
    // §11.4: an odd count is repeated, so `4` is four on and four off.
    try testing.expectEqualSlices(f64, &.{ 4, 4 }, try dashesOf("4"));
    try testing.expectEqualSlices(f64, &.{ 4, 2, 1, 4, 2, 1 }, try dashesOf("4,2,1"));
}

test "a dash is a length, with a unit or as a percentage" {
    // Ten percent of the diagonal, an em, and an inch in user units.
    try testing.expectEqualSlices(f64, &.{ 4, 10, 96, 4, 10, 96 }, try dashesOf("10% 1em 1in"));
    try testing.expectEqualSlices(f64, &.{ 2, 3 }, try dashesOf(" 2px , 3 "));
}

test "a dash array that is not one leaves the stroke solid" {
    for ([_][]const u8{ "", "   ", "none", "0", "0 0", "0,0,0", "-4 2", "abc" }) |raw| {
        try testing.expectEqual(@as(usize, 0), (try dashesOf(raw)).len);
    }
}

test "a dash array stops at the first value that is not a length" {
    // The same leniency a `points` list gets, and for the same reason: resvg
    // and every browser draw the dashes they managed to read.
    try testing.expectEqualSlices(f64, &.{ 4, 2 }, try dashesOf("4 2 bogus"));
}

test "a dash array longer than the ceiling is refused" {
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    for (0..max_dashes) |_| try long.appendSlice(testing.allocator, "1 ");
    var storage: [max_dashes]f64 = undefined;
    try testing.expectError(error.TooManyDashes, readDashes(long.items, .{ .width = 1, .height = 1 }, &storage));
}

test "a shape with no stroke named is not stroked" {
    const gpa = testing.allocator;
    // SVG's initial `stroke` is `none`, so unlike `fill` the caller's color
    // is *not* the default here -- a shape stroked without asking would put
    // lines in a picture the document does not have.
    var surface = try render(gpa, square(""), .{ .width = 20, .height = 20 });
    defer surface.deinit(gpa);
    var doc = try document.read(gpa, square(""));
    defer doc.deinit();
    var it = doc.paths();
    const only = (try it.next()).?.shape;
    try testing.expectEqual(@as(?color.Paint, null), only.stroke);
    try testing.expectEqual(@as(?Stroke, null), try resolveStroke(only, .{}));
}

test "a stroke of zero or negative width is not drawn" {
    const gpa = testing.allocator;
    for ([_][]const u8{
        "<svg viewBox=\"0 0 8 8\"><line x1=\"0\" y1=\"4\" x2=\"8\" y2=\"4\" stroke=\"red\" stroke-width=\"0\"/></svg>",
        "<svg viewBox=\"0 0 8 8\"><line x1=\"0\" y1=\"4\" x2=\"8\" y2=\"4\" stroke=\"red\" stroke-width=\"-3\"/></svg>",
        "<svg viewBox=\"0 0 8 8\"><line x1=\"0\" y1=\"4\" x2=\"8\" y2=\"4\" stroke=\"none\"/></svg>",
        "<svg viewBox=\"0 0 8 8\"><line x1=\"0\" y1=\"4\" x2=\"8\" y2=\"4\" stroke=\"red\" stroke-opacity=\"0\"/></svg>",
    }) |src| {
        var surface = try render(gpa, src, .{ .width = 16, .height = 16 });
        defer surface.deinit(gpa);
        for (0..16) |y| for (0..16) |x| {
            try testing.expectEqual(
                @as(u8, 0),
                surface.getPixel(@intCast(x), @intCast(y)).?.rgba.a,
            );
        };
    }
}

test "a stroked line finally draws something" {
    const gpa = testing.allocator;
    var surface = try render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><line x1=\"0\" y1=\"4\" x2=\"8\" y2=\"4\" stroke=\"red\" stroke-width=\"2\"/></svg>",
        .{ .width = 16, .height = 16 },
    );
    defer surface.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), surface.getPixel(8, 8).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), surface.getPixel(8, 1).?.rgba.a);
}

test "fill is painted first and the stroke over it" {
    const gpa = testing.allocator;
    var surface = try render(
        gpa,
        "<svg viewBox=\"0 0 16 16\"><rect x=\"4\" y=\"4\" width=\"8\" height=\"8\" " ++
            "fill=\"blue\" stroke=\"red\" stroke-width=\"4\"/></svg>",
        .{ .width = 16, .height = 16 },
    );
    defer surface.deinit(gpa);
    const middle = z2d.pixel.RGBA.fromPixel(surface.getPixel(8, 8).?).demultiply();
    const edge = z2d.pixel.RGBA.fromPixel(surface.getPixel(4, 8).?).demultiply();
    try testing.expectEqual(@as(u8, 255), middle.b);
    try testing.expectEqual(@as(u8, 255), edge.r);
}

test "a stroke style this reader does not know is refused" {
    const gpa = testing.allocator;
    const line = "<svg viewBox=\"0 0 8 8\"><line x1=\"0\" y1=\"4\" x2=\"8\" y2=\"4\" stroke=\"red\" ";
    try testing.expectError(error.BadStrokeStyle, render(
        gpa,
        line ++ "stroke-linecap=\"ROUND\"/></svg>",
        .{},
    ));
    try testing.expectError(error.BadStrokeStyle, render(
        gpa,
        line ++ "stroke-linejoin=\"bogus\"/></svg>",
        .{},
    ));
    try testing.expectError(error.BadStrokeStyle, render(
        gpa,
        line ++ "stroke-miterlimit=\"wide\"/></svg>",
        .{},
    ));
    // A miter limit below one is clamped rather than refused, which is what
    // resvg does: `0.5` draws exactly what `1` draws.
    var surface = try render(gpa, line ++ "stroke-miterlimit=\"0.5\"/></svg>", .{});
    defer surface.deinit(gpa);
}

test "an entity reference in an attribute value is resolved" {
    const gpa = testing.allocator;
    // `&#90;` is `Z`, so this closes the subpath and fills a square. Without
    // decoding it reaches the path parser as five literal characters and is
    // `error.UnknownCommand`.
    var surface = try render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><path d=\"M0 0H8V8H0&#90;\" fill=\"red\"/></svg>",
        .{ .width = 16, .height = 16 },
    );
    defer surface.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), surface.getPixel(8, 8).?.rgba.a);
}

test "a reference is resolved in every kind of attribute value" {
    const gpa = testing.allocator;
    // A color, a number, a length, a transform, a `points` list and a dash
    // array -- the parsed ones through the reader's buffer and the borrowed
    // ones where they are drawn.
    const cases = [_][]const u8{
        // `&#114;ed` is `red`.
        "<svg viewBox=\"0 0 8 8\"><rect width=\"8\" height=\"8\" fill=\"&#114;ed\"/></svg>",
        // `&#56;` is `8`.
        "<svg viewBox=\"0 0 8 8\"><rect width=\"&#56;\" height=\"8\" fill=\"red\"/></svg>",
        // A transform list.
        "<svg viewBox=\"0 0 8 8\"><rect width=\"8\" height=\"8\" fill=\"red\" transform=\"translate(&#48;,0)\"/></svg>",
        // A `points` list, decoded with an allocator rather than a buffer.
        "<svg viewBox=\"0 0 8 8\"><polygon points=\"0,0 8,0 8,&#56; 0,8\" fill=\"red\"/></svg>",
    };
    for (cases) |src| {
        var surface = try render(gpa, src, .{ .width = 16, .height = 16 });
        defer surface.deinit(gpa);
        try testing.expectEqual(@as(u8, 255), surface.getPixel(8, 8).?.rgba.a);
    }

    // And a dash array, which is read where the stroke is resolved.
    var dashed = try render(
        gpa,
        "<svg viewBox=\"0 0 16 16\"><line x1=\"0\" y1=\"8\" x2=\"16\" y2=\"8\" " ++
            "stroke=\"red\" stroke-width=\"4\" stroke-dasharray=\"&#52; 2\"/></svg>",
        .{ .width = 16, .height = 16 },
    );
    defer dashed.deinit(gpa);
    // Dashed rather than solid: something along the line is unpainted.
    var gaps: usize = 0;
    for (0..16) |x| {
        if (dashed.getPixel(@intCast(x), 8).?.rgba.a == 0) gaps += 1;
    }
    try testing.expect(gaps > 0);
}

test "an entity nobody declared is refused rather than drawn as text" {
    const gpa = testing.allocator;
    try testing.expectError(error.UnknownEntity, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><rect width=\"8\" height=\"8\" fill=\"&nosuch;\"/></svg>",
        .{},
    ));
    try testing.expectError(error.UnknownEntity, render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><path d=\"M0 0H8V8H0&nosuch;\"/></svg>",
        .{},
    ));
}

test "a path past the node limit is refused" {
    try testing.expectError(error.PathTooComplex, render(testing.allocator, icon, .{
        .limits = .{ .max_path_nodes = 2 },
    }));
}

test "draw paints into a surface somebody else made" {
    const gpa = testing.allocator;
    var surface = try z2d.Surface.initPixel(
        .{ .rgb = .{ .r = 0, .g = 0, .b = 0 } },
        gpa,
        64,
        32,
    );
    defer surface.deinit(gpa);

    try draw(gpa, &surface, icon, .{
        .x = 32,
        .y = 0,
        .width = 32,
        .height = 32,
    }, .{ .fill = .{ .rgb = .{ .r = 0, .g = 255, .b = 0 } } });

    // Painted on the right half and not on the left.
    try testing.expectEqual(@as(u8, 255), surface.getPixel(48, 16).?.rgb.g);
    try testing.expectEqual(@as(u8, 0), surface.getPixel(16, 16).?.rgb.g);
}

/// Records what a document asked for, and answers nothing.
///
/// Enough for every question here that is about the *request* rather than the
/// glyphs: which families were offered and in what order, and what weight and
/// style went with them. Answering nothing means the render ends in
/// `NoFontSupplied`, which is fine -- by then the asking has happened, and it
/// is what these tests are looking at.
///
/// The alternative would be a font to draw with, and a unit test has none it
/// can count on: `SVG_TEST_FONT` is what the devshell sets, and the tests have
/// to pass outside it too.
/// `tests/oracle` is where text is checked against a real face, against resvg,
/// with both given the same file.
const Asked = struct {
    /// Copied rather than borrowed. A request's `family` points into the
    /// document's arena, which `render` releases before it returns, so
    /// keeping the slice and reading it afterwards is a use-after-free -- and
    /// one that showed up as a crash rather than as a wrong answer.
    var storage: [8][64]u8 = undefined;
    var lengths: [8]usize = undefined;
    var count: usize = 0;
    var weight: u16 = 0;
    var italic: bool = false;

    fn resolve(ctx: ?*anyopaque, req: FontRequest) ?[]const u8 {
        _ = ctx;
        if (count < storage.len) {
            const n = @min(req.family.len, storage[count].len);
            @memcpy(storage[count][0..n], req.family[0..n]);
            lengths[count] = n;
            count += 1;
        }
        weight = req.weight;
        italic = req.italic;
        return null;
    }

    fn family(i: usize) []const u8 {
        return storage[i][0..lengths[i]];
    }

    fn reset() void {
        count = 0;
        weight = 0;
        italic = false;
    }

    fn resolver() FontResolver {
        return .{ .ctx = null, .resolve = Asked.resolve };
    }
};

test "text is refused when there is no font to draw it with" {
    const gpa = testing.allocator;
    const src = "<svg viewBox=\"0 0 32 32\"><text x=\"2\" y=\"20\" font-size=\"12\">hi</text></svg>";

    // No resolver at all.
    try testing.expectError(error.NoFontSupplied, render(gpa, src, .{}));

    // And a resolver that answers nothing, not even a default: refused rather
    // than drawn with the text missing, which would be a picture that looks
    // finished and is not.
    Asked.reset();
    try testing.expectError(error.NoFontSupplied, render(gpa, src, .{
        .fonts = Asked.resolver(),
    }));
}

test "the font-family list is offered in order, then the default" {
    Asked.reset();
    _ = render(
        testing.allocator,
        "<svg viewBox=\"0 0 32 32\"><text x=\"2\" y=\"20\" font-size=\"12\"" ++
            " font-family=\"'Fancy One', Second , Third\">hi</text></svg>",
        .{ .fonts = Asked.resolver() },
    ) catch {};

    // §10.10's list is a preference order, so each name is offered in turn --
    // trimmed and unquoted -- and the empty one at the end is the request for
    // whatever the resolver calls its default.
    try testing.expectEqual(@as(usize, 4), Asked.count);
    try testing.expectEqualStrings("Fancy One", Asked.family(0));
    try testing.expectEqualStrings("Second", Asked.family(1));
    try testing.expectEqualStrings("Third", Asked.family(2));
    try testing.expectEqualStrings("", Asked.family(3));
}

test "a document naming no family asks only for the default" {
    Asked.reset();
    _ = render(
        testing.allocator,
        "<svg viewBox=\"0 0 32 32\"><text x=\"2\" y=\"20\" font-size=\"12\">hi</text></svg>",
        .{ .fonts = Asked.resolver() },
    ) catch {};
    try testing.expectEqual(@as(usize, 1), Asked.count);
    try testing.expectEqualStrings("", Asked.family(0));
}

test "a font request carries the weight and the style" {
    for ([_]struct { attrs: []const u8, weight: u16, italic: bool }{
        .{ .attrs = "", .weight = 400, .italic = false },
        .{ .attrs = " font-weight=\"bold\"", .weight = 700, .italic = false },
        .{ .attrs = " font-weight=\"600\"", .weight = 600, .italic = false },
        .{ .attrs = " font-style=\"italic\"", .weight = 400, .italic = true },
        // `oblique` is a slanted upright rather than a true italic, and a
        // resolver asked for one and given the other is closer than one asked
        // for nothing.
        .{ .attrs = " font-style=\"oblique\"", .weight = 400, .italic = true },
        .{ .attrs = " font-weight=\"bold\" font-style=\"italic\"", .weight = 700, .italic = true },
    }) |case| {
        Asked.reset();
        const src = try std.fmt.allocPrint(
            testing.allocator,
            "<svg viewBox=\"0 0 32 32\"><text x=\"2\" y=\"20\" font-size=\"12\"{s}>hi</text></svg>",
            .{case.attrs},
        );
        defer testing.allocator.free(src);
        _ = render(testing.allocator, src, .{ .fonts = Asked.resolver() }) catch {};
        try testing.expectEqual(case.weight, Asked.weight);
        try testing.expectEqual(case.italic, Asked.italic);
    }
}

test "a font property is inherited through a container" {
    Asked.reset();
    _ = render(
        testing.allocator,
        "<svg viewBox=\"0 0 32 32\"><g font-family=\"Outer\" font-weight=\"bold\">" ++
            "<text x=\"2\" y=\"20\" font-size=\"12\">hi</text></g></svg>",
        .{ .fonts = Asked.resolver() },
    ) catch {};
    try testing.expectEqualStrings("Outer", Asked.family(0));
    try testing.expectEqual(@as(u16, 700), Asked.weight);
}

test "a text property the reader cannot read is refused" {
    const gpa = testing.allocator;
    for ([_]struct { attrs: []const u8, want: anyerror }{
        .{ .attrs = " text-anchor=\"center\"", .want = error.BadTextAnchor },
        .{ .attrs = " font-weight=\"heavy\"", .want = error.BadFontWeight },
        .{ .attrs = " font-weight=\"0\"", .want = error.BadFontWeight },
        .{ .attrs = " font-style=\"slanted\"", .want = error.BadFontStyle },
    }) |case| {
        const src = try std.fmt.allocPrint(
            gpa,
            "<svg viewBox=\"0 0 32 32\"><text x=\"2\" y=\"20\"{s}>hi</text></svg>",
            .{case.attrs},
        );
        defer gpa.free(src);
        try testing.expectError(case.want, render(gpa, src, .{ .fonts = Asked.resolver() }));
    }
}

test "whitespace in a text run is collapsed" {
    const gpa = testing.allocator;
    for ([_]struct { raw: []const u8, want: []const u8 }{
        .{ .raw = "  hello   world  ", .want = "hello world" },
        .{ .raw = "\n    indented\n    across lines\n  ", .want = "indented across lines" },
        .{ .raw = "\t\ttabs\tbetween\t", .want = "tabs between" },
        .{ .raw = "", .want = "" },
        .{ .raw = "   ", .want = "" },
        .{ .raw = "one", .want = "one" },
    }) |case| {
        const got = try collapseWhitespace(gpa, case.raw, false, false);
        defer gpa.free(got);
        try testing.expectEqualStrings(case.want, got);
    }
}

test "a run keeps the spaces at its edges it is told to" {
    const gpa = testing.allocator;
    for ([_]struct { raw: []const u8, lead: bool, trail: bool, want: []const u8 }{
        .{ .raw = "  a  b  ", .lead = true, .trail = true, .want = " a b " },
        .{ .raw = "a", .lead = true, .trail = false, .want = " a" },
        // A trailing space needs something to trail.
        .{ .raw = "   ", .lead = false, .trail = true, .want = "" },
    }) |case| {
        const got = try collapseWhitespace(gpa, case.raw, case.lead, case.trail);
        defer gpa.free(got);
        try testing.expectEqualStrings(case.want, got);
    }
}

test "a node budget too small to draw with is refused, not overflowed" {
    const gpa = testing.allocator;

    // Found by the fuzzer, through a `<pattern>`. Several builders produce a
    // fixed number of nodes whatever the budget says -- there is no sensible
    // half-drawn rectangle -- so the budget can be overshot, and subtracting
    // past zero in a `usize` is an integer overflow rather than an error.
    for ([_][]const u8{
        "<svg viewBox=\"0 0 8 8\"><rect width=\"8\" height=\"8\"/></svg>",
        "<svg viewBox=\"0 0 8 8\"><circle cx=\"4\" cy=\"4\" r=\"3\"/></svg>",
        "<svg viewBox=\"0 0 8 8\"><ellipse cx=\"4\" cy=\"4\" rx=\"3\" ry=\"2\"/></svg>",
    }) |src| {
        try testing.expectError(error.PathTooComplex, render(gpa, src, .{
            .width = 8,
            .height = 8,
            .limits = .{ .max_path_nodes = 2 },
        }));
    }

    // And the way the fuzzer reached it: a pattern spends one budget across
    // every cell of its lattice, so a fine enough one drains it to nearly
    // nothing and the next rectangle asks for five.
    try testing.expectError(error.PathTooComplex, render(
        gpa,
        "<svg viewBox=\"0 0 32 32\"><pattern id=\"p\" width=\"2\" height=\"2\"" ++
            " patternUnits=\"userSpaceOnUse\"><rect width=\"1\" height=\"1\"/></pattern>" ++
            "<rect width=\"32\" height=\"32\" fill=\"url(#p)\"/></svg>",
        .{ .width = 32, .height = 32, .limits = .{ .max_path_nodes = 40 } },
    ));

    // A budget that is enough still draws.
    var fine = try render(
        gpa,
        "<svg viewBox=\"0 0 8 8\"><rect width=\"8\" height=\"8\" fill=\"black\"/></svg>",
        .{ .width = 8, .height = 8, .limits = .{ .max_path_nodes = 64 } },
    );
    defer fine.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), fine.getPixel(4, 4).?.rgba.a);
}

test "the node ceiling is what keeps text from outrunning the budget" {
    // Text is the one builder whose size the document chooses freely -- a run
    // is as many nodes as its glyphs need -- so it consults the ceiling before
    // appending rather than after, which is what the other builders that can
    // overshoot do not. Checked here directly, because drawing a glyph needs
    // a font and a unit test has none it can count on: `SVG_TEST_FONT` is
    // what the devshell sets, and the tests have to pass outside it too.
    const gpa = testing.allocator;
    var p: z2d.Path = .empty;
    defer p.deinit(gpa);
    try p.moveTo(gpa, 0, 0);
    try p.lineTo(gpa, 1, 1);

    // `max_nodes` is what this build may add, so with two already there and a
    // budget of six, six more fit and seven do not.
    try withinBudget(&p, 6, .{ .max_nodes = 6 });
    try testing.expectError(error.PathTooComplex, withinBudget(&p, 7, .{ .max_nodes = 6 }));
    // Adding nothing always fits, even with nothing left.
    try withinBudget(&p, 0, .{ .max_nodes = 0 });
    try testing.expectError(error.PathTooComplex, withinBudget(&p, 1, .{ .max_nodes = 0 }));
    // A budget so large that the ceiling would wrap is still a budget, and
    // saturating rather than wrapping is what keeps it one.
    try withinBudget(&p, 1 << 40, .{ .max_nodes = std.math.maxInt(usize) });
}

test "an Arc measures a path and answers points along it" {
    const gpa = testing.allocator;
    var arc: Arc = .{};
    defer arc.deinit(gpa);

    // A right-angled path: ten across, then ten down.
    try arc.add(gpa, 0, 0);
    try arc.add(gpa, 10, 0);
    try arc.add(gpa, 10, 10);
    try testing.expectApproxEqAbs(@as(f64, 20), arc.total(), 1e-9);

    // Along the first leg, heading east.
    const a = arc.at(5).?;
    try testing.expectApproxEqAbs(@as(f64, 5), a.x, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0), a.y, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0), a.angle, 1e-9);

    // Along the second, heading south -- which is a quarter turn in SVG's
    // coordinates, where y grows downwards.
    const b = arc.at(15).?;
    try testing.expectApproxEqAbs(@as(f64, 10), b.x, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 5), b.y, 1e-9);
    try testing.expectApproxEqAbs(std.math.pi / 2.0, b.angle, 1e-9);

    // Both ends are on the path; past either is not, which is §10.13's rule
    // for a glyph that simply is not rendered.
    try testing.expect(arc.at(0) != null);
    try testing.expect(arc.at(20) != null);
    try testing.expect(arc.at(-0.5) == null);
    try testing.expect(arc.at(20.5) == null);

    // A repeated point adds no length and leaves no segment without a
    // direction to take a tangent from.
    try arc.add(gpa, 10, 10);
    try testing.expectApproxEqAbs(@as(f64, 20), arc.total(), 1e-9);
    try testing.expectEqual(@as(usize, 3), arc.xs.items.len);
}

test "flattening a curve gets its length about right" {
    const gpa = testing.allocator;

    // A quarter circle of radius ten, as the cubic that approximates one.
    // The cubic is not exactly a circle, so its length is not exactly
    // `pi * r / 2` either -- it is within a fraction of a percent, and so is
    // the flattening, which is far finer than a glyph's placement can show.
    const k = 0.5522847498307936;
    var p: z2d.Path = .empty;
    defer p.deinit(gpa);
    try p.moveTo(gpa, 10, 0);
    try p.curveTo(gpa, 10, 10 * k, 10 * k, 10, 0, 10);

    var arc: Arc = .{};
    defer arc.deinit(gpa);
    try flatten(gpa, p.nodes.items, &arc);

    const truth = std.math.pi * 10.0 / 2.0;
    try testing.expectApproxEqRel(truth, arc.total(), 0.002);
}

test "only the first subpath of a textPath's shape is followed" {
    const gpa = testing.allocator;
    // §10.13 lays text along *the* path, and gives no rule for where one
    // subpath ends and the next begins, so the first is what is followed.
    var p: z2d.Path = .empty;
    defer p.deinit(gpa);
    try p.moveTo(gpa, 0, 0);
    try p.lineTo(gpa, 6, 0);
    try p.moveTo(gpa, 100, 100);
    try p.lineTo(gpa, 200, 100);

    var arc: Arc = .{};
    defer arc.deinit(gpa);
    try flatten(gpa, p.nodes.items, &arc);
    try testing.expectApproxEqAbs(@as(f64, 6), arc.total(), 1e-9);
}

// -- images ------------------------------------------------------------------

const quad_png = bitmap.fixtures.quad_png;
const checker_png = bitmap.fixtures.checker_png;

fn renderImage(gpa: Allocator, body: []const u8, vb_w: u32, vb_h: u32, opts: Options) Error!z2d.Surface {
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.print(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {d} {d}\">{s}</svg>", .{ vb_w, vb_h, body });
    var o = opts;
    o.width = vb_w;
    o.height = vb_h;
    return render(gpa, src.items, o);
}

fn rgbaAt(sfc: *z2d.Surface, x: i32, y: i32) z2d.pixel.RGBA {
    return sfc.getPixel(x, y).?.rgba;
}

const opaque_red: z2d.pixel.RGBA = .{ .r = 255, .g = 0, .b = 0, .a = 255 };
const opaque_green: z2d.pixel.RGBA = .{ .r = 0, .g = 255, .b = 0, .a = 255 };
const opaque_blue: z2d.pixel.RGBA = .{ .r = 0, .g = 0, .b = 255, .a = 255 };
const transparent: z2d.pixel.RGBA = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

test "an image fills its rectangle, each pixel where the picture puts it" {
    const gpa = testing.allocator;
    var sfc = try renderImage(gpa, "<image href=\"" ++ quad_png ++
        "\" width=\"8\" height=\"8\" image-rendering=\"optimizeSpeed\"/>", 8, 8, .{});
    defer sfc.deinit(gpa);
    try testing.expectEqual(opaque_red, rgbaAt(&sfc, 1, 1));
    try testing.expectEqual(opaque_green, rgbaAt(&sfc, 6, 1));
    try testing.expectEqual(opaque_blue, rgbaAt(&sfc, 1, 6));
    try testing.expectEqual(transparent, rgbaAt(&sfc, 6, 6));
    // Hard edges: the last red column is still red, the next is green.
    try testing.expectEqual(opaque_red, rgbaAt(&sfc, 3, 0));
    try testing.expectEqual(opaque_green, rgbaAt(&sfc, 4, 0));
}

test "smooth sampling blends across the middle and holds at the edges" {
    const gpa = testing.allocator;
    var sfc = try renderImage(gpa, "<image href=\"" ++ quad_png ++ "\" width=\"8\" height=\"8\"/>", 8, 8, .{});
    defer sfc.deinit(gpa);
    // The corners are past the outermost pixel centers, where there is
    // nothing further to blend with.
    try testing.expectEqual(opaque_red, rgbaAt(&sfc, 0, 0));
    try testing.expectEqual(opaque_green, rgbaAt(&sfc, 7, 0));
    try testing.expectEqual(opaque_blue, rgbaAt(&sfc, 0, 7));
    // Across the middle of the top row, red gives way to green.
    const mid = rgbaAt(&sfc, 3, 0);
    try testing.expect(mid.r > 0 and mid.r < 255 and mid.g > 0 and mid.g < 255);
}

test "an image is fitted into its rectangle by preserveAspectRatio" {
    const gpa = testing.allocator;
    // `meet`, centered: the square picture is eight wide in a sixteen-wide
    // rectangle, so four columns are left on each side.
    {
        var sfc = try renderImage(gpa, "<image href=\"" ++ quad_png ++
            "\" width=\"16\" height=\"8\" image-rendering=\"pixelated\"/>", 16, 8, .{});
        defer sfc.deinit(gpa);
        try testing.expectEqual(transparent, rgbaAt(&sfc, 1, 1));
        try testing.expectEqual(opaque_red, rgbaAt(&sfc, 5, 1));
        try testing.expectEqual(opaque_green, rgbaAt(&sfc, 10, 1));
        try testing.expectEqual(transparent, rgbaAt(&sfc, 14, 1));
    }
    // `slice`: sixteen square in a rectangle eight high, so it overflows by
    // four above and below and is cut to the rectangle.
    {
        var sfc = try renderImage(gpa, "<image href=\"" ++ quad_png ++
            "\" y=\"4\" width=\"16\" height=\"8\" preserveAspectRatio=\"xMidYMid slice\"" ++
            " image-rendering=\"pixelated\"/>", 16, 16, .{});
        defer sfc.deinit(gpa);
        try testing.expectEqual(transparent, rgbaAt(&sfc, 2, 2));
        try testing.expectEqual(opaque_red, rgbaAt(&sfc, 2, 5));
        try testing.expectEqual(opaque_blue, rgbaAt(&sfc, 2, 10));
        try testing.expectEqual(transparent, rgbaAt(&sfc, 2, 14));
    }
    // `none` stretches.
    {
        var sfc = try renderImage(gpa, "<image href=\"" ++ quad_png ++
            "\" width=\"16\" height=\"8\" preserveAspectRatio=\"none\" image-rendering=\"pixelated\"/>", 16, 8, .{});
        defer sfc.deinit(gpa);
        try testing.expectEqual(opaque_red, rgbaAt(&sfc, 1, 1));
        try testing.expectEqual(opaque_green, rgbaAt(&sfc, 14, 1));
    }
}

test "an auto size is the picture's own, or what the other side implies" {
    const gpa = testing.allocator;
    {
        var sfc = try renderImage(gpa, "<image href=\"" ++ quad_png ++ "\"/>", 4, 4, .{});
        defer sfc.deinit(gpa);
        try testing.expectEqual(opaque_red, rgbaAt(&sfc, 0, 0));
        try testing.expectEqual(transparent, rgbaAt(&sfc, 3, 3));
        try testing.expectEqual(transparent, rgbaAt(&sfc, 2, 0));
    }
    {
        var sfc = try renderImage(gpa, "<image href=\"" ++ quad_png ++
            "\" width=\"4\" image-rendering=\"pixelated\"/>", 8, 8, .{});
        defer sfc.deinit(gpa);
        try testing.expectEqual(opaque_blue, rgbaAt(&sfc, 0, 3));
        try testing.expectEqual(transparent, rgbaAt(&sfc, 0, 5));
    }
}

test "an image's opacity, clip and bounding box are its own" {
    const gpa = testing.allocator;
    {
        var sfc = try renderImage(gpa, "<image href=\"" ++ quad_png ++
            "\" width=\"8\" height=\"8\" opacity=\"0.5\"/>", 8, 8, .{});
        defer sfc.deinit(gpa);
        const px = rgbaAt(&sfc, 0, 0);
        try testing.expect(@abs(@as(i32, px.a) - 128) <= 1);
        try testing.expect(@abs(@as(i32, px.r) - 128) <= 1);
    }
    // The left half of the image's own rectangle, in bounding-box units.
    {
        var sfc = try renderImage(
            gpa,
            "<clipPath id=\"c\" clipPathUnits=\"objectBoundingBox\"><rect width=\"0.5\" height=\"1\"/></clipPath>" ++
                "<image href=\"" ++ quad_png ++ "\" x=\"8\" width=\"8\" height=\"8\"" ++
                " clip-path=\"url(#c)\" image-rendering=\"pixelated\"/>",
            16,
            8,
            .{},
        );
        defer sfc.deinit(gpa);
        try testing.expectEqual(opaque_red, rgbaAt(&sfc, 9, 1));
        try testing.expectEqual(transparent, rgbaAt(&sfc, 13, 1));
    }
    // And a group holding an auto-sized one measures it from its header.
    {
        var sfc = try renderImage(
            gpa,
            "<clipPath id=\"c\" clipPathUnits=\"objectBoundingBox\"><rect width=\"0.5\" height=\"1\"/></clipPath>" ++
                "<g clip-path=\"url(#c)\"><image href=\"" ++ quad_png ++ "\" transform=\"scale(4)\"" ++
                " image-rendering=\"pixelated\"/></g>",
            8,
            8,
            .{},
        );
        defer sfc.deinit(gpa);
        try testing.expectEqual(opaque_red, rgbaAt(&sfc, 1, 1));
        try testing.expectEqual(transparent, rgbaAt(&sfc, 5, 1));
    }
}

test "every format z2dimg reads is drawn" {
    const gpa = testing.allocator;
    const cases = [_]struct { href: []const u8, want: z2d.pixel.RGBA, tolerance: i32 }{
        .{
            .href = bitmap.fixtures.jpeg,
            .want = .{ .r = 128, .g = 64, .b = 32, .a = 255 },
            .tolerance = 3,
        },
        .{
            .href = bitmap.fixtures.webp,
            .want = .{ .r = 0, .g = 128, .b = 255, .a = 255 },
            .tolerance = 0,
        },
        .{
            .href = bitmap.fixtures.gif,
            .want = .{ .r = 255, .g = 255, .b = 0, .a = 255 },
            .tolerance = 0,
        },
    };
    for (cases) |case| {
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(gpa);
        try src.print(gpa, "<image href=\"{s}\" width=\"4\" height=\"4\"/>", .{case.href});
        var sfc = try renderImage(gpa, src.items, 4, 4, .{});
        defer sfc.deinit(gpa);
        const px = rgbaAt(&sfc, 2, 2);
        try testing.expect(@abs(@as(i32, px.r) - case.want.r) <= case.tolerance);
        try testing.expect(@abs(@as(i32, px.g) - case.want.g) <= case.tolerance);
        try testing.expect(@abs(@as(i32, px.b) - case.want.b) <= case.tolerance);
        try testing.expectEqual(case.want.a, px.a);
    }
}

test "a picture drawn small is reduced first, so it averages rather than aliases" {
    const gpa = testing.allocator;
    // Sixteen alternating pixels drawn into eight: each device pixel covers
    // one black and one white, and smooth sampling says so everywhere.
    var smooth = try renderImage(gpa, "<image href=\"" ++ checker_png ++ "\" width=\"8\" height=\"8\"/>", 8, 8, .{});
    defer smooth.deinit(gpa);
    for (0..8) |y| for (0..8) |x| {
        const px = rgbaAt(&smooth, @intCast(x), @intCast(y));
        try testing.expect(@abs(@as(i32, px.r) - 128) <= 1);
    };
    // Nearest takes one of the two, which is the aliasing the reduction is for.
    var nearest = try renderImage(gpa, "<image href=\"" ++ checker_png ++
        "\" width=\"8\" height=\"8\" image-rendering=\"optimizeSpeed\"/>", 8, 8, .{});
    defer nearest.deinit(gpa);
    const px = rgbaAt(&nearest, 3, 3);
    try testing.expect(px.r == 0 or px.r == 255);
}

test "a picture is decoded once however often it is drawn" {
    const gpa = testing.allocator;
    // A `<use>` twice and a pattern of many cells, all of one `<image>`, under
    // a budget of one decode.
    var sfc = try renderImage(
        gpa,
        "<defs><image id=\"p\" href=\"" ++ quad_png ++ "\" width=\"2\" height=\"2\"/>" ++
            "<pattern id=\"t\" width=\"2\" height=\"2\" patternUnits=\"userSpaceOnUse\"><use href=\"#p\"/></pattern></defs>" ++
            "<use href=\"#p\"/><use href=\"#p\" x=\"2\"/>" ++
            "<rect y=\"4\" width=\"16\" height=\"4\" fill=\"url(#t)\"/>",
        16,
        8,
        .{ .limits = .{ .max_images = 1 } },
    );
    defer sfc.deinit(gpa);
    try testing.expectEqual(opaque_red, rgbaAt(&sfc, 2, 0));
    try testing.expect(rgbaAt(&sfc, 8, 4).r > 200);
}

test "an image inside a mask masks by its luminance" {
    const gpa = testing.allocator;
    var sfc = try renderImage(
        gpa,
        "<mask id=\"m\"><image href=\"" ++ checker_png ++
            "\" width=\"8\" height=\"8\"/></mask>" ++
            "<rect width=\"8\" height=\"8\" fill=\"black\" mask=\"url(#m)\"/>",
        8,
        8,
        .{},
    );
    defer sfc.deinit(gpa);
    try testing.expect(@abs(@as(i32, rgbaAt(&sfc, 4, 4).a) - 128) <= 2);
}

test "every way an image can be refused is its own error" {
    const gpa = testing.allocator;
    const Case = struct { body: []const u8, err: anyerror, limits: Limits = .{} };
    const cases = [_]Case{
        .{ .body = "<image href=\"a.png\" width=\"4\" height=\"4\"/>", .err = error.UnresolvedImage },
        .{ .body = "<image href=\"data:image/png;base64\" width=\"4\" height=\"4\"/>", .err = error.BadDataUrl },
        .{ .body = "<image href=\"data:image/png,hello\" width=\"4\" height=\"4\"/>", .err = error.UnsupportedImageFormat },
        // An SVG is drawn, and one that says nothing of its size is refused
        // as a document saying nothing of its size is.
        .{ .body = "<image href=\"data:image/svg+xml,&lt;svg/>\" width=\"4\" height=\"4\"/>", .err = error.NoSize },
        .{ .body = "<image href=\"data:;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAAC\" width=\"4\" height=\"4\"/>", .err = error.BadImageData },
        .{ .body = "<image href=\"" ++ quad_png ++ "\" image-rendering=\"fuzzy\"/>", .err = error.BadImageRendering },
        .{
            .body = "<image href=\"" ++ quad_png ++ "\"/>",
            .err = error.EmbeddedImageTooLarge,
            .limits = .{ .max_image_pixels = 3 },
        },
        .{
            .body = "<image href=\"" ++ quad_png ++ "\"/><image href=\"" ++ quad_png ++ "\"/>",
            .err = error.TooManyImages,
            .limits = .{ .max_images = 1 },
        },
    };
    for (cases) |case| {
        try testing.expectError(case.err, renderImage(gpa, case.body, 4, 4, .{ .limits = case.limits }));
    }
}

test "a resolver answers for a picture named by anything but a data URL" {
    const gpa = testing.allocator;
    const Ctx = struct {
        png: []const u8,
        fn resolve(ctx: ?*anyopaque, href: []const u8) ?[]const u8 {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            return if (std.mem.eql(u8, href, "quad.png")) self.png else null;
        }
    };
    const b64 = quad_png["data:image/png;base64,".len..];
    var buf: [128]u8 = undefined;
    const n = try std.base64.standard.Decoder.calcSizeForSlice(b64);
    try std.base64.standard.Decoder.decode(buf[0..n], b64);
    var ctx: Ctx = .{ .png = buf[0..n] };

    var sfc = try renderImage(gpa, "<image href=\"quad.png\" width=\"4\" height=\"4\" image-rendering=\"pixelated\"/>", 4, 4, .{
        .images = .{ .ctx = &ctx, .resolve = Ctx.resolve },
    });
    defer sfc.deinit(gpa);
    try testing.expectEqual(opaque_red, rgbaAt(&sfc, 0, 0));
    try testing.expectError(error.UnresolvedImage, renderImage(gpa, "<image href=\"other.png\" width=\"4\" height=\"4\"/>", 4, 4, .{
        .images = .{ .ctx = &ctx, .resolve = Ctx.resolve },
    }));
}

test "an element whose layer is refused frees its clip once" {
    const gpa = testing.allocator;
    // `Layers.open` frees the clip it is handed when it refuses, and each
    // caller used to free it again from an `errdefer`. A shape, a group and
    // an image each take that path, and each must come back as the refusal
    // rather than as a double free.
    const clip = "<svg viewBox=\"0 0 8 8\"><clipPath id=\"c\"><rect width=\"4\" height=\"4\"/></clipPath>";
    for ([_][]const u8{
        clip ++ "<rect width=\"8\" height=\"8\" clip-path=\"url(#c)\"/></svg>",
        clip ++ "<g clip-path=\"url(#c)\"><rect width=\"8\" height=\"8\"/></g></svg>",
        clip ++ "<image href=\"" ++ quad_png ++ "\" width=\"8\" height=\"8\" clip-path=\"url(#c)\"/></svg>",
    }) |src| {
        try testing.expectError(
            error.TooManyLayers,
            render(gpa, src, .{ .width = 8, .height = 8, .limits = .{ .max_layers = 0 } }),
        );
    }
}

test "a region in user space defaults to percentages of the viewport" {
    const gpa = testing.allocator;
    // §14.4's and §15.7.5's `-10%`, `-10%`, `120%`, `120%` are percentages
    // in user space as much as in bounding-box units. Taken as the fractions
    // they are stored as, the region was a tenth of a unit from the origin
    // and a little over one unit across -- masking nearly everything away and
    // cutting a blur down to a speck.
    {
        var sfc = try render(gpa, "<svg viewBox=\"0 0 20 20\"><mask id=\"m\" maskUnits=\"userSpaceOnUse\">" ++
            "<rect width=\"20\" height=\"20\" fill=\"#808080\"/></mask>" ++
            "<rect width=\"20\" height=\"20\" fill=\"black\" mask=\"url(#m)\"/></svg>", .{ .width = 20, .height = 20 });
        defer sfc.deinit(gpa);
        try testing.expect(@abs(@as(i32, sfc.getPixel(10, 10).?.rgba.a) - 128) <= 1);
        try testing.expect(@abs(@as(i32, sfc.getPixel(18, 18).?.rgba.a) - 128) <= 1);
    }
    {
        var sfc = try render(gpa, "<svg viewBox=\"0 0 20 20\"><filter id=\"f\" filterUnits=\"userSpaceOnUse\">" ++
            "<feGaussianBlur stdDeviation=\"1.5\"/></filter>" ++
            "<rect x=\"5\" y=\"5\" width=\"10\" height=\"10\" filter=\"url(#f)\"/></svg>", .{ .width = 20, .height = 20 });
        defer sfc.deinit(gpa);
        // The middle of the square, far from the origin, and the blur
        // spilling past its edge.
        try testing.expect(sfc.getPixel(10, 10).?.rgba.a > 200);
        try testing.expect(sfc.getPixel(4, 10).?.rgba.a > 0);
    }
}

test "a use's own opacity and clip apply to what it draws" {
    const gpa = testing.allocator;
    var sfc = try render(gpa, "<svg viewBox=\"0 0 20 10\"><defs><rect id=\"r\" width=\"8\" height=\"8\" fill=\"black\"/>" ++
        "<clipPath id=\"c\"><rect width=\"4\" height=\"8\"/></clipPath></defs>" ++
        "<use href=\"#r\" opacity=\"0.5\"/><use href=\"#r\" x=\"10\" clip-path=\"url(#c)\"/></svg>", .{ .width = 20, .height = 10 });
    defer sfc.deinit(gpa);
    try testing.expect(@abs(@as(i32, sfc.getPixel(4, 4).?.rgba.a) - 128) <= 1);
    // The clip moves with the `<use>`'s `x`: the left half of the second one.
    try testing.expectEqual(@as(u8, 255), sfc.getPixel(11, 4).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), sfc.getPixel(16, 4).?.rgba.a);
}

test "a hidden shape paints nothing, and a visible child of a hidden group does" {
    const gpa = testing.allocator;
    var sfc = try render(gpa, "<svg viewBox=\"0 0 20 10\"><g visibility=\"hidden\">" ++
        "<rect width=\"10\" height=\"10\" fill=\"black\"/>" ++
        "<rect x=\"10\" width=\"10\" height=\"10\" fill=\"black\" visibility=\"visible\"/>" ++
        "</g></svg>", .{ .width = 20, .height = 10 });
    defer sfc.deinit(gpa);
    try testing.expectEqual(@as(u8, 0), sfc.getPixel(5, 5).?.rgba.a);
    try testing.expectEqual(@as(u8, 255), sfc.getPixel(15, 5).?.rgba.a);
}

test "a hidden child of a clip path cuts nothing" {
    const gpa = testing.allocator;
    var sfc = try render(gpa, "<svg viewBox=\"0 0 20 10\"><clipPath id=\"c\">" ++
        "<rect width=\"10\" height=\"10\"/>" ++
        "<rect x=\"10\" width=\"10\" height=\"10\" visibility=\"hidden\"/>" ++
        "</clipPath><rect width=\"20\" height=\"10\" fill=\"black\" clip-path=\"url(#c)\"/></svg>", .{ .width = 20, .height = 10 });
    defer sfc.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), sfc.getPixel(5, 5).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), sfc.getPixel(15, 5).?.rgba.a);
}

test "markers go on every vertex, facing the path" {
    const gpa = testing.allocator;
    var sfc = try render(gpa, "<svg viewBox=\"0 0 30 10\"><marker id=\"m\" markerUnits=\"userSpaceOnUse\" " ++
        "markerWidth=\"4\" markerHeight=\"4\" refX=\"0\" refY=\"2\" orient=\"auto\"><rect width=\"4\" height=\"4\"/></marker>" ++
        "<path d=\"M5 5 L15 5 L25 5\" style=\"marker: url(#m)\"/></svg>", .{ .width = 30, .height = 10 });
    defer sfc.deinit(gpa);
    // Each one starts on its vertex and runs along the line.
    for ([_]i32{ 6, 16, 26 }) |x| try testing.expectEqual(@as(u8, 255), sfc.getPixel(x, 5).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), sfc.getPixel(3, 5).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), sfc.getPixel(11, 5).?.rgba.a);
}

test "a marker scales with the stroke in strokeWidth units" {
    const gpa = testing.allocator;
    var sfc = try render(gpa, "<svg viewBox=\"0 0 20 20\"><marker id=\"m\" markerWidth=\"2\" markerHeight=\"2\" refX=\"1\" refY=\"1\">" ++
        "<rect width=\"2\" height=\"2\"/></marker>" ++
        "<path d=\"M10 10 L10 10\" stroke-width=\"4\" marker-start=\"url(#m)\"/></svg>", .{ .width = 20, .height = 20 });
    defer sfc.deinit(gpa);
    // Two by two, four times over: eight across, centered on the vertex.
    try testing.expectEqual(@as(u8, 255), sfc.getPixel(6, 10).?.rgba.a);
    try testing.expectEqual(@as(u8, 255), sfc.getPixel(13, 10).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), sfc.getPixel(4, 10).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), sfc.getPixel(15, 10).?.rgba.a);
}

test "a marker met again inside itself draws nothing more" {
    const gpa = testing.allocator;
    var sfc = try render(gpa, "<svg viewBox=\"0 0 30 10\"><g style=\"marker: url(#m)\"><marker id=\"m\" markerUnits=\"userSpaceOnUse\" " ++
        "markerWidth=\"4\" markerHeight=\"4\" refX=\"2\" refY=\"2\"><path d=\"M0 2 L4 2\" stroke=\"black\" stroke-width=\"4\"/></marker>" ++
        "<path d=\"M5 5 L25 5\"/></g></svg>", .{ .width = 30, .height = 10 });
    defer sfc.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), sfc.getPixel(5, 5).?.rgba.a);
    try testing.expectEqual(@as(u8, 255), sfc.getPixel(24, 5).?.rgba.a);
}

test "markers are refused past the budget, and from anything but a marker" {
    const gpa = testing.allocator;
    const doc = "<svg viewBox=\"0 0 10 10\"><marker id=\"m\"><rect width=\"1\" height=\"1\"/></marker>" ++
        "<polyline points=\"0 0 1 1 2 2 3 3\" style=\"marker: url(#m)\"/></svg>";
    var limits: Limits = .{};
    limits.max_markers = 3;
    try testing.expectError(error.TooManyMarkers, render(gpa, doc, .{ .width = 10, .height = 10, .limits = limits }));
    limits.max_markers = 4;
    var sfc = try render(gpa, doc, .{ .width = 10, .height = 10, .limits = limits });
    sfc.deinit(gpa);
    try testing.expectError(error.BadMarker, render(gpa, "<svg viewBox=\"0 0 10 10\"><rect id=\"r\" width=\"1\" height=\"1\"/>" ++
        "<path d=\"M0 0 L5 5\" marker-end=\"url(#r)\"/></svg>", .{ .width = 10, .height = 10 }));
    try testing.expectError(error.UnknownReference, render(gpa, "<svg viewBox=\"0 0 10 10\">" ++
        "<path d=\"M0 0 L5 5\" marker-end=\"url(#nothing)\"/></svg>", .{ .width = 10, .height = 10 }));
}

test "an feImage draws a picture into its subregion, an element where it is, and nothing for nothing" {
    const gpa = testing.allocator;
    // A one-pixel red PNG, fitted into the left half.
    const png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==";
    var sfc = try render(gpa, "<svg viewBox=\"0 0 20 10\"><filter id=\"f\" filterUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"20\" height=\"10\">" ++
        "<feImage href=\"" ++ png ++ "\" width=\"10\" preserveAspectRatio=\"none\"/></filter>" ++
        "<rect width=\"1\" height=\"1\" filter=\"url(#f)\"/></svg>", .{ .width = 20, .height = 10 });
    defer sfc.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), sfc.getPixel(5, 5).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), sfc.getPixel(15, 5).?.rgba.a);

    var el = try render(gpa, "<svg viewBox=\"0 0 20 10\"><defs><rect id=\"r\" x=\"12\" width=\"4\" height=\"10\"/></defs>" ++
        "<filter id=\"f\" filterUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"20\" height=\"10\"><feImage href=\"#r\"/></filter>" ++
        "<filter id=\"g\" filterUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"20\" height=\"10\"><feImage href=\"#nothing\"/></filter>" ++
        "<rect width=\"1\" height=\"1\" filter=\"url(#f)\"/><rect width=\"10\" height=\"10\" filter=\"url(#g)\"/></svg>", .{ .width = 20, .height = 10 });
    defer el.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), el.getPixel(14, 5).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), el.getPixel(4, 5).?.rgba.a);
}

test "an feImage of an element that filters itself with it is bounded" {
    const gpa = testing.allocator;
    try testing.expectError(error.TooManyMaskHops, render(gpa, "<svg viewBox=\"0 0 8 8\">" ++
        "<filter id=\"f\"><feImage href=\"#r\"/></filter><rect id=\"r\" width=\"4\" height=\"4\" filter=\"url(#f)\"/></svg>", .{ .width = 8, .height = 8 }));
}

test "font metrics scale to the size, and default where the face is silent" {
    // A face recording everything, at 2048 units to the em, drawn at 16.
    const full = textMetrics(.{
        .underline_position = -150,
        .underline_thickness = 100,
        .strikeout_position = 600,
        .strikeout_size = 90,
        .subscript_y_offset = 300,
        .superscript_y_offset = 700,
        .x_height = 1100,
    }, 2048, 1900, -500, 16);
    const k = 16.0 / 2048.0;
    try testing.expectApproxEqAbs(1900 * k, full.ascent, 1e-9);
    try testing.expectApproxEqAbs(-500 * k, full.descent, 1e-9);
    try testing.expectApproxEqAbs(-150 * k, full.underline_position, 1e-9);
    try testing.expectApproxEqAbs(90 * k, full.strikeout_thickness, 1e-9);
    try testing.expectApproxEqAbs(700 * k, full.superscript, 1e-9);

    // And one recording nothing.
    const bare = textMetrics(.{}, 1000, 800, -200, 10);
    try testing.expectApproxEqAbs(-10.0 / 9.0, bare.underline_position, 1e-9);
    try testing.expectApproxEqAbs(10.0 / 12.0, bare.underline_thickness, 1e-9);
    try testing.expectApproxEqAbs(0.45 * 10, bare.x_height, 1e-9);
    try testing.expectApproxEqAbs(0.45 * 10.0 / 2.0, bare.strikeout_position, 1e-9);
    // The strikeout is as thick as the underline when nothing says.
    try testing.expectApproxEqAbs(bare.underline_thickness, bare.strikeout_thickness, 1e-9);
    try testing.expectApproxEqAbs(2, bare.subscript, 1e-9);
    try testing.expectApproxEqAbs(4, bare.superscript, 1e-9);
}

test "word spacing goes after word separators, letter spacing after everything" {
    const run: shapes.Text = .{
        .utf8 = "",
        .x = null,
        .y = null,
        .dx = 0,
        .dy = 0,
        .owner = undefined,
        .element = undefined,
        .starts_element = false,
        .rotate = null,
        .text_length = null,
        .on_path = null,
        .letter_spacing = 1,
        .word_spacing = 10,
    };
    try testing.expectEqual(@as(f64, 1), spacingAfter(run, "a"));
    try testing.expectEqual(@as(f64, 11), spacingAfter(run, " "));
    try testing.expectEqual(@as(f64, 11), spacingAfter(run, "\u{a0}"));
    try testing.expectEqual(@as(f64, 11), spacingAfter(run, "\u{1361}"));
    try testing.expectEqual(@as(f64, 1), spacingAfter(run, "\t"));
}

test "a caller's stylesheet recolors and outlines a picture without editing it" {
    // A square in the middle of a 24-unit box, with nothing said about paint.
    const plain =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path d="M6 6H18V18H6Z"/></svg>
    ;
    var surface = try render(testing.allocator, plain, .{
        .width = 48,
        .height = 48,
        .background = .{ .rgb = .{ .r = 0, .g = 0, .b = 0 } },
        .stylesheets = &.{"path { fill: #00ff00; stroke: #0000ff; stroke-width: 2 }"},
    });
    defer surface.deinit(testing.allocator);

    // The inside is the sheet's fill rather than the caller's default.
    try testing.expectEqual(@as(u8, 255), surface.getPixel(24, 24).?.rgb.g);
    // The edge, at 12 pixels, is under a stroke two units -- four pixels --
    // wide, so a pixel just inside it is the stroke's color.
    const edge = surface.getPixel(13, 24).?.rgb;
    try testing.expectEqual(@as(u8, 255), edge.b);
    try testing.expectEqual(@as(u8, 0), edge.g);
}

test "a caller's stylesheet outweighs an attribute, and loses a tie to the document's own" {
    const attributed =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path fill="#0000ff" d="M0 0H24V24H0Z"/></svg>
    ;
    var over = try render(testing.allocator, attributed, .{
        .stylesheets = &.{"path { fill: #ff0000 }"},
    });
    defer over.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 255), over.getPixel(12, 12).?.rgba.r);

    const styled =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><style>path { fill: #0000ff }</style><path d="M0 0H24V24H0Z"/></svg>
    ;
    var tie = try render(testing.allocator, styled, .{
        .stylesheets = &.{"path { fill: #ff0000 }"},
    });
    defer tie.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 255), tie.getPixel(12, 12).?.rgba.b);
    try testing.expectEqual(@as(u8, 0), tie.getPixel(12, 12).?.rgba.r);
}

test "a non-scaling stroke is as wide as it says in the surface's pixels" {
    const gpa = testing.allocator;
    // Thirty-two units shown at sixty-four pixels, and a rectangle stretched
    // four times across: its sides are x=8 and x=56, its top y=4.
    const src = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 32 16\" width=\"64\" height=\"32\">" ++
        "<rect x=\"1\" y=\"2\" width=\"6\" height=\"10\" transform=\"scale(4 1)\" fill=\"none\" stroke=\"black\" stroke-width=\"2\" {s}/></svg>";
    const Case = struct { attr: []const u8, scale: u32, side: usize, top: usize };
    for ([_]Case{
        // Two pixels on every side, whatever the transform and the viewBox
        // do.
        .{ .attr = "vector-effect=\"non-scaling-stroke\"", .scale = 1, .side = 2, .top = 2 },
        // And still two drawn at twice the document's size: the surface's
        // pixels, as Inkscape draws it and as Chrome draws an `<img>` of it.
        .{ .attr = "vector-effect=\"non-scaling-stroke\"", .scale = 2, .side = 2, .top = 2 },
        // And the ordinary stroke, stretched with its rectangle, as resvg
        // and Inkscape both draw it.
        .{ .attr = "", .scale = 1, .side = 16, .top = 4 },
    }) |c| {
        var buf: [512]u8 = undefined;
        var sfc = try render(gpa, try std.fmt.bufPrint(&buf, src, .{c.attr}), .{ .width = 64 * c.scale, .height = 32 * c.scale });
        defer sfc.deinit(gpa);
        const k: i32 = @intCast(c.scale);
        // Across the left side at mid-height, and down through the top at
        // mid-width.
        var side: usize = 0;
        var x: i32 = 0;
        while (x < 32 * k) : (x += 1) {
            if (sfc.getPixel(x, 14 * k).?.rgba.a > 128) side += 1;
        }
        var top: usize = 0;
        var y: i32 = 0;
        while (y < 10 * k) : (y += 1) {
            if (sfc.getPixel(32 * k, y).?.rgba.a > 128) top += 1;
        }
        try testing.expectEqual(c.side, side);
        try testing.expectEqual(c.top, top);
    }
}

test "a gradient under a transform that collapses the plane draws nothing, and frees its stops" {
    // Found by the fuzzer: the stops were built and then dropped when the
    // placement turned out to have no inverse.
    const gpa = testing.allocator;
    var sfc = try render(gpa, "<svg viewBox=\"0 0 8 8\"><linearGradient id=\"g\"><stop stop-color=\"red\"/><stop offset=\"1\" stop-color=\"blue\"/></linearGradient>" ++
        "<path d=\"M1 1 L2 6\" stroke=\"url(#g)\" transform=\"scale(3 0)\"/></svg>", .{ .width = 8, .height = 8 });
    defer sfc.deinit(gpa);
    try testing.expectEqual(@as(u8, 0), sfc.getPixel(4, 4).?.rgba.a);
}

test "CSS Color 4 reaches every property a color is written in" {
    const gpa = testing.allocator;
    var sfc = try render(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 4 1\">" ++
        "<linearGradient id=\"g\"><stop stop-color=\"lab(50% 40 -20)\"/><stop offset=\"1\" stop-color=\"lab(50% 40 -20)\"/></linearGradient>" ++
        "<filter id=\"f\" x=\"0\" y=\"0\" width=\"1\" height=\"1\"><feFlood flood-color=\"color(srgb 0.2 0.4 0.6)\"/></filter>" ++
        "<rect width=\"1\" height=\"1\" fill=\"oklch(70% 0.15 150)\"/>" ++
        "<rect x=\"1\" width=\"1\" height=\"1\" style=\"color: hsl(0.5turn 50% 50%)\" fill=\"currentColor\"/>" ++
        "<rect x=\"2\" width=\"1\" height=\"1\" fill=\"url(#g)\"/>" ++
        "<rect x=\"3\" width=\"1\" height=\"1\" filter=\"url(#f)\"/></svg>", .{ .width = 4, .height = 1 });
    defer sfc.deinit(gpa);
    // The values from the color tests; the flood goes through linearRGB and
    // back, which is where a level can go.
    const want = [4][3]u8{ .{ 76, 184, 106 }, .{ 64, 191, 191 }, .{ 171, 90, 154 }, .{ 51, 102, 153 } };
    for (want, 0..) |rgb, x| {
        const px = sfc.getPixel(@intCast(x), 0).?.rgba;
        for (rgb, [3]u8{ px.r, px.g, px.b }) |w, h| {
            if (@abs(@as(i16, w) - @as(i16, h)) > 1) {
                std.debug.print("x={d}: {d},{d},{d}\n", .{ x, px.r, px.g, px.b });
                return error.TestExpectedEqual;
            }
        }
    }
    try testing.expectError(error.UnsupportedColorMix, render(gpa, "<svg viewBox=\"0 0 1 1\"><rect width=\"1\" height=\"1\" " ++
        "filter=\"drop-shadow(1px 1px color-mix(in srgb, currentColor, red))\"/></svg>", .{ .width = 1, .height = 1 }));
}

test "CSS transforms, origins and boxes land where Chrome puts them" {
    // Each box is what Chrome 140 painted for the same document, as an
    // `<img>` at 40 by 40: the extent of the pixels more than half covered.
    // Allowed a pixel either way, for where two rasterizers put an edge.
    const gpa = testing.allocator;
    const Case = struct { name: []const u8, sheet: []const u8, body: []const u8, box: [4]i32 };
    for ([_]Case{
        .{ .name = "attr translate", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" transform=\"translate(5)\"/>", .box = .{ 15, 10, 25, 20 } },
        .{ .name = "style px", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" style=\"transform: translate(5px)\"/>", .box = .{ 15, 10, 25, 20 } },
        .{ .name = "sheet two", .sheet = ".s{transform: translate(5px, 10px)}", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" class=\"s\"/>", .box = .{ 15, 20, 25, 30 } },
        .{ .name = "view-box %", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" style=\"transform: translate(50%)\"/>", .box = .{ 30, 10, 40, 20 } },
        .{ .name = "fill-box %", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" style=\"transform-box: fill-box; transform: translate(50%)\"/>", .box = .{ 15, 10, 25, 20 } },
        .{ .name = "attr origin", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" transform=\"scale(2)\" transform-origin=\"15 15\"/>", .box = .{ 5, 5, 25, 25 } },
        .{ .name = "center view-box", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" transform=\"scale(2)\" style=\"transform-origin: center\"/>", .box = .{ 0, 0, 20, 20 } },
        .{ .name = "center fill-box", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" transform=\"scale(2)\" style=\"transform-box: fill-box; transform-origin: center\"/>", .box = .{ 5, 5, 25, 25 } },
        .{ .name = "fill-box default origin", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" transform=\"scale(2)\" style=\"transform-box: fill-box\"/>", .box = .{ 10, 10, 30, 30 } },
        .{ .name = "origin on attr rotate", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" transform=\"rotate(90 15 15)\" style=\"transform-origin: 5px 5px\"/>", .box = .{ 20, 10, 30, 20 } },
        .{ .name = "list order", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" style=\"transform: scale(0.5) translate(10px, 10px)\"/>", .box = .{ 10, 10, 15, 15 } },
        .{ .name = "skewX", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" style=\"transform: skewX(45deg)\"/>", .box = .{ 21, 10, 39, 20 } },
        .{ .name = "matrix", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" style=\"transform: matrix(1, 0, 0, 1, 5, 5)\"/>", .box = .{ 15, 15, 25, 25 } },
        .{ .name = "group fill-box", .sheet = "", .body = "<g style=\"transform-box: fill-box; transform-origin: center; transform: scale(2)\"><rect x=\"10\" y=\"10\" width=\"10\" height=\"10\"/><rect x=\"25\" y=\"25\" width=\"5\" height=\"5\"/></g>", .box = .{ 0, 0, 40, 40 } },
        .{ .name = "nested view-box", .sheet = "", .body = "<svg x=\"0\" y=\"0\" width=\"40\" height=\"40\" viewBox=\"0 0 20 20\"><rect x=\"5\" y=\"5\" width=\"5\" height=\"5\" style=\"transform-origin: center; transform: scale(2)\"/></svg>", .box = .{ 0, 0, 20, 20 } },
        .{ .name = "none wins", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" transform=\"translate(5)\" style=\"transform: none\"/>", .box = .{ 10, 10, 20, 20 } },
        .{ .name = "use fill-box", .sheet = "", .body = "<defs><rect id=\"r\" x=\"10\" y=\"10\" width=\"10\" height=\"10\"/></defs><use href=\"#r\" x=\"5\" style=\"transform-box: fill-box; transform-origin: center; transform: scale(2)\"/>", .box = .{ 15, 5, 35, 25 } },
        .{ .name = "bottom right fill-box", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" transform=\"scale(2)\" style=\"transform-box: fill-box; transform-origin: bottom right\"/>", .box = .{ 0, 0, 20, 20 } },
        .{ .name = "em", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" style=\"font-size: 10px; transform: translate(1em)\"/>", .box = .{ 20, 10, 30, 20 } },
        .{ .name = "rotate turn origin", .sheet = "", .body = "<rect x=\"10\" y=\"10\" width=\"10\" height=\"10\" style=\"transform: rotate(0.25turn) scale(0.5, 1); transform-origin: 15px 15px\"/>", .box = .{ 10, 13, 20, 17 } },
    }) |c| {
        var buf: [1024]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf, "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"40\" viewBox=\"0 0 40 40\"><style>{s}</style>{s}</svg>", .{ c.sheet, c.body });
        var sfc = try render(gpa, src, .{ .width = 40, .height = 40 });
        defer sfc.deinit(gpa);
        var got = [4]i32{ 40, 40, 0, 0 };
        var y: i32 = 0;
        while (y < 40) : (y += 1) {
            var x: i32 = 0;
            while (x < 40) : (x += 1) {
                if (sfc.getPixel(x, y).?.rgba.a <= 128) continue;
                got = .{ @min(got[0], x), @min(got[1], y), @max(got[2], x + 1), @max(got[3], y + 1) };
            }
        }
        for (c.box, got) |want, have| {
            if (@abs(want - have) > 1) {
                std.debug.print("{s}: {any}, Chrome {any}\n", .{ c.name, got, c.box });
                return error.TestExpectedEqual;
            }
        }
    }
}

test "fill-box measures text through the rasterizer, and its failure is the real one" {
    const gpa = testing.allocator;
    // The walk cannot lay text out, so it asks the rasterizer; with a
    // resolver that answers nothing the measuring fails for want of a font,
    // and that is what comes out -- not the walk's stand-in for it.
    Asked.reset();
    try testing.expectError(error.NoFontSupplied, render(gpa, "<svg viewBox=\"0 0 8 8\">" ++
        "<g style=\"transform-box: fill-box; transform-origin: center; transform: scale(2)\"><rect width=\"1\" height=\"1\"/>" ++
        "<text font-family=\"Measured\">a</text></g></svg>", .{ .fonts = Asked.resolver() }));
    try testing.expectEqualStrings("Measured", Asked.family(0));
    // The box reached through a `<use>` excludes its `x` and `y`, and a box
    // measured once is the box however many times it is asked for.
    var sfc = try render(gpa, "<svg viewBox=\"0 0 40 10\"><defs><g id=\"g\" style=\"transform-box: fill-box; transform-origin: center; transform: scale(0.5)\">" ++
        "<rect width=\"10\" height=\"10\"/></g></defs><use href=\"#g\"/><use href=\"#g\" x=\"20\"/></svg>", .{ .width = 40, .height = 10 });
    defer sfc.deinit(gpa);
    for ([_]i32{ 5, 25 }) |x| try testing.expectEqual(@as(u8, 255), sfc.getPixel(x, 5).?.rgba.a);
    for ([_]i32{ 1, 21, 9, 29 }) |x| try testing.expectEqual(@as(u8, 0), sfc.getPixel(x, 5).?.rgba.a);
}

test "what transform, transform-origin and transform-box cannot read is refused" {
    const gpa = testing.allocator;
    const Case = struct { style: []const u8, want: anyerror };
    for ([_]Case{
        .{ .style = "transform: translate(5)", .want = error.BadTransform },
        .{ .style = "transform: rotateY(10deg)", .want = error.UnsupportedTransform },
        .{ .style = "transform: scale(2); transform-origin: left left", .want = error.BadTransformOrigin },
        .{ .style = "transform: scale(2); transform-origin: top 1px", .want = error.BadTransformOrigin },
        .{ .style = "transform: scale(2); transform-origin: 1px 2px 3px 4px", .want = error.BadTransformOrigin },
        .{ .style = "transform: scale(2); transform-box: padding-box", .want = error.BadTransformBox },
        .{ .style = "transform: scale(2); transform-box: stroke-box", .want = error.UnsupportedTransformBox },
    }) |c| {
        var buf: [256]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf, "<svg viewBox=\"0 0 8 8\"><rect width=\"1\" height=\"1\" style=\"{s}\"/></svg>", .{c.style});
        testing.expectError(c.want, render(gpa, src, .{})) catch |err| {
            std.debug.print("{s}\n", .{c.style});
            return err;
        };
    }
}

test "a paint's fallback is painted when its reference is no paint server" {
    const gpa = testing.allocator;
    // §11.2: an element that is not a gradient or a pattern is as invalid a
    // reference as one that is not there. Chrome paints the fallback; resvg
    // paints nothing, which is why tests/oracle does not hold this case.
    var sfc = try render(gpa, "<svg viewBox=\"0 0 1 1\"><rect id=\"r\" width=\"0\" height=\"0\"/>" ++
        "<rect width=\"1\" height=\"1\" fill=\"url(#r) #000080\"/></svg>", .{ .width = 1, .height = 1 });
    defer sfc.deinit(gpa);
    try testing.expectEqual(@as(u8, 128), sfc.getPixel(0, 0).?.rgba.b);
    // Without a fallback it is still refused, where it is painted.
    try testing.expectError(error.UnsupportedPaintServer, render(gpa, "<svg viewBox=\"0 0 1 1\"><rect id=\"r\" width=\"0\" height=\"0\"/>" ++
        "<rect width=\"1\" height=\"1\" fill=\"url(#r)\"/></svg>", .{ .width = 1, .height = 1 }));
}

test "an SVG is drawn as a picture, fitted, and on its own terms" {
    const gpa = testing.allocator;
    // A picture twice as wide as it is tall, fitted into a square under the
    // default `xMidYMid meet`: a band across the middle, cut to the square.
    const wide = "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='20' height='10'%3E" ++
        "%3Crect width='20' height='10' fill='%23f00'/%3E%3C/svg%3E";
    var sfc = try render(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 8 8\"><image width=\"8\" height=\"8\" href=\"" ++ wide ++ "\"/></svg>", .{ .width = 8, .height = 8 });
    defer sfc.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), sfc.getPixel(4, 4).?.rgba.r);
    try testing.expectEqual(@as(u8, 0), sfc.getPixel(4, 0).?.rgba.a);
    try testing.expectEqual(@as(u8, 0), sfc.getPixel(4, 7).?.rgba.a);

    // With no size of its own, an `<image>` takes the picture's.
    var auto = try render(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 40 20\"><image href=\"" ++ wide ++ "\"/></svg>", .{ .width = 40, .height = 20 });
    defer auto.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), auto.getPixel(19, 9).?.rgba.r);
    try testing.expectEqual(@as(u8, 0), auto.getPixel(21, 9).?.rgba.a);

    // The caller's stylesheet is for the caller's document, and its resolver
    // is not asked on the picture's behalf.
    var styled = try render(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 8 8\"><image width=\"8\" height=\"8\" href=\"" ++ wide ++ "\"/></svg>", .{
        .width = 8,
        .height = 8,
        .stylesheets = &.{"rect { fill: blue }"},
    });
    defer styled.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), styled.getPixel(4, 4).?.rgba.r);
    const Anything = struct {
        fn resolve(_: ?*anyopaque, _: []const u8) ?[]const u8 {
            return "<svg xmlns='http://www.w3.org/2000/svg' width='1' height='1'><image width='1' height='1' href='again.svg'/></svg>";
        }
    };
    try testing.expectError(error.UnresolvedImage, render(gpa, "<svg viewBox=\"0 0 8 8\"><image width=\"8\" height=\"8\" href=\"outer.svg\"/></svg>", .{
        .width = 8,
        .height = 8,
        .images = .{ .resolve = Anything.resolve },
    }));
}

test "pictures inside pictures are bounded" {
    const gpa = testing.allocator;
    // Five SVGs deep, each the picture of the one outside it, which is one
    // more than the nesting a mask or a pattern may reach.
    var buf: [4096]u8 = undefined;
    var inner: []const u8 = "<svg xmlns='http://www.w3.org/2000/svg' width='1' height='1'><rect width='1' height='1'/></svg>";
    var storage: [6][4096]u8 = undefined;
    for (0..5) |i| {
        var escaped: std.ArrayList(u8) = .empty;
        defer escaped.deinit(gpa);
        for (inner) |c| switch (c) {
            '<' => try escaped.appendSlice(gpa, "%3C"),
            '>' => try escaped.appendSlice(gpa, "%3E"),
            '%' => try escaped.appendSlice(gpa, "%25"),
            '\'' => try escaped.appendSlice(gpa, "%27"),
            '#' => try escaped.appendSlice(gpa, "%23"),
            ' ' => try escaped.appendSlice(gpa, "%20"),
            else => try escaped.append(gpa, c),
        };
        inner = try std.fmt.bufPrint(&storage[i], "<svg xmlns='http://www.w3.org/2000/svg' width='1' height='1'><image width='1' height='1' href='data:image/svg+xml,{s}'/></svg>", .{escaped.items});
    }
    const doc = try std.fmt.bufPrint(&buf, "{s}", .{inner});
    try testing.expectError(error.TooManyMaskHops, render(gpa, doc, .{ .width = 1, .height = 1 }));
}

test "a run is split into whole characters, or refused, whatever its bytes" {
    // Found by the fuzzer once it had a font to lay text out with: a run
    // that ended part way through a character was cut into a slice shorter
    // than its first byte promised, and decoding that asserted rather than
    // answered. Every slice is one well-formed character now, or the run is
    // `BadFont`, as z2d's shaper would call it.
    var prng: std.Random.DefaultPrng = .init(1234);
    const r = prng.random();
    const run: shapes.Text = .{ .utf8 = "", .x = null, .y = null, .dx = 0, .dy = 0, .owner = undefined, .element = undefined, .starts_element = false, .rotate = null, .text_length = null, .on_path = null, .letter_spacing = 1, .word_spacing = 10 };
    var buf: [12]u8 = undefined;
    for (0..200_000) |_| {
        const n = r.intRangeAtMost(usize, 1, buf.len);
        for (buf[0..n]) |*b| b.* = if (r.boolean()) r.intRangeAtMost(u8, 0x80, 0xFF) else r.int(u8);
        var bounds: std.ArrayListUnmanaged(usize) = .empty;
        defer bounds.deinit(testing.allocator);
        splitCodepoints(testing.allocator, buf[0..n], &bounds) catch continue;
        for (0..bounds.items.len - 1) |i| {
            const glyph = buf[0..n][bounds.items[i]..bounds.items[i + 1]];
            if (glyph.len == 0 or glyph.len > 4) {
                std.debug.print("bad slice {any} from {any}\n", .{ bounds.items, buf[0..n] });
                return error.BadSlice;
            }
            _ = spacingAfter(run, glyph);
        }
    }
}

test "a style element's media query is asked about the size it is drawn at, and the caller's scheme" {
    const gpa = testing.allocator;
    // As Chrome draws it as an `<img>`: the narrow sheet at 64 pixels and not
    // at 256, print never, and the dark one when the caller says dark.
    const src = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"64\" height=\"64\" viewBox=\"0 0 8 8\">" ++
        "<style>rect { fill: blue }</style><style media=\"(max-width: 100px)\">rect { fill: red }</style>" ++
        "<style media=\"print\">rect { fill: green }</style><style media=\"(prefers-color-scheme: dark)\">circle { fill: white }</style>" ++
        "<rect width=\"8\" height=\"4\"/><circle cx=\"4\" cy=\"6\" r=\"2\" fill=\"black\"/></svg>";
    const Case = struct { size: u32, scheme: css.media.ColorScheme, rect: [3]u8, circle: [3]u8 };
    for ([_]Case{
        .{ .size = 64, .scheme = .light, .rect = .{ 255, 0, 0 }, .circle = .{ 0, 0, 0 } },
        .{ .size = 256, .scheme = .light, .rect = .{ 0, 0, 255 }, .circle = .{ 0, 0, 0 } },
        .{ .size = 64, .scheme = .dark, .rect = .{ 255, 0, 0 }, .circle = .{ 255, 255, 255 } },
    }) |c| {
        var sfc = try render(gpa, src, .{ .width = c.size, .height = c.size, .color_scheme = c.scheme });
        defer sfc.deinit(gpa);
        const k: i32 = @intCast(c.size / 8);
        const r = sfc.getPixel(4 * k, k).?.rgba;
        const o = sfc.getPixel(4 * k, 6 * k).?.rgba;
        try testing.expectEqualSlices(u8, &c.rect, &.{ r.r, r.g, r.b });
        try testing.expectEqualSlices(u8, &c.circle, &.{ o.r, o.g, o.b });
    }
}

test "the structural and logical pseudo-classes, and @media, draw as Chrome draws them" {
    // A square per selector: structural, logical, attribute and namespaced
    // ones, `:empty`, and `@media` blocks asked about the drawn size and the
    // color scheme, nested among them. Each color is what Chrome 140 draws
    // for the same document as an `<img>` at that size and in that scheme.
    const gpa = testing.allocator;
    const src = "<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:s=\"http://www.w3.org/2000/svg\" width=\"160\" height=\"40\" viewBox=\"0 0 16 4\"><style>\n@namespace s url(http://www.w3.org/2000/svg);\nrect { fill: gray }\ng > rect:first-child { fill: red }\ng > rect:nth-child(3) { fill: blue }\ng > rect:last-child { fill: green }\ng > rect:nth-child(2 of .a) { fill: orange }\nrect:not(.a):nth-of-type(5) { fill: purple }\nrect:is(.b, .c) { fill: teal }\nrect:where(.d) { fill: navy }\nrect[data-k^=pre] { fill: gold }\nrect[data-k$=post] { fill: pink }\nrect[data-k*=mid] { fill: brown }\nrect[data-k=\"CASE\" i] { fill: lime }\n:root > s|g > s|rect.e { fill: olive }\ncircle:empty { fill: maroon }\n@media (max-width: 200px) { rect.f { fill: black } }\n@media (min-width: 201px) { rect.f { fill: white } }\n@media (prefers-color-scheme: dark) { rect.g { fill: cyan } }\n@media print { rect.g { fill: red } }\n@media screen { @media (max-width: 200px) { rect.h { fill: coral } } }\n</style><g><rect x=\"0\" width=\"1\" height=\"4\"/><rect x=\"1\" width=\"1\" height=\"4\" class=\"a\"/><rect x=\"2\" width=\"1\" height=\"4\"/><rect x=\"3\" width=\"1\" height=\"4\" class=\"a\"/><rect x=\"4\" width=\"1\" height=\"4\"/><rect x=\"5\" width=\"1\" height=\"4\" class=\"b\"/><rect x=\"6\" width=\"1\" height=\"4\" class=\"d\"/><rect x=\"7\" width=\"1\" height=\"4\" data-k=\"prefix\"/><rect x=\"8\" width=\"1\" height=\"4\" data-k=\"the-post\"/><rect x=\"9\" width=\"1\" height=\"4\" data-k=\"amidst\"/><rect x=\"10\" width=\"1\" height=\"4\" data-k=\"case\"/><rect x=\"11\" width=\"1\" height=\"4\" class=\"e\"/><rect x=\"12\" width=\"1\" height=\"4\" class=\"f\"/><rect x=\"13\" width=\"1\" height=\"4\" class=\"g\"/><rect x=\"14\" width=\"1\" height=\"4\" class=\"h\"/><circle cx=\"15.5\" cy=\"2\" r=\"0.5\"/></g></svg>";
    const Case = struct { size: u32, scheme: css.media.ColorScheme, colors: [16][3]u8 };
    for ([_]Case{
        .{ .size = 160, .scheme = .light, .colors = .{ .{ 255, 0, 0 }, .{ 128, 128, 128 }, .{ 0, 0, 255 }, .{ 255, 165, 0 }, .{ 128, 0, 128 }, .{ 0, 128, 128 }, .{ 0, 0, 128 }, .{ 255, 215, 0 }, .{ 255, 192, 203 }, .{ 165, 42, 42 }, .{ 0, 255, 0 }, .{ 128, 128, 0 }, .{ 0, 0, 0 }, .{ 128, 128, 128 }, .{ 255, 127, 80 }, .{ 128, 0, 0 } } },
        .{ .size = 320, .scheme = .light, .colors = .{ .{ 255, 0, 0 }, .{ 128, 128, 128 }, .{ 0, 0, 255 }, .{ 255, 165, 0 }, .{ 128, 0, 128 }, .{ 0, 128, 128 }, .{ 0, 0, 128 }, .{ 255, 215, 0 }, .{ 255, 192, 203 }, .{ 165, 42, 42 }, .{ 0, 255, 0 }, .{ 128, 128, 0 }, .{ 255, 255, 255 }, .{ 128, 128, 128 }, .{ 128, 128, 128 }, .{ 128, 0, 0 } } },
        .{ .size = 160, .scheme = .dark, .colors = .{ .{ 255, 0, 0 }, .{ 128, 128, 128 }, .{ 0, 0, 255 }, .{ 255, 165, 0 }, .{ 128, 0, 128 }, .{ 0, 128, 128 }, .{ 0, 0, 128 }, .{ 255, 215, 0 }, .{ 255, 192, 203 }, .{ 165, 42, 42 }, .{ 0, 255, 0 }, .{ 128, 128, 0 }, .{ 0, 0, 0 }, .{ 0, 255, 255 }, .{ 255, 127, 80 }, .{ 128, 0, 0 } } },
    }) |c| {
        var sfc = try render(gpa, src, .{ .width = c.size, .height = c.size / 4, .color_scheme = c.scheme });
        defer sfc.deinit(gpa);
        const k: i32 = @intCast(c.size / 16);
        for (c.colors, 0..) |want, i| {
            const px = sfc.getPixel(@as(i32, @intCast(i)) * k + @divFloor(k, 2), 2 * k).?.rgba;
            testing.expectEqualSlices(u8, &want, &.{ px.r, px.g, px.b }) catch |err| {
                std.debug.print("square {d} at {d} {t}\n", .{ i, c.size, c.scheme });
                return err;
            };
        }
    }
    // What a still picture can never match is refused, not left unmatched.
    for ([_][]const u8{ "rect:hover{fill:red}", "rect:has(+ rect){fill:red}", "@supports (fill: red) { rect { fill: red } }", "@layer a { rect { fill: red } }", "rect::before{fill:red}", "g { rect { fill: red } }" }) |sheet| {
        var buf: [256]u8 = undefined;
        const doc = try std.fmt.bufPrint(&buf, "<svg viewBox=\"0 0 1 1\"><style>{s}</style><rect width=\"1\" height=\"1\"/></svg>", .{sheet});
        testing.expect(if (render(gpa, doc, .{ .width = 1, .height = 1 })) |s| blk: {
            var sf = s;
            sf.deinit(gpa);
            break :blk false;
        } else |_| true) catch |err| {
            std.debug.print("{s}\n", .{sheet});
            return err;
        };
    }
}

test "light-dark follows the used color scheme, as Chrome draws it" {
    // CSS Color Adjust 1: with no `color-scheme` a document is light whatever
    // the reader prefers; `light dark` follows the reader, `dark` and `only
    // light` do not; the attribute is no presentation attribute. And it
    // reaches `currentColor`, a gradient's stops and an `feFlood`, each by the
    // scheme where it is written. Every color is Chrome 140's for the same
    // document as an `<img>`, in a light and a dark reader.
    const gpa = testing.allocator;
    const src = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"20\" viewBox=\"0 0 10 2\"><defs><linearGradient id=\"g\" style=\"color-scheme: light dark\"><stop stop-color=\"light-dark(red, blue)\"/><stop offset=\"1\" stop-color=\"light-dark(red, blue)\"/></linearGradient><filter id=\"f\" x=\"0\" y=\"0\" width=\"1\" height=\"1\" style=\"color-scheme: light dark\"><feFlood flood-color=\"light-dark(gold, purple)\"/></filter></defs><rect x=\"0\" width=\"1\" height=\"2\" fill=\"light-dark(red, blue)\"/><g style=\"color-scheme: light dark\"><rect x=\"1\" width=\"1\" height=\"2\" fill=\"light-dark(red, blue)\"/></g><g style=\"color-scheme: dark\"><rect x=\"2\" width=\"1\" height=\"2\" fill=\"light-dark(red, blue)\"/></g><g style=\"color-scheme: only light\"><rect x=\"3\" width=\"1\" height=\"2\" fill=\"light-dark(red, blue)\"/></g><g color-scheme=\"light dark\"><rect x=\"4\" width=\"1\" height=\"2\" fill=\"light-dark(red, blue)\"/></g><g style=\"color-scheme: light dark; color: light-dark(green, orange)\"><rect x=\"5\" width=\"1\" height=\"2\" fill=\"currentColor\"/></g><rect x=\"6\" width=\"1\" height=\"2\" fill=\"url(#g)\"/><rect x=\"7\" width=\"1\" height=\"2\" filter=\"url(#f)\"/><rect x=\"9\" width=\"1\" height=\"2\" style=\"color-scheme: dark\" fill=\"light-dark(black, white)\"/></svg>";
    const squares = [_]i32{ 0, 1, 2, 3, 4, 5, 6, 7, 9 };
    const Case = struct { scheme: css.media.ColorScheme, colors: [9][3]u8 };
    for ([_]Case{
        .{ .scheme = .light, .colors = .{ .{ 255, 0, 0 }, .{ 255, 0, 0 }, .{ 0, 0, 255 }, .{ 255, 0, 0 }, .{ 255, 0, 0 }, .{ 0, 128, 0 }, .{ 255, 0, 0 }, .{ 255, 215, 0 }, .{ 255, 255, 255 } } },
        .{ .scheme = .dark, .colors = .{ .{ 255, 0, 0 }, .{ 0, 0, 255 }, .{ 0, 0, 255 }, .{ 255, 0, 0 }, .{ 255, 0, 0 }, .{ 255, 165, 0 }, .{ 0, 0, 255 }, .{ 128, 0, 128 }, .{ 255, 255, 255 } } },
    }) |c| {
        var sfc = try render(gpa, src, .{ .width = 100, .height = 20, .color_scheme = c.scheme });
        defer sfc.deinit(gpa);
        for (squares, c.colors) |i, want| {
            const px = sfc.getPixel(i * 10 + 5, 5).?.rgba;
            testing.expectEqualSlices(u8, &want, &.{ px.r, px.g, px.b }) catch |err| {
                std.debug.print("square {d} {t}\n", .{ i, c.scheme });
                return err;
            };
        }
    }
}

test "a color that waits on currentColor comes to the element's color, as Chrome draws it" {
    // `light-dark(currentColor, …)` and a relative color made from
    // `currentColor`, in a fill, a stroke, and in `color` itself -- where
    // `currentColor` is the parent's color, or the caller's where nothing
    // above names one, as Chrome's initial black is here. Every color is
    // Chrome 140's for the same document as an `<img>`, light and dark.
    const gpa = testing.allocator;
    const src = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"60\" height=\"20\" viewBox=\"0 0 6 2\" style=\"color-scheme: light dark\"><rect x=\"0\" width=\"1\" height=\"2\" color=\"teal\" fill=\"light-dark(currentColor, blue)\"/><g color=\"red\"><rect x=\"1\" width=\"1\" height=\"2\" style=\"color: light-dark(currentColor, white)\" fill=\"currentColor\"/></g><rect x=\"2\" width=\"1\" height=\"2\" style=\"color: light-dark(currentColor, orange)\" fill=\"currentColor\"/><rect x=\"3\" width=\"1\" height=\"2\" color=\"rgb(10, 20, 30)\" fill=\"rgb(from currentColor r g 255)\"/><rect x=\"4.25\" y=\"0.25\" width=\"0.5\" height=\"1.5\" color=\"purple\" fill=\"none\" stroke-width=\"0.5\" stroke=\"light-dark(currentColor, lime)\"/><g color=\"navy\"><g style=\"color: light-dark(currentColor, gold)\"><rect x=\"5\" width=\"1\" height=\"2\" fill=\"light-dark(currentColor, pink)\"/></g></g></svg>";
    const at = [_][2]i32{ .{ 5, 10 }, .{ 15, 10 }, .{ 25, 10 }, .{ 35, 10 }, .{ 43, 10 }, .{ 55, 10 } };
    const Case = struct { scheme: css.media.ColorScheme, colors: [6][3]u8 };
    for ([_]Case{
        .{ .scheme = .light, .colors = .{ .{ 0, 128, 128 }, .{ 255, 0, 0 }, .{ 0, 0, 0 }, .{ 10, 20, 255 }, .{ 128, 0, 128 }, .{ 0, 0, 128 } } },
        .{ .scheme = .dark, .colors = .{ .{ 0, 0, 255 }, .{ 255, 255, 255 }, .{ 255, 165, 0 }, .{ 10, 20, 255 }, .{ 0, 255, 0 }, .{ 255, 192, 203 } } },
    }) |c| {
        var sfc = try render(gpa, src, .{
            .width = 60,
            .height = 20,
            .color_scheme = c.scheme,
            .fill = .{ .rgba = .{ .r = 0, .g = 0, .b = 0, .a = 255 } },
        });
        defer sfc.deinit(gpa);
        for (at, c.colors, 0..) |p, want, i| {
            const px = sfc.getPixel(p[0], p[1]).?.rgba;
            testing.expectEqualSlices(u8, &want, &.{ px.r, px.g, px.b }) catch |err| {
                std.debug.print("square {d} {t}\n", .{ i, c.scheme });
                return err;
            };
        }
    }
}

test "a color-mix with currentColor in it mixes the element's color, as Chrome draws it" {
    // As a fill, as `color` itself (mixing the parent's), in a stop (the
    // gradient's color), and around a `light-dark()` that waits too. Each
    // color is Chrome 140's for the same document as an `<img>`.
    const gpa = testing.allocator;
    const src = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"20\" viewBox=\"0 0 4 2\"><linearGradient id=\"g\" color=\"lime\"><stop stop-color=\"color-mix(in srgb, currentColor, black)\"/></linearGradient><rect x=\"0\" width=\"1\" height=\"2\" color=\"blue\" fill=\"color-mix(in srgb, currentColor, red)\"/><g color=\"white\"><rect x=\"1\" width=\"1\" height=\"2\" style=\"color: color-mix(in srgb, currentColor 25%, black)\" fill=\"currentColor\"/></g><rect x=\"2\" width=\"1\" height=\"2\" fill=\"url(#g)\"/><rect x=\"3\" width=\"1\" height=\"2\" color=\"teal\" fill=\"color-mix(in srgb, light-dark(currentColor, red), white)\"/></svg>";
    var sfc = try render(gpa, src, .{ .width = 40, .height = 20 });
    defer sfc.deinit(gpa);
    const want = [_][3]u8{ .{ 128, 0, 128 }, .{ 64, 64, 64 }, .{ 0, 128, 0 }, .{ 128, 192, 192 } };
    for (want, 0..) |w, i| {
        const px = sfc.getPixel(@intCast(5 + 10 * i), 10).?.rgba;
        testing.expectEqualSlices(u8, &w, &.{ px.r, px.g, px.b }) catch |err| {
            std.debug.print("square {d}\n", .{i});
            return err;
        };
    }
}

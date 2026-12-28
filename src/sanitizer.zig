// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Making an SVG somebody else wrote safe to serve.
//!
//! ```zig
//! const clean = try svg.sanitize(gpa, upload, .{});
//! defer gpa.free(clean);
//! ```
//!
//! What comes back is a new document, holding only static SVG and making no
//! loads. It is meant to be served as `image/svg+xml`, either behind an
//! `<img>` or opened at its own address, where a browser would run whatever
//! script it held with the authority of the site it came from.
//!
//! **It is not made safe to paste into an HTML page.** Inside one, its
//! `<style>` applies to the whole page and its ids share the page's.
//!
//! ## Built, not edited
//!
//! The document is parsed, and the output is written afresh from the tree out
//! of names on an allowlist. Nothing is copied across because it looked
//! harmless, so what a browser's parser might make of the original's odd
//! corners does not matter: those bytes are not in the output. There is never
//! a document type, a comment or a processing instruction in it, and every
//! element is in the SVG namespace.
//!
//! ## Removed, not refused
//!
//! The renderer refuses what it cannot draw. This removes what it does not
//! allow and carries on, and `Options.report` is how to find out what went.
//! It refuses only a document there is no trustworthy version of: one that is
//! not well-formed, is not an SVG, or is past one of the `Limits`.
//!
//! `sandbox.sanitize` does the same in a process that can do nothing else.
//!
//! ## What it does not do
//!
//! Embedded bitmaps are recognized by their signature and not decoded, so a
//! PNG built to attack a PNG decoder is passed on as it is. And a picture can
//! still be slow to draw: `Limits.max_expanded` bounds what `<use>` can
//! multiply, but not a filter over an enormous region or a pattern of
//! enormously many tiles.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const css = @import("css");
const uri = @import("uri");
const xml = @import("zxml");
const ztree = @import("ztree");

const document = @import("document.zig");
const svg_ns = document.svg_ns;
const xlink_ns = document.xlink_ns;

pub const Error = error{
    /// The document element is not an `<svg>`.
    NotAnSvg,
    /// The document is larger than `Limits.max_input_bytes`.
    InputTooLarge,
    /// The sanitized document is larger than `Limits.max_output_bytes`.
    OutputTooLarge,
    /// More elements than `Limits.max_elements`, embedded documents included.
    TooManyElements,
    /// More elements than `Limits.max_expanded` once every `<use>` has been
    /// replaced by what it names.
    TooManyExpandedElements,
    /// More nodes than `Limits.max_nodes`, more namespace declarations in
    /// scope at once than anybody writes, or a stylesheet of too many rules.
    TooComplex,
    /// Text that is not UTF-8, or not characters XML allows.
    InvalidText,
} || ztree.ParseError;

/// How much a document somebody else wrote may cost, here and in the browser
/// of whoever looks at it.
pub const Limits = struct {
    /// The largest document to read.
    max_input_bytes: usize = 1 << 24,
    /// The largest document to produce.
    max_output_bytes: usize = 1 << 24,
    /// The most elements, as written, embedded SVG documents included.
    max_elements: usize = 1 << 16,
    /// The most elements after every `<use>` is replaced by what it names.
    ///
    /// Ten groups that each use the one before ten times are a few hundred
    /// bytes and ten billion shapes, and the browser asked to draw them is
    /// the visitor's.
    max_expanded: u64 = 1 << 18,
    /// The most elements, attributes, comments and processing instructions
    /// together, which is what the memory taken to read a document follows.
    max_nodes: usize = 1 << 19,
    /// The most work the document's own entities may ask for over the whole
    /// document, in bytes of replacement text read.
    max_entity_bytes: u64 = 1 << 20,
    /// How deep to follow an SVG embedded in an SVG as a picture. Anything
    /// deeper is removed.
    max_picture_depth: usize = 4,
};

/// What to do with an `<a>`.
pub const Links = enum {
    /// Keep the `<a>` and what it holds, but not where it goes.
    remove,
    /// Keep a link to an `http:` or `https:` URL.
    keep_web,
};

pub const Options = struct {
    limits: Limits = .{},
    /// Whether the reader of the picture can be sent somewhere by clicking on
    /// it. A link to another element of the same document is always kept.
    links: Links = .remove,
    /// Where to record what was removed. Null throws it away.
    report: ?*Report = null,
};

/// Why something was removed.
pub const Kind = enum {
    /// A `<script>`, an `onload`, or a `javascript:` URL.
    script,
    /// `<animate>` and the rest, and CSS's animations.
    animation,
    /// `<foreignObject>`, or an HTML element.
    foreign,
    /// A reference that would have been fetched without anybody asking.
    load,
    /// A reference that would have been followed when clicked.
    link,
    /// A `<use>` naming nothing in the document, or drawing itself.
    reference,
    /// An embedded picture of a kind that is not kept, or a broken one.
    picture,
    /// CSS outside what a still picture needs, or malformed.
    style,
    /// Something that was never part of the picture: a comment, `<metadata>`,
    /// an editor's own elements and attributes.
    metadata,
    /// An SVG element or attribute that is on no list here.
    unknown,
};

/// What sort of thing was removed.
pub const What = enum { element, attribute, property, rule, text, comment, instruction };

/// A name out of the document, cut short if it is a long one.
pub const Name = struct {
    buf: [max]u8 = undefined,
    len: u8 = 0,

    pub const max = 63;

    pub fn slice(self: *const Name) []const u8 {
        return self.buf[0..self.len];
    }

    fn of(text: []const u8) Name {
        var n: Name = .{};
        var end = @min(text.len, max);
        // Not in the middle of a character.
        if (end < text.len) {
            while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
        }
        @memcpy(n.buf[0..end], text[0..end]);
        n.len = @intCast(end);
        return n;
    }
};

/// A half-open range of bytes.
pub const Span = ztree.Span;

/// One thing that is not in the output.
pub const Removal = struct {
    kind: Kind,
    what: What,
    /// The element, attribute or property's name; empty for text and comments.
    name: Name,
    /// The element it was in or on, or empty when it was in none.
    element: Name,
    /// The `id` of that element, or of the nearest one around it that has
    /// one; empty when none does.
    id: Name,
    /// Where it stands in the bytes `sanitize` was given.
    ///
    /// All of it: an element is from its `<` to the end of its end tag, and
    /// an attribute from its name to its closing quote. A property is placed
    /// by the `style` attribute or the `<style>` it was in and a rule by the
    /// `<style>`, and anything in an embedded SVG by the attribute that held
    /// the picture, since the picture's own bytes are not in the document as
    /// they stand.
    ///
    /// Null when it was written nowhere: an attribute the document type gives
    /// a default for, on an element that did not have it.
    span: ?Span,
};

/// What was removed from a document.
///
/// The buffer is the caller's and may be empty: `counts` is kept whatever
/// fits, so `report.count(.script) > 0` needs no buffer at all.
pub const Report = struct {
    buf: []Removal = &.{},
    len: usize = 0,
    /// How many removals did not fit in `buf`.
    overflow: usize = 0,
    counts: std.EnumArray(Kind, usize) = .initFill(0),

    pub fn items(self: *const Report) []const Removal {
        return self.buf[0..self.len];
    }

    pub fn count(self: *const Report, kind: Kind) usize {
        return self.counts.get(kind);
    }

    /// Whether nothing was removed.
    pub fn isEmpty(self: *const Report) bool {
        return self.len == 0 and self.overflow == 0;
    }

    fn add(self: *Report, removal: Removal) void {
        self.counts.getPtr(removal.kind).* += 1;
        if (self.len == self.buf.len) {
            self.overflow += 1;
            return;
        }
        self.buf[self.len] = removal;
        self.len += 1;
    }
};

/// A document holding what is static and self-contained in `src`, as UTF-8.
/// The caller owns it.
pub fn sanitize(gpa: Allocator, src: []const u8, options: Options) Error![]u8 {
    if (src.len > options.limits.max_input_bytes) return error.InputTooLarge;
    var budget: Budget = .{
        .elements = options.limits.max_elements,
        .nodes = options.limits.max_nodes,
        .entity_bytes = options.limits.max_entity_bytes,
        .rules = max_rules,
    };
    const made = try sanitizeOne(gpa, src, options, &budget, 0, null);
    return made.bytes;
}

/// The most style rules in one document. Each selector is parsed to see that
/// it is one, which is the most expensive thing done per byte here.
const max_rules = 1 << 14;
/// The most namespace declarations in scope at any one element. Resolving a
/// prefix walks them.
const max_ns_in_scope = 256;
/// The most text the `@namespace` rules of one stylesheet may come to. It is
/// read again with each selector.
const max_namespace_text = 4096;
const max_media_depth = 16;

/// What is left of the limits that a document and the ones embedded in it
/// share.
const Budget = struct {
    elements: usize,
    nodes: usize,
    entity_bytes: u64,
    rules: usize,
};

const Made = struct { bytes: []u8, expanded: u64 };

fn sanitizeOne(gpa: Allocator, src: []const u8, options: Options, budget: *Budget, depth: usize, holder: ?Span) Error!Made {
    try prescan(gpa, src, budget);

    // The document's own entities are expanded, because Illustrator writes
    // its namespaces with them. Nothing external is ever fetched.
    const tree = try ztree.parse(gpa, src, .{ .entities = .strict, .dtd = true });
    defer tree.destroy();

    const root = tree.documentElement() orelse return error.NotAnSvg;
    if (!isSvgName(tree.node(root).name) or !std.mem.eql(u8, tree.node(root).name.local, "svg")) {
        return error.NotAnSvg;
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var s: Sanitizer = .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .tree = tree,
        .options = options,
        .budget = budget,
        .depth = depth,
        .holder = holder,
        .plans = try arena.allocator().alloc(Plan, tree.nodes.items.len),
    };
    defer s.out.deinit(gpa);
    @memset(s.plans, .{});

    // Whatever stands outside the document element is not in the output at all.
    for (tree.node(tree.root).children.items) |child| switch (tree.node(child).kind) {
        .comment => s.removed(.metadata, .comment, "", null, child),
        .pi => {
            // `xml-stylesheet` is how a document names a program, in XSLT, to
            // be run over it.
            const target = tree.node(child).name.local;
            const styles = std.mem.eql(u8, target, "xml-stylesheet");
            s.removed(if (styles) .load else .metadata, .instruction, target, null, child);
        },
        else => {},
    };

    try s.planElement(root);
    try s.resolveUses(root);

    try s.raw("<svg xmlns=\"" ++ svg_ns ++ "\"");
    const declarations = s.out.items.len;
    try s.writeRest(root, "svg");
    // Known only now, and declared once rather than at every use of it.
    if (s.uses_xlink) {
        try s.out.insertSlice(gpa, declarations, " xmlns:xlink=\"" ++ xlink_ns ++ "\"");
        try s.checkSize();
    }
    try checkText(s.out.items);
    return .{ .bytes = try s.out.toOwnedSlice(gpa), .expanded = s.expanded };
}

/// Everything written has to be characters XML allows, or no browser will
/// read it. A whole-output check, so that no path to the output can miss it.
fn checkText(text: []const u8) Error!void {
    const view = std.unicode.Utf8View.init(text) catch return error.InvalidText;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| switch (c) {
        '\t', '\n', '\r', 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF => {},
        else => return error.InvalidText,
    };
}

// -- before there is a tree --------------------------------------------------

/// Reads the document once without keeping it, to find out what keeping it
/// would cost.
///
/// zxml bounds the expansion of one value and not of a document, so a million
/// attributes each just inside that bound is a small file and hours of work.
/// Counting first means none of it is done.
fn prescan(gpa: Allocator, src: []const u8, budget: *Budget) Error!void {
    var reader: xml.Reader = .initDtd(gpa, src, .{});
    defer reader.deinit();
    var costs: std.StringHashMapUnmanaged(u64) = .empty;
    defer costs.deinit(gpa);
    // How many namespace declarations are in scope at each open element.
    var scope: [xml.max_depth + 1]usize = @splat(0);

    while (true) {
        switch (try reader.next()) {
            .eof => return,
            .declaration, .doctype, .cdata, .end_element => {},
            .comment, .pi => try spend(&budget.nodes, 1, error.TooComplex),
            .text => |t| try spendEntities(gpa, &reader, &costs, t, budget),
            .start_element => |e| {
                try spend(&budget.elements, 1, error.TooManyElements);
                try spend(&budget.nodes, 1 + e.attributes.len, error.TooComplex);
                // `depth` already counts this element.
                const at = @min(reader.depth, scope.len - 1);
                scope[at] = if (at > 0) scope[at - 1] else 0;
                for (e.attributes) |a| {
                    if (std.mem.startsWith(u8, a.name, "xmlns")) scope[at] += 1;
                    try spendEntities(gpa, &reader, &costs, a.raw_value, budget);
                }
                if (scope[at] > max_ns_in_scope) return error.TooComplex;
            },
        }
    }
}

fn spend(left: anytype, n: @TypeOf(left.*), err: Error) Error!void {
    if (n > left.*) return err;
    left.* -= n;
}

fn spendEntities(
    gpa: Allocator,
    reader: *const xml.Reader,
    costs: *std.StringHashMapUnmanaged(u64),
    text: []const u8,
    budget: *Budget,
) Error!void {
    const dtd = if (reader.dtd) |*d| d else return;
    const cost = try entityCost(gpa, dtd, costs, text, 0);
    try spend(&budget.entity_bytes, cost, error.EntityExpansionLimit);
}

/// How many bytes of replacement text are read in expanding `text`. Kept per
/// entity, so that working it out costs what the declarations are long rather
/// than what they come to.
fn entityCost(
    gpa: Allocator,
    dtd: *const xml.Dtd,
    costs: *std.StringHashMapUnmanaged(u64),
    text: []const u8,
    depth: usize,
) Error!u64 {
    if (depth > xml.max_entity_depth) return error.RecursiveEntity;
    var total: u64 = 0;
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, text, at, '&')) |amp| {
        const semi = std.mem.findScalarPos(u8, text, amp, ';') orelse break;
        const name = text[amp + 1 .. semi];
        at = semi + 1;
        const replacement = switch (dtd.resolve(name)) {
            .text => |t| t,
            // The parser says what is wrong with these.
            .undeclared, .external, .unparsed => continue,
        };
        const cost = costs.get(name) orelse blk: {
            const nested = try entityCost(gpa, dtd, costs, replacement, depth + 1);
            const c = nested +| replacement.len +| 1;
            try costs.put(gpa, name, c);
            break :blk c;
        };
        total +|= cost;
    }
    return total;
}

// -- the allowlists ----------------------------------------------------------

const Set = std.StaticStringMap(void);

fn setOf(comptime names: []const u8) Set {
    @setEvalBranchQuota(100_000);
    comptime var list: []const struct { []const u8 } = &.{};
    comptime var it = std.mem.tokenizeAny(u8, names, " \n");
    inline while (comptime it.next()) |n| list = list ++ .{.{n}};
    return .initComptime(list);
}

/// Every element of a still picture, and what describes it.
const elements = setOf(
    \\svg g defs symbol use switch a title desc style
    \\path rect circle ellipse line polyline polygon image
    \\text tspan textPath tref
    \\linearGradient radialGradient stop pattern clipPath mask marker
    \\filter feBlend feColorMatrix feComponentTransfer feComposite
    \\feConvolveMatrix feDiffuseLighting feDisplacementMap feDistantLight
    \\feDropShadow feFlood feFuncA feFuncB feFuncG feFuncR feGaussianBlur
    \\feImage feMerge feMergeNode feMorphology feOffset fePointLight
    \\feSpecularLighting feSpotLight feTile feTurbulence
);

const animations = setOf("animate animateColor animateMotion animateTransform set mpath discard");

/// Elements whose text is part of the document rather than its layout.
const text_elements = setOf("text tspan textPath tref title desc a");

/// Attributes whose values are read as numbers, names or keywords, and which
/// no value can make refer to anything.
const plain_attributes = setOf(
    \\id class role lang
    \\version viewBox preserveAspectRatio
    \\requiredExtensions requiredFeatures systemLanguage
    \\x y z dx dy x1 y1 x2 y2 cx cy r rx ry fx fy fr
    \\width height d path points pathLength rotate offset
    \\textLength lengthAdjust startOffset method spacing side
    \\gradientUnits spreadMethod
    \\patternUnits patternContentUnits
    \\clipPathUnits maskUnits maskContentUnits
    \\markerUnits markerWidth markerHeight orient refX refY
    \\filterUnits primitiveUnits filterRes in in2 result
    \\amplitude azimuth baseFrequency bias diffuseConstant divisor edgeMode
    \\elevation exponent intercept k1 k2 k3 k4 kernelMatrix kernelUnitLength
    \\limitingConeAngle mode numOctaves operator order pointsAtX pointsAtY
    \\pointsAtZ preserveAlpha radius scale seed slope specularConstant
    \\specularExponent stdDeviation stitchTiles surfaceScale tableValues
    \\targetX targetY type values xChannelSelector yChannelSelector
);

/// Properties, in a stylesheet or as presentation attributes. Their values
/// are CSS, and are read as CSS before they are believed.
const properties = setOf(
    \\alignment-baseline background background-color baseline-shift
    \\block-size clip clip-path clip-rule color color-interpolation
    \\color-interpolation-filters color-profile color-rendering color-scheme
    \\cx cy d direction display dominant-baseline enable-background
    \\fill fill-opacity fill-rule filter flood-color flood-opacity
    \\font font-family font-feature-settings font-kerning font-size
    \\font-size-adjust font-stretch font-style font-synthesis font-variant
    \\font-variant-alternates font-variant-caps font-variant-east-asian
    \\font-variant-ligatures font-variant-numeric font-variant-position
    \\font-variation-settings font-weight
    \\glyph-orientation-horizontal glyph-orientation-vertical
    \\height image-rendering inline-size isolation kerning letter-spacing
    \\lighting-color line-height
    \\marker marker-end marker-mid marker-start
    \\mask mask-clip mask-composite mask-image mask-mode mask-origin
    \\mask-position mask-repeat mask-size mask-type mix-blend-mode
    \\opacity overflow paint-order r rx ry
    \\shape-inside shape-margin shape-padding shape-rendering shape-subtract
    \\solid-color solid-opacity stop-color stop-opacity
    \\stroke stroke-dasharray stroke-dashoffset stroke-linecap
    \\stroke-linejoin stroke-miterlimit stroke-opacity stroke-width
    \\text-align text-align-last text-anchor text-decoration
    \\text-decoration-color text-decoration-fill text-decoration-line
    \\text-decoration-stroke text-decoration-style
    \\text-decoration-thickness text-indent text-orientation text-overflow
    \\text-rendering text-transform text-underline-offset
    \\transform transform-box transform-origin rotate scale translate
    \\unicode-bidi vector-effect visibility white-space width
    \\word-spacing writing-mode x y
);

/// Attributes that are transforms under another name.
const css_attributes = setOf("gradientTransform patternTransform");

/// Functions a value may call. An allowlist, because `url()` is not the only
/// one that loads: `image-set("https://...")` and `src("...")` do too.
const functions = setOf(
    \\rgb rgba hsl hsla hwb lab lch oklab oklch color color-mix light-dark
    \\icc-color device-cmyk
    \\calc min max clamp round mod rem sin cos tan asin acos atan atan2 pow
    \\sqrt hypot log exp abs sign var
    \\matrix matrix3d translate translatex translatey translatez translate3d
    \\scale scalex scaley scalez scale3d rotate rotatex rotatey rotatez
    \\rotate3d skew skewx skewy perspective
    \\blur brightness contrast drop-shadow grayscale hue-rotate invert opacity
    \\saturate sepia
    \\circle ellipse polygon inset path rect xywh
);

fn isSvgName(name: ztree.Name) bool {
    // No namespace is taken for SVG, as the renderer takes it. The output
    // says so outright, since a browser would not.
    return name.uri.len == 0 or std.mem.eql(u8, name.uri, svg_ns);
}

fn elementKind(name: ztree.Name) Kind {
    if (std.ascii.eqlIgnoreCase(name.local, "script") or
        std.ascii.eqlIgnoreCase(name.local, "handler") or
        std.ascii.eqlIgnoreCase(name.local, "listener")) return .script;
    if (std.mem.eql(u8, name.uri, "http://www.w3.org/1999/xhtml")) return .foreign;
    if (!isSvgName(name)) return .metadata;
    if (animations.has(name.local)) return .animation;
    if (std.ascii.eqlIgnoreCase(name.local, "foreignObject")) return .foreign;
    if (std.mem.eql(u8, name.local, "metadata")) return .metadata;
    return .unknown;
}

fn isHandler(local: []const u8) bool {
    return local.len > 2 and std.ascii.startsWithIgnoreCase(local, "on");
}

fn isAria(local: []const u8) bool {
    const prefix = "aria-";
    if (!std.mem.startsWith(u8, local, prefix) or local.len == prefix.len) return false;
    for (local[prefix.len..]) |c| if (!std.ascii.isLower(c)) return false;
    return true;
}

// -- references --------------------------------------------------------------

/// What a URL parser takes off either end of what it is given.
const url_padding = blk: {
    var set: [33]u8 = undefined;
    for (&set, 0..) |*c, i| c.* = i;
    break :blk set;
};

/// The `x` of a `#x`, or null when the text is anything else.
///
/// A line break or a tab is taken out of a URL wherever it stands, so a
/// fragment holding one names something other than what it says; there is no
/// honest reason for one, and it is not taken for a reference at all. Nor is
/// `xpointer()`, SVG 1.1's other way of writing an id, or a fragment
/// directive.
fn localId(raw: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, raw, &url_padding);
    if (t.len < 2 or t[0] != '#') return null;
    for (t) |c| if (c < 0x20) return null;
    if (std.ascii.startsWithIgnoreCase(t[1..], "xpointer(")) return null;
    if (std.mem.find(u8, t, ":~:") != null) return null;
    return t[1..];
}

/// Whether this is an absolute `http:` or `https:` URL and nothing cleverer.
fn webUrl(raw: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, raw, &url_padding);
    if (!std.ascii.startsWithIgnoreCase(t, "http://") and
        !std.ascii.startsWithIgnoreCase(t, "https://")) return null;
    for (t) |c| if (c <= 0x20 or c == 0x7F or c == '\\') return null;
    return t;
}

/// Why a URL that is not allowed was not: it is a script, or it goes out.
fn urlKind(raw: []const u8, otherwise: Kind) Kind {
    // A browser reads `java&#10;script:` as `javascript:`, so the report does
    // as well. Nothing depends on this but the word used.
    const want = "javascript:";
    var matched: usize = 0;
    for (std.mem.trim(u8, raw, &url_padding)) |c| {
        if (c == '\t' or c == '\n' or c == '\r') continue;
        if (std.ascii.toLower(c) != want[matched]) return otherwise;
        matched += 1;
        if (matched == want.len) return .script;
    }
    return otherwise;
}

/// The media type of a bitmap, by its signature. What a `data:` URL claims is
/// not asked.
fn sniff(bytes: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, bytes, "\xFF\xD8\xFF")) return "image/jpeg";
    if (std.mem.startsWith(u8, bytes, "GIF87a") or
        std.mem.startsWith(u8, bytes, "GIF89a")) return "image/gif";
    if (bytes.len >= 12 and std.mem.startsWith(u8, bytes, "RIFF") and
        std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
    return null;
}

// -- the sanitizer -----------------------------------------------------------

/// What was decided about one node before anything was written.
///
/// Whether an element is in the output has to be settled first, because ids
/// are resolved against the elements that are: a `<script id="a">` in front of
/// a `<g id="a">` is what `#a` means before sanitizing, and not after.
const Plan = struct {
    kept: bool = false,
    /// For a `<use>` or an `<image>`: its reference, checked and ready to
    /// write. Without one it is written as a `<g>` with nothing to draw, which
    /// is the same picture and leaves its id where it was.
    href: ?[]const u8 = null,
    href_is_xlink: bool = false,
    /// For a `<use>`, the attribute that was read from.
    href_attr: ztree.NodeId = 0,
    /// For a `<use>`, the element it names.
    target: ?ztree.NodeId = null,
    /// For an `<image>` of an SVG, what that came to when expanded.
    embedded: u64 = 0,
    state: enum { new, open, done } = .new,
    /// How many elements this comes to with every `<use>` replaced.
    cost: u64 = 0,
};

const Sanitizer = struct {
    gpa: Allocator,
    arena: Allocator,
    tree: *ztree.Document,
    options: Options,
    budget: *Budget,
    depth: usize,
    /// For an embedded document, where the attribute that holds it is.
    holder: ?Span,
    plans: []Plan,
    out: std.ArrayList(u8) = .empty,
    uses_xlink: bool = false,
    expanded: u64 = 0,

    // -- reporting -----------------------------------------------------------

    /// `element` is what it was in or on, and `source` the node it is placed
    /// by.
    fn removed(s: *Sanitizer, kind: Kind, what: What, name: []const u8, element: ?ztree.NodeId, source: ztree.NodeId) void {
        const report = s.options.report orelse return;
        // Not worth walking up the tree for one that will only be counted.
        if (report.len == report.buf.len) {
            report.add(.{ .kind = kind, .what = what, .name = .{}, .element = .{}, .id = .{}, .span = null });
            return;
        }
        var id: []const u8 = "";
        var at = element;
        while (at) |node| : (at = s.tree.node(node).parent) {
            if (s.tree.node(node).kind != .element) break;
            if (s.tree.attributeValue(node, "", "id")) |v| {
                id = v;
                break;
            }
        }
        report.add(.{
            .kind = kind,
            .what = what,
            .name = .of(name),
            .element = .of(if (element) |e| s.tree.node(e).name.local else ""),
            .id = .of(id),
            .span = if (s.depth > 0) s.holder else s.tree.node(source).span,
        });
    }

    // -- deciding ------------------------------------------------------------

    /// Decides which elements at and under `node` are kept, and reads the
    /// pictures. Recursion is bounded by zxml's `max_depth`.
    fn planElement(s: *Sanitizer, node: ztree.NodeId) Error!void {
        s.plans[node].kept = true;
        const local = s.tree.node(node).name.local;
        if (std.mem.eql(u8, local, "image")) try s.planImage(node);
        // What is in these is text, whatever it looks like.
        const text_only = isTextOnly(local);
        // Nothing else belongs in these, and one that loses its reference is
        // written as a `<g>`, which would draw it.
        const described_only = std.mem.eql(u8, local, "use") or std.mem.eql(u8, local, "image");
        for (s.tree.node(node).children.items) |child| {
            const n = s.tree.node(child);
            if (n.kind != .element) continue;
            const allowed = !text_only and isSvgName(n.name) and elements.has(n.name.local) and
                (!described_only or std.mem.eql(u8, n.name.local, "title") or std.mem.eql(u8, n.name.local, "desc"));
            if (allowed) {
                try s.planElement(child);
            } else {
                const kind = elementKind(n.name);
                s.removed(kind, .element, n.name.local, node, child);
            }
        }
    }

    fn isTextOnly(local: []const u8) bool {
        return std.mem.eql(u8, local, "title") or std.mem.eql(u8, local, "desc") or
            std.mem.eql(u8, local, "style");
    }

    /// The `href` and then the `xlink:href` of an element, which is the order
    /// a browser prefers them in.
    const Href = struct { attr: ztree.NodeId, value: []const u8, xlink: bool };

    fn hrefs(s: *Sanitizer, node: ztree.NodeId) [2]?Href {
        var found: [2]?Href = .{ null, null };
        for (s.tree.node(node).attributes.items) |attr| {
            const n = s.tree.node(attr);
            if (n.name.is("", "href")) found[0] = .{ .attr = attr, .value = n.value, .xlink = false };
            if (n.name.is(xlink_ns, "href")) found[1] = .{ .attr = attr, .value = n.value, .xlink = true };
        }
        return found;
    }

    fn planImage(s: *Sanitizer, node: ztree.NodeId) Error!void {
        for (s.hrefs(node)) |maybe| {
            const h = maybe orelse continue;
            if (s.plans[node].href != null) return;
            if (try s.picture(node, h.attr)) |url| {
                s.plans[node].href = url;
                s.plans[node].href_is_xlink = h.xlink;
            }
        }
    }

    /// An embedded picture as a `data:` URL written afresh, or null when it
    /// is not one that is kept -- which has been reported.
    fn picture(s: *Sanitizer, node: ztree.NodeId, attr: ztree.NodeId) Error!?[]const u8 {
        const t = std.mem.trim(u8, s.tree.node(attr).value, &url_padding);
        if (!std.ascii.startsWithIgnoreCase(t, "data:")) {
            s.removed(urlKind(t, .load), .attribute, "href", node, attr);
            return null;
        }
        const url = uri.data.Url.parse(s.gpa, t) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                s.removed(.picture, .attribute, "href", node, attr);
                return null;
            },
        };
        defer url.deinit();

        if (sniff(url.data)) |media_type| return try s.dataUrl(media_type, url.data);

        const said_svg = if (url.media_type) |mt|
            std.ascii.eqlIgnoreCase(std.mem.trim(u8, mt, " \t"), "image/svg+xml")
        else
            false;
        if (!said_svg or s.depth >= s.options.limits.max_picture_depth) {
            s.removed(.picture, .attribute, "href", node, attr);
            return null;
        }
        // A limit reached in there is a limit reached: what is embedded
        // spends the same budget. A document that cannot be read is one
        // picture that cannot be, and the rest of the drawing stands.
        const made = sanitizeOne(s.gpa, url.data, s.options, s.budget, s.depth + 1, if (s.depth > 0) s.holder else s.tree.node(attr).span) catch |err| switch (err) {
            error.OutOfMemory,
            error.InputTooLarge,
            error.OutputTooLarge,
            error.TooManyElements,
            error.TooManyExpandedElements,
            error.TooComplex,
            error.EntityExpansionLimit,
            => return err,
            else => {
                s.removed(.picture, .attribute, "href", node, attr);
                return null;
            },
        };
        defer s.gpa.free(made.bytes);
        s.plans[node].embedded = made.expanded;
        return try s.dataUrl("image/svg+xml", made.bytes);
    }

    fn dataUrl(s: *Sanitizer, media_type: []const u8, bytes: []const u8) Error![]const u8 {
        const encoder = std.base64.standard.Encoder;
        const start = try std.fmt.allocPrint(s.arena, "data:{s};base64,", .{media_type});
        const size = encoder.calcSize(bytes.len);
        if (size > s.options.limits.max_output_bytes) return error.OutputTooLarge;
        const url = try s.arena.alloc(u8, start.len + size);
        @memcpy(url[0..start.len], start);
        _ = encoder.encode(url[start.len..], bytes);
        return url;
    }

    /// Finds what every `<use>` names, takes the reference out of any that
    /// would draw itself, and adds up what the document comes to.
    fn resolveUses(s: *Sanitizer, root: ztree.NodeId) Error!void {
        // The first of a duplicated id, which is the one a browser finds.
        var ids: std.StringHashMapUnmanaged(ztree.NodeId) = .empty;
        for (s.tree.nodes.items, 0..) |node, i| {
            if (node.kind != .element or !s.plans[i].kept) continue;
            const id = s.tree.attributeValue(@intCast(i), "", "id") orelse continue;
            const slot = try ids.getOrPut(s.arena, id);
            if (!slot.found_existing) slot.value_ptr.* = @intCast(i);
        }

        for (s.tree.nodes.items, 0..) |node, i| {
            if (node.kind != .element or !s.plans[i].kept) continue;
            if (!std.mem.eql(u8, node.name.local, "use")) continue;
            const use: ztree.NodeId = @intCast(i);
            for (s.hrefs(use)) |maybe| {
                const h = maybe orelse continue;
                const raw_value = h.value;
                if (s.plans[i].href != null) break;
                const id = localId(raw_value) orelse {
                    s.removed(urlKind(raw_value, .load), .attribute, "href", use, h.attr);
                    continue;
                };
                const target = try s.lookup(&ids, id) orelse {
                    s.removed(.reference, .attribute, "href", use, h.attr);
                    continue;
                };
                s.plans[i].href = std.mem.trim(u8, raw_value, &url_padding);
                s.plans[i].href_is_xlink = h.xlink;
                s.plans[i].href_attr = h.attr;
                s.plans[i].target = target;
            }
        }

        s.expanded = try s.expand(root);
        if (s.expanded > s.options.limits.max_expanded) return error.TooManyExpandedElements;
    }

    /// The element an id names.
    ///
    /// A browser tries a fragment as it is written and then percent-decoded.
    /// Which it finds decides what is drawn, so one that could be either of
    /// two elements is not kept.
    fn lookup(s: *Sanitizer, ids: *const std.StringHashMapUnmanaged(ztree.NodeId), id: []const u8) Error!?ztree.NodeId {
        const as_written = ids.get(id);
        if (std.mem.findScalar(u8, id, '%') == null) return as_written;
        const buf = try s.arena.dupe(u8, id);
        const decoded = ids.get(std.Uri.percentDecodeInPlace(buf));
        if (as_written != null and decoded != null and as_written.? != decoded.?) return null;
        return as_written orelse decoded;
    }

    /// How many elements `root` comes to, with each `<use>` replaced by what
    /// it names.
    ///
    /// Depth first with a stack of its own, since a chain of `<use>` can be as
    /// long as the document. One that names an element still being added up
    /// is drawing something that contains itself: its reference goes, and with
    /// every such reference gone the sums are exact.
    fn expand(s: *Sanitizer, root: ztree.NodeId) Error!u64 {
        const Frame = struct { node: ztree.NodeId, child: usize = 0, used: bool = false };
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(s.gpa);
        try stack.append(s.gpa, .{ .node = root });
        s.plans[root].state = .open;
        s.plans[root].cost = 1;

        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const plan = &s.plans[top.node];
            const children = s.tree.node(top.node).children.items;
            const next = if (top.child < children.len) blk: {
                const c = children[top.child];
                top.child += 1;
                if (!s.plans[c].kept) continue;
                break :blk c;
            } else if (!top.used and plan.target != null) blk: {
                top.used = true;
                break :blk plan.target.?;
            } else {
                plan.cost +|= plan.embedded;
                plan.state = .done;
                const cost = plan.cost;
                _ = stack.pop();
                if (stack.items.len > 0) {
                    const above = &s.plans[stack.items[stack.items.len - 1].node];
                    above.cost +|= cost;
                }
                continue;
            };
            switch (s.plans[next].state) {
                .new => {
                    s.plans[next].state = .open;
                    s.plans[next].cost = 1;
                    try stack.append(s.gpa, .{ .node = next });
                },
                .done => plan.cost +|= s.plans[next].cost,
                .open => {
                    // Only a `<use>` can get here: a child is never open
                    // before its parent.
                    s.removed(.reference, .attribute, "href", top.node, plan.href_attr);
                    plan.target = null;
                    plan.href = null;
                },
            }
        }
        return s.plans[root].cost;
    }

    // -- writing -------------------------------------------------------------

    fn checkSize(s: *Sanitizer) Error!void {
        if (s.out.items.len > s.options.limits.max_output_bytes) return error.OutputTooLarge;
    }

    fn raw(s: *Sanitizer, text: []const u8) Error!void {
        try s.out.appendSlice(s.gpa, text);
        try s.checkSize();
    }

    fn escaped(s: *Sanitizer, text: []const u8, in: enum { text, attribute }) Error!void {
        var from: usize = 0;
        for (text, 0..) |c, i| {
            const as = switch (c) {
                '<' => "&lt;",
                '>' => "&gt;",
                '&' => "&amp;",
                // Written as itself it would be read back as a line feed.
                '\r' => "&#13;",
                '"' => if (in == .attribute) "&quot;" else continue,
                // And these, in an attribute, as spaces.
                '\n' => if (in == .attribute) "&#10;" else continue,
                '\t' => if (in == .attribute) "&#9;" else continue,
                else => continue,
            };
            try s.raw(text[from..i]);
            try s.raw(as);
            from = i + 1;
        }
        try s.raw(text[from..]);
    }

    fn attribute(s: *Sanitizer, name: []const u8, value: []const u8) Error!void {
        try s.raw(" ");
        try s.raw(name);
        try s.raw("=\"");
        try s.escaped(value, .attribute);
        try s.raw("\"");
    }

    fn writeHref(s: *Sanitizer, value: []const u8, xlink: bool) Error!void {
        if (xlink) s.uses_xlink = true;
        try s.attribute(if (xlink) "xlink:href" else "href", value);
    }

    fn writeElement(s: *Sanitizer, node: ztree.NodeId) Error!void {
        const local = s.tree.node(node).name.local;
        if (std.mem.eql(u8, local, "use") or std.mem.eql(u8, local, "image")) {
            const plan = s.plans[node];
            const href = plan.href orelse {
                if (s.hrefs(node)[0] == null and s.hrefs(node)[1] == null) {
                    s.removed(.reference, .element, local, s.tree.node(node).parent, node);
                }
                // The rest of its attributes go with it, and a script among
                // them is something the caller asked to be told about.
                for (s.tree.node(node).attributes.items) |a| {
                    const name = s.tree.node(a).name.local;
                    if (isHandler(name)) s.removed(.script, .attribute, name, node, a);
                }
                try s.raw("<g");
                if (s.tree.attributeValue(node, "", "id")) |id| try s.attribute("id", id);
                // With what describes it, and any ids in there: they were
                // counted when the other references were resolved.
                return s.writeContent(node, "g");
            };
            try s.raw("<");
            try s.raw(local);
            try s.writeHref(href, plan.href_is_xlink);
            return s.writeRest(node, local);
        }
        try s.raw("<");
        try s.raw(local);
        try s.writeRest(node, local);
    }

    /// An element from after its name to the end of it.
    fn writeRest(s: *Sanitizer, node: ztree.NodeId, local: []const u8) Error!void {
        for (s.tree.node(node).attributes.items) |a| try s.writeAttribute(node, local, a);

        if (std.mem.eql(u8, local, "style")) {
            const sheet = try s.stylesheet(node);
            if (sheet.len == 0) return s.raw("/>");
            try s.raw(">");
            try s.escaped(sheet, .text);
            return s.raw("</style>");
        }

        try s.writeContent(node, local);
    }

    /// What is in an element, and its end tag, `local` being its name in the
    /// output.
    fn writeContent(s: *Sanitizer, node: ztree.NodeId, local: []const u8) Error!void {
        const open = s.out.items.len;
        try s.raw(">");
        const content = s.out.items.len;
        const holds_text = text_elements.has(local);
        for (s.tree.node(node).children.items) |child| {
            const n = s.tree.node(child);
            switch (n.kind) {
                .element => if (s.plans[child].kept) try s.writeElement(child),
                .text => {
                    // Text that is nowhere it could be drawn is a note
                    // somebody left. White space there is the layout.
                    if (holds_text or std.mem.trim(u8, n.value, " \t\r\n").len == 0) {
                        try s.escaped(n.value, .text);
                    } else {
                        s.removed(.metadata, .text, "", node, child);
                    }
                },
                .comment => s.removed(.metadata, .comment, "", node, child),
                .pi => s.removed(.metadata, .instruction, n.name.local, node, child),
                .document, .attribute, .namespace => {},
            }
        }
        if (s.out.items.len == content) {
            s.out.shrinkRetainingCapacity(open);
            return s.raw("/>");
        }
        try s.raw("</");
        try s.raw(local);
        try s.raw(">");
    }

    fn writeAttribute(s: *Sanitizer, node: ztree.NodeId, element: []const u8, attr: ztree.NodeId) Error!void {
        const name = s.tree.node(attr).name;
        const value = s.tree.node(attr).value;

        const xlink = std.mem.eql(u8, name.uri, xlink_ns);
        if (std.mem.eql(u8, name.local, "href") and (xlink or name.uri.len == 0)) {
            return s.writeReference(node, element, attr, xlink);
        }
        if (std.mem.eql(u8, name.uri, ztree.xml_ns)) {
            if (std.mem.eql(u8, name.local, "space")) return s.attribute("xml:space", value);
            if (std.mem.eql(u8, name.local, "lang")) return s.attribute("xml:lang", value);
            // `xml:base` moves what every reference is relative to.
            return s.removed(.load, .attribute, name.local, node, attr);
        }
        if (isHandler(name.local)) return s.removed(.script, .attribute, name.local, node, attr);
        if (name.uri.len != 0) return s.removed(.metadata, .attribute, name.local, node, attr);

        if (std.mem.eql(u8, name.local, "style")) {
            const block = try s.declarations(node, attr, value);
            if (block.len > 0) try s.attribute("style", block);
            return;
        }
        if (std.mem.eql(u8, element, "style")) {
            // On a `<style>`, `media` is a query and `type` says whether this
            // is CSS at all; `stylesheet` has the last word on that.
            if (std.mem.eql(u8, name.local, "media")) {
                const query = try s.cssText(value, .query) orelse
                    return s.removed(.style, .attribute, "media", node, attr);
                return s.attribute("media", query);
            }
            if (std.mem.eql(u8, name.local, "type")) return s.attribute("type", value);
        }
        if (plain_attributes.has(name.local) or isAria(name.local)) return s.attribute(name.local, value);
        if (properties.has(name.local) or css_attributes.has(name.local)) {
            const text = try s.cssText(value, .value) orelse
                return s.removed(valueKind(value), .attribute, name.local, node, attr);
            return s.attribute(name.local, text);
        }
        const kind: Kind = if (std.mem.startsWith(u8, name.local, "data-")) .metadata else .unknown;
        s.removed(kind, .attribute, name.local, node, attr);
    }

    fn writeReference(s: *Sanitizer, node: ztree.NodeId, element: []const u8, attr: ztree.NodeId, xlink: bool) Error!void {
        const value = s.tree.node(attr).value;
        // Settled already, and written ahead of the other attributes.
        if (std.mem.eql(u8, element, "use") or std.mem.eql(u8, element, "image")) return;

        const trimmed = std.mem.trim(u8, value, &url_padding);
        if (localId(value) != null) return s.writeHref(trimmed, xlink);
        if (std.mem.eql(u8, element, "a")) {
            if (s.options.links == .keep_web) {
                if (webUrl(value)) |url| return s.writeHref(url, xlink);
            }
            return s.removed(urlKind(value, .link), .attribute, "href", node, attr);
        }
        if (std.mem.eql(u8, element, "feImage")) {
            const url = try s.picture(node, attr) orelse return;
            return s.writeHref(url, xlink);
        }
        s.removed(urlKind(value, .load), .attribute, "href", node, attr);
    }

    // -- CSS -----------------------------------------------------------------

    const CssUse = enum { value, query, selector };

    /// `src` as CSS written afresh, or null when there is anything in it that
    /// is not allowed where it stands.
    ///
    /// Every bracket has to be closed and every string finished, because the
    /// text is about to be put next to other text, and an unfinished one would
    /// swallow it.
    fn cssText(s: *Sanitizer, src: []const u8, use: CssUse) Error!?[]const u8 {
        var t: css.Tokenizer = .init(src);
        // What closes each bracket that is open.
        var open: [64]css.tokenizer.Tag = undefined;
        var depth: usize = 0;
        var before: css.tokenizer.Tag = .whitespace;
        while (true) {
            const tok = t.next();
            defer before = tok.tag;
            const closes: css.tokenizer.Tag = switch (tok.tag) {
                .eof => break,
                .bad_string, .bad_url, .cdo, .cdc, .semicolon, .open_curly, .close_curly, .at_keyword => return null,
                // `5url(/a)` is a number with an odd unit and then a bracket.
                // It calls nothing, and to anything that reads CSS less
                // carefully than a browser it looks as though it does.
                .open_paren => if (before == .dimension or before == .hash) return null else .close_paren,
                .open_square => .close_square,
                .function => blk: {
                    // A selector's functions are the selector parser's to
                    // judge, and none of them loads anything.
                    if (use != .selector and !try allowedFunction(src, tok, &t)) return null;
                    break :blk .close_paren;
                },
                .close_paren, .close_square => {
                    if (depth == 0 or open[depth - 1] != tok.tag) return null;
                    depth -= 1;
                    continue;
                },
                .url => {
                    if (use != .value or tok.unterminated or tok.needs_decode) return null;
                    if (localId(tok.raw(src)) == null) return null;
                    continue;
                },
                .string => {
                    if (tok.unterminated) return null;
                    // No name of a font or a feature needs these, and without
                    // them no string looks like anything but a string.
                    if (std.mem.findAny(u8, tok.raw(src), "()<>{}\\;") != null) return null;
                    continue;
                },
                .ident, .hash, .dimension => {
                    // `.a\:b` is a class people really do write. An escape in
                    // a value is only ever hiding something.
                    if (tok.needs_decode and use != .selector) return null;
                    continue;
                },
                else => continue,
            };
            if (depth == open.len) return null;
            open[depth] = closes;
            depth += 1;
        }
        if (depth != 0) return null;
        var out: std.ArrayList(u8) = .empty;
        try css.serialize.tokens(s.arena, src, &out);
        return std.mem.trim(u8, out.items, " \t\r\n\x0c");
    }

    /// Whether `tok` calls something on the list -- and, when it is a `url(`
    /// with its argument quoted, whether that names something in here. `t` is
    /// just past `tok` and is not moved.
    fn allowedFunction(src: []const u8, tok: css.Token, t: *const css.Tokenizer) Error!bool {
        if (tok.needs_decode) return false;
        var buf: [32]u8 = undefined;
        const name = tok.raw(src);
        if (name.len > buf.len) return false;
        const lower = std.ascii.lowerString(&buf, name);
        if (!std.mem.eql(u8, lower, "url")) return functions.has(lower);

        var ahead = t.*;
        var arg = ahead.next();
        while (arg.tag == .whitespace) arg = ahead.next();
        if (arg.tag != .string or arg.needs_decode or arg.unterminated) return false;
        if (localId(arg.raw(src)) == null) return false;
        var end = ahead.next();
        while (end.tag == .whitespace) end = ahead.next();
        return end.tag == .close_paren;
    }

    /// Why a value was turned down, for the report and nothing else.
    fn valueKind(value: []const u8) Kind {
        for ([_][]const u8{ "url(", "image-set(", "src(", "image(" }) |f| {
            if (std.ascii.findIgnoreCase(value, f) != null) return .load;
        }
        return .style;
    }

    /// The declarations of a block that are allowed. `source` is the `style`
    /// attribute or the `<style>` the block is in.
    fn declarations(s: *Sanitizer, node: ztree.NodeId, source: ztree.NodeId, block: []const u8) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var it = css.declaration.iterate(block);
        while (it.next()) |d| {
            var buf: [64]u8 = undefined;
            const known = !d.escaped and d.name.len <= buf.len and blk: {
                const lower = std.ascii.lowerString(&buf, d.name);
                break :blk properties.has(lower) or css_attributes.has(d.name) or isCustomProperty(lower);
            };
            if (!known) {
                s.removed(propertyKind(d.name), .property, d.name, node, source);
                continue;
            }
            const value = try s.cssText(d.value, .value) orelse {
                s.removed(valueKind(d.value), .property, d.name, node, source);
                continue;
            };
            if (value.len == 0) continue;
            if (out.items.len > 0) try out.append(s.arena, ';');
            try out.appendSlice(s.arena, d.name);
            try out.append(s.arena, ':');
            try out.appendSlice(s.arena, value);
            if (d.important) try out.appendSlice(s.arena, "!important");
        }
        return out.items;
    }

    fn isCustomProperty(name: []const u8) bool {
        if (name.len < 3 or !std.mem.startsWith(u8, name, "--")) return false;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
        return true;
    }

    fn propertyKind(name: []const u8) Kind {
        if (std.ascii.startsWithIgnoreCase(name, "animation") or
            std.ascii.startsWithIgnoreCase(name, "transition")) return .animation;
        // An editor's own, such as `-inkscape-font-specification`.
        if (std.mem.startsWith(u8, name, "-")) return .metadata;
        return .style;
    }

    /// What is left of a `<style>` element's text.
    fn stylesheet(s: *Sanitizer, node: ztree.NodeId) Error![]const u8 {
        if (s.tree.attributeValue(node, "", "type")) |t| {
            const kind = std.mem.trim(u8, t, " \t\r\n");
            if (kind.len != 0 and !std.ascii.eqlIgnoreCase(kind, "text/css")) {
                s.removed(.style, .text, "", node, node);
                return "";
            }
        }
        // Its own text and not its descendants', which is all of it that is
        // a stylesheet; `planElement` has reported any elements.
        var text: std.ArrayList(u8) = .empty;
        for (s.tree.node(node).children.items) |c| {
            if (s.tree.node(c).kind == .text) try text.appendSlice(s.arena, s.tree.node(c).value);
        }
        var out: std.ArrayList(u8) = .empty;
        var namespaces: std.ArrayList(u8) = .empty;
        try s.rules(node, text.items, &out, &namespaces, 0);
        return out.items;
    }

    /// The rules of a stylesheet, or of an `@media` block in one.
    fn rules(
        s: *Sanitizer,
        node: ztree.NodeId,
        src: []const u8,
        out: *std.ArrayList(u8),
        namespaces: *std.ArrayList(u8),
        depth: usize,
    ) Error!void {
        var t: css.Tokenizer = .init(src);
        var tok = t.next();
        while (true) {
            switch (tok.tag) {
                .eof => return,
                .whitespace, .cdo, .cdc => {
                    tok = t.next();
                    continue;
                },
                else => {},
            }
            try spend(&s.budget.rules, 1, error.TooComplex);

            const first = tok;
            const at_rule = first.tag == .at_keyword;
            const start = if (at_rule) first.loc.end else first.loc.start;
            if (at_rule) tok = t.next();

            // The prelude: up to a `{`, or a `;` that ends an at-rule, outside
            // any other bracket.
            var nested: usize = 0;
            while (true) : (tok = t.next()) switch (tok.tag) {
                .eof => break,
                .open_curly => if (nested == 0) break else {
                    nested += 1;
                },
                .semicolon => if (at_rule and nested == 0) break,
                .open_paren, .open_square, .function => nested += 1,
                .close_paren, .close_square, .close_curly => nested -|= 1,
                else => {},
            };
            const prelude = src[start..tok.loc.start];
            var block: ?[]const u8 = null;
            if (tok.tag == .open_curly) {
                const from = tok.loc.end;
                nested = 1;
                while (nested > 0) {
                    tok = t.next();
                    switch (tok.tag) {
                        .eof => break,
                        .open_curly, .open_paren, .open_square, .function => nested += 1,
                        .close_curly, .close_paren, .close_square => nested -= 1,
                        else => {},
                    }
                }
                block = src[from..tok.loc.start];
            }
            if (tok.tag != .eof) tok = t.next();

            if (at_rule) {
                try s.atRule(node, first.raw(src), prelude, block, out, namespaces, depth);
            } else {
                try s.styleRule(node, prelude, block, out, namespaces.items);
            }
        }
    }

    fn atRule(
        s: *Sanitizer,
        node: ztree.NodeId,
        name: []const u8,
        prelude: []const u8,
        block: ?[]const u8,
        out: *std.ArrayList(u8),
        namespaces: *std.ArrayList(u8),
        depth: usize,
    ) Error!void {
        if (std.ascii.eqlIgnoreCase(name, "media") and block != null and depth < max_media_depth) {
            if (try s.cssText(prelude, .query)) |query| {
                var inner: std.ArrayList(u8) = .empty;
                try s.rules(node, block.?, &inner, namespaces, depth + 1);
                if (inner.items.len == 0) return;
                try out.appendSlice(s.arena, "@media ");
                try out.appendSlice(s.arena, query);
                try out.append(s.arena, '{');
                try out.appendSlice(s.arena, inner.items);
                try out.append(s.arena, '}');
                return;
            }
        }
        // Only ahead of every other rule, which is the only place it counts.
        if (std.ascii.eqlIgnoreCase(name, "namespace") and block == null and
            depth == 0 and out.items.len == namespaces.items.len)
        {
            if (try s.namespaceRule(prelude)) |rule| {
                if (namespaces.items.len + rule.len <= max_namespace_text) {
                    try namespaces.appendSlice(s.arena, rule);
                    try out.appendSlice(s.arena, rule);
                    return;
                }
            }
        }
        const kind: Kind = if (std.ascii.eqlIgnoreCase(name, "import") or
            std.ascii.eqlIgnoreCase(name, "font-face"))
            .load
        else if (std.ascii.endsWithIgnoreCase(name, "keyframes"))
            .animation
        else
            .style;
        s.removed(kind, .rule, name, node, node);
    }

    /// An `@namespace`, written afresh. Its URL is a name and is never
    /// fetched, but it is only kept when it is one an SVG has any use for.
    fn namespaceRule(s: *Sanitizer, prelude: []const u8) Error!?[]const u8 {
        var t: css.Tokenizer = .init(prelude);
        var prefix: []const u8 = "";
        var url: ?[]const u8 = null;
        while (true) {
            const tok = t.next();
            if (tok.needs_decode or tok.unterminated) return null;
            switch (tok.tag) {
                .eof => break,
                .whitespace => {},
                .ident => {
                    if (prefix.len > 0 or url != null) return null;
                    prefix = tok.raw(prelude);
                },
                .string, .url => {
                    if (url != null) return null;
                    url = tok.raw(prelude);
                },
                // `url(` with its argument quoted.
                .function => if (!std.ascii.eqlIgnoreCase(tok.raw(prelude), "url")) return null,
                .close_paren => {},
                else => return null,
            }
        }
        const known: []const u8 = for ([_][]const u8{ svg_ns, xlink_ns }) |ns| {
            if (std.mem.eql(u8, url orelse return null, ns)) break ns;
        } else return null;
        return try std.fmt.allocPrint(s.arena, "@namespace {s}{s}\"{s}\";", .{
            prefix, if (prefix.len > 0) " " else "", known,
        });
    }

    fn styleRule(
        s: *Sanitizer,
        node: ztree.NodeId,
        prelude: []const u8,
        block: ?[]const u8,
        out: *std.ArrayList(u8),
        namespaces: []const u8,
    ) Error!void {
        const selector = std.mem.trim(u8, prelude, " \t\r\n\x0c");
        const text = if (block != null) try s.cssText(selector, .selector) else null;
        if (text == null or !try s.isSelector(text.?, namespaces)) {
            return s.removed(.style, .rule, selector, node, node);
        }
        const body = try s.declarations(node, node, block.?);
        if (body.len == 0) return;
        try out.appendSlice(s.arena, text.?);
        try out.append(s.arena, '{');
        try out.appendSlice(s.arena, body);
        try out.append(s.arena, '}');
    }

    /// Whether this is a selector a still picture can use, by the same reading
    /// the renderer gives it: no `:hover`, no pseudo-elements, no nesting.
    fn isSelector(s: *Sanitizer, text: []const u8, namespaces: []const u8) Error!bool {
        const src = try std.fmt.allocPrint(s.gpa, "{s}{s}{{}}", .{ namespaces, text });
        defer s.gpa.free(src);
        var sheet = css.parseWith(s.gpa, &.{src}, .{ .profile = .svg2 }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        defer sheet.deinit();
        return sheet.rules.len == 1;
    }
};

// -- tests -------------------------------------------------------------------

fn expectClean(src: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    const got = try sanitize(gpa, src, .{});
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
    // Sanitizing what has been sanitized changes nothing.
    const again = try sanitize(gpa, got, .{});
    defer gpa.free(again);
    try testing.expectEqualStrings(got, again);
}

const head = "<svg xmlns=\"http://www.w3.org/2000/svg\">";
const xhead = "<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\">";

test "a still picture comes back as it was" {
    const src = head ++
        "\n  <title>A &amp; B</title><defs><linearGradient id=\"g\"><stop offset=\"0\" stop-color=\"rgb(1, 2, 3)\"/></linearGradient></defs>" ++
        "<g role=\"img\" aria-label=\"x\"><rect id=\"r\" width=\"4\" height=\"4\" fill=\"url(#g) red\"/></g><use href=\"#r\" x=\"4\"/></svg>";
    try expectClean(src, src);
}

test "names in no namespace, or prefixed, come out as SVG" {
    try expectClean("<svg><rect/></svg>", head ++ "<rect/></svg>");
    try expectClean("<s:svg xmlns:s='http://www.w3.org/2000/svg'><s:g/></s:svg>", head[0 .. head.len - 1] ++ "><g/></svg>");
}

test "scripts and handlers go" {
    try expectClean(head ++ "<script>x()</script><g onload='x()' OnClick='y()'/></svg>", head ++ "<g/></svg>");
}

test "references out of the document go, and the ones in it stay" {
    try expectClean(head ++ "<use href='http://e.test/a.svg#x'/><use href='/a.gif#x' id='u'/></svg>", head ++ "<g/><g id=\"u\"/></svg>");
    try expectClean(head ++ "<rect fill='url(http://e.test/a#b)' stroke='url(\"#a\")'/></svg>", head ++ "<rect stroke=\"url(&quot;#a&quot;)\"/></svg>");
    try expectClean(head ++ "<linearGradient xmlns:q='http://www.w3.org/1999/xlink' id='a'/><linearGradient xmlns:q='http://www.w3.org/1999/xlink' q:href='#a'/></svg>", xhead ++ "<linearGradient id=\"a\"/><linearGradient xlink:href=\"#a\"/></svg>");
}

test "a link loses where it goes, unless it was asked for" {
    const gpa = testing.allocator;
    const src = head ++ "<a href='https://e.test/?a=1&amp;b=2'><rect/></a><a href='javascript:x()'/><a href='#r'/></svg>";
    try expectClean(src, head ++ "<a><rect/></a><a/><a href=\"#r\"/></svg>");
    const kept = try sanitize(gpa, src, .{ .links = .keep_web });
    defer gpa.free(kept);
    try testing.expectEqualStrings(head ++ "<a href=\"https://e.test/?a=1&amp;b=2\"><rect/></a><a/><a href=\"#r\"/></svg>", kept);
}

test "declarations are kept one by one" {
    try expectClean(
        head ++ "<rect style='fill:red ! important;behavior:url(#x);stroke:url(//e.test/);--tone:blue;STROKE-WIDTH:2;fill:expression(1)'/></svg>",
        head ++ "<rect style=\"fill:red!important;--tone:blue;STROKE-WIDTH:2\"/></svg>",
    );
    // A bracket left open would swallow whatever was put after it.
    try expectClean(head ++ "<rect style='fill:rgb(1,2'/><rect style='fill:\\75rl(#a)'/></svg>", head ++ "<rect/><rect/></svg>");
}

test "every way CSS has of loading something goes" {
    for ([_][]const u8{
        "url(http://e.test/)",    "url('http://e.test/')", "URL(http://e.test/)",
        "image-set('/a.png' 1x)", "src('/a.png')",         "u\\72l(/a)",
        "image('/a.png')",        "cross-fade(url(/a))",   "url(#a) url(/b)",
        "url()",                  "url('')",               "-webkit-image-set(url(/a) 1x)",
        "var(--a, url(/b))",      "url('#a' /b)",          "element(#a)",
        "5url(/a)",               "#url(/a)",
    }) |value| {
        const src = try std.fmt.allocPrint(testing.allocator, head ++ "<style>a{{fill:{s}}}</style><g mask=\"{s}\"/></svg>", .{ value, value });
        defer testing.allocator.free(src);
        try expectClean(src, head ++ "<style/><g/></svg>");
    }
}

test "a stylesheet keeps its still rules" {
    try expectClean(
        head ++ "<style type='text/css'>@import url(/a.css);@namespace s url(http://www.w3.org/2000/svg);" ++
            "<![CDATA[ /* note */ s|g > rect:nth-child(2n+1), .a\\:b { fill : red ; cursor:url(/c) }" ++
            " rect:hover{fill:blue} @font-face{font-family:x;src:url(data:font/woff,)}" ++
            "@media (prefers-color-scheme:dark){ .a{fill:white} @media print{b:hover{}} }" ++
            "@keyframes k{from{fill:red}} .z{fill:green ]]></style></svg>",
        head ++ "<style type=\"text/css\">@namespace s \"http://www.w3.org/2000/svg\";" ++
            "s|g &gt; rect:nth-child(2n/**/+1), .a\\:b{fill:red}@media (prefers-color-scheme:dark){.a{fill:white}}.z{fill:green}</style></svg>",
    );
    try expectClean(head ++ "<style type='text/less'>a{fill:red}</style></svg>", head ++ "<style type=\"text/less\"/></svg>");
}

test "notes and an editor's own things go" {
    try expectClean(
        "<?xml version='1.0'?><!-- a --><svg xmlns='http://www.w3.org/2000/svg' xmlns:i='urn:i' i:v='1' data-x='1'><!-- b --><metadata>me</metadata><i:view/>loose<g i:label='q'/></svg>",
        head ++ "<g/></svg>",
    );
}

test "the document's own entities are expanded, and no others" {
    try expectClean(
        "<!DOCTYPE svg [<!ENTITY ns 'http://www.w3.org/2000/svg'>]><svg xmlns='&ns;'><title>&#60;b&#62;</title></svg>",
        head ++ "<title>&lt;b&gt;</title></svg>",
    );
    try testing.expectError(error.ExternalEntityReference, sanitize(
        testing.allocator,
        "<!DOCTYPE svg [<!ENTITY x SYSTEM 'file:///etc/passwd'>]><svg><title>&x;</title></svg>",
        .{},
    ));
    // An attribute given a default by the document type is looked at like one
    // that was written.
    try expectClean("<!DOCTYPE svg [<!ATTLIST g onload CDATA 'x()' fill CDATA 'red'>]><svg><g/></svg>", head ++ "<g fill=\"red\"/></svg>");
}

test "entities are bounded over the document and not only in one value" {
    const gpa = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    // Each reference reads a million bytes and comes to nothing.
    try src.appendSlice(gpa, "<!DOCTYPE svg [<!ENTITY z ''><!ENTITY a '");
    for (0..100) |_| try src.appendSlice(gpa, "&z;");
    try src.appendSlice(gpa, "'><!ENTITY b '");
    for (0..100) |_| try src.appendSlice(gpa, "&a;");
    try src.appendSlice(gpa, "'><!ENTITY c '");
    for (0..20) |_| try src.appendSlice(gpa, "&b;");
    try src.appendSlice(gpa, "'>]><svg>");
    for (0..50) |_| try src.appendSlice(gpa, "<g id='&c;'/>");
    try src.appendSlice(gpa, "</svg>");
    try testing.expectError(error.EntityExpansionLimit, sanitize(gpa, src.items, .{}));
}

/// Ten groups, each using the one before ten times.
fn bomb(gpa: Allocator, decoy: []const u8) ![]u8 {
    var src: std.ArrayList(u8) = .empty;
    errdefer src.deinit(gpa);
    try src.appendSlice(gpa, head);
    try src.appendSlice(gpa, decoy);
    try src.appendSlice(gpa, "<g id='a0'><rect/></g>");
    for (1..11) |i| {
        try src.print(gpa, "<g id='a{d}'>", .{i});
        for (0..10) |_| try src.print(gpa, "<use href='#a{d}'/>", .{i - 1});
        try src.appendSlice(gpa, "</g>");
    }
    try src.appendSlice(gpa, "</svg>");
    return src.toOwnedSlice(gpa);
}

test "what <use> multiplies is bounded, whatever stands in front of it" {
    const gpa = testing.allocator;
    // Each decoy has the id the bomb is built on and is not in the output, or
    // not as it was, so a count made with it would come out small.
    for ([_][]const u8{
        "",
        "<script id='a5'/>",
        "<metadata id='a5'/>",
        "<style><g id='a5'/></style>",
        "<title><g id='a5'/></title>",
        "<use href='#none'><g id='a5'/></use>",
        "<image href='/a.png'><g id='a5'/></image>",
    }) |decoy| {
        const src = try bomb(gpa, decoy);
        defer gpa.free(src);
        try testing.expectError(error.TooManyExpandedElements, sanitize(gpa, src, .{}));
    }
}

test "a <use> that draws itself loses its reference" {
    try expectClean(head ++ "<g id='a'><use href='#a'/></g></svg>", head ++ "<g id=\"a\"><g/></g></svg>");
    try expectClean(
        head ++ "<g id='a'><use href='#b'/></g><g id='b'><use href='#a'/></g></svg>",
        head ++ "<g id=\"a\"><use href=\"#b\"/></g><g id=\"b\"><g/></g></svg>",
    );
}

test "an id is found the way a browser finds it" {
    try expectClean(head ++ "<g id='a'/><use href='#%61'/></svg>", head ++ "<g id=\"a\"/><use href=\"#%61\"/></svg>");
    // Either of two elements, depending on who is asked.
    try expectClean(head ++ "<g id='a'/><g id='%61'/><use href='#%61'/></svg>", head ++ "<g id=\"a\"/><g id=\"%61\"/><g/></svg>");
}

test "bitmaps are known by their bytes, and anything else goes" {
    // GIF89a, said to be HTML.
    try expectClean(head ++ "<image href='data:text/html;base64,R0lGODlhAQ=='/></svg>", head ++ "<image href=\"data:image/gif;base64,R0lGODlhAQ==\"/></svg>");
    // HTML, said to be a GIF.
    try expectClean(head ++ "<image href='data:image/gif,%3Cscript%3E'/><image href='/a.png' id='i'/></svg>", head ++ "<g/><g id=\"i\"/></svg>");
}

test "an SVG in an SVG is sanitized too" {
    const gpa = testing.allocator;
    const got = try sanitize(gpa, head ++ "<image href='data:image/svg+xml,%3Csvg%3E%3Cscript/%3E%3Crect/%3E%3C/svg%3E'/></svg>", .{});
    defer gpa.free(got);
    const start = std.mem.find(u8, got, "base64,").? + "base64,".len;
    const end = std.mem.findScalarPos(u8, got, start, '"').?;
    var buf: [256]u8 = undefined;
    const size = try std.base64.standard.Decoder.calcSizeForSlice(got[start..end]);
    try std.base64.standard.Decoder.decode(buf[0..size], got[start..end]);
    try testing.expectEqualStrings(head ++ "<rect/></svg>", buf[0..size]);
    // And not without end.
    const flat = try sanitize(gpa, got, .{ .limits = .{ .max_picture_depth = 0 } });
    defer gpa.free(flat);
    try testing.expectEqualStrings(head ++ "<g/></svg>", flat);
}

test "the limits refuse" {
    const gpa = testing.allocator;
    const src = head ++ "<g/><g a='1' b='2'/></svg>";
    try testing.expectError(error.InputTooLarge, sanitize(gpa, src, .{ .limits = .{ .max_input_bytes = 10 } }));
    try testing.expectError(error.OutputTooLarge, sanitize(gpa, src, .{ .limits = .{ .max_output_bytes = 10 } }));
    try testing.expectError(error.TooManyElements, sanitize(gpa, src, .{ .limits = .{ .max_elements = 2 } }));
    try testing.expectError(error.TooComplex, sanitize(gpa, src, .{ .limits = .{ .max_nodes = 5 } }));
}

test "what is not an SVG is refused" {
    const gpa = testing.allocator;
    try testing.expectError(error.NotAnSvg, sanitize(gpa, "<html/>", .{}));
    try testing.expectError(error.NotAnSvg, sanitize(gpa, "<svg xmlns='http://www.w3.org/1999/xhtml'/>", .{}));
    try testing.expectError(error.InvalidText, sanitize(gpa, "<svg id='\xff'/>", .{}));
    try testing.expectError(error.InvalidText, sanitize(gpa, "<svg id='\x01'/>", .{}));
    try testing.expectError(error.MismatchedEndTag, sanitize(gpa, "<svg><g></svg>", .{}));
}

test "the report says what went and where from" {
    const gpa = testing.allocator;
    var buf: [2]Removal = undefined;
    var report: Report = .{ .buf = &buf };
    const got = try sanitize(gpa, head ++ "<g id='logo'><rect onload='x()'/></g><script/><!-- --></svg>", .{ .report = &report });
    defer gpa.free(got);
    try testing.expect(!report.isEmpty());
    try testing.expectEqual(2, report.items().len);
    try testing.expectEqual(1, report.overflow);
    try testing.expectEqual(2, report.count(.script));
    try testing.expectEqual(1, report.count(.metadata));
    // Elements are decided on first.
    try testing.expectEqualStrings("script", report.items()[0].name.slice());
    const handler = &report.items()[1];
    try testing.expectEqual(What.attribute, handler.what);
    try testing.expectEqualStrings("onload", handler.name.slice());
    try testing.expectEqualStrings("rect", handler.element.slice());
    try testing.expectEqualStrings("logo", handler.id.slice());
}

test "the report says which bytes went" {
    const gpa = testing.allocator;
    // What each removal has to point at, in the order they are reported:
    // elements and references are decided on before anything is written.
    const embedded = "href='data:image/svg+xml,%3Csvg onload=%22x()%22/%3E'";
    const cases = [_]struct { []const u8, []const []const u8 }{
        .{ "<?xml-stylesheet href='a'?><!-- \u{e9} --><svg/>", &.{ "<?xml-stylesheet href='a'?>", "<!-- \u{e9} -->" } },
        .{ "<svg><g onload='x()'/><script>y()</script></svg>", &.{ "<script>y()</script>", "onload='x()'" } },
        .{ "<svg><use href='#u'/><use id='u' href='#u'/>note</svg>", &.{ "href='#u'", "note" } },
        .{ "<svg><g style='fill:url(/a)'/><style>@import 'b';g:hover{}</style></svg>", &.{
            "style='fill:url(/a)'",
            "<style>@import 'b';g:hover{}</style>",
            "<style>@import 'b';g:hover{}</style>",
        } },
        // The reference goes and the element with it, and the script it held
        // is still told of.
        .{ "<svg><image href='1' onerror='x()'/></svg>", &.{ "href='1'", "onerror='x()'" } },
        .{ "<svg><image " ++ embedded ++ "/></svg>", &.{embedded} },
        // Read as Latin-1, and placed in the bytes as they were given.
        .{ "<?xml version='1.0' encoding='iso-8859-1'?><svg id='\xe9\xe9'><script/></svg>", &.{"<script/>"} },
    };
    for (cases) |c| {
        const src, const wants = c;
        var buf: [8]Removal = undefined;
        var report: Report = .{ .buf = &buf };
        gpa.free(try sanitize(gpa, src, .{ .report = &report }));
        try testing.expectEqual(wants.len, report.items().len);
        for (wants, report.items()) |want, got| {
            try testing.expectEqualStrings(want, src[got.span.?.start..got.span.?.end]);
        }
    }

    var buf: [1]Removal = undefined;
    var report: Report = .{ .buf = &buf };
    gpa.free(try sanitize(gpa, "<!DOCTYPE svg [<!ATTLIST g onload CDATA 'x()'>]><svg><g/></svg>", .{ .report = &report }));
    try testing.expectEqual(null, report.items()[0].span);
}

test "a long name is cut between characters" {
    const n: Name = .of("\u{e9}" ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\u{e9}\u{e9}");
    try testing.expect(std.unicode.utf8ValidateSlice(n.slice()));
    try testing.expectEqual(62, n.slice().len);
}

test "every allocation can fail" {
    const src = "<!DOCTYPE svg [<!ENTITY r 'red'>]>" ++ xhead ++
        "<style>@media print{.a{fill:&r;}}</style><g id='a'/><use xlink:href='#%61'/><image href='data:image/svg+xml,%3Csvg/%3E'/></svg>";
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, text: []const u8) !void {
            gpa.free(try sanitize(gpa, text, .{}));
        }
    }.run, .{src});
}

const std = @import("std");

pub const max_output_bytes: usize = 32 * 1024;

pub const FormatOptions = struct {
    line_ending: []const u8 = "\n",
    base_indent: []const u8 = "",
};

pub const ExpandResult = struct {
    text: []u8,
    anchor: usize,
    head: usize,
};

const shorthands = std.StaticStringMap([]const u8).initComptime(.{
    // Display & Layout
    .{ "d:n", "display: none;" },
    .{ "dn", "display: none;" },
    .{ "d:b", "display: block;" },
    .{ "db", "display: block;" },
    .{ "d:i", "display: inline;" },
    .{ "di", "display: inline;" },
    .{ "d:ib", "display: inline-block;" },
    .{ "dib", "display: inline-block;" },
    .{ "d:f", "display: flex;" },
    .{ "df", "display: flex;" },
    .{ "d:if", "display: inline-flex;" },
    .{ "dif", "display: inline-flex;" },
    .{ "d:g", "display: grid;" },
    .{ "dg", "display: grid;" },
    .{ "d:ig", "display: inline-grid;" },
    .{ "dig", "display: inline-grid;" },
    .{ "d:c", "display: contents;" },

    // Flexbox & Grid alignment
    .{ "fdr", "flex-direction: row;" },
    .{ "fdrr", "flex-direction: row-reverse;" },
    .{ "fdc", "flex-direction: column;" },
    .{ "fdcr", "flex-direction: column-reverse;" },
    .{ "fww", "flex-wrap: wrap;" },
    .{ "fxww", "flex-wrap: wrap;" },
    .{ "fxwn", "flex-wrap: nowrap;" },
    .{ "aic", "align-items: center;" },
    .{ "aifs", "align-items: flex-start;" },
    .{ "aife", "align-items: flex-end;" },
    .{ "ais", "align-items: stretch;" },
    .{ "aib", "align-items: baseline;" },
    .{ "acc", "align-content: center;" },
    .{ "asc", "align-self: center;" },
    .{ "jcc", "justify-content: center;" },
    .{ "jcfs", "justify-content: flex-start;" },
    .{ "jcfe", "justify-content: flex-end;" },
    .{ "jcsb", "justify-content: space-between;" },
    .{ "jcsa", "justify-content: space-around;" },
    .{ "jcse", "justify-content: space-evenly;" },
    .{ "pic", "place-items: center;" },
    .{ "pcc", "place-content: center;" },

    // Positioning
    .{ "pos", "position: relative;" },
    .{ "posr", "position: relative;" },
    .{ "posa", "position: absolute;" },
    .{ "posf", "position: fixed;" },
    .{ "poss", "position: sticky;" },
    .{ "post", "position: static;" },
    .{ "pos:r", "position: relative;" },
    .{ "pos:a", "position: absolute;" },
    .{ "pos:f", "position: fixed;" },
    .{ "pos:s", "position: sticky;" },

    // Box & Spacing helpers
    .{ "ma", "margin: auto;" },
    .{ "m0a", "margin: 0 auto;" },
    .{ "m0-a", "margin: 0 auto;" },
    .{ "wa", "width: auto;" },
    .{ "ha", "height: auto;" },
    .{ "bxzb", "box-sizing: border-box;" },
    .{ "bxzc", "box-sizing: content-box;" },

    // Typography
    .{ "tac", "text-align: center;" },
    .{ "tal", "text-align: left;" },
    .{ "tar", "text-align: right;" },
    .{ "taj", "text-align: justify;" },
    .{ "tdn", "text-decoration: none;" },
    .{ "tdu", "text-decoration: underline;" },
    .{ "tdl", "text-decoration: line-through;" },
    .{ "ttu", "text-transform: uppercase;" },
    .{ "ttl", "text-transform: lowercase;" },
    .{ "ttc", "text-transform: capitalize;" },
    .{ "ttn", "text-transform: none;" },
    .{ "wsnw", "white-space: nowrap;" },
    .{ "wsp", "white-space: pre;" },
    .{ "wspw", "white-space: pre-wrap;" },
    .{ "toe", "text-overflow: ellipsis;" },
    .{ "fwb", "font-weight: bold;" },
    .{ "fwn", "font-weight: normal;" },
    .{ "fsi", "font-style: italic;" },
    .{ "fsn", "font-style: normal;" },

    // Overflow & Visibility
    .{ "ovh", "overflow: hidden;" },
    .{ "ova", "overflow: auto;" },
    .{ "ovs", "overflow: scroll;" },
    .{ "ovv", "overflow: visible;" },
    .{ "ovxh", "overflow-x: hidden;" },
    .{ "ovxa", "overflow-x: auto;" },
    .{ "ovyh", "overflow-y: hidden;" },
    .{ "ovya", "overflow-y: auto;" },
    .{ "vh", "visibility: hidden;" },
    .{ "vv", "visibility: visible;" },

    // Interaction & Misc
    .{ "curp", "cursor: pointer;" },
    .{ "curd", "cursor: default;" },
    .{ "curt", "cursor: text;" },
    .{ "curn", "cursor: not-allowed;" },
    .{ "bdn", "border: none;" },
    .{ "oln", "outline: none;" },
    .{ "pen", "pointer-events: none;" },
    .{ "pea", "pointer-events: auto;" },
    .{ "usn", "user-select: none;" },
    .{ "bgn", "background: none;" },
    .{ "bgt", "background: transparent;" },
    .{ "bgct", "background-color: transparent;" },
    .{ "ct", "color: transparent;" },
    .{ "listn", "list-style: none;" },
    .{ "fln", "float: none;" },
    .{ "fll", "float: left;" },
    .{ "flr", "float: right;" },
    .{ "clb", "clear: both;" },
});

const PropKind = enum {
    length,
    unitless,
    color,
    border,
    keyword,
};

const PropDef = struct {
    name: []const u8,
    kind: PropKind,
};

const props = std.StaticStringMap(PropDef).initComptime(.{
    // Margin / Padding
    .{ "m", PropDef{ .name = "margin", .kind = .length } },
    .{ "mt", PropDef{ .name = "margin-top", .kind = .length } },
    .{ "mr", PropDef{ .name = "margin-right", .kind = .length } },
    .{ "mb", PropDef{ .name = "margin-bottom", .kind = .length } },
    .{ "ml", PropDef{ .name = "margin-left", .kind = .length } },
    .{ "mx", PropDef{ .name = "margin-inline", .kind = .length } },
    .{ "my", PropDef{ .name = "margin-block", .kind = .length } },
    .{ "p", PropDef{ .name = "padding", .kind = .length } },
    .{ "pt", PropDef{ .name = "padding-top", .kind = .length } },
    .{ "pr", PropDef{ .name = "padding-right", .kind = .length } },
    .{ "pb", PropDef{ .name = "padding-bottom", .kind = .length } },
    .{ "pl", PropDef{ .name = "padding-left", .kind = .length } },
    .{ "px", PropDef{ .name = "padding-inline", .kind = .length } },
    .{ "py", PropDef{ .name = "padding-block", .kind = .length } },

    // Sizing
    .{ "w", PropDef{ .name = "width", .kind = .length } },
    .{ "h", PropDef{ .name = "height", .kind = .length } },
    .{ "maw", PropDef{ .name = "max-width", .kind = .length } },
    .{ "mah", PropDef{ .name = "max-height", .kind = .length } },
    .{ "miw", PropDef{ .name = "min-width", .kind = .length } },
    .{ "mih", PropDef{ .name = "min-height", .kind = .length } },

    // Positioning offsets
    .{ "t", PropDef{ .name = "top", .kind = .length } },
    .{ "r", PropDef{ .name = "right", .kind = .length } },
    .{ "b", PropDef{ .name = "bottom", .kind = .length } },
    .{ "l", PropDef{ .name = "left", .kind = .length } },
    .{ "ins", PropDef{ .name = "inset", .kind = .length } },

    // Grid / Flex spacing
    .{ "g", PropDef{ .name = "gap", .kind = .length } },
    .{ "rg", PropDef{ .name = "row-gap", .kind = .length } },
    .{ "cg", PropDef{ .name = "column-gap", .kind = .length } },
    .{ "fb", PropDef{ .name = "flex-basis", .kind = .length } },

    // Borders & Radius
    .{ "bdrs", PropDef{ .name = "border-radius", .kind = .length } },
    .{ "bdw", PropDef{ .name = "border-width", .kind = .length } },
    .{ "bd", PropDef{ .name = "border", .kind = .border } },
    .{ "bdt", PropDef{ .name = "border-top", .kind = .border } },
    .{ "bdr", PropDef{ .name = "border-right", .kind = .border } },
    .{ "bdb", PropDef{ .name = "border-bottom", .kind = .border } },
    .{ "bdl", PropDef{ .name = "border-left", .kind = .border } },
    .{ "ol", PropDef{ .name = "outline", .kind = .border } },

    // Typography lengths
    .{ "fz", PropDef{ .name = "font-size", .kind = .length } },
    .{ "lts", PropDef{ .name = "letter-spacing", .kind = .length } },
    .{ "ti", PropDef{ .name = "text-indent", .kind = .length } },

    // Unitless numeric properties
    .{ "z", PropDef{ .name = "z-index", .kind = .unitless } },
    .{ "op", PropDef{ .name = "opacity", .kind = .unitless } },
    .{ "fw", PropDef{ .name = "font-weight", .kind = .unitless } },
    .{ "lh", PropDef{ .name = "line-height", .kind = .unitless } },
    .{ "fg", PropDef{ .name = "flex-grow", .kind = .unitless } },
    .{ "fs", PropDef{ .name = "flex-shrink", .kind = .unitless } },
    .{ "fx", PropDef{ .name = "flex", .kind = .unitless } },
    .{ "ord", PropDef{ .name = "order", .kind = .unitless } },
    .{ "colm", PropDef{ .name = "columns", .kind = .unitless } },

    // Colors
    .{ "c", PropDef{ .name = "color", .kind = .color } },
    .{ "bg", PropDef{ .name = "background", .kind = .color } },
    .{ "bgc", PropDef{ .name = "background-color", .kind = .color } },
    .{ "bdc", PropDef{ .name = "border-color", .kind = .color } },
    .{ "olc", PropDef{ .name = "outline-color", .kind = .color } },
    .{ "fill", PropDef{ .name = "fill", .kind = .color } },
    .{ "stroke", PropDef{ .name = "stroke", .kind = .color } },

    // Keyword / open-value properties
    .{ "d", PropDef{ .name = "display", .kind = .keyword } },
    .{ "ff", PropDef{ .name = "font-family", .kind = .keyword } },
    .{ "bgi", PropDef{ .name = "background-image", .kind = .keyword } },
    .{ "bgsz", PropDef{ .name = "background-size", .kind = .keyword } },
    .{ "bgp", PropDef{ .name = "background-position", .kind = .keyword } },
    .{ "bgr", PropDef{ .name = "background-repeat", .kind = .keyword } },
    .{ "bxsh", PropDef{ .name = "box-shadow", .kind = .keyword } },
    .{ "tsh", PropDef{ .name = "text-shadow", .kind = .keyword } },
    .{ "trf", PropDef{ .name = "transform", .kind = .keyword } },
    .{ "trs", PropDef{ .name = "transition", .kind = .keyword } },
    .{ "anim", PropDef{ .name = "animation", .kind = .keyword } },
    .{ "gtc", PropDef{ .name = "grid-template-columns", .kind = .keyword } },
    .{ "gtr", PropDef{ .name = "grid-template-rows", .kind = .keyword } },
    .{ "gc", PropDef{ .name = "grid-column", .kind = .keyword } },
    .{ "gr", PropDef{ .name = "grid-row", .kind = .keyword } },
    .{ "pi", PropDef{ .name = "place-items", .kind = .keyword } },
    .{ "pc", PropDef{ .name = "place-content", .kind = .keyword } },
    .{ "fil", PropDef{ .name = "filter", .kind = .keyword } },
    .{ "bdfil", PropDef{ .name = "backdrop-filter", .kind = .keyword } },
    .{ "cnt", PropDef{ .name = "content", .kind = .keyword } },
    .{ "cur", PropDef{ .name = "cursor", .kind = .keyword } },
    .{ "ov", PropDef{ .name = "overflow", .kind = .keyword } },
    .{ "ovx", PropDef{ .name = "overflow-x", .kind = .keyword } },
    .{ "ovy", PropDef{ .name = "overflow-y", .kind = .keyword } },
    .{ "fl", PropDef{ .name = "float", .kind = .keyword } },
    .{ "cl", PropDef{ .name = "clear", .kind = .keyword } },
});

const unit_aliases = std.StaticStringMap([]const u8).initComptime(.{
    .{ "p", "%" },
    .{ "e", "em" },
    .{ "r", "rem" },
    .{ "x", "ex" },
    .{ "px", "px" },
    .{ "em", "em" },
    .{ "rem", "rem" },
    .{ "vh", "vh" },
    .{ "vw", "vw" },
    .{ "vmin", "vmin" },
    .{ "vmax", "vmax" },
    .{ "dvh", "dvh" },
    .{ "svh", "svh" },
    .{ "lvh", "lvh" },
    .{ "ch", "ch" },
    .{ "fr", "fr" },
    .{ "deg", "deg" },
    .{ "s", "s" },
    .{ "ms", "ms" },
    .{ "%", "%" },
});

pub fn expand(gpa: std.mem.Allocator, abbrev: []const u8, opts: FormatOptions) error{OutOfMemory}!?ExpandResult {
    if (abbrev.len == 0) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var caret: ?usize = null;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, abbrev, '+');
    while (it.next()) |part| {
        if (part.len == 0 or count >= 32) {
            out.deinit(gpa);
            return null;
        }
        if (count > 0) {
            if (out.items.len + opts.line_ending.len + opts.base_indent.len > max_output_bytes) {
                out.deinit(gpa);
                return null;
            }
            try out.appendSlice(gpa, opts.line_ending);
            try out.appendSlice(gpa, opts.base_indent);
        }
        switch (try expandSingle(gpa, part, &out)) {
            .invalid => {
                out.deinit(gpa);
                return null;
            },
            .ok => |decl_caret| {
                if (caret == null and decl_caret != null) {
                    caret = decl_caret;
                }
            },
        }
        count += 1;
    }

    if (count == 0) {
        out.deinit(gpa);
        return null;
    }

    const owned = try out.toOwnedSlice(gpa);
    const pos = caret orelse owned.len;
    return .{
        .text = owned,
        .anchor = pos,
        .head = pos,
    };
}

const SingleResult = union(enum) {
    invalid,
    ok: ?usize,
};

/// Expands a single CSS declaration into `out`.
fn expandSingle(gpa: std.mem.Allocator, raw: []const u8, out: *std.ArrayList(u8)) error{OutOfMemory}!SingleResult {
    var work = raw;
    var important = false;
    if (work.len > 1 and work[work.len - 1] == '!') {
        important = true;
        work = work[0 .. work.len - 1];
    }

    if (shorthands.get(work)) |lit| {
        if (important and lit.len > 0 and lit[lit.len - 1] == ';') {
            try out.appendSlice(gpa, lit[0 .. lit.len - 1]);
            try out.appendSlice(gpa, " !important;");
        } else {
            try out.appendSlice(gpa, lit);
        }
        return .{ .ok = null };
    }

    // Split alphabetic property prefix from value suffix (with optional `:` separator).
    var alpha_end: usize = 0;
    while (alpha_end < work.len and std.ascii.isAlphabetic(work[alpha_end])) : (alpha_end += 1) {}
    if (alpha_end == 0) return .invalid;

    // Try longest matching prefix down to 1 so e.g. `bdt1-s-#ccc` matches `bdt` and `m10` matches `m`.
    var matched_len: usize = alpha_end;
    var prop: ?PropDef = null;
    while (matched_len > 0) : (matched_len -= 1) {
        if (props.get(work[0..matched_len])) |p| {
            prop = p;
            break;
        }
    }
    const prop_def = prop orelse return .invalid;
    // Reject words that merely share a 1-letter prefix unless separated by `:`.
    var rest = work[matched_len..];
    if (rest.len > 0 and rest[0] == ':') {
        rest = rest[1..];
    } else if (matched_len < alpha_end) {
        return .invalid;
    }

    try out.appendSlice(gpa, prop_def.name);
    try out.appendSlice(gpa, ": ");

    if (rest.len == 0) {
        const caret_pos = out.items.len;
        if (important) try out.appendSlice(gpa, " !important");
        try out.append(gpa, ';');
        return .{ .ok = caret_pos };
    }

    const start_len = out.items.len;
    if (!try appendValues(gpa, prop_def.kind, rest, out)) {
        out.items.len = start_len;
        return .invalid;
    }
    if (important) try out.appendSlice(gpa, " !important");
    try out.append(gpa, ';');
    return .{ .ok = null };
}

fn appendValues(gpa: std.mem.Allocator, kind: PropKind, raw: []const u8, out: *std.ArrayList(u8)) !bool {
    var i: usize = 0;
    var val_idx: usize = 0;
    while (i < raw.len) {
        if (val_idx > 0) try out.append(gpa, ' ');

        // Extract one `-`-separated value token, preserving a leading `-` for negative numbers.
        const tok_start = i;
        if (raw[i] == '-') i += 1;
        while (i < raw.len and raw[i] != '-') : (i += 1) {}
        const tok = raw[tok_start..i];
        if (tok.len == 0) return false;

        if (!try appendSingleValue(gpa, kind, tok, out)) return false;
        val_idx += 1;

        if (i < raw.len and raw[i] == '-') {
            i += 1;
            if (i == raw.len) return false;
        }
    }
    return val_idx > 0;
}

fn appendSingleValue(gpa: std.mem.Allocator, kind: PropKind, tok: []const u8, out: *std.ArrayList(u8)) !bool {
    if (tok[0] == '#') {
        return try appendColorToken(gpa, tok, out);
    }

    if (std.mem.eql(u8, tok, "a")) {
        try out.appendSlice(gpa, "auto");
        return true;
    }
    if (std.mem.eql(u8, tok, "n")) {
        try out.appendSlice(gpa, "none");
        return true;
    }
    if (kind == .border) {
        if (std.mem.eql(u8, tok, "s")) {
            try out.appendSlice(gpa, "solid");
            return true;
        }
        if (std.mem.eql(u8, tok, "d")) {
            try out.appendSlice(gpa, "dashed");
            return true;
        }
        if (std.mem.eql(u8, tok, "dt")) {
            try out.appendSlice(gpa, "dotted");
            return true;
        }
        if (std.mem.eql(u8, tok, "db")) {
            try out.appendSlice(gpa, "double");
            return true;
        }
    }

    // Parse optional leading sign + digits/dot + unit suffix.
    var pos: usize = 0;
    const is_neg = tok[0] == '-';
    if (is_neg) pos += 1;
    const num_start = pos;
    var has_digit = false;
    var has_dot = false;
    while (pos < tok.len) : (pos += 1) {
        const ch = tok[pos];
        if (std.ascii.isDigit(ch)) {
            has_digit = true;
        } else if (ch == '.' and !has_dot) {
            has_dot = true;
        } else {
            break;
        }
    }

    if (!has_digit) {
        // Accept explicit keyword tokens for keyword/color properties (e.g. `c:red`, `d:flex`).
        if (kind == .keyword or kind == .color) {
            for (tok) |ch| {
                if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
            }
            try out.appendSlice(gpa, tok);
            return true;
        }
        return false;
    }

    const num_slice = tok[num_start..pos];
    const unit_raw = tok[pos..];
    if (is_neg) try out.append(gpa, '-');
    if (num_slice[0] == '.') try out.append(gpa, '0');
    try out.appendSlice(gpa, num_slice);

    if (unit_raw.len > 0) {
        const mapped = unit_aliases.get(unit_raw) orelse return false;
        try out.appendSlice(gpa, mapped);
    } else if (kind != .unitless and !isZeroSlice(num_slice)) {
        try out.appendSlice(gpa, if (has_dot) "em" else "px");
    }
    return true;
}

fn isZeroSlice(s: []const u8) bool {
    for (s) |c| {
        if (c != '0' and c != '.') return false;
    }
    return s.len > 0;
}

fn appendColorToken(gpa: std.mem.Allocator, tok: []const u8, out: *std.ArrayList(u8)) !bool {
    const body = tok[1..];
    if (body.len == 0) return false;

    const dot = std.mem.indexOfScalar(u8, body, '.');
    const hex = if (dot) |d| body[0..d] else body;
    if (hex.len == 0) return false;
    for (hex) |c| {
        if (!std.ascii.isHex(c)) return false;
    }

    if (dot) |d| {
        const alpha_raw = body[d + 1 ..];
        if (alpha_raw.len == 0) return false;
        for (alpha_raw) |c| {
            if (!std.ascii.isDigit(c)) return false;
        }
        const rgb = expandHexRgb(hex) orelse return false;
        var buf: [64]u8 = undefined;
        const formatted = std.fmt.bufPrint(&buf, "rgba({d}, {d}, {d}, 0.{s})", .{ rgb[0], rgb[1], rgb[2], alpha_raw }) catch return false;
        try out.appendSlice(gpa, formatted);
        return true;
    }

    switch (hex.len) {
        1 => {
            try out.append(gpa, '#');
            try out.append(gpa, hex[0]);
            try out.append(gpa, hex[0]);
            try out.append(gpa, hex[0]);
            return true;
        },
        2 => {
            try out.append(gpa, '#');
            for (0..3) |_| try out.appendSlice(gpa, hex);
            return true;
        },
        3, 4, 6, 8 => {
            try out.append(gpa, '#');
            try out.appendSlice(gpa, hex);
            return true;
        },
        else => return false,
    }
}

fn expandHexRgb(hex: []const u8) ?[3]u8 {
    switch (hex.len) {
        1 => {
            const v = hexVal(hex[0]) orelse return null;
            const byte = v * 17;
            return .{ byte, byte, byte };
        },
        2 => {
            const hi = hexVal(hex[0]) orelse return null;
            const lo = hexVal(hex[1]) orelse return null;
            const byte = hi * 16 + lo;
            return .{ byte, byte, byte };
        },
        3 => {
            const r = (hexVal(hex[0]) orelse return null) * 17;
            const g = (hexVal(hex[1]) orelse return null) * 17;
            const b = (hexVal(hex[2]) orelse return null) * 17;
            return .{ r, g, b };
        },
        6 => {
            const r = (hexVal(hex[0]) orelse return null) * 16 + (hexVal(hex[1]) orelse return null);
            const g = (hexVal(hex[2]) orelse return null) * 16 + (hexVal(hex[3]) orelse return null);
            const b = (hexVal(hex[4]) orelse return null) * 16 + (hexVal(hex[5]) orelse return null);
            return .{ r, g, b };
        },
        else => return null,
    }
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

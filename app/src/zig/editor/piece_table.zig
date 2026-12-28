const std = @import("std");

pub const LineEnding = enum {
    lf,
    crlf,

    pub fn bytes(self: LineEnding) []const u8 {
        return switch (self) {
            .lf => "\n",
            .crlf => "\r\n",
        };
    }

    pub fn label(self: LineEnding) []const u8 {
        return switch (self) {
            .lf => "LF",
            .crlf => "CRLF",
        };
    }
};

pub const Source = enum {
    original,
    add,
};

pub const Piece = struct {
    source: Source,
    start: usize,
    len: usize,
    line_breaks: u32,
    doc_offset: usize = 0,
    doc_line: usize = 0,
};

pub const LineRange = struct {
    start: usize,
    end: usize,
    end_with_eol: usize,
};

pub const LineCol = struct {
    line: usize,
    col: usize,
};

pub const PieceTable = struct {
    const newline_block_bytes = 512;
    const max_direct_newlines = 1024 * 1024;

    original: []const u8,
    /// Either sorted offsets, or cumulative counts at block boundaries for dense files.
    original_newlines: []u32,
    original_newlines_are_blocks: bool = false,
    original_max_line_bytes: usize = 0,
    add: std.ArrayList(u8),
    add_newlines: std.ArrayList(u32) = .empty,
    pieces: std.ArrayList(Piece),
    total_bytes: usize,
    total_line_breaks: usize,
    line_ending: LineEnding,
    last_insert_end: ?usize,
    last_insert_piece: usize = 0,
    revision: u64 = 0,
    change_observer: ?ChangeObserver = null,
    wrap_cache: @import("wrap.zig").CacheSet = .{},

    pub const ChangeObserver = struct {
        context: *anyopaque,
        // Runs immediately before a committed mutation, with the old positions.
        before: *const fn (*anyopaque, *const PieceTable, usize, usize, []const u8) void,
    };

    fn notifyChange(self: *PieceTable, start: usize, end: usize, text: []const u8, added_breaks: usize) void {
        if (self.change_observer) |observer| observer.before(observer.context, self, start, end, text);
        if (self.wrap_cache.hasCache()) {
            const first = self.offsetToLineCol(start).line;
            const last = if (end == start) first else self.offsetToLineCol(end).line;
            self.wrap_cache.changed(first, last + 1, first + added_breaks + 1);
        }
    }

    fn observesChanges(self: *const PieceTable) bool {
        return self.change_observer != null or self.wrap_cache.hasCache();
    }

    pub fn initEmpty() PieceTable {
        return .{
            .original = &.{},
            .original_newlines = &.{},
            .add = .empty,
            .pieces = .empty,
            .total_bytes = 0,
            .total_line_breaks = 0,
            .line_ending = .lf,
            .last_insert_end = null,
        };
    }

    pub fn initFromBytes(gpa: std.mem.Allocator, content: []const u8) !PieceTable {
        const owned = try gpa.dupe(u8, content);
        errdefer gpa.free(owned);
        return initFromOwnedBytes(gpa, owned);
    }

    /// Takes ownership on success. The caller still owns `owned` on error.
    pub fn initFromOwnedBytes(gpa: std.mem.Allocator, owned: []u8) !PieceTable {
        if (owned.len > std.math.maxInt(u32)) return error.FileTooLarge;
        var nl_list: std.ArrayList(u32) = .empty;
        defer nl_list.deinit(gpa);

        var crlf_count: usize = 0;
        var max_line_bytes: usize = 0;
        var idx: usize = 0;
        var dense = false;
        while (std.mem.indexOfScalarPos(u8, owned, idx, '\n')) |nl| {
            if (nl_list.items.len == max_direct_newlines) {
                dense = true;
                break;
            }
            try nl_list.append(gpa, @intCast(nl));
            crlf_count += @intFromBool(nl > idx and owned[nl - 1] == '\r');
            max_line_bytes = @max(max_line_bytes, nl - idx);
            idx = nl + 1;
        }
        const nl_slice = if (dense) blk: {
            nl_list.clearAndFree(gpa);
            const blocks = try gpa.alloc(u32, (owned.len - 1) / newline_block_bytes + 2);
            blocks[0] = 0;
            for (blocks[1..], 0..) |*count, block| {
                const start = block * newline_block_bytes;
                const end = start + @min(owned.len - start, newline_block_bytes);
                count.* = blocks[block] + @as(u32, @intCast(std.mem.countScalar(u8, owned[start..end], '\n')));
            }
            crlf_count = 0;
            for (owned[0 .. owned.len - 1], owned[1..]) |prev, byte| {
                crlf_count += @intFromBool(prev == '\r' and byte == '\n');
            }
            break :blk blocks;
        } else try nl_list.toOwnedSlice(gpa);
        errdefer gpa.free(nl_slice);
        const nls = if (dense) nl_slice[nl_slice.len - 1] else @as(u32, @intCast(nl_slice.len));

        var pieces: std.ArrayList(Piece) = .empty;
        errdefer pieces.deinit(gpa);

        if (owned.len > 0) {
            try pieces.append(gpa, .{
                .source = .original,
                .start = 0,
                .len = owned.len,
                .line_breaks = nls,
            });
        }

        return .{
            .original = owned,
            .original_newlines = nl_slice,
            .original_newlines_are_blocks = dense,
            .original_max_line_bytes = if (dense) 0 else @max(max_line_bytes, owned.len - idx),
            .add = .empty,
            .pieces = pieces,
            .total_bytes = owned.len,
            .total_line_breaks = nls,
            .line_ending = if (crlf_count > nls - crlf_count) .crlf else .lf,
            .last_insert_end = null,
        };
    }

    pub fn deinit(self: *PieceTable, gpa: std.mem.Allocator) void {
        gpa.free(self.original);
        gpa.free(self.original_newlines);
        self.add.deinit(gpa);
        self.add_newlines.deinit(gpa);
        self.pieces.deinit(gpa);
        self.wrap_cache.deinit(gpa);
        self.* = undefined;
    }

    pub fn totalBytes(self: *const PieceTable) usize {
        return self.total_bytes;
    }

    pub fn lineCount(self: *const PieceTable) usize {
        return self.total_line_breaks + 1;
    }

    pub fn pieceSlice(self: *const PieceTable, piece: Piece) []const u8 {
        const buf = switch (piece.source) {
            .original => self.original,
            .add => self.add.items,
        };
        return buf[piece.start .. piece.start + piece.len];
    }

    pub fn singleSlice(self: *const PieceTable) ?[]const u8 {
        if (self.pieces.items.len == 0) return "";
        if (self.pieces.items.len == 1) return self.pieceSlice(self.pieces.items[0]);
        return null;
    }

    fn recomputeOffsetsFrom(self: *PieceTable, start_idx: usize) void {
        var off: usize = 0;
        var line: usize = 0;
        if (start_idx > 0) {
            const prev = self.pieces.items[start_idx - 1];
            off = prev.doc_offset + prev.len;
            line = prev.doc_line + prev.line_breaks;
        }
        for (self.pieces.items[start_idx..]) |*p| {
            p.doc_offset = off;
            p.doc_line = line;
            off += p.len;
            line += p.line_breaks;
        }
    }

    fn originalNewlineRank(self: *const PieceTable, offset: usize) usize {
        if (!self.original_newlines_are_blocks) return lowerBound(self.original_newlines, offset);
        const block = offset / newline_block_bytes;
        return self.original_newlines[block] + std.mem.countScalar(u8, self.original[block * newline_block_bytes .. offset], '\n');
    }

    fn originalNewlineAt(self: *const PieceTable, ordinal: usize) usize {
        if (!self.original_newlines_are_blocks) return self.original_newlines[ordinal];
        const block = lowerBound(self.original_newlines, ordinal + 1) - 1;
        const start = block * newline_block_bytes;
        const end = start + @min(self.original.len - start, newline_block_bytes);
        var skip = ordinal - self.original_newlines[block];
        for (self.original[start..end], start..) |byte, offset| {
            if (byte != '\n') continue;
            if (skip == 0) return offset;
            skip -= 1;
        }
        unreachable;
    }

    fn countNewlines(self: *const PieceTable, source: Source, start: usize, len: usize) u32 {
        if (len == 0) return 0;
        switch (source) {
            .original => {
                const lo = self.originalNewlineRank(start);
                const hi = self.originalNewlineRank(start + len);
                return @intCast(hi - lo);
            },
            .add => {
                const lo = lowerBound(self.add_newlines.items, start);
                const hi = lowerBound(self.add_newlines.items, start + len);
                return @intCast(hi - lo);
            },
        }
    }

    fn appendAddBytesAssumeCapacity(self: *PieceTable, add_start: usize, text: []const u8) u32 {
        self.add.appendSliceAssumeCapacity(text);
        var count: u32 = 0;
        var idx: usize = 0;
        while (std.mem.indexOfScalarPos(u8, text, idx, '\n')) |nl| {
            self.add_newlines.appendAssumeCapacity(@intCast(add_start + nl));
            count += 1;
            idx = nl + 1;
        }
        return count;
    }

    pub const BatchEdit = struct {
        start: usize,
        end: usize,
        text: []const u8,
    };

    /// Applies ascending, non-overlapping edits in a single O(P + M) pass.
    pub fn applyBatchEdits(self: *PieceTable, gpa: std.mem.Allocator, edits: []const BatchEdit) !void {
        if (edits.len == 0) return;
        if (edits.len == 1) {
            const edit = edits[0];
            if (edit.end > edit.start) try self.delete(gpa, edit.start, edit.end - edit.start);
            if (edit.text.len > 0) try self.insert(gpa, edit.start, edit.text);
            return;
        }
        var inserted_bytes: usize = 0;
        var added_breaks: usize = 0;
        for (edits) |edit| {
            inserted_bytes += edit.text.len;
            if (edit.text.len > 0) added_breaks += std.mem.countScalar(u8, edit.text, '\n');
        }
        if (self.add.items.len + inserted_bytes > std.math.maxInt(u32)) return error.FileTooLarge;
        try self.add.ensureUnusedCapacity(gpa, inserted_bytes);
        try self.add_newlines.ensureUnusedCapacity(gpa, added_breaks);
        var scratch: std.ArrayList(Piece) = .empty;
        defer scratch.deinit(gpa);
        try scratch.ensureTotalCapacity(gpa, self.pieces.items.len + 2 * edits.len);
        self.applyBatchEditsWithScratch(edits, &scratch);
    }

    /// Non-allocating variant; caller must have reserved `add`, `add_newlines`, and `scratch`.
    pub fn applyBatchEditsWithScratch(self: *PieceTable, edits: []const BatchEdit, scratch: *std.ArrayList(Piece)) void {
        if (edits.len == 0) return;
        if (self.change_observer) |observer| {
            var idx = edits.len;
            while (idx != 0) {
                idx -= 1;
                const edit = edits[idx];
                observer.before(observer.context, self, edit.start, edit.end, edit.text);
            }
        }
        const track_wrap = self.wrap_cache.hasCache();
        const wrap_first_line = if (track_wrap) self.offsetToLineCol(edits[0].start).line else 0;
        const wrap_old_last_line = if (track_wrap) self.offsetToLineCol(edits[edits.len - 1].end).line else 0;
        const old_total_breaks = self.total_line_breaks;

        scratch.clearRetainingCapacity();
        const old_pieces = self.pieces.items;
        var pi: usize = 0;
        var in_piece: usize = 0;
        var cur_off: usize = 0;
        var out_off: usize = 0;
        var out_line: usize = 0;

        const appendPiece = struct {
            fn call(dst: *std.ArrayList(Piece), p: Piece, off: *usize, line: *usize) void {
                if (p.len == 0) return;
                if (dst.items.len > 0) {
                    const last = &dst.items[dst.items.len - 1];
                    if (last.source == p.source and last.start + last.len == p.start) {
                        last.len += p.len;
                        last.line_breaks += p.line_breaks;
                        off.* += p.len;
                        line.* += p.line_breaks;
                        return;
                    }
                }
                var out_p = p;
                out_p.doc_offset = off.*;
                out_p.doc_line = line.*;
                dst.appendAssumeCapacity(out_p);
                off.* += p.len;
                line.* += p.line_breaks;
            }
        }.call;

        for (edits) |edit| {
            // Emit kept bytes from `cur_off` to `edit.start`.
            while (cur_off < edit.start and pi < old_pieces.len) {
                const p = old_pieces[pi];
                const avail = p.len - in_piece;
                const take = @min(avail, edit.start - cur_off);
                const brks = if (take == p.len and in_piece == 0)
                    p.line_breaks
                else
                    self.countNewlines(p.source, p.start + in_piece, take);
                appendPiece(scratch, .{
                    .source = p.source,
                    .start = p.start + in_piece,
                    .len = take,
                    .line_breaks = brks,
                }, &out_off, &out_line);
                cur_off += take;
                in_piece += take;
                if (in_piece == p.len) {
                    pi += 1;
                    in_piece = 0;
                }
            }

            // Emit inserted text into `.add`.
            if (edit.text.len > 0) {
                const add_start = self.add.items.len;
                const added_breaks = self.appendAddBytesAssumeCapacity(add_start, edit.text);
                appendPiece(scratch, .{
                    .source = .add,
                    .start = add_start,
                    .len = edit.text.len,
                    .line_breaks = added_breaks,
                }, &out_off, &out_line);
            }

            // Skip deleted bytes `[edit.start, edit.end)`.
            while (cur_off < edit.end and pi < old_pieces.len) {
                const p = old_pieces[pi];
                const avail = p.len - in_piece;
                const skip = @min(avail, edit.end - cur_off);
                cur_off += skip;
                in_piece += skip;
                if (in_piece == p.len) {
                    pi += 1;
                    in_piece = 0;
                }
            }
        }

        // Emit tail after the last edit.
        while (pi < old_pieces.len) {
            const p = old_pieces[pi];
            const take = p.len - in_piece;
            const brks = if (take == p.len and in_piece == 0)
                p.line_breaks
            else
                self.countNewlines(p.source, p.start + in_piece, take);
            appendPiece(scratch, .{
                .source = p.source,
                .start = p.start + in_piece,
                .len = take,
                .line_breaks = brks,
            }, &out_off, &out_line);
            pi += 1;
            in_piece = 0;
        }

        std.mem.swap(std.ArrayList(Piece), &self.pieces, scratch);
        self.total_bytes = out_off;
        self.total_line_breaks = out_line;
        self.last_insert_end = null;
        self.last_insert_piece = 0;
        self.revision +%= 1;

        if (track_wrap) {
            const delta_lines = @as(isize, @intCast(out_line)) - @as(isize, @intCast(old_total_breaks));
            const new_end_raw = @as(isize, @intCast(wrap_old_last_line + 1)) + delta_lines;
            const new_end: usize = if (new_end_raw <= @as(isize, @intCast(wrap_first_line)))
                wrap_first_line + 1
            else
                @intCast(new_end_raw);
            self.wrap_cache.changed(wrap_first_line, wrap_old_last_line + 1, new_end);
        }
    }

    fn makePiece(self: *const PieceTable, source: Source, start: usize, len: usize) Piece {
        return .{
            .source = source,
            .start = start,
            .len = len,
            .line_breaks = self.countNewlines(source, start, len),
        };
    }

    pub fn insert(self: *PieceTable, gpa: std.mem.Allocator, offset_in: usize, text: []const u8) !void {
        if (text.len == 0) return;
        const offset = @min(offset_in, self.total_bytes);

        const add_start = self.add.items.len;
        if (add_start + text.len > std.math.maxInt(u32)) return error.FileTooLarge;
        const added_breaks = @as(u32, @intCast(std.mem.countScalar(u8, text, '\n')));
        try self.add.ensureUnusedCapacity(gpa, text.len);
        try self.add_newlines.ensureUnusedCapacity(gpa, added_breaks);

        // Coalesce sequential inserts at the exact end of the previous insert.
        if (self.last_insert_end) |last_end| {
            if (last_end == offset and self.last_insert_piece < self.pieces.items.len) {
                const piece = &self.pieces.items[self.last_insert_piece];
                if (piece.doc_offset + piece.len == offset and piece.source == .add and piece.start + piece.len == add_start) {
                    self.notifyChange(offset, offset, text, added_breaks);
                    _ = self.appendAddBytesAssumeCapacity(add_start, text);
                    self.revision +%= 1;
                    piece.len += text.len;
                    piece.line_breaks += added_breaks;
                    for (self.pieces.items[self.last_insert_piece + 1 ..]) |*tail| {
                        tail.doc_offset += text.len;
                        tail.doc_line += added_breaks;
                    }
                    self.total_bytes += text.len;
                    self.total_line_breaks += added_breaks;
                    self.last_insert_end = offset + text.len;
                    return;
                }
            }
        }

        const new_piece = Piece{
            .source = .add,
            .start = add_start,
            .len = text.len,
            .line_breaks = added_breaks,
        };

        const loc = self.locateOffset(offset);
        if (self.observesChanges()) {
            const extra: usize = if (loc.piece_idx == self.pieces.items.len or loc.in_piece == 0) 1 else 2;
            try self.pieces.ensureUnusedCapacity(gpa, extra);
            self.notifyChange(offset, offset, text, added_breaks);
        }
        _ = self.appendAddBytesAssumeCapacity(add_start, text);
        var inserted_idx = loc.piece_idx;
        if (loc.piece_idx == self.pieces.items.len) {
            try self.pieces.append(gpa, new_piece);
        } else if (loc.in_piece == 0) {
            try self.pieces.insert(gpa, loc.piece_idx, new_piece);
        } else {
            const target = self.pieces.items[loc.piece_idx];
            const left = self.makePiece(target.source, target.start, loc.in_piece);
            const right = self.makePiece(target.source, target.start + loc.in_piece, target.len - loc.in_piece);
            const replacement = [_]Piece{ left, new_piece, right };
            try self.pieces.replaceRange(gpa, loc.piece_idx, 1, &replacement);
            inserted_idx = loc.piece_idx + 1;
        }
        self.recomputeOffsetsFrom(loc.piece_idx);
        self.last_insert_piece = inserted_idx;
        self.revision +%= 1;

        self.total_bytes += text.len;
        self.total_line_breaks += added_breaks;
        self.last_insert_end = offset + text.len;
    }

    pub fn delete(self: *PieceTable, gpa: std.mem.Allocator, start_in: usize, len_in: usize) !void {
        if (len_in == 0 or start_in >= self.total_bytes) return;
        const start = start_in;
        const end = @min(start + len_in, self.total_bytes);
        const del_len = end - start;
        if (del_len == 0) return;

        self.last_insert_end = null;

        const start_loc = self.locateOffset(start);
        const end_loc = self.locateOffset(end);

        var removed_breaks: usize = 0;
        var prefix: ?Piece = null;
        var suffix: ?Piece = null;

        var replace_start = start_loc.piece_idx;
        var replace_len: usize = 1;
        if (start_loc.piece_idx == end_loc.piece_idx) {
            const target = self.pieces.items[start_loc.piece_idx];
            if (start_loc.in_piece > 0) {
                prefix = self.makePiece(target.source, target.start, start_loc.in_piece);
            }
            if (end_loc.in_piece < target.len) {
                suffix = self.makePiece(target.source, target.start + end_loc.in_piece, target.len - end_loc.in_piece);
            }
            const kept_breaks = (if (prefix) |p| p.line_breaks else 0) + (if (suffix) |s| s.line_breaks else 0);
            removed_breaks = target.line_breaks - kept_breaks;
        } else {
            if (start_loc.in_piece > 0) {
                const first = self.pieces.items[start_loc.piece_idx];
                const left = self.makePiece(first.source, first.start, start_loc.in_piece);
                prefix = left;
                removed_breaks += first.line_breaks - left.line_breaks;
                replace_start = start_loc.piece_idx;
            }

            var i = start_loc.piece_idx + @intFromBool(start_loc.in_piece > 0);
            while (i < end_loc.piece_idx) : (i += 1) {
                removed_breaks += self.pieces.items[i].line_breaks;
            }

            var replace_end = end_loc.piece_idx;
            if (end_loc.piece_idx < self.pieces.items.len and end_loc.in_piece > 0) {
                const last = self.pieces.items[end_loc.piece_idx];
                if (end_loc.in_piece < last.len) {
                    const right = self.makePiece(last.source, last.start + end_loc.in_piece, last.len - end_loc.in_piece);
                    suffix = right;
                    removed_breaks += last.line_breaks - right.line_breaks;
                } else {
                    removed_breaks += last.line_breaks;
                }
                replace_end = end_loc.piece_idx + 1;
            }
            replace_len = replace_end - replace_start;
        }

        var buf: [2]Piece = undefined;
        var count: usize = 0;
        if (prefix) |p| {
            buf[count] = p;
            count += 1;
        }
        if (suffix) |s| {
            buf[count] = s;
            count += 1;
        }
        // Replacing one piece by two is the only delete path that can grow the list.
        if (self.observesChanges() and count > replace_len) try self.pieces.ensureUnusedCapacity(gpa, count - replace_len);
        self.notifyChange(start, end, "", 0);
        try self.pieces.replaceRange(gpa, replace_start, replace_len, buf[0..count]);

        self.recomputeOffsetsFrom(@min(start_loc.piece_idx, self.pieces.items.len));
        self.last_insert_piece = 0;
        self.total_bytes -= del_len;
        self.total_line_breaks -= removed_breaks;
        self.revision +%= 1;
    }

    pub fn byteAt(self: *const PieceTable, offset: usize) ?u8 {
        if (offset >= self.total_bytes) return null;
        const loc = self.locateOffset(offset);
        if (loc.piece_idx >= self.pieces.items.len) return null;
        const slice = self.pieceSlice(self.pieces.items[loc.piece_idx]);
        return slice[loc.in_piece];
    }

    /// Borrows a range if it fits in one piece. The slice expires on mutation.
    pub fn contiguousSlice(self: *const PieceTable, start: usize, end: usize) ?[]const u8 {
        std.debug.assert(start <= end and end <= self.total_bytes);
        if (start == end) return "";
        const loc = self.locateOffset(start);
        const piece = self.pieceSlice(self.pieces.items[loc.piece_idx]);
        const len = end - start;
        if (len > piece.len - loc.in_piece) return null;
        return piece[loc.in_piece..][0..len];
    }

    pub fn copyRange(self: *const PieceTable, start_in: usize, end_in: usize, out: []u8) usize {
        if (start_in >= end_in or start_in >= self.total_bytes or out.len == 0) return 0;
        const end = @min(end_in, self.total_bytes);
        const want = @min(end - start_in, out.len);
        if (want == 0) return 0;

        var loc = self.locateOffset(start_in);
        var copied: usize = 0;
        var in_piece = loc.in_piece;

        while (copied < want and loc.piece_idx < self.pieces.items.len) {
            const slice = self.pieceSlice(self.pieces.items[loc.piece_idx]);
            const avail = slice.len - in_piece;
            const take = @min(avail, want - copied);
            @memcpy(out[copied .. copied + take], slice[in_piece .. in_piece + take]);
            copied += take;
            loc.piece_idx += 1;
            in_piece = 0;
        }
        return copied;
    }

    pub fn copyRangeAlloc(self: *const PieceTable, gpa: std.mem.Allocator, start: usize, end: usize) ![]u8 {
        const clamped_start = @min(start, self.total_bytes);
        const clamped_end = @min(@max(end, clamped_start), self.total_bytes);
        const len = clamped_end - clamped_start;
        const buf = try gpa.alloc(u8, len);
        if (len > 0) {
            _ = self.copyRange(clamped_start, clamped_end, buf);
        }
        return buf;
    }

    pub fn toOwnedBytes(self: *const PieceTable, gpa: std.mem.Allocator) ![]u8 {
        return self.copyRangeAlloc(gpa, 0, self.total_bytes);
    }

    pub fn lineRange(self: *const PieceTable, line_idx: usize) LineRange {
        const count = self.lineCount();
        if (count == 0 or line_idx >= count) {
            return .{ .start = self.total_bytes, .end = self.total_bytes, .end_with_eol = self.total_bytes };
        }
        const start = if (line_idx == 0) 0 else self.newlineOffset(line_idx - 1) + 1;
        const end_with_eol = if (line_idx + 1 < count) self.newlineOffset(line_idx) + 1 else self.total_bytes;
        var end = end_with_eol;
        if (line_idx + 1 < count and end > start) {
            end -= 1; // strip '\n'
            if (end > start and self.byteAt(end - 1) == '\r') {
                end -= 1; // strip '\r'
            }
        }
        return .{ .start = start, .end = end, .end_with_eol = end_with_eol };
    }

    pub fn copyLine(self: *const PieceTable, line_idx: usize, out: []u8) usize {
        const range = self.lineRange(line_idx);
        return self.copyRange(range.start, range.end, out);
    }

    pub fn offsetToLineCol(self: *const PieceTable, offset_in: usize) LineCol {
        const offset = @min(offset_in, self.total_bytes);
        if (offset == self.total_bytes) {
            const line = self.total_line_breaks;
            const line_start = if (line == 0) 0 else self.newlineOffset(line - 1) + 1;
            return .{ .line = line, .col = offset - line_start };
        }
        const loc = self.locateOffset(offset);
        const piece = self.pieces.items[loc.piece_idx];
        const line = piece.doc_line + self.countNewlines(piece.source, piece.start, loc.in_piece);
        const line_start = if (line == 0) 0 else self.newlineOffset(line - 1) + 1;
        return .{ .line = line, .col = offset - line_start };
    }

    pub fn lineColToOffset(self: *const PieceTable, line_idx: usize, col: usize) usize {
        const range = self.lineRange(line_idx);
        const line_len = range.end - range.start;
        return range.start + @min(col, line_len);
    }

    fn newlineOffset(self: *const PieceTable, nl_index: usize) usize {
        if (nl_index >= self.total_line_breaks or self.pieces.items.len == 0) return self.total_bytes;

        var lo: usize = 0;
        var hi: usize = self.pieces.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.pieces.items[mid].doc_line <= nl_index) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        const piece = self.pieces.items[lo - 1];
        const remaining = nl_index - piece.doc_line;
        switch (piece.source) {
            .original => {
                const base = self.originalNewlineRank(piece.start);
                return piece.doc_offset + (self.originalNewlineAt(base + remaining) - piece.start);
            },
            .add => {
                const base = lowerBound(self.add_newlines.items, piece.start);
                return piece.doc_offset + (self.add_newlines.items[base + remaining] - piece.start);
            },
        }
    }

    const OffsetLoc = struct {
        piece_idx: usize,
        in_piece: usize,
    };

    fn locateOffset(self: *const PieceTable, offset: usize) OffsetLoc {
        if (offset >= self.total_bytes or self.pieces.items.len == 0) {
            return .{ .piece_idx = self.pieces.items.len, .in_piece = 0 };
        }
        var lo: usize = 0;
        var hi: usize = self.pieces.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.pieces.items[mid].doc_offset <= offset) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        const idx = lo - 1;
        return .{ .piece_idx = idx, .in_piece = offset - self.pieces.items[idx].doc_offset };
    }

    fn lowerBound(haystack: []const u32, needle: usize) usize {
        var lo: usize = 0;
        var hi: usize = haystack.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (haystack[mid] < needle) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }
};

test "piece table empty and basic insert/delete" {
    const gpa = std.testing.allocator;
    var pt = PieceTable.initEmpty();
    defer pt.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), pt.totalBytes());
    try std.testing.expectEqual(@as(usize, 1), pt.lineCount());

    try pt.insert(gpa, 0, "hello");
    try pt.insert(gpa, 5, " world");
    //Sequential typing coalesces into 1 piece.
    try std.testing.expectEqual(@as(usize, 1), pt.pieces.items.len);

    try pt.insert(gpa, 5, ",");
    const text1 = try pt.toOwnedBytes(gpa);
    defer gpa.free(text1);
    try std.testing.expectEqualStrings("hello, world", text1);

    try pt.delete(gpa, 5, 2);
    const text2 = try pt.toOwnedBytes(gpa);
    defer gpa.free(text2);
    try std.testing.expectEqualStrings("helloworld", text2);
}

test "piece table multi-line CRLF/LF and middle split" {
    const gpa = std.testing.allocator;
    var pt = try PieceTable.initFromBytes(gpa, "alpha\r\nbeta\r\ngamma");
    defer pt.deinit(gpa);

    try std.testing.expectEqual(LineEnding.crlf, pt.line_ending);
    try std.testing.expectEqual(@as(usize, 3), pt.lineCount());

    const r0 = pt.lineRange(0);
    try std.testing.expectEqual(@as(usize, 0), r0.start);
    try std.testing.expectEqual(@as(usize, 5), r0.end);
    try std.testing.expectEqual(@as(usize, 7), r0.end_with_eol);

    const r1 = pt.lineRange(1);
    try std.testing.expectEqual(@as(usize, 7), r1.start);
    try std.testing.expectEqual(@as(usize, 11), r1.end);

    try pt.insert(gpa, 9, "_X_");
    var line_buf: [64]u8 = undefined;
    const len = pt.copyLine(1, &line_buf);
    try std.testing.expectEqualStrings("be_X_ta", line_buf[0..len]);

    const lc = pt.offsetToLineCol(12);
    try std.testing.expectEqual(@as(usize, 1), lc.line);
    try std.testing.expectEqual(@as(usize, 5), lc.col);
    try std.testing.expectEqual(@as(usize, 12), pt.lineColToOffset(1, 5));
}

test "dense original newline index handles empty blocks, CRLF crossings and edits" {
    const gpa = std.testing.allocator;
    const dense_pairs = PieceTable.max_direct_newlines;
    // The first newline straddles a block boundary. The next complete block is empty.
    const prefix = PieceTable.newline_block_bytes * 3;
    const bytes = try gpa.alloc(u8, prefix + 1 + dense_pairs * 2);
    @memset(bytes[0..prefix], 'x');
    bytes[PieceTable.newline_block_bytes - 1] = '\r';
    bytes[PieceTable.newline_block_bytes] = '\n';
    bytes[prefix] = 'x';
    for (0..dense_pairs) |i| @memcpy(bytes[prefix + 1 + i * 2 ..][0..2], "\r\n");
    var table = PieceTable.initFromOwnedBytes(gpa, bytes) catch |err| {
        gpa.free(bytes);
        return err;
    };
    defer table.deinit(gpa);
    try std.testing.expect(table.original_newlines_are_blocks);
    try std.testing.expect(table.original.ptr == bytes.ptr);
    try std.testing.expectEqual(LineEnding.crlf, table.line_ending);
    try std.testing.expectEqual(dense_pairs + 2, table.lineCount());
    try std.testing.expectEqual(PieceTable.newline_block_bytes - 1, table.lineRange(0).end);
    try std.testing.expectEqual(prefix + 3, table.lineRange(2).start);
    try std.testing.expectEqual(dense_pairs + 1, table.offsetToLineCol(bytes.len).line);
    try table.insert(gpa, prefix, "\n");
    try std.testing.expectEqual(prefix + 1, table.lineRange(2).start);
    try std.testing.expectEqual(dense_pairs + 3, table.lineCount());
}

test "piece table 100k line stress" {
    const gpa = std.testing.allocator;
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    var tmp: [32]u8 = undefined;
    for (0..100_000) |i| {
        const line = try std.fmt.bufPrint(&tmp, "line {d}\n", .{i});
        try big.appendSlice(gpa, line);
    }

    var pt = try PieceTable.initFromBytes(gpa, big.items);
    defer pt.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 100_001), pt.lineCount());
    var buf: [64]u8 = undefined;
    const n = pt.copyLine(99_999, &buf);
    try std.testing.expectEqualStrings("line 99999", buf[0..n]);

    const mid = pt.lineRange(50_000).start;
    try pt.insert(gpa, mid, "INSERTED ");
    const n2 = pt.copyLine(50_000, &buf);
    try std.testing.expectEqualStrings("INSERTED line 50000", buf[0..n2]);

    // Verify cumulative offset and line metadata remain exact across fragmented pieces.
    var off_sum: usize = 0;
    var line_sum: usize = 0;
    for (pt.pieces.items) |p| {
        try std.testing.expectEqual(off_sum, p.doc_offset);
        try std.testing.expectEqual(line_sum, p.doc_line);
        off_sum += p.len;
        line_sum += p.line_breaks;
    }
    try std.testing.expectEqual(pt.totalBytes(), off_sum);
    try std.testing.expectEqual(pt.total_line_breaks, line_sum);
}

const std = @import("std");
const pt = @import("piece_table.zig");
const cursor = @import("cursor.zig");
const history = @import("history.zig");
const syntax = @import("syntax.zig");
const auto_edit = @import("auto_edit.zig");
const search = @import("search.zig");
const text_edit = @import("document/text_edit.zig");
const typing = @import("document/typing.zig");
const line_ops = @import("document/line_ops.zig");
const comments = @import("document/comments.zig");
const emmet = @import("emmet.zig");
const editorconfig_mod = @import("../workspace/editorconfig.zig");

test "EditorConfig affects typing and normalizes save bytes without touching the original" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "main.zig", "const a = 1;\nconst b = 2;");
    defer doc.deinit(gpa);
    doc.editorconfig = editorconfig_mod.forFile("[*]\nindent_style = space\nindent_size = 3\nend_of_line = crlf\ninsert_final_newline = true\n", "main.zig");
    doc.applyIndentSettings(4, false);
    try std.testing.expectEqual(LineEnding.crlf, doc.lineEnding());
    try doc.indentOrTab(gpa, 0);
    const original = try doc.exportBytes(gpa);
    defer gpa.free(original);
    try std.testing.expectEqualStrings("   const a = 1;\nconst b = 2;", original);
    const normalized = (try doc.normalizedSaveBytes(gpa, original)).?;
    defer gpa.free(normalized);
    try std.testing.expectEqualStrings("   const a = 1;\r\nconst b = 2;\r\n", normalized);
    try std.testing.expectEqual(null, try doc.normalizedSaveBytes(gpa, normalized));
    try std.testing.expectEqual(null, try doc.normalizedSaveBytes(gpa, ""));
}

test "EditorConfig inserts the configured EOL with smart indentation" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "main.py", "def f():");
    defer doc.deinit(gpa);
    doc.editorconfig = editorconfig_mod.forFile("[*]\nindent_style = tab\nend_of_line = crlf\n", "main.py");
    doc.applyIndentSettings(4, true);
    doc.cursors.items.items[0] = Selection.caret(doc.table.totalBytes());
    try doc.insertNewline(gpa, 0);
    const bytes = try doc.exportBytes(gpa);
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("def f():\r\n\t", bytes);
}

test "EditorConfig LF normalization preserves bare CR bytes across repeated saves" {
    const gpa = std.testing.allocator;
    const source = "a\r\r\nb\r\nc\r";
    var doc = try Document.initFromFileBytes(gpa, 1, "text.txt", source);
    defer doc.deinit(gpa);
    doc.editorconfig = editorconfig_mod.forFile("[*]\nend_of_line = lf\ninsert_final_newline = true\n", "text.txt");
    const normalized = (try doc.normalizedSaveBytes(gpa, source)).?;
    defer gpa.free(normalized);
    try std.testing.expectEqualStrings("a\r\r\nb\nc\r", normalized);
    try std.testing.expectEqual(null, try doc.normalizedSaveBytes(gpa, normalized));
}

test "EditorConfig LF Enter preserves a bare CR through save normalization" {
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |auto_indent| {
        var doc = try Document.initFromFileBytes(gpa, 1, "text.txt", "old\r\n  a\r");
        defer doc.deinit(gpa);
        doc.editorconfig = editorconfig_mod.forFile("[*]\nend_of_line = lf\n", "text.txt");
        doc.auto_indent = auto_indent;
        doc.cursors.items.items[0] = Selection.caret(doc.table.totalBytes());

        try doc.insertNewline(gpa, 0);
        const bytes = try doc.exportBytes(gpa);
        defer gpa.free(bytes);
        const normalized = (try doc.normalizedSaveBytes(gpa, bytes)).?;
        defer gpa.free(normalized);
        try std.testing.expectEqualStrings("old\n  a\r\r\n  ", normalized);
        try std.testing.expectEqual(null, try doc.normalizedSaveBytes(gpa, normalized));
        try std.testing.expectEqual(bytes.len, doc.cursors.primarySelection().head);
    }
}

test "EditorConfig trims trailing whitespace on save and keeps bare CR bytes literal" {
    const gpa = std.testing.allocator;
    const source = "a  \r\nb\t\nc\r \n  \nlast  ";
    var doc = try Document.initFromFileBytes(gpa, 1, "text.txt", source);
    defer doc.deinit(gpa);
    doc.editorconfig = editorconfig_mod.forFile("[*]\ntrim_trailing_whitespace = true\n", "text.txt");
    const trimmed = (try doc.normalizedSaveBytes(gpa, source)).?;
    defer gpa.free(trimmed);
    try std.testing.expectEqualStrings("a\r\nb\nc\r \n\nlast", trimmed);
    try std.testing.expectEqual(null, try doc.normalizedSaveBytes(gpa, trimmed));

    doc.editorconfig = editorconfig_mod.forFile("[*]\ntrim_trailing_whitespace = true\nend_of_line = lf\ninsert_final_newline = true\n", "text.txt");
    const normalized = (try doc.normalizedSaveBytes(gpa, source)).?;
    defer gpa.free(normalized);
    try std.testing.expectEqualStrings("a\nb\nc\r \n\nlast\n", normalized);
    try std.testing.expectEqual(null, try doc.normalizedSaveBytes(gpa, normalized));

    doc.editorconfig = editorconfig_mod.forFile("[*]\ntrim_trailing_whitespace = true\n", "text.txt");
    const eof_only = (try doc.normalizedSaveBytes(gpa, "a\nb  ")).?;
    defer gpa.free(eof_only);
    try std.testing.expectEqualStrings("a\nb", eof_only);

    doc.editorconfig = editorconfig_mod.forFile("[*]\nend_of_line = crlf\n", "text.txt");
    const crlf = (try doc.normalizedSaveBytes(gpa, "a\r\nb\nc\n")).?;
    defer gpa.free(crlf);
    try std.testing.expectEqualStrings("a\r\nb\r\nc\r\n", crlf);
}

pub const PieceTable = pt.PieceTable;
pub const LineEnding = pt.LineEnding;
pub const Selection = cursor.Selection;
pub const TextEdit = text_edit.TextEdit;

const CursorSet = cursor.CursorSet;
const History = history.History;
const Language = syntax.Language;
const SyntaxCache = syntax.SyntaxCache;
const SearchState = search.SearchState;

pub const Document = struct {
    pub const Digest = [64]u8;
    pub const RecoveryKey = [32]u8;
    pub const SaveStamp = struct {
        size: u64,
        write_time: u64,
    };
    pub const View = struct {
        caret: usize,
        scroll_x: ?f32,
        scroll_y: ?f32,
        wrap_columns: ?u16 = null,
    };

    id: u32,
    table: PieceTable,
    cursors: CursorSet,
    history: History,
    cursor_undo: @import("cursor_undo.zig").History = .{},
    syntax_cache: SyntaxCache,
    search: SearchState,
    language: Language,
    path: ?[]u8,
    display_name: []u8,
    scroll_y: f32,
    target_scroll_y: f32,
    scroll_x: f32,
    target_scroll_x: f32,
    wrap_scroll_columns: ?u16 = null,
    max_line_w: f32,
    tab_size: u8,
    insert_spaces: bool,
    /// Column of the print-width guide; null when `.editorconfig` sets `max_line_length = off`.
    print_width: ?u16 = 80,
    editorconfig: editorconfig_mod.Options = .{},
    auto_closing_brackets: bool,
    auto_indent: bool,
    disk_digest: ?Digest = null,
    disk_conflict: bool = false,
    disk_generation: u64 = 0,
    last_save_stamp: ?SaveStamp = null,
    watch_id: ?usize = null,
    reload_pending: bool = false,
    recovery_key: ?RecoveryKey = null,
    recovery_revision: u64 = 0,
    deferred_view: ?View = null,
    pending_view: ?View = null,

    pub fn initEmpty(gpa: std.mem.Allocator, id: u32, name: []const u8) !Document {
        const display = try gpa.dupe(u8, name);
        errdefer gpa.free(display);
        var cursors = try CursorSet.init(gpa);
        errdefer cursors.deinit(gpa);
        return .{
            .id = id,
            .table = PieceTable.initEmpty(),
            .cursors = cursors,
            .history = History.init(),
            .syntax_cache = SyntaxCache.init(),
            .search = SearchState.init(),
            .language = .plain,
            .path = null,
            .display_name = display,
            .scroll_y = 0,
            .target_scroll_y = 0,
            .scroll_x = 0,
            .target_scroll_x = 0,
            .max_line_w = 0,
            .tab_size = Language.plain.defaultTabSize(),
            .insert_spaces = true,
            .auto_closing_brackets = true,
            .auto_indent = true,
        };
    }

    pub fn initFromFileBytes(gpa: std.mem.Allocator, id: u32, path_in: ?[]const u8, bytes: []const u8) !Document {
        const owned = try gpa.dupe(u8, bytes);
        errdefer gpa.free(owned);
        return initFromOwnedFileBytes(gpa, id, path_in, owned);
    }

    /// Adopts the allocation on success, leaving ownership with the caller on error.
    pub fn initFromOwnedFileBytes(gpa: std.mem.Allocator, id: u32, path_in: ?[]const u8, bytes: []u8) !Document {
        var cursors = try CursorSet.init(gpa);
        errdefer cursors.deinit(gpa);

        const path_owned: ?[]u8 = if (path_in) |p| try gpa.dupe(u8, p) else null;
        errdefer if (path_owned) |p| gpa.free(p);

        const name_slice = if (path_in) |p| std.fs.path.basenameWindows(p) else "untitled";
        const display = try gpa.dupe(u8, name_slice);
        errdefer gpa.free(display);

        const lang: Language = if (path_in) |p| Language.fromPath(p) else .plain;

        return .{
            .id = id,
            .table = try PieceTable.initFromOwnedBytes(gpa, bytes),
            .cursors = cursors,
            .history = History.init(),
            .syntax_cache = SyntaxCache.init(),
            .search = SearchState.init(),
            .language = lang,
            .path = path_owned,
            .display_name = display,
            .scroll_y = 0,
            .target_scroll_y = 0,
            .scroll_x = 0,
            .target_scroll_x = 0,
            .max_line_w = 0,
            .tab_size = lang.defaultTabSize(),
            .insert_spaces = true,
            .auto_closing_brackets = true,
            .auto_indent = true,
        };
    }

    pub fn deinit(self: *Document, gpa: std.mem.Allocator) void {
        self.table.deinit(gpa);
        self.cursors.deinit(gpa);
        self.history.deinit(gpa);
        self.cursor_undo.deinit(gpa);
        self.syntax_cache.deinit(gpa);
        self.search.deinit(gpa);
        if (self.path) |p| gpa.free(p);
        gpa.free(self.display_name);
        self.* = undefined;
    }

    pub fn isDirty(self: *const Document) bool {
        return self.history.isDirty();
    }

    pub fn markSaved(self: *Document) void {
        self.history.markSaved();
    }

    /// A restored snapshot has no undo history, but still represents unsaved edits.
    pub fn markRecovered(self: *Document) void {
        self.history.current_seq = self.history.next_seq;
        self.history.next_seq += 1;
    }

    pub fn setFilePath(self: *Document, gpa: std.mem.Allocator, new_path: []const u8) !void {
        const p = try gpa.dupe(u8, new_path);
        errdefer gpa.free(p);
        const name = try gpa.dupe(u8, std.fs.path.basenameWindows(new_path));
        if (self.path) |old| gpa.free(old);
        gpa.free(self.display_name);
        self.path = p;
        self.display_name = name;
        const prev_default = self.language.defaultTabSize();
        self.language = Language.fromPath(new_path);
        if (self.tab_size == prev_default) {
            self.tab_size = self.language.defaultTabSize();
        }
        self.syntax_cache.reset();
    }

    /// Bound whole-document tooling independently of the detected language.
    pub fn usesLargeFileMode(self: *const Document) bool {
        return self.table.totalBytes() >= 8 * 1024 * 1024 or
            self.table.lineCount() > 100_000 or self.table.original_newlines_are_blocks or
            self.table.original_max_line_bytes > 64 * 1024;
    }

    pub fn exportBytes(self: *const Document, gpa: std.mem.Allocator) ![]u8 {
        return self.table.toOwnedBytes(gpa);
    }

    pub fn applyIndentSettings(self: *Document, default_width: u8, default_spaces: bool) void {
        self.insert_spaces = self.editorconfig.insertSpaces(default_spaces);
        self.tab_size = self.editorconfig.width(default_width, self.insert_spaces);
    }

    pub fn lineEnding(self: *const Document) LineEnding {
        return switch (self.editorconfig.lineEnding() orelse return self.table.line_ending) {
            .lf => .lf,
            .crlf => .crlf,
        };
    }

    pub fn normalizedSaveBytes(self: *const Document, gpa: std.mem.Allocator, bytes: []const u8) !?[]u8 {
        if (self.usesLargeFileMode() or bytes.len == 0 or std.mem.eql(u8, bytes, "\xef\xbb\xbf")) return null;
        const target = self.editorconfig.lineEnding();
        const trim = self.editorconfig.trimTrailingWhitespace();
        const add_final = self.editorconfig.addFinalNewline();
        if (target == null and !trim and !add_final) return null;
        const eol = self.lineEnding().bytes();
        var out: LazyCopy = .{ .src = bytes, .eol = eol };
        errdefer out.deinit(gpa);
        var start: usize = 0;
        while (std.mem.findScalarPos(u8, bytes, start, '\n')) |end| : (start = end + 1) {
            const content_end = if (end > start and bytes[end - 1] == '\r') end - 1 else end;
            const content = trimLine(bytes[start..content_end], trim);
            try out.append(gpa, content);
            try out.append(gpa, if (target == null) bytes[content_end .. end + 1] else saveEnding(content, eol));
        }
        try out.append(gpa, trimLine(bytes[start..], trim));
        // Don't turn a trailing bare CR into a CRLF that a later save would remove.
        if (add_final) if (out.last()) |last| {
            if (last != '\n' and !(last == '\r' and eol.len == 1)) try out.append(gpa, eol);
        };
        return out.finish(gpa);
    }

    /// Mirrors `src` without allocating until the output first diverges, so
    /// saving an already-normalized file costs one scan and no copy.
    const LazyCopy = struct {
        src: []const u8,
        eol: []const u8,
        /// While `out` is null, the output equals `src[0..cursor]`.
        cursor: usize = 0,
        out: ?std.ArrayList(u8) = null,

        fn append(self: *LazyCopy, gpa: std.mem.Allocator, piece: []const u8) !void {
            if (self.out == null) {
                const rest = self.src[self.cursor..];
                if (piece.len <= rest.len and (piece.ptr == rest.ptr or std.mem.eql(u8, piece, rest[0..piece.len]))) {
                    self.cursor += piece.len;
                    return;
                }
                // Reserve CRLF growth up front so LF -> CRLF conversion doesn't reallocate per doubling.
                const growth = if (self.eol.len == 2) std.mem.count(u8, rest, "\n") else 0;
                var list = try std.ArrayList(u8).initCapacity(gpa, self.src.len + growth + self.eol.len);
                list.appendSliceAssumeCapacity(self.src[0..self.cursor]);
                self.out = list;
            }
            try self.out.?.appendSlice(gpa, piece);
        }

        fn last(self: *const LazyCopy) ?u8 {
            if (self.out) |list| return if (list.items.len != 0) list.items[list.items.len - 1] else null;
            return if (self.cursor != 0) self.src[self.cursor - 1] else null;
        }

        fn finish(self: *LazyCopy, gpa: std.mem.Allocator) !?[]u8 {
            if (self.out) |*list| return try list.toOwnedSlice(gpa);
            // Only trailing whitespace at EOF was dropped.
            return if (self.cursor == self.src.len) null else try gpa.dupe(u8, self.src[0..self.cursor]);
        }

        fn deinit(self: *LazyCopy, gpa: std.mem.Allocator) void {
            if (self.out) |*list| list.deinit(gpa);
        }
    };

    fn trimLine(content: []const u8, trim: bool) []const u8 {
        if (!trim) return content;
        const trimmed = std.mem.trimEnd(u8, content, " \t");
        // Exposing a bare CR before the newline would make it part of the line ending.
        return if (trimmed.len != content.len and trimmed.len != 0 and trimmed[trimmed.len - 1] == '\r') content else trimmed;
    }

    fn saveEnding(content: []const u8, eol: []const u8) []const u8 {
        // Stripping this CR would turn the preceding literal CR into an EOL.
        if (eol.len == 1 and content.len != 0 and content[content.len - 1] == '\r') return "\r\n";
        return eol;
    }

    pub fn lineCount(self: *const Document) usize {
        return self.table.lineCount();
    }

    pub fn invalidateFromOffset(self: *Document, offset: usize) void {
        if (self.syntax_cache.dirty_from == 0) return;
        self.syntax_cache.invalidateFrom(self.table.offsetToLineCol(offset).line);
    }

    pub fn ensureSyntaxStateBefore(self: *Document, gpa: std.mem.Allocator, target_line: usize) !void {
        if (!self.language.tracksLineState() or self.usesLargeFileMode()) return;
        const limit = @min(target_line, self.table.lineCount());
        try self.syntax_cache.states.ensureTotalCapacity(gpa, limit);
        if (self.syntax_cache.dirty_from < limit) {
            var line_buf: [auto_edit.max_scan_line_bytes]u8 = undefined;
            var sl = self.syntax_cache.dirty_from;
            while (sl < limit) : (sl += 1) {
                const st_before = self.syntax_cache.stateBeforeLine(sl);
                const lr = self.table.lineRange(sl);
                const len = lr.end - lr.start;
                if (self.table.contiguousSlice(lr.start, lr.end)) |bytes| {
                    const st_after = syntax.advanceLineState(self.language, bytes, st_before);
                    try self.syntax_cache.recordEndState(gpa, sl, st_after);
                } else if (len <= line_buf.len) {
                    _ = self.table.copyRange(lr.start, lr.end, line_buf[0..len]);
                    const st_after = syntax.advanceLineState(self.language, line_buf[0..len], st_before);
                    try self.syntax_cache.recordEndState(gpa, sl, st_after);
                } else {
                    const alloc_buf = try self.table.copyRangeAlloc(gpa, lr.start, lr.end);
                    defer gpa.free(alloc_buf);
                    const st_after = syntax.advanceLineState(self.language, alloc_buf, st_before);
                    try self.syntax_cache.recordEndState(gpa, sl, st_after);
                }
            }
        }
    }

    // ---- Typing & clipboard ----

    pub fn typeText(self: *Document, gpa: std.mem.Allocator, text: []const u8, timestamp_ms: i64) !void {
        try typing.typeText(self, gpa, text, timestamp_ms);
    }

    pub fn insertText(self: *Document, gpa: std.mem.Allocator, text: []const u8, timestamp_ms: i64) !void {
        try typing.insertText(self, gpa, text, timestamp_ms);
    }

    pub fn insertNewline(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try typing.insertNewline(self, gpa, timestamp_ms);
    }

    pub fn backspace(self: *Document, gpa: std.mem.Allocator, word: bool, timestamp_ms: i64) !void {
        try typing.backspace(self, gpa, word, timestamp_ms);
    }

    pub fn deleteForward(self: *Document, gpa: std.mem.Allocator, word: bool, timestamp_ms: i64) !void {
        try typing.deleteForward(self, gpa, word, timestamp_ms);
    }

    pub fn copyText(self: *const Document, gpa: std.mem.Allocator) ![]u8 {
        return typing.copyText(self, gpa);
    }

    pub fn cutText(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) ![]u8 {
        return typing.cutText(self, gpa, timestamp_ms);
    }

    pub fn pasteText(self: *Document, gpa: std.mem.Allocator, text: []const u8, timestamp_ms: i64) !void {
        if (text.len == 0) return;
        try typing.insertText(self, gpa, text, timestamp_ms);
    }

    // ---- Line & structural edits ----

    pub fn indentOrTab(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try line_ops.editIndentation(self, gpa, timestamp_ms, .tab);
    }

    pub fn expandEmmet(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !bool {
        return emmet.expandInDocument(self, gpa, timestamp_ms);
    }

    pub fn indentLines(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try line_ops.editIndentation(self, gpa, timestamp_ms, .indent);
    }

    pub fn outdentLines(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try line_ops.editIndentation(self, gpa, timestamp_ms, .outdent);
    }

    pub fn deleteLines(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try line_ops.deleteLines(self, gpa, timestamp_ms);
    }

    pub fn duplicateLines(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try line_ops.copyLines(self, gpa, timestamp_ms, true);
    }

    pub fn duplicateLinesUp(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try line_ops.copyLines(self, gpa, timestamp_ms, false);
    }

    pub fn insertLineBelow(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try line_ops.insertLineBelow(self, gpa, timestamp_ms);
    }

    pub fn insertLineAbove(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try line_ops.insertLineAbove(self, gpa, timestamp_ms);
    }

    pub fn moveLinesUp(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try line_ops.moveLines(self, gpa, timestamp_ms, false);
    }

    pub fn moveLinesDown(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try line_ops.moveLines(self, gpa, timestamp_ms, true);
    }

    pub fn trimTrailingWhitespace(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try line_ops.trimTrailingWhitespace(self, gpa, timestamp_ms);
    }

    pub fn convertLineEndings(self: *Document, gpa: std.mem.Allocator, target: LineEnding, timestamp_ms: i64) !void {
        try line_ops.convertLineEndings(self, gpa, target, timestamp_ms);
    }

    pub fn replaceCurrent(self: *Document, gpa: std.mem.Allocator, replacement: []const u8, timestamp_ms: i64) !bool {
        return line_ops.replaceCurrent(self, gpa, replacement, timestamp_ms);
    }

    pub fn replaceAll(self: *Document, gpa: std.mem.Allocator, replacement: []const u8, timestamp_ms: i64) !usize {
        return line_ops.replaceAll(self, gpa, replacement, timestamp_ms);
    }

    // ---- Comments ----

    pub fn toggleLineComment(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try comments.editLineComments(self, gpa, timestamp_ms, .toggle);
    }

    pub fn setLineComment(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64, add: bool) !void {
        try comments.editLineComments(self, gpa, timestamp_ms, if (add) .add else .remove);
    }

    pub fn toggleBlockComment(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try comments.editBlockComments(self, gpa, timestamp_ms, null);
    }

    // ---- Batch / formatted edits ----

    pub fn selectNextOccurrence(self: *Document, gpa: std.mem.Allocator) !bool {
        return self.cursors.selectNextOccurrence(gpa, &self.table);
    }

    pub fn selectAllOccurrences(self: *Document, gpa: std.mem.Allocator) !usize {
        return self.cursors.selectAllOccurrences(gpa, &self.table);
    }

    pub fn applyTextEditsWithSelection(
        self: *Document,
        gpa: std.mem.Allocator,
        edits: []const TextEdit,
        primary: usize,
        primary_sel: ?Selection,
        timestamp_ms: i64,
    ) !void {
        try text_edit.applyTextEditsWithSelection(self, gpa, edits, primary, primary_sel, timestamp_ms);
    }

    /// Apply a formatter's output as one undo step, leaving shared prefix/suffix
    /// bytes in the piece table and retaining cursor positions where possible.
    pub fn applyFormatted(self: *Document, gpa: std.mem.Allocator, before: []const u8, after: []const u8, timestamp_ms: i64) !bool {
        return text_edit.applyFormatted(self, gpa, before, after, timestamp_ms);
    }

    pub fn undo(self: *Document, gpa: std.mem.Allocator) !bool {
        const off = (try self.history.undoEarliestOffset(gpa, &self.table, &self.cursors)) orelse return false;
        const line = self.table.offsetToLineCol(@min(off, self.table.totalBytes())).line;
        self.syntax_cache.invalidateFrom(line);
        return true;
    }

    pub fn redo(self: *Document, gpa: std.mem.Allocator) !bool {
        const off = (try self.history.redoEarliestOffset(gpa, &self.table, &self.cursors)) orelse return false;
        const line = self.table.offsetToLineCol(@min(off, self.table.totalBytes())).line;
        self.syntax_cache.invalidateFrom(line);
        return true;
    }
};

fn expectDocumentBytes(doc: *const Document, expected: []const u8) !void {
    const bytes = try doc.exportBytes(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(expected, bytes);
}

test "syntax cache allocates only for the lexed prefix and skips large files" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "small.c", "/*\ncomment\n*/\n");
    defer doc.deinit(gpa);
    try std.testing.expectEqual(0, doc.syntax_cache.states.capacity);
    try doc.ensureSyntaxStateBefore(gpa, 2);
    try std.testing.expectEqual(2, doc.syntax_cache.states.items.len);
    doc.syntax_cache.invalidateFrom(1);
    try std.testing.expectEqual(1, doc.syntax_cache.states.items.len);
    try doc.ensureSyntaxStateBefore(gpa, 3);
    try std.testing.expectEqual(syntax.LexState.normal, doc.syntax_cache.stateBeforeLine(3));

    const bytes = try gpa.alloc(u8, 100_001);
    @memset(bytes, '\n');
    var large = Document.initFromOwnedFileBytes(gpa, 2, "large.c", bytes) catch |err| {
        gpa.free(bytes);
        return err;
    };
    defer large.deinit(gpa);
    try std.testing.expect(large.usesLargeFileMode());
    try large.ensureSyntaxStateBefore(gpa, large.lineCount() - 1);
    try std.testing.expectEqual(0, large.syntax_cache.states.capacity);
    try large.insertText(gpa, "edit", 0);
    try std.testing.expectEqualStrings("edit", large.table.contiguousSlice(0, 4).?);
}

test "a long line selects large file mode independently of file extension" {
    const gpa = std.testing.allocator;
    const bytes = try gpa.alloc(u8, 64 * 1024 + 1);
    @memset(bytes, 'x');
    var doc = Document.initFromOwnedFileBytes(gpa, 1, "test.unknown", bytes) catch |err| {
        gpa.free(bytes);
        return err;
    };
    defer doc.deinit(gpa);
    try std.testing.expectEqual(Language.plain, doc.language);
    try std.testing.expect(doc.usesLargeFileMode());
}

test "formatting keeps cursors around the change and undo restores bytes and dirty state" {
    const gpa = std.testing.allocator;
    const before = "let x= 'é';\r\n  x  ++;\r\n";
    const after = "let x = 'ê';\n  x++;\n";
    var doc = try Document.initFromFileBytes(gpa, 1, "main.js", before);
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, Selection.caret(4));
    try doc.cursors.addCursor(gpa, .{ .anchor = before.len, .head = before.len - 2 });

    try std.testing.expect(try doc.applyFormatted(gpa, before, after, 1000));
    doc.markSaved();
    try std.testing.expectEqual(@as(usize, 4), doc.cursors.items.items[0].head);
    try std.testing.expectEqual(after.len, doc.cursors.primarySelection().anchor);
    try std.testing.expect(try doc.undo(gpa));
    const undone = try doc.exportBytes(gpa);
    defer gpa.free(undone);
    try std.testing.expectEqualStrings(before, undone);
    try std.testing.expect(doc.isDirty());
    try std.testing.expectEqual(before.len - 2, doc.cursors.primarySelection().head);
    try std.testing.expect(try doc.redo(gpa));
    const redone = try doc.exportBytes(gpa);
    defer gpa.free(redone);
    try std.testing.expectEqualStrings(after, redone);
    try std.testing.expect(!doc.isDirty());
}

test "document multi-cursor editing, comment toggle, line move, replaceAll, undo/redo" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "main.zig", "const a = foo;\nconst b = foo;");
    defer doc.deinit(gpa);

    try std.testing.expectEqual(Language.zig, doc.language);

    try doc.cursors.setSingle(gpa, Selection.caret(10));
    try std.testing.expect(try doc.selectNextOccurrence(gpa));
    try std.testing.expect(try doc.selectNextOccurrence(gpa));
    try doc.insertText(gpa, "bar", 1000);

    const after_mc = try doc.exportBytes(gpa);
    defer gpa.free(after_mc);
    try std.testing.expectEqualStrings("const a = bar;\nconst b = bar;", after_mc);

    try std.testing.expect(try doc.undo(gpa));
    const after_undo = try doc.exportBytes(gpa);
    defer gpa.free(after_undo);
    try std.testing.expectEqualStrings("const a = foo;\nconst b = foo;", after_undo);

    try doc.cursors.setSingle(gpa, Selection.caret(0));
    try doc.toggleLineComment(gpa, 2000);
    const commented = try doc.exportBytes(gpa);
    defer gpa.free(commented);
    try std.testing.expectEqualStrings("// const a = foo;\nconst b = foo;", commented);

    try doc.moveLinesDown(gpa, 3000);
    const moved = try doc.exportBytes(gpa);
    defer gpa.free(moved);
    try std.testing.expectEqualStrings("const b = foo;\n// const a = foo;", moved);

    try doc.search.setQuery(gpa, "foo");
    try doc.search.findAll(gpa, &doc.table, 0);
    const replaced = try doc.replaceAll(gpa, "baz", 4000);
    try std.testing.expectEqual(@as(usize, 2), replaced);
    const after_rep = try doc.exportBytes(gpa);
    defer gpa.free(after_rep);
    try std.testing.expectEqualStrings("const b = baz;\n// const a = baz;", after_rep);
}

test "line indentation uses tab stops and rebases disjoint reversed selections" {
    const gpa = std.testing.allocator;
    const before = " a\r\n\tb\r\n\r\nkeep\r\n  z";
    var doc = try Document.initFromFileBytes(gpa, 1, "main.zig", before);
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, .{ .anchor = 10, .head = 0 });
    try doc.cursors.addCursor(gpa, Selection.caret(18));

    try doc.indentLines(gpa, 1);
    try expectDocumentBytes(&doc, "  a\r\n    b\r\n\r\nkeep\r\n    z");
    try std.testing.expectEqualSlices(Selection, &.{ .{ .anchor = 14, .head = 0 }, Selection.caret(24) }, doc.cursors.items.items);
    try std.testing.expectEqual(@as(usize, 1), doc.cursors.primary);
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, before);
    try std.testing.expectEqual(Selection.caret(18), doc.cursors.primarySelection());
    try std.testing.expect(try doc.redo(gpa));
    try std.testing.expectEqual(Selection.caret(24), doc.cursors.primarySelection());

    try doc.outdentLines(gpa, 2);
    try expectDocumentBytes(&doc, "a\r\n  b\r\n\r\nkeep\r\n  z");
    try std.testing.expectEqualSlices(Selection, &.{ .{ .anchor = 10, .head = 0 }, Selection.caret(18) }, doc.cursors.items.items);
}

test "Tab advances a caret and indents a full-line selection in the same action" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "main.zig", "abcd\nx\n  y");
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, Selection.caret(1));
    try doc.cursors.addCursor(gpa, .{ .anchor = 6, .head = 5 });

    try doc.indentOrTab(gpa, 1);
    try expectDocumentBytes(&doc, "a bcd\n  x\n  y");
    try std.testing.expectEqualSlices(Selection, &.{ Selection.caret(2), .{ .anchor = 9, .head = 6 } }, doc.cursors.items.items);
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, "abcd\nx\n  y");
}

test "line comment toggles independently and explicit chords add or remove one prefix" {
    const gpa = std.testing.allocator;
    const before = "  aa\r\n    bb\r\n\r\nend\r\n// yes\r\nlast";
    const toggled = "  // aa\r\n  //   bb\r\n\r\nend\r\nyes\r\nlast";
    var doc = try Document.initFromFileBytes(gpa, 1, "main.zig", before);
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, .{ .anchor = 16, .head = 2 });
    try doc.cursors.addCursor(gpa, Selection.caret(24));

    try doc.toggleLineComment(gpa, 1);
    try expectDocumentBytes(&doc, toggled);
    try std.testing.expectEqualSlices(Selection, &.{ .{ .anchor = 22, .head = 5 }, Selection.caret(27) }, doc.cursors.items.items);
    try doc.setLineComment(gpa, 2, true);
    try expectDocumentBytes(&doc, "  // // aa\r\n  // //   bb\r\n\r\nend\r\n// yes\r\nlast");
    try doc.setLineComment(gpa, 3, false);
    try expectDocumentBytes(&doc, toggled);
    try doc.toggleLineComment(gpa, 4);
    try expectDocumentBytes(&doc, before);
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, toggled);
}

test "block comment wraps independent selections and places a caret between tokens" {
    const gpa = std.testing.allocator;
    const before = "a + b + c";
    const wrapped = "a + /*  */b + /* c */";
    var doc = try Document.initFromFileBytes(gpa, 1, "main.css", before);
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, Selection.caret(4));
    try doc.cursors.addCursor(gpa, .{ .anchor = 9, .head = 8 });

    try doc.toggleBlockComment(gpa, 1);
    try expectDocumentBytes(&doc, wrapped);
    try std.testing.expectEqualSlices(Selection, &.{ Selection.caret(7), .{ .anchor = 18, .head = 17 } }, doc.cursors.items.items);
    try doc.toggleBlockComment(gpa, 2);
    try expectDocumentBytes(&doc, before);
    try std.testing.expectEqualSlices(Selection, &.{ Selection.caret(4), .{ .anchor = 9, .head = 8 } }, doc.cursors.items.items);
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, wrapped);
}

test "trim trailing whitespace preserves CRLF and maps all cursor endpoints" {
    const gpa = std.testing.allocator;
    const before = "a \t\r\n\t\r\nb  ";
    var doc = try Document.initFromFileBytes(gpa, 1, null, before);
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, Selection.caret(2));
    try doc.cursors.addCursor(gpa, .{ .anchor = 11, .head = 8 });

    try doc.trimTrailingWhitespace(gpa, 1);
    try expectDocumentBytes(&doc, "a\r\n\r\nb");
    try std.testing.expectEqualSlices(Selection, &.{ Selection.caret(1), .{ .anchor = 6, .head = 5 } }, doc.cursors.items.items);
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, before);
    try std.testing.expectEqual(Selection.caret(2), doc.cursors.items.items[0]);
}

test "copy lines preserves selection direction and columns on both copies" {
    const gpa = std.testing.allocator;
    const before = "ab\r\ncd\r\nef";
    const after = "ab\r\nab\r\ncd\r\nef\r\nef";
    var doc = try Document.initFromFileBytes(gpa, 1, null, before);
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, .{ .anchor = 4, .head = 1 });
    try doc.cursors.addCursor(gpa, Selection.caret(9));

    try doc.duplicateLinesUp(gpa, 1);
    try expectDocumentBytes(&doc, after);
    try std.testing.expectEqualSlices(Selection, &.{ .{ .anchor = 4, .head = 1 }, Selection.caret(13) }, doc.cursors.items.items);
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, before);
    try doc.duplicateLines(gpa, 2);
    try expectDocumentBytes(&doc, after);
    try std.testing.expectEqualSlices(Selection, &.{ .{ .anchor = 8, .head = 5 }, Selection.caret(17) }, doc.cursors.items.items);
    try std.testing.expectEqual(@as(usize, 1), doc.cursors.primary);
}

test "completion applies original ranges and undoes edits as one action" {
    const gpa = std.testing.allocator;
    const initial = "head\r\n😀pri();\r\ntail";
    var doc = try Document.initFromFileBytes(gpa, 1, "main.java", initial);
    defer doc.deinit(gpa);
    const prefix = std.mem.indexOf(u8, initial, "pri").?;
    const tail = std.mem.indexOf(u8, initial, "tail").?;
    try doc.cursors.setSingle(gpa, Selection.caret(prefix + 3));

    try doc.applyTextEditsWithSelection(gpa, &.{
        .{ .start = 0, .end = 0, .text = "import a;\r\n" },
        .{ .start = prefix, .end = prefix + 3, .text = "print" },
        .{ .start = tail, .end = tail + 4, .text = "" },
    }, 1, null, 1000);
    const completed = try doc.exportBytes(gpa);
    defer gpa.free(completed);
    try std.testing.expectEqualStrings("import a;\r\nhead\r\n😀print();\r\n", completed);
    try std.testing.expectEqual("import a;\r\n".len + prefix + "print".len, doc.cursors.primarySelection().head);

    try std.testing.expect(try doc.undo(gpa));
    const undone = try doc.exportBytes(gpa);
    defer gpa.free(undone);
    try std.testing.expectEqualStrings(initial, undone);
    try std.testing.expectEqual(prefix + 3, doc.cursors.primarySelection().head);

    try std.testing.expect(try doc.redo(gpa));
    const redone = try doc.exportBytes(gpa);
    defer gpa.free(redone);
    try std.testing.expectEqualStrings(completed, redone);
}

test "per-language default indentation is 2 globally and 4 for Python" {
    const gpa = std.testing.allocator;
    var empty_doc = try Document.initEmpty(gpa, 1, "untitled");
    defer empty_doc.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 2), empty_doc.tab_size);

    try empty_doc.setFilePath(gpa, "script.py");
    try std.testing.expectEqual(Language.python, empty_doc.language);
    try std.testing.expectEqual(@as(u8, 4), empty_doc.tab_size);

    try empty_doc.setFilePath(gpa, "script.ts");
    try std.testing.expectEqual(Language.ts_js, empty_doc.language);
    try std.testing.expectEqual(@as(u8, 2), empty_doc.tab_size);

    var zig_doc = try Document.initFromFileBytes(gpa, 2, "main.zig", "const x = 1;");
    defer zig_doc.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 2), zig_doc.tab_size);

    var py_doc = try Document.initFromFileBytes(gpa, 3, "app.py", "def f():\n    pass\n");
    defer py_doc.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 4), py_doc.tab_size);

    var pyi_doc = try Document.initFromFileBytes(gpa, 4, "types.pyi", "x: int\n");
    defer pyi_doc.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 4), pyi_doc.tab_size);
}

test "VS Code auto-brackets, surround, overtype skip, pair backspace, and multi-cursor undo/redo" {
    const gpa = std.testing.allocator;

    {
        var doc = try Document.initFromFileBytes(gpa, 1, "main.py", "");
        defer doc.deinit(gpa);

        try doc.typeText(gpa, "(", 100);
        var bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("()", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 1), doc.cursors.primarySelection().head);

        try doc.typeText(gpa, "\"", 110);
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("(\"\")", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 2), doc.cursors.primarySelection().head);

        try doc.backspace(gpa, false, 120);
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("()", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 1), doc.cursors.primarySelection().head);

        const rev_before = doc.table.revision;
        try doc.typeText(gpa, ")", 130);
        try std.testing.expectEqual(rev_before, doc.table.revision);
        try std.testing.expectEqual(@as(usize, 2), doc.cursors.primarySelection().head);

        try doc.cursors.setSingle(gpa, .{ .anchor = 0, .head = 2 });
        try doc.typeText(gpa, "[", 200);
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("[()]", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 1), doc.cursors.primarySelection().anchor);
        try std.testing.expectEqual(@as(usize, 3), doc.cursors.primarySelection().head);
    }

    {
        var doc = try Document.initFromFileBytes(gpa, 2, "app.py", "s = f\"\"");
        defer doc.deinit(gpa);
        try doc.cursors.setSingle(gpa, Selection.caret(doc.table.totalBytes()));
        try doc.typeText(gpa, "\"", 300);
        var bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("s = f\"\"\"\"\"\"", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 8), doc.cursors.primarySelection().head);

        try doc.typeText(gpa, "{", 310);
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("s = f\"\"\"{}\"\"\"", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 9), doc.cursors.primarySelection().head);
    }

    {
        var doc = try Document.initFromFileBytes(gpa, 3, "main.zig", "fn a\nfn b");
        defer doc.deinit(gpa);
        try doc.cursors.setSingle(gpa, Selection.caret(4));
        try doc.cursors.addCursor(gpa, Selection.caret(9));

        try doc.typeText(gpa, "(", 400);
        var bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("fn a()\nfn b()", bytes);
        gpa.free(bytes);

        try std.testing.expect(try doc.undo(gpa));
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("fn a\nfn b", bytes);
        gpa.free(bytes);

        try std.testing.expect(try doc.redo(gpa));
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("fn a()\nfn b()", bytes);
        gpa.free(bytes);
    }
}

test "smart auto-indent on newline, electric outdent, soft-tab backspace, and undo/redo" {
    const gpa = std.testing.allocator;

    {
        var doc = try Document.initFromFileBytes(gpa, 1, "main.zig", "fn foo() void {}");
        defer doc.deinit(gpa);
        try doc.cursors.setSingle(gpa, Selection.caret(15));
        try doc.insertNewline(gpa, 100);
        var bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("fn foo() void {\n  \n}", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 18), doc.cursors.primarySelection().head);

        try std.testing.expect(try doc.undo(gpa));
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("fn foo() void {}", bytes);
        gpa.free(bytes);
    }

    {
        var doc = try Document.initFromFileBytes(gpa, 2, "main.py", "def f():");
        defer doc.deinit(gpa);
        try doc.cursors.setSingle(gpa, Selection.caret(8));
        try doc.insertNewline(gpa, 200);
        var bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("def f():\n    ", bytes);
        gpa.free(bytes);

        try doc.backspace(gpa, false, 210);
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("def f():\n", bytes);
        gpa.free(bytes);

        var doc_ts = try Document.initFromFileBytes(gpa, 3, "app.ts", "function f() {\n  ");
        defer doc_ts.deinit(gpa);
        try doc_ts.cursors.setSingle(gpa, Selection.caret(doc_ts.table.totalBytes()));
        try doc_ts.typeText(gpa, "}", 300);
        bytes = try doc_ts.exportBytes(gpa);
        try std.testing.expectEqualStrings("function f() {\n}", bytes);
        gpa.free(bytes);
    }
}

test "batch line comment toggle uses a single separator space" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "build.bat", "echo hi\necho bye");
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, .{ .anchor = 0, .head = doc.table.totalBytes() });

    try doc.toggleLineComment(gpa, 100);
    var bytes = try doc.exportBytes(gpa);
    try std.testing.expectEqualStrings("@REM echo hi\n@REM echo bye", bytes);
    gpa.free(bytes);

    try doc.toggleLineComment(gpa, 200);
    bytes = try doc.exportBytes(gpa);
    try std.testing.expectEqualStrings("echo hi\necho bye", bytes);
    gpa.free(bytes);
}

test "commitTextEdits does not allocate syntax cache for plain or untracked documents" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "notes.txt", "a\nb\nc\nd\ne");
    defer doc.deinit(gpa);

    try doc.applyTextEditsWithSelection(gpa, &.{.{ .start = 0, .end = 1, .text = "x" }}, 0, null, 100);
    try std.testing.expectEqual(@as(usize, 0), doc.syntax_cache.states.capacity);
}

test "multi-cursor insertText, deleteForward, and replaceAll undo and redo cleanly with length changes" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "main.zig", "foo bar foo");
    defer doc.deinit(gpa);

    try doc.cursors.setSingle(gpa, .{ .anchor = 0, .head = 3 });
    try doc.cursors.addCursor(gpa, .{ .anchor = 8, .head = 11 });
    try doc.insertText(gpa, "quux", 100);
    try expectDocumentBytes(&doc, "quux bar quux");
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, "foo bar foo");
    try std.testing.expect(try doc.redo(gpa));
    try expectDocumentBytes(&doc, "quux bar quux");

    try doc.cursors.setSingle(gpa, Selection.caret(0));
    try doc.cursors.addCursor(gpa, Selection.caret(9));
    try doc.deleteForward(gpa, false, 200);
    try expectDocumentBytes(&doc, "uux bar uux");
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, "quux bar quux");
    try std.testing.expect(try doc.redo(gpa));
    try expectDocumentBytes(&doc, "uux bar uux");

    try doc.search.setQuery(gpa, "uux");
    try doc.search.findAll(gpa, &doc.table, 0);
    try std.testing.expectEqual(@as(usize, 2), try doc.replaceAll(gpa, "longer", 300));
    try expectDocumentBytes(&doc, "longer bar longer");
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, "uux bar uux");
    try std.testing.expect(try doc.redo(gpa));
    try expectDocumentBytes(&doc, "longer bar longer");
}

test "undo and redo preserve syntax_cache prefix above the modified line" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "app.ts", "const a = 1;\nconst b = 2;\n/* c */\nconst d = 4;\n");
    defer doc.deinit(gpa);

    try doc.ensureSyntaxStateBefore(gpa, 4);
    try std.testing.expectEqual(@as(usize, 4), doc.syntax_cache.dirty_from);

    const line2_start = doc.table.lineRange(2).start;
    try doc.cursors.setSingle(gpa, Selection.caret(line2_start));
    try doc.insertText(gpa, "// ", 100);
    try std.testing.expectEqual(@as(usize, 2), doc.syntax_cache.dirty_from);

    try doc.ensureSyntaxStateBefore(gpa, 4);
    try std.testing.expectEqual(@as(usize, 4), doc.syntax_cache.dirty_from);

    try std.testing.expect(try doc.undo(gpa));
    try std.testing.expectEqual(@as(usize, 2), doc.syntax_cache.dirty_from);

    try doc.ensureSyntaxStateBefore(gpa, 4);
    try std.testing.expectEqual(@as(usize, 4), doc.syntax_cache.dirty_from);

    try std.testing.expect(try doc.redo(gpa));
    try std.testing.expectEqual(@as(usize, 2), doc.syntax_cache.dirty_from);
}

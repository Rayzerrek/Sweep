const std = @import("std");
const pt = @import("editor/piece_table.zig");
const doc_mod = @import("editor/document.zig");
const text_edit = @import("editor/document/text_edit.zig");
const line_ops = @import("editor/document/line_ops.zig");
const cursor_mod = @import("editor/cursor.zig");
const search_mod = @import("editor/search.zig");
const syntax = @import("editor/syntax.zig");
const wrap = @import("editor/wrap.zig");
const completion = @import("app/lsp/completion.zig");
const project_search = @import("workspace/project_search.zig");
const css_frameworks = @import("app/css_frameworks.zig");
const tailwind = @import("app/css_frameworks/tailwind.zig");
const bootstrap = @import("app/css_frameworks/bootstrap.zig");

const PieceTable = pt.PieceTable;
const Document = doc_mod.Document;
const Selection = cursor_mod.Selection;
const CursorSet = cursor_mod.CursorSet;

fn nowNs(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn medianMs(samples: []i96) f64 {
    std.mem.sort(i96, samples, {}, std.sort.asc(i96));
    const ns: f64 = @floatFromInt(samples[samples.len / 2]);
    return ns / 1_000_000.0;
}

fn printResult(name: []const u8, ms: f64, note: []const u8) void {
    std.debug.print("{s:<34} {d:>10.3} ms  ({s})\n", .{ name, ms, note });
}

fn buildLinesBuffer(gpa: std.mem.Allocator, lines: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var tmp: [128]u8 = undefined;
    for (0..lines) |i| {
        const line = try std.fmt.bufPrint(&tmp, "const item_{d} = computeValue(alpha_{d}, beta_{d}); // FooBar comment line {d}\n", .{ i, i % 97, i % 53, i });
        try buf.appendSlice(gpa, line);
    }
    return buf.toOwnedSlice(gpa);
}

fn benchPieceTableAddLines(gpa: std.mem.Allocator, io: std.Io) !void {
    const raw = try buildLinesBuffer(gpa, 50_000);
    defer gpa.free(raw);

    var table = PieceTable.initEmpty();
    defer table.deinit(gpa);
    // Simulate a large paste / applyFormatted / convertLineEndings leaving content in `.add`.
    try table.insert(gpa, 0, raw);

    var samples: [3]i96 = undefined;
    var sink: usize = 0;
    for (&samples) |*s| {
        const t0 = nowNs(io);
        const total = table.lineCount();
        for (0..@min(total, 5000)) |line| {
            const idx = line * 10;
            const r = table.lineRange(idx);
            sink +%= r.end - r.start;
        }
        s.* = nowNs(io) - t0;
    }
    std.mem.doNotOptimizeAway(sink);
    printResult("piece_table_add_lines", medianMs(&samples), "5000 lineRange() on 50k-line .add");
}

fn benchPieceTableBatchEdits(gpa: std.mem.Allocator, io: std.Io) !void {
    const raw = try buildLinesBuffer(gpa, 50_000);
    defer gpa.free(raw);

    const edit_count: usize = 5000;
    var samples_apply: [3]i96 = undefined;
    var samples_undo: [3]i96 = undefined;
    var samples_redo: [3]i96 = undefined;

    for (0..3) |iter| {
        var doc = try Document.initFromFileBytes(gpa, 1, "bench.zig", raw);
        defer doc.deinit(gpa);

        const edits = try gpa.alloc(text_edit.TextEdit, edit_count);
        defer gpa.free(edits);
        for (0..edit_count) |i| {
            const off = doc.table.lineRange(i * 10).start;
            edits[i] = .{ .start = off, .end = off + 5, .text = "let  " };
        }

        const t0 = nowNs(io);
        try text_edit.commitTextEdits(&doc, gpa, edits, edit_count * 5, doc.cursors.items.items, doc.cursors.primary, .other, 100);
        const t1 = nowNs(io);
        _ = try doc.history.undo(gpa, &doc.table, &doc.cursors);
        const t2 = nowNs(io);
        _ = try doc.history.redo(gpa, &doc.table, &doc.cursors);
        const t3 = nowNs(io);

        samples_apply[iter] = t1 - t0;
        samples_undo[iter] = t2 - t1;
        samples_redo[iter] = t3 - t2;
    }

    printResult("batch_edits_apply_5000", medianMs(&samples_apply), "commitTextEdits 5000 on 50k lines");
    printResult("batch_edits_undo_5000", medianMs(&samples_undo), "undo 5000 ops on 50k lines");
    printResult("batch_edits_redo_5000", medianMs(&samples_redo), "redo 5000 ops on 50k lines");
}

fn benchConvertLineEndings(gpa: std.mem.Allocator, io: std.Io) !void {
    const raw = try buildLinesBuffer(gpa, 50_000);
    defer gpa.free(raw);

    var samples: [5]i96 = undefined;
    for (&samples) |*s| {
        var doc = try Document.initFromFileBytes(gpa, 1, "bench.txt", raw);
        defer doc.deinit(gpa);
        const t0 = nowNs(io);
        try line_ops.convertLineEndings(&doc, gpa, .crlf, 100);
        s.* = nowNs(io) - t0;
    }
    printResult("convert_line_endings_50k", medianMs(&samples), "LF->CRLF 50k lines (~4MB)");
}

fn benchSearchEditedCi(gpa: std.mem.Allocator, io: std.Io) !void {
    const raw = try buildLinesBuffer(gpa, 50_000);
    defer gpa.free(raw);

    var table = try PieceTable.initFromBytes(gpa, raw);
    defer table.deinit(gpa);
    // Fragment piece table slightly so singleSlice() returns null.
    try table.insert(gpa, 100, "// edited\n");
    try table.insert(gpa, table.totalBytes() / 2, "// mid\n");

    var sstate = search_mod.SearchState.init();
    defer sstate.deinit(gpa);
    try sstate.setQuery(gpa, "foobar");
    sstate.options.case_sensitive = false;

    var samples: [5]i96 = undefined;
    var count: usize = 0;
    for (&samples) |*s| {
        sstate.clear();
        const t0 = nowNs(io);
        try sstate.findAll(gpa, &table, 0);
        s.* = nowNs(io) - t0;
        count = sstate.matches.items.len;
    }
    std.mem.doNotOptimizeAway(count);
    printResult("search_edited_ci_4mb", medianMs(&samples), "case-insensitive findAll on edited ~4MB");

    // Ctrl+D x 50 on edited file.
    var dsamples: [5]i96 = undefined;
    for (&dsamples) |*s| {
        var cs = try CursorSet.init(gpa);
        defer cs.deinit(gpa);
        const pos = std.mem.indexOf(u8, raw, "FooBar").?;
        try cs.setSingle(gpa, .{ .anchor = pos + 10, .head = pos + 16 });
        const t0 = nowNs(io);
        for (0..50) |_| {
            _ = try cs.selectNextOccurrence(gpa, &table);
        }
        s.* = nowNs(io) - t0;
    }
    printResult("cursor_ctrl_d_x50_edited", medianMs(&dsamples), "50x selectNextOccurrence on edited ~4MB");
}

fn benchCursorBracketsAndNormalize(gpa: std.mem.Allocator, io: std.Io) !void {
    const depth = 220;
    const filler = "aaaa bbbb cccc ";
    var nested: std.ArrayList(u8) = .empty;
    defer nested.deinit(gpa);
    for (0..depth) |_| {
        try nested.append(gpa, '(');
        try nested.appendSlice(gpa, filler);
    }
    for (0..depth) |_| {
        try nested.appendSlice(gpa, filler);
        try nested.append(gpa, ')');
    }

    var table = try PieceTable.initFromBytes(gpa, nested.items);
    defer table.deinit(gpa);

    var bsamples: [5]i96 = undefined;
    var sink: usize = 0;
    for (&bsamples) |*s| {
        var cs = try CursorSet.init(gpa);
        defer cs.deinit(gpa);
        try cs.setSingle(gpa, Selection.caret(0));
        const t0 = nowNs(io);
        cs.jumpToBracket(&table);
        s.* = nowNs(io) - t0;
        sink +%= cs.primarySelection().head;
    }
    std.mem.doNotOptimizeAway(sink);
    printResult("cursor_jump_bracket_depth220", medianMs(&bsamples), "jumpToBracket depth 220");

    // CursorSet.normalize on 10,000 unsorted cursors.
    var prng = std.Random.DefaultPrng.init(0x123456);
    const rand = prng.random();
    var nsamples: [5]i96 = undefined;
    for (&nsamples) |*s| {
        var cs = try CursorSet.init(gpa);
        defer cs.deinit(gpa);
        cs.items.clearRetainingCapacity();
        for (0..10_000) |_| {
            const p = rand.uintLessThan(usize, 500_000);
            try cs.items.append(gpa, Selection.caret(p));
        }
        cs.primary = 5000;
        const t0 = nowNs(io);
        cs.normalize();
        s.* = nowNs(io) - t0;
    }
    printResult("cursor_normalize_10k", medianMs(&nsamples), "normalize 10k unsorted cursors");
}

fn benchSyntaxAdvanceState(gpa: std.mem.Allocator, io: std.Io) !void {
    const line = "    pub const result = computeSomething(alpha, beta, gamma + 12345) * factor; // trailing comment";
    const lines = 50_000;
    var samples: [5]i96 = undefined;
    var sink: u16 = 0;
    for (&samples) |*s| {
        var state: syntax.LexState = .normal;
        const t0 = nowNs(io);
        for (0..lines) |i| {
            const l = if (i % 20 == 0) "    /* block start */ const x = \"hello world\";" else line;
            state = syntax.advanceLineState(.ts_js, l, state);
            sink +%= @backingInt(state);
        }
        s.* = nowNs(io) - t0;
    }
    _ = gpa;
    std.mem.doNotOptimizeAway(sink);
    printResult("syntax_advance_state_50k", medianMs(&samples), "advanceLineState 50k TS lines");
}

fn benchSyntaxUnclosedBraces(gpa: std.mem.Allocator, io: std.Io) !void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    try line.appendSlice(gpa, "const s = \"");
    for (0..2000) |_| {
        try line.appendSlice(gpa, "{abcdef");
    }
    try line.appendSlice(gpa, "\";");

    var tokens: std.ArrayList(syntax.Token) = .empty;
    defer tokens.deinit(gpa);

    var samples: [5]i96 = undefined;
    for (&samples) |*s| {
        const t0 = nowNs(io);
        _ = try syntax.tokenizeLine(gpa, .python, line.items, .normal, &tokens);
        s.* = nowNs(io) - t0;
    }
    printResult("syntax_unclosed_braces_2000", medianMs(&samples), "tokenizeLine 2000 unclosed '{' in string");
}

fn benchWrapColdReflow(gpa: std.mem.Allocator, io: std.Io) !void {
    const raw = try buildLinesBuffer(gpa, 50_000);
    defer gpa.free(raw);

    var samples_orig: [3]i96 = undefined;
    var samples_add: [3]i96 = undefined;
    for (0..3) |i| {
        var t_orig = try PieceTable.initFromBytes(gpa, raw);
        defer t_orig.deinit(gpa);
        const t0 = nowNs(io);
        const v1 = wrap.CacheSet.prepare(&t_orig, gpa, 80, 4);
        samples_orig[i] = nowNs(io) - t0;
        std.mem.doNotOptimizeAway(v1.count());

        var t_add = PieceTable.initEmpty();
        defer t_add.deinit(gpa);
        try t_add.insert(gpa, 0, raw);
        const t1 = nowNs(io);
        const v2 = wrap.CacheSet.prepare(&t_add, gpa, 80, 4);
        samples_add[i] = nowNs(io) - t1;
        std.mem.doNotOptimizeAway(v2.count());
    }
    printResult("wrap_cold_reflow_orig_50k", medianMs(&samples_orig), "wrap prepare 50k lines (original)");
    printResult("wrap_cold_reflow_add_50k", medianMs(&samples_add), "wrap prepare 50k lines (.add)");
}

fn benchLspCompletion4096(gpa: std.mem.Allocator, io: std.Io) !void {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    try payload.appendSlice(gpa, "{\"isIncomplete\":false,\"items\":[");
    var tmp: [512]u8 = undefined;
    for (0..4096) |i| {
        if (i > 0) try payload.append(gpa, ',');
        const item = try std.fmt.bufPrint(&tmp,
            \\{{"label":"handleRequestItem_{d}","kind":3,"detail":"(req: Request) => Promise<Response>","documentation":"Doc string for item {d}","sortText":"{d:0>5}","filterText":"handleRequestItem_{d}","insertText":"handleRequestItem_{d}($1)","insertTextFormat":2,"labelDetails":{{"detail":"(req)","description":"module.ts"}},"textEdit":{{"range":{{"start":{{"line":0,"character":0}},"end":{{"line":0,"character":3}}}},"newText":"handleRequestItem_{d}"}}}}
        , .{ i, i, i, i, i, i });
        try payload.appendSlice(gpa, item);
    }
    try payload.appendSlice(gpa, "]}");

    var table = try PieceTable.initFromBytes(gpa, "han\n");
    defer table.deinit(gpa);

    var samples: [5]i96 = undefined;
    var best_len: usize = 0;
    for (&samples) |*s| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var ranked: completion.Ranked = .{};
        var incomplete = false;
        const t0 = nowNs(io);
        try completion.bestCompletions(arena.allocator(), payload.items, &table, 3, &ranked, &incomplete);
        s.* = nowNs(io) - t0;
        best_len = ranked.len;
    }
    std.mem.doNotOptimizeAway(best_len);
    printResult("lsp_completion_4096", medianMs(&samples), "bestCompletions 4096 items");
}

fn benchProjectSearchScan(gpa: std.mem.Allocator, io: std.Io) !void {
    var tmp_dir_name_buf: [64]u8 = undefined;
    const tmp_name = try std.fmt.bufPrint(&tmp_dir_name_buf, ".sweep_perf_tmp_{d}", .{nowNs(io)});
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(io, tmp_name, .default_dir);
    defer cwd.deleteTree(io, tmp_name) catch {};
    var root = try cwd.openDir(io, tmp_name, .{ .iterate = true });
    defer root.close(io);

    const file_body = try buildLinesBuffer(gpa, 128);
    defer gpa.free(file_body);

    var path_buf: [128]u8 = undefined;
    for (0..400) |i| {
        const sub = try std.fmt.bufPrint(&path_buf, "file_{d}.txt", .{i});
        try root.writeFile(io, .{ .sub_path = sub, .data = file_body });
    }

    const cancelled = std.atomic.Value(bool).init(false);
    var samples: [3]i96 = undefined;
    var matched: usize = 0;
    for (&samples) |*s| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const t0 = nowNs(io);
        const res = try project_search.scan(arena.allocator(), io, root, "ZZZ_NOT_FOUND_NEEDLE", &cancelled);
        s.* = nowNs(io) - t0;
        matched = res.matches.items.len;
    }
    std.mem.doNotOptimizeAway(matched);
    printResult("project_search_400_files", medianMs(&samples), "scan 400 files (~4MB miss)");
}

fn benchCssFrameworks(gpa: std.mem.Allocator, io: std.Io) !void {
    const queries = [_][]const u8{ "bg-", "text-", "p-", "m-", "flex", "col-md-", "border-", "bg-bl" };
    const detected: css_frameworks.Detected = .{ .tailwind = true, .bootstrap = true };
    var samples: [5]i96 = undefined;
    var sink: usize = 0;
    for (&samples) |*s| {
        const t0 = nowNs(io);
        for (0..500) |i| {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            var out: std.ArrayList(@import("app/lsp/types.zig").Item) = .empty;
            try css_frameworks.complete(arena.allocator(), detected, queries[i % queries.len], 0, 0, &out);
            sink +%= out.items.len;
        }
        s.* = nowNs(io) - t0;
    }
    std.mem.doNotOptimizeAway(sink);
    printResult("css_framework_collect_500", medianMs(&samples), "500x css_frameworks.complete (TW+BS)");
    _ = tailwind;
    _ = bootstrap;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    std.debug.print("=== Sweep Zig Core Performance Benchmark ===\n", .{});
    try benchPieceTableAddLines(gpa, io);
    try benchPieceTableBatchEdits(gpa, io);
    try benchConvertLineEndings(gpa, io);
    try benchSearchEditedCi(gpa, io);
    try benchCursorBracketsAndNormalize(gpa, io);
    try benchSyntaxAdvanceState(gpa, io);
    try benchSyntaxUnclosedBraces(gpa, io);
    try benchWrapColdReflow(gpa, io);
    try benchLspCompletion4096(gpa, io);
    try benchProjectSearchScan(gpa, io);
    try benchCssFrameworks(gpa, io);
}

const std = @import("std");
const editor = @import("../../editor/document.zig");
const types = @import("types.zig");
const uri_mod = @import("uri.zig");

const Allocator = std.mem.Allocator;
const PieceTable = editor.PieceTable;
const Position = types.Position;
const Range = types.Range;
const SyncKind = types.SyncKind;
const Capabilities = types.Capabilities;

pub const ExplicitNull = struct {
    pub fn jsonStringify(_: ExplicitNull, out: *std.json.Stringify) !void {
        try out.write(null);
    }
};

pub const NullArray = struct {
    len: usize,

    pub fn jsonStringify(self: NullArray, out: *std.json.Stringify) !void {
        try out.beginArray();
        for (0..self.len) |_| try out.write(null);
        try out.endArray();
    }
};

pub const Raw = struct {
    bytes: []const u8,

    pub fn jsonStringify(self: Raw, out: *std.json.Stringify) !void {
        try out.beginWriteRaw();
        try out.writer.writeAll(self.bytes);
        out.endWriteRaw();
    }
};

pub const DocText = struct {
    table: *const PieceTable,

    pub fn jsonStringify(self: DocText, out: *std.json.Stringify) !void {
        if (self.table.totalBytes() > types.max_frame) return error.WriteFailed;
        try out.beginWriteRaw();
        try out.writer.writeByte('"');
        var border: [4]u8 = undefined;
        var border_len: usize = 0;
        var border_need: usize = 0;
        for (self.table.pieces.items) |piece| {
            var bytes = uri_mod.pieceBytes(self.table, piece);
            if (border_len != 0) {
                const count = @min(border_need - border_len, bytes.len);
                @memcpy(border[border_len..][0..count], bytes[0..count]);
                border_len += count;
                bytes = bytes[count..];
                if (border_len < border_need) continue;
                if (!std.unicode.utf8ValidateSlice(border[0..border_len])) return error.WriteFailed;
                try out.writer.writeAll(border[0..border_len]);
                border_len = 0;
            }
            if (bytes.len != 0 and bytes[bytes.len - 1] >= 0x80) {
                var start = bytes.len - 1;
                while (start > 0 and bytes.len - start < 4 and uri_mod.isContinuation(bytes[start])) start -= 1;
                const need = std.unicode.utf8ByteSequenceLength(bytes[start]) catch return error.WriteFailed;
                if (need > bytes.len - start) {
                    border_len = bytes.len - start;
                    border_need = need;
                    @memcpy(border[0..border_len], bytes[start..]);
                    bytes = bytes[0..start];
                }
            }
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.WriteFailed;
            while (bytes.len != 0) {
                const count = @min(bytes.len, 32 * 1024);
                try std.json.Stringify.encodeJsonStringChars(bytes[0..count], .{}, out.writer);
                if (out.writer.end > types.max_frame) return error.WriteFailed;
                bytes = bytes[count..];
            }
        }
        if (border_len != 0) return error.WriteFailed;
        try out.writer.writeByte('"');
        out.endWriteRaw();
    }
};

pub const Json = struct {
    scanner: std.json.Scanner,
    diagnostics: std.json.Diagnostics = .{},
    bytes: []const u8,
    tmp: Allocator,

    pub fn init(tmp: Allocator, bytes: []const u8) Json {
        return .{ .scanner = .initCompleteInput(tmp, bytes), .bytes = bytes, .tmp = tmp };
    }

    pub fn bind(self: *Json) void {
        self.scanner.enableDiagnostics(&self.diagnostics);
    }

    pub fn peek(self: *Json) !std.json.TokenType {
        return self.scanner.peekNextTokenType() catch |err| switch (err) {
            error.BufferUnderrun => unreachable,
            else => |e| return e,
        };
    }

    pub fn take(self: *Json, wanted: std.json.TokenType) !bool {
        if (try self.peek() != wanted) return false;
        _ = try self.scanner.next();
        return true;
    }

    pub fn key(self: *Json) !?[]const u8 {
        switch (try self.peek()) {
            .object_end => {
                _ = try self.scanner.next();
                return null;
            },
            .string => {},
            else => return error.InvalidJson,
        }
        const token = try self.scanner.nextAllocMax(self.tmp, .alloc_if_needed, 256);
        return switch (token) {
            .string, .allocated_string => |name| name,
            else => unreachable,
        };
    }

    pub fn value(self: *Json, keep: bool) ![]const u8 {
        switch (try self.peek()) {
            .object_end, .array_end, .end_of_document => return error.InvalidJson,
            else => {},
        }
        const start = self.diagnostics.getByteOffset();
        try self.scanner.skipValue();
        return if (keep) self.bytes[@intCast(start)..@intCast(self.diagnostics.getByteOffset())] else "";
    }
};

pub fn objectFields(tmp: Allocator, bytes: []const u8, comptime Fields: type) !Fields {
    var json = Json.init(tmp, bytes);
    json.bind();
    defer json.scanner.deinit();
    var result: Fields = .{};
    if (!try json.take(.object_begin)) return error.InvalidJson;
    while (try json.key()) |k| {
        var found = false;
        inline for (@typeInfo(Fields).@"struct".field_names) |name| {
            if (std.mem.eql(u8, k, name)) {
                @field(result, name) = try json.value(true);
                found = true;
            }
        }
        if (!found) _ = try json.value(false);
    }
    return result;
}

pub fn arraySize(tmp: Allocator, raw: []const u8, limit: usize) !usize {
    var json = Json.init(tmp, raw);
    json.bind();
    defer json.scanner.deinit();
    if (!try json.take(.array_begin)) return error.InvalidJson;
    var len: usize = 0;
    while (!try json.take(.array_end)) {
        if (len == limit) return error.ValueTooLong;
        _ = try json.value(false);
        len += 1;
    }
    return len;
}

pub const Envelope = struct {
    id: ?[]const u8 = null,
    method: ?[]const u8 = null,
    result: ?[]const u8 = null,
    failure: ?[]const u8 = null,
    params: ?[]const u8 = null,
};

pub fn readEnvelope(tmp: Allocator, bytes: []const u8) !Envelope {
    var json = Json.init(tmp, bytes);
    json.bind();
    defer json.scanner.deinit();
    if (!try json.take(.object_begin)) return error.InvalidJson;
    var result: Envelope = .{};
    var skip_params = false;
    while (try json.key()) |k| {
        if (std.mem.eql(u8, k, "id")) {
            switch (try json.peek()) {
                .string, .number => result.id = try json.value(true),
                else => _ = try json.value(false),
            }
        } else if (std.mem.eql(u8, k, "method")) {
            result.method = jsonString(tmp, try json.value(true), 256);
            if (result.method) |method| {
                if (std.mem.eql(u8, method, "window/logMessage") or
                    std.mem.eql(u8, method, "$/progress") or
                    std.mem.eql(u8, method, "telemetry/event")) return .{};
                if (std.mem.eql(u8, method, "textDocument/publishDiagnostics") and bytes.len > 512 * 1024) {
                    skip_params = true;
                }
            }
        } else if (std.mem.eql(u8, k, "result")) {
            result.result = try json.value(true);
        } else if (std.mem.eql(u8, k, "error")) {
            result.failure = try json.value(true);
        } else if (std.mem.eql(u8, k, "params")) {
            result.params = try json.value(!skip_params);
        } else {
            _ = try json.value(false);
        }
    }
    if (skip_params) return .{};
    return result;
}

pub fn jsonString(tmp: Allocator, raw: []const u8, limit: usize) ?[]const u8 {
    if (raw.len < 2 or raw.len > limit * 6 + 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
    const body = raw[1 .. raw.len - 1];
    if (std.mem.indexOfScalar(u8, body, '\\') == null) return if (body.len <= limit) body else null;
    var scanner = std.json.Scanner.initCompleteInput(tmp, raw);
    defer scanner.deinit();
    return switch (scanner.nextAllocMax(tmp, .alloc_if_needed, limit) catch return null) {
        .string, .allocated_string => |text| if (text.len <= limit) text else null,
        else => null,
    };
}

pub fn jsonUInt(raw: []const u8) ?usize {
    if (raw.len == 0 or raw.len > 20) return null;
    for (raw) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    return std.fmt.parseInt(usize, raw, 10) catch null;
}

pub fn optionalString(tmp: Allocator, raw: ?[]const u8, limit: usize) ?[]const u8 {
    return if (raw) |value| jsonString(tmp, value, limit) else null;
}

pub fn optionalUInt(raw: ?[]const u8) ?usize {
    return if (raw) |value| jsonUInt(value) else null;
}

pub fn isTrue(raw: ?[]const u8) bool {
    return if (raw) |value| std.mem.eql(u8, value, "true") else false;
}

fn syncKind(raw: ?[]const u8) SyncKind {
    return switch (optionalUInt(raw) orelse 0) {
        1 => .full,
        2 => .incremental,
        else => .none,
    };
}

fn parseTriggerList(gpa: Allocator, tmp: Allocator, raw: []const u8, list: *std.ArrayList([]u8)) !void {
    var json = Json.init(tmp, raw);
    json.bind();
    defer json.scanner.deinit();
    if (!try json.take(.array_begin)) return;
    while (!try json.take(.array_end)) {
        const trigger = jsonString(tmp, try json.value(true), 8) orelse continue;
        if (trigger.len == 0 or list.items.len >= 32) continue;
        const owned = try gpa.dupe(u8, trigger);
        errdefer gpa.free(owned);
        try list.append(gpa, owned);
    }
}

fn providerEnabled(raw: ?[]const u8) bool {
    const v = raw orelse return false;
    return v.len > 0 and (std.mem.eql(u8, v, "true") or v[0] == '{');
}

pub fn parseCapabilities(gpa: Allocator, tmp: Allocator, result: []const u8) !Capabilities {
    const outer = try objectFields(tmp, result, struct { capabilities: ?[]const u8 = null });
    const fields = try objectFields(tmp, outer.capabilities orelse return error.InvalidCapabilities, struct {
        positionEncoding: ?[]const u8 = null,
        textDocumentSync: ?[]const u8 = null,
        completionProvider: ?[]const u8 = null,
        signatureHelpProvider: ?[]const u8 = null,
        hoverProvider: ?[]const u8 = null,
        definitionProvider: ?[]const u8 = null,
    });
    if (fields.positionEncoding != null) {
        const encoding = optionalString(tmp, fields.positionEncoding, 16) orelse return error.InvalidCapabilities;
        if (!std.mem.eql(u8, encoding, "utf-16")) return error.UnsupportedPositionEncoding;
    }
    var caps: Capabilities = .{};
    errdefer caps.deinit(gpa);
    if (fields.textDocumentSync) |raw| {
        if (raw[0] == '{') {
            const sync = try objectFields(tmp, raw, struct {
                openClose: ?[]const u8 = null,
                change: ?[]const u8 = null,
                save: ?[]const u8 = null,
            });
            caps.open_close = isTrue(sync.openClose);
            caps.sync = syncKind(sync.change);
            if (sync.save) |save| {
                if (save[0] == '{') {
                    const options = try objectFields(tmp, save, struct { includeText: ?[]const u8 = null });
                    caps.save = true;
                    caps.include_text = isTrue(options.includeText);
                } else {
                    caps.save = isTrue(save);
                }
            }
        } else {
            caps.sync = syncKind(raw);
            caps.open_close = caps.sync != .none;
        }
    }
    if (fields.completionProvider) |raw| {
        if (raw[0] == '{') {
            caps.completion = true;
            const completion = try objectFields(tmp, raw, struct {
                triggerCharacters: ?[]const u8 = null,
                resolveProvider: ?[]const u8 = null,
            });
            caps.completion_resolve = isTrue(completion.resolveProvider);
            if (completion.triggerCharacters) |triggers| {
                try parseTriggerList(gpa, tmp, triggers, &caps.triggers);
            }
        }
    }
    if (fields.signatureHelpProvider) |raw| {
        if (raw[0] == '{') {
            caps.signature_help = true;
            const sh = try objectFields(tmp, raw, struct {
                triggerCharacters: ?[]const u8 = null,
                retriggerCharacters: ?[]const u8 = null,
            });
            if (sh.triggerCharacters) |triggers| {
                try parseTriggerList(gpa, tmp, triggers, &caps.sig_triggers);
            }
            if (sh.retriggerCharacters) |retriggers| {
                try parseTriggerList(gpa, tmp, retriggers, &caps.sig_retriggers);
            }
        }
    }
    caps.hover = providerEnabled(fields.hoverProvider);
    caps.definition = providerEnabled(fields.definitionProvider);
    return caps;
}

pub fn parsePosition(tmp: Allocator, bytes: []const u8) !?Position {
    if (bytes[0] != '{') return null;
    const fields = try objectFields(tmp, bytes, struct { line: ?[]const u8 = null, character: ?[]const u8 = null });
    return .{
        .line = optionalUInt(fields.line) orelse return null,
        .character = optionalUInt(fields.character) orelse return null,
    };
}

pub fn parseRange(tmp: Allocator, raw: []const u8) !?Range {
    if (raw[0] != '{') return null;
    const fields = try objectFields(tmp, raw, struct { start: ?[]const u8 = null, end: ?[]const u8 = null });
    const start = try parsePosition(tmp, fields.start orelse return null) orelse return null;
    const end = try parsePosition(tmp, fields.end orelse return null) orelse return null;
    if (start.line > end.line or (start.line == end.line and start.character > end.character)) return null;
    return .{ .start = start, .end = end };
}

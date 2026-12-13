const std = @import("std");
const formatter = @import("formatter.zig");
const workspace_trust = @import("workspace_trust.zig");
const c = @import("../windows/platform.zig").c;

pub const After = enum { none, close_tab, quit };

pub const Job = struct {
    // The worker only reads these fields. The window thread owns the list and
    // save intent, and only reads the result after joining the worker.
    doc_id: u32,
    revision: u64,
    path: []u8,
    tool_folder: []const u8,
    tool_path: []const u8,
    revoked: std.atomic.Value(bool) = .init(false),
    input: []u8,
    target: *anyopaque,
    thread: std.Thread = undefined,
    next: ?*Job,
    after: After,
    save_requested: bool,
    repeat_revision: ?u64 = null,
    discarded: bool = false,
    output: ?[*]u8 = null,
    output_len: usize = 0,
    result: Result = .skipped,

    pub const Result = enum {
        skipped,
        unchanged,
        formatted,
        failed,
        timed_out,
        too_large,
        invalid_output,

        pub fn issue(self: Result) ?[]const u8 {
            return switch (self) {
                .unchanged, .formatted => null,
                .skipped => "No compatible formatter was found for this document.",
                .failed => "Formatter failed.",
                .timed_out => "Formatter timed out.",
                .too_large => "Formatter output was too large.",
                .invalid_output => "Formatter returned invalid text.",
            };
        }

        pub fn warning(self: Result) ?[]const u8 {
            return switch (self) {
                .skipped, .unchanged, .formatted => null,
                .failed => "Formatter failed; saved without formatting.",
                .timed_out => "Formatter timed out; saved without formatting.",
                .too_large => "Formatter output was too large; saved without formatting.",
                .invalid_output => "Formatter returned invalid text; saved without formatting.",
            };
        }
    };

    pub fn start(self: *Job) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    pub fn destroy(self: *Job, gpa: std.mem.Allocator) void {
        c.sweep_free_buffer(self.output);
        gpa.free(self.input);
        gpa.free(self.path);
        gpa.free(self.tool_folder);
        gpa.free(self.tool_path);
        gpa.destroy(self);
    }

    pub fn formattedBytes(self: *const Job) []const u8 {
        return if (self.output) |output| output[0..self.output_len] else "";
    }

    fn run(self: *Job) void {
        self.result = self.format() catch .failed;
        c.sweep_window_post_formatter_done(self.target, self);
    }

    fn authorizeLaunch(context: ?*anyopaque) callconv(.c) bool {
        const self: *Job = @ptrCast(@alignCast(context.?));
        return workspace_trust.matchesFile(self.tool_path, self.path) and !self.revoked.load(.acquire);
    }

    fn format(self: *Job) !Result {
        if (self.revoked.load(.acquire) or !isText(self.input)) return .skipped;
        var io: std.Io.Threaded = .init_single_threaded;
        defer io.deinit();
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        const command = try formatter.resolve(gpa, io.io(), self.tool_path, self.tool_folder) orelse return .skipped;
        var args: std.ArrayList([*c]const u8) = .empty;
        try args.ensureTotalCapacity(gpa, command.argv.len);
        for (command.argv) |arg| args.appendAssumeCapacity(arg.ptr);
        const status = c.sweep_formatter_run(args.items.ptr, args.items.len, command.cwd.ptr, self.input.ptr, self.input.len, @ptrCast(&self.output), &self.output_len, authorizeLaunch, self);
        switch (status) {
            0 => {},
            2 => return .timed_out,
            3 => return .too_large,
            else => return .failed,
        }
        const bytes = self.formattedBytes();
        // Identical output is already validated. Keep the full comparison off the UI thread.
        if (std.mem.eql(u8, self.input, bytes)) return .unchanged;
        if (!isText(bytes) or (bytes.len == 0 and std.mem.trim(u8, self.input, " \t\r\n").len != 0)) {
            return .invalid_output;
        }
        return .formatted;
    }
};

fn isText(bytes: []const u8) bool {
    return std.mem.findScalar(u8, bytes, 0) == null and std.unicode.utf8ValidateSlice(bytes);
}

const QuickSelect = @This();

const std = @import("std");
const oni = @import("oniguruma");
const terminal = @import("terminal/main.zig");
const input = @import("input.zig");
const Allocator = std.mem.Allocator;

const alphabet = "asdfghjklqwertyuiopzxcvbnm";
const octet = "(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[0-9]{1,2})";
const pattern =
    \\(?x)(?i:https?|ftp|file|ssh)://[^\s\x00<>"']+
    \\|(?<![\w.~+@/-])[\w.~+@-]*/[\w.~+@%/-]+(?::[0-9]+){0,2}
    \\|\b\h{8}-(?:\h{4}-){3}\h{12}\b
    \\|(?<![\w.~+@/-])[\w~-][\w.~+@-]*\.\w+(?::[0-9]+){1,2}
    \\|\b(?:\h{7,40}|\h{64})\b
++ "|\\b(?:" ++ octet ++ "\\.){3}" ++ octet ++ "\\b";

const Match = struct {
    text: [:0]const u8,
    label_start: usize,
    end: usize,
};

frame: terminal.RenderState = .empty,
matches: std.ArrayList(Match) = .empty,
prefix: ?usize = null,
paste: bool = false,
dirty: bool = true,

pub fn destroy(self: *QuickSelect, alloc: Allocator) void {
    self.deinit(alloc);
    alloc.destroy(self);
}

fn deinit(self: *QuickSelect, alloc: Allocator) void {
    self.frame.deinit(alloc);
    for (self.matches.items) |m| alloc.free(m.text);
    self.matches.deinit(alloc);
}

pub fn prepare(self: *QuickSelect, alloc: Allocator) !void {
    self.frame.endUpdate();
    const rows = self.frame.row_data.slice();
    const cells = rows.items(.cells)[self.frame.viewportStart()..][0..self.frame.rows];
    var buffer: std.Io.Writer.Allocating = .init(alloc);
    defer buffer.deinit();
    var map: terminal.RenderState.StringMap = .empty;
    defer map.deinit(alloc);
    try self.frame.string(&buffer.writer, .{ .alloc = alloc, .map = &map });

    // Wide characters have an extra empty cell. Remove it without
    // collapsing real gaps between tokens or losing cell coordinates.
    const bytes = buffer.written();
    var len: usize = 0;
    for (bytes, map.items) |byte, pt| {
        if (byte == 0) switch (cells[pt.y].items(.raw)[pt.x].wide) {
            .spacer_head, .spacer_tail => continue,
            else => {},
        };
        bytes[len] = byte;
        map.items[len] = pt;
        len += 1;
    }

    var regex = try oni.Regex.init(pattern, .{}, oni.Encoding.utf8, oni.Syntax.default, null);
    defer regex.deinit();
    var offset: usize = 0;
    while (offset < len and self.matches.items.len < alphabet.len * alphabet.len) {
        var region = regex.search(bytes[offset..len], .{}) catch |err| switch (err) {
            error.Mismatch => break,
            else => return err,
        };
        defer region.deinit();
        const start = offset + @as(usize, @intCast(region.starts()[0]));
        offset += @intCast(region.ends()[0]);
        const text = std.mem.trimEnd(u8, bytes[start..offset], ".,;:!?)]}");
        if (text.len == 0) continue;
        const first = map.items[start];
        const last = map.items[start + text.len - 1];
        try self.matches.ensureUnusedCapacity(alloc, 1);
        self.matches.appendAssumeCapacity(.{
            .text = try alloc.dupeSentinel(u8, text, 0),
            .label_start = @as(usize, first.y) * self.frame.cols + first.x,
            .end = @as(usize, last.y) * self.frame.cols + last.x + 1,
        });
    }

    // Prefer blank cells to the left, falling back to overlaying the match.
    for (self.matches.items) |*m| {
        const row = cells[m.label_start / self.frame.cols].items(.raw);
        const x = m.label_start % self.frame.cols;
        const width: usize = if (self.twoLetters()) 2 else 1;
        for (0..@min(x, width)) |i| {
            const cell = row[x - i - 1];
            if (!cell.isBlank() and cell.codepoint() != ' ') break;
            m.label_start -= 1;
        }
    }
    self.paint();
}

fn twoLetters(self: *const QuickSelect) bool {
    return self.matches.items.len > alphabet.len;
}

fn paint(self: *QuickSelect) void {
    const rows = self.frame.row_data.slice();
    const cells = rows.items(.cells)[self.frame.viewportStart()..];
    @memset(rows.items(.selection), null);
    self.frame.cursor.viewport = null;
    self.frame.dirty = .full;
    self.dirty = true;
    for (self.matches.items, 0..) |m, i| {
        const label = [2]u8{ alphabet[i / alphabet.len], alphabet[i % alphabet.len] };
        const letters = if (self.twoLetters()) label[0..2] else label[1..2];
        const active = self.prefix == null or self.prefix == i / alphabet.len;
        for (m.label_start..m.end) |pos| {
            const row = cells[pos / self.frame.cols].slice();
            const x = pos % self.frame.cols;
            const cell = &row.items(.raw)[x];
            const style = &row.items(.style)[x];
            if (pos - m.label_start < letters.len) {
                cell.* = .init(letters[pos - m.label_start]);
                // Distinct synthetic IDs split shaping runs at label boundaries.
                cell.style_id = std.math.maxInt(@TypeOf(cell.style_id));
                style.* = .{
                    .fg_color = .rgb(.{ .r = 25, .g = 25, .b = 25 }),
                    .bg_color = if (active) .rgb(.{ .r = 255, .g = 210, .b = 75 }) else .palette(8),
                    .flags = .{ .bold = true },
                };
            } else {
                if (cell.wide == .spacer_tail and pos == m.label_start + letters.len) cell.* = .init(' ');
                if (cell.style_id == 0) {
                    cell.style_id = std.math.maxInt(@TypeOf(cell.style_id)) - 1;
                    style.* = .{};
                }
                style.flags.underline = if (active) .single else .none;
            }
        }
    }
}

pub const Result = union(enum) {
    pending,
    cancel,
    selected: struct { text: [:0]const u8, paste: bool },
};

pub fn key(self: *QuickSelect, event: input.KeyEvent) Result {
    if (event.action != .press or event.key.modifier()) return .pending;
    switch (event.key) {
        .escape => return .cancel,
        .backspace => {
            self.prefix = null;
            self.paste = false;
            self.paint();
            return .pending;
        },
        else => {},
    }
    if (event.mods.ctrl or event.mods.alt or event.mods.super or event.composing) return .pending;
    const cp = if (event.utf8.len == 1) event.utf8[0] else event.unshifted_codepoint;
    if (cp > 127) return .pending;
    const ch = std.ascii.toLower(@intCast(cp));
    const index = std.mem.indexOfScalar(u8, alphabet, ch) orelse return .pending;
    const paste = event.mods.shift or std.ascii.isUpper(@intCast(cp));
    if (self.twoLetters() and self.prefix == null) {
        if (index * alphabet.len >= self.matches.items.len) return .pending;
        self.prefix = index;
        self.paste = paste;
        self.paint();
        return .pending;
    }
    const base = (self.prefix orelse 0) * alphabet.len;
    if (base + index >= self.matches.items.len) return .pending;
    return .{ .selected = .{ .text = self.matches.items[base + index].text, .paste = paste or self.paste } };
}

test "QuickSelect snapshots wrapped text, wide characters and independent matches" {
    const t = std.testing;
    var term: terminal.Terminal = try .init(t.io, t.allocator, .{ .cols = 18, .rows = 12 });
    defer term.deinit(t.allocator);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("a3f81bc src/目录/main.zig:42:3\r\n" ++
        "(https://example.org/a?q=1) 127.0.0.1\r\n" ++
        "00112233-4455-6677-8899-aabbccddeeff\r\n" ++
        "256.0.0.1 deadbe /tmp/foo ~/bar ./test ../docs/file");
    var qs: QuickSelect = .{};
    defer qs.deinit(t.allocator);
    try qs.frame.beginUpdate(t.allocator, &term);
    try qs.prepare(t.allocator);
    stream.nextSlice("\x1b[2Jnew output");

    const expected = [_][]const u8{
        "a3f81bc",
        "src/目录/main.zig:42:3",
        "https://example.org/a?q=1",
        "127.0.0.1",
        "00112233-4455-6677-8899-aabbccddeeff",
        "/tmp/foo",
        "~/bar",
        "./test",
        "../docs/file",
    };
    try t.expectEqual(expected.len, qs.matches.items.len);
    for (expected, qs.matches.items) |want, match| try t.expectEqualStrings(want, match.text);
    try t.expectEqual('a', qs.frame.row_data.items(.cells)[0].items(.raw)[0].codepoint());
    try t.expectEqual(7, qs.matches.items[1].label_start);
    try t.expectEqualStrings(expected[1], qs.key(.{ .utf8 = "s" }).selected.text);
    try t.expect(!qs.key(.{ .utf8 = "s" }).selected.paste);
    try t.expect(qs.key(.{ .utf8 = "S" }).selected.paste);
    try t.expect(qs.key(.{ .key = .escape }) == .cancel);
    try t.expect(qs.key(.{ .utf8 = "s", .action = .release }) == .pending);
}

test "QuickSelect filters two-letter labels and handles backspace" {
    const t = std.testing;
    var term: terminal.Terminal = try .init(t.io, t.allocator, .{ .cols = 80, .rows = 5 });
    defer term.deinit(t.allocator);
    var stream = term.vtStream();
    defer stream.deinit();
    for (0..26) |_| stream.nextSlice("abcdef0 ");
    stream.nextSlice("main.zig:123");
    var qs: QuickSelect = .{};
    defer qs.deinit(t.allocator);
    try qs.frame.beginUpdate(t.allocator, &term);
    try qs.prepare(t.allocator);
    try t.expectEqual(27, qs.matches.items.len);
    try t.expect(qs.key(.{ .utf8 = "A" }) == .pending);
    try t.expect(qs.key(.{ .key = .backspace }) == .pending);
    try t.expect(qs.key(.{ .utf8 = "s" }) == .pending);
    const result = qs.key(.{ .utf8 = "a" }).selected;
    try t.expectEqualStrings("main.zig:123", result.text);
    try t.expect(!result.paste);
}

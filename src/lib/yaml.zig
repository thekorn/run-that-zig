//! A YAML reader for ecosystem files. It returns the same std.json.Value tree
//! as the JSON loader and resolves plain scalars like js-yaml's default
//! schema, which pm2 uses: null, booleans, integers and floats.
//!
//! Supported: block mappings and sequences (including `- key: value` items),
//! flow collections (also across lines), plain, single- and double-quoted
//! scalars, `|` and `>` block scalars with chomping, comments, and one
//! document with optional `---`. Anchors, aliases, tags and multi-line
//! quoted strings are rejected with an error.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Diag = struct {
    line: usize = 0,
    buf: [256]u8 = undefined,
    msg: []const u8 = "",
};

pub const Error = error{ Invalid, OutOfMemory };

const Line = struct {
    num: usize,
    indent: usize,
    raw: []const u8,
    /// raw[indent..], or the rest of a `- ` item being parsed in place.
    text: []const u8,
};

const Parser = struct {
    a: Allocator,
    lines: []Line,
    i: usize = 0,
    diag: *Diag,

    fn fail(p: *Parser, num: usize, comptime fmt: []const u8, args: anytype) Error {
        p.diag.line = num;
        p.diag.msg = std.mem.print(&p.diag.buf, fmt, args) catch p.diag.buf[0..];
        return error.Invalid;
    }

    /// Skips blank and comment-only lines; returns the next content line.
    fn peek(p: *Parser) ?*Line {
        while (p.i < p.lines.len) : (p.i += 1) {
            const l = &p.lines[p.i];
            const t = std.mem.trim(u8, l.text, " ");
            if (t.len > 0 and t[0] != '#') return l;
        }
        return null;
    }

    fn parseBlock(p: *Parser, indent: usize) Error!Value {
        const l = p.peek() orelse return .null;
        if (isSeqItem(l.text)) return p.parseSeq(indent);
        if (try p.keyEnd(l)) |_| return p.parseMap(indent);
        // A lone scalar or flow collection as a whole node.
        p.i += 1;
        return p.parseValueText(l, std.mem.trim(u8, l.text, " "), if (indent == 0) 0 else indent - 1);
    }

    fn parseSeq(p: *Parser, indent: usize) Error!Value {
        var arr: std.json.Array = .init(p.a);
        while (p.peek()) |l| {
            if (l.indent != indent or !isSeqItem(l.text)) break;
            var off: usize = 1;
            while (off < l.text.len and l.text[off] == ' ') off += 1;
            const rest = l.text[off..];
            if (rest.len == 0 or rest[0] == '#') {
                p.i += 1;
                try arr.append(try p.parseChild(indent, false));
            } else if (isSeqItem(rest) or try p.keyEnd(&Line{ .num = l.num, .indent = 0, .raw = rest, .text = rest }) != null) {
                // `- - x` or `- key: v`: the rest is a node starting at its column.
                l.indent += off;
                l.text = rest;
                try arr.append(try p.parseBlock(l.indent));
            } else {
                p.i += 1;
                try arr.append(try p.parseValueText(l, rest, indent));
            }
        }
        return .{ .array = arr };
    }

    fn parseMap(p: *Parser, indent: usize) Error!Value {
        var obj: std.json.ObjectMap = .empty;
        while (p.peek()) |l| {
            if (l.indent != indent or isSeqItem(l.text)) break;
            const end = try p.keyEnd(l) orelse return p.fail(l.num, "expected \"key: value\"", .{});
            const key = try p.parseKey(l, l.text[0..end]);
            const rest = std.mem.trim(u8, l.text[end + 1 ..], " ");
            p.i += 1;
            const val = if (rest.len == 0 or rest[0] == '#')
                try p.parseChild(indent, true)
            else
                try p.parseValueText(l, rest, indent);
            const gop = try obj.getOrPut(p.a, key);
            if (gop.found_existing) return p.fail(l.num, "duplicated mapping key \"{s}\"", .{key});
            gop.value_ptr.* = val;
        }
        if (p.peek()) |l| if (l.indent > indent) return p.fail(l.num, "bad indentation", .{});
        return .{ .object = obj };
    }

    /// The node under a key or `-` with nothing after it: a more indented
    /// block, a sequence at the key's indent (allowed in mappings), or null.
    fn parseChild(p: *Parser, indent: usize, seq_same_indent: bool) Error!Value {
        const l = p.peek() orelse return .null;
        if (l.indent > indent) return p.parseBlock(l.indent);
        if (seq_same_indent and l.indent == indent and isSeqItem(l.text)) return p.parseSeq(indent);
        return .null;
    }

    fn parseKey(p: *Parser, l: *const Line, raw: []const u8) Error![]const u8 {
        const t = std.mem.trim(u8, raw, " ");
        if (t.len > 0 and (t[0] == '"' or t[0] == '\'')) {
            var f: Flow = .{ .p = p, .s = t, .num = l.num };
            const s = try f.quoted();
            if (f.pos != t.len) return p.fail(l.num, "unexpected text after quoted key", .{});
            return s;
        }
        if (t.len > 0 and (t[0] == '&' or t[0] == '*' or t[0] == '!' or t[0] == '?'))
            return p.fail(l.num, "anchors, aliases, tags and complex keys are not supported", .{});
        return t;
    }

    /// Index of the ':' that ends a mapping key on this line, if any.
    fn keyEnd(p: *Parser, l: *const Line) Error!?usize {
        const t = l.text;
        if (t.len == 0) return null;
        var i: usize = 0;
        if (t[0] == '"' or t[0] == '\'') {
            var f: Flow = .{ .p = p, .s = t, .num = l.num };
            _ = f.quoted() catch |e| switch (e) {
                // An unterminated quote is reported when the value is parsed.
                error.Invalid => return null,
                else => return e,
            };
            i = f.pos;
            while (i < t.len and t[i] == ' ') i += 1;
            return if (i < t.len and t[i] == ':' and (i + 1 == t.len or t[i + 1] == ' ')) i else null;
        }
        if (t[0] == '[' or t[0] == '{') return null;
        while (i < t.len) : (i += 1) {
            if (t[i] == '#' and i > 0 and t[i - 1] == ' ') return null;
            if (t[i] == ':' and (i + 1 == t.len or t[i + 1] == ' ' or t[i + 1] == '\t')) return i;
        }
        return null;
    }

    /// A value written after `key:` or `- `. `parent` is the indent of the
    /// key or item, which continuation lines must exceed.
    fn parseValueText(p: *Parser, l: *const Line, rest: []const u8, parent: usize) Error!Value {
        switch (rest[0]) {
            '|', '>' => return p.blockScalar(l, rest, parent),
            '&', '*', '!' => return p.fail(l.num, "anchors, aliases and tags are not supported", .{}),
            '[', '{' => {
                var text = rest;
                while (!try flowClosed(p, l.num, text)) {
                    const next = p.peek() orelse return p.fail(l.num, "unterminated flow collection", .{});
                    text = try p.a.print("{s} {s}", .{ text, stripComment(next.text) });
                    p.i += 1;
                }
                return p.inlineValue(l.num, text);
            },
            '"', '\'' => return p.inlineValue(l.num, rest),
            else => {
                // A plain scalar may continue on more indented lines.
                var text: []const u8 = std.mem.trim(u8, stripComment(rest), " ");
                while (p.i < p.lines.len) {
                    const n = &p.lines[p.i];
                    const t = std.mem.trim(u8, n.text, " ");
                    if (t.len == 0 or t[0] == '#' or n.indent <= parent) break;
                    // A key or item here is misplaced, not part of the scalar.
                    if (isSeqItem(t) or try p.keyEnd(n) != null) break;
                    text = try p.a.print("{s} {s}", .{ text, std.mem.trim(u8, stripComment(t), " ") });
                    p.i += 1;
                }
                return resolvePlain(p.a, text);
            },
        }
    }

    fn inlineValue(p: *Parser, num: usize, text: []const u8) Error!Value {
        var f: Flow = .{ .p = p, .s = text, .num = num };
        const v = try f.value();
        f.ws();
        if (f.pos < text.len and text[f.pos] != '#') return p.fail(num, "unexpected text after value: {s}", .{text[f.pos..]});
        return v;
    }

    fn blockScalar(p: *Parser, l: *const Line, header: []const u8, parent: usize) Error!Value {
        const folded = header[0] == '>';
        var chomp: enum { clip, strip, keep } = .clip;
        var explicit: ?usize = null;
        for (std.mem.trim(u8, stripComment(header[1..]), " ")) |ch| switch (ch) {
            '-' => chomp = .strip,
            '+' => chomp = .keep,
            '1'...'9' => explicit = parent + (ch - '0'),
            else => return p.fail(l.num, "invalid block scalar header {s}", .{header}),
        };
        // Content lines: blank, or indented more than the parent.
        var content: std.ArrayList([]const u8) = .empty;
        var indent: ?usize = explicit;
        while (p.i < p.lines.len) : (p.i += 1) {
            const n = p.lines[p.i];
            const blank = std.mem.trim(u8, n.raw, " ").len == 0;
            if (!blank) {
                if (n.indent <= parent) break;
                if (indent == null) indent = n.indent;
                if (n.indent < indent.?) break;
            }
            try content.append(p.a, n.raw);
        }
        const ind = indent orelse parent + 1;
        var trailing: usize = 0;
        while (content.items.len > 0 and std.mem.trim(u8, content.items[content.items.len - 1], " ").len == 0) {
            _ = content.pop();
            trailing += 1;
        }
        // Blank lines at the end belong to the block but not to the next node.
        var out: std.ArrayList(u8) = .empty;
        var pending: usize = 0;
        var first = true;
        var prev_more = false;
        for (content.items) |raw| {
            const line = if (raw.len > ind) raw[ind..] else "";
            if (std.mem.trim(u8, line, " ").len == 0) {
                if (!folded and !first) try out.append(p.a, '\n');
                if (folded or first) pending += 1;
                continue;
            }
            const more = line[0] == ' ' or line[0] == '\t';
            if (folded) {
                if (!first) {
                    if (pending == 0)
                        try out.append(p.a, if (more or prev_more) '\n' else ' ')
                    else
                        try out.appendNTimes(p.a, '\n', pending + @intFromBool(more or prev_more));
                } else try out.appendNTimes(p.a, '\n', pending);
            } else if (first) {
                try out.appendNTimes(p.a, '\n', pending);
            } else try out.append(p.a, '\n');
            try out.appendSlice(p.a, line);
            pending = 0;
            first = false;
            prev_more = more;
        }
        switch (chomp) {
            .strip => {},
            .clip => if (out.items.len > 0) try out.append(p.a, '\n'),
            .keep => if (out.items.len > 0 or trailing > 0) try out.appendNTimes(p.a, '\n', trailing + @intFromBool(out.items.len > 0)),
        }
        return .{ .string = out.items };
    }
};

/// Parses `[...]` and `{...}`, quoted and plain scalars inside one string.
const Flow = struct {
    p: *Parser,
    s: []const u8,
    num: usize,
    pos: usize = 0,

    fn ws(f: *Flow) void {
        while (f.pos < f.s.len and (f.s[f.pos] == ' ' or f.s[f.pos] == '\t')) f.pos += 1;
    }

    fn value(f: *Flow) Error!Value {
        f.ws();
        if (f.pos >= f.s.len) return .null;
        switch (f.s[f.pos]) {
            '[' => {
                f.pos += 1;
                var arr: std.json.Array = .init(f.p.a);
                while (true) {
                    f.ws();
                    if (f.pos >= f.s.len) return f.p.fail(f.num, "unterminated flow sequence", .{});
                    if (f.s[f.pos] == ']') break;
                    try arr.append(try f.value());
                    f.ws();
                    if (f.pos < f.s.len and f.s[f.pos] == ',') {
                        f.pos += 1;
                    } else if (f.pos >= f.s.len or f.s[f.pos] != ']') {
                        return f.p.fail(f.num, "expected ',' or ']' in flow sequence", .{});
                    }
                }
                f.pos += 1;
                return .{ .array = arr };
            },
            '{' => {
                f.pos += 1;
                var obj: std.json.ObjectMap = .empty;
                while (true) {
                    f.ws();
                    if (f.pos >= f.s.len) return f.p.fail(f.num, "unterminated flow mapping", .{});
                    if (f.s[f.pos] == '}') break;
                    const key: []const u8 = if (f.s[f.pos] == '"' or f.s[f.pos] == '\'') try f.quoted() else f.plain(true);
                    f.ws();
                    var val: Value = .null;
                    if (f.pos < f.s.len and f.s[f.pos] == ':') {
                        f.pos += 1;
                        val = try f.value();
                        f.ws();
                    }
                    const gop = try obj.getOrPut(f.p.a, key);
                    if (gop.found_existing) return f.p.fail(f.num, "duplicated mapping key \"{s}\"", .{key});
                    gop.value_ptr.* = val;
                    if (f.pos < f.s.len and f.s[f.pos] == ',') {
                        f.pos += 1;
                    } else if (f.pos >= f.s.len or f.s[f.pos] != '}') {
                        return f.p.fail(f.num, "expected ',' or '}}' in flow mapping", .{});
                    }
                }
                f.pos += 1;
                return .{ .object = obj };
            },
            '"', '\'' => return .{ .string = try f.quoted() },
            '&', '*', '!' => return f.p.fail(f.num, "anchors, aliases and tags are not supported", .{}),
            else => return resolvePlain(f.p.a, f.plain(false)),
        }
    }

    /// A plain scalar in flow context: ends at , [ ] { } or ": ".
    fn plain(f: *Flow, is_key: bool) []const u8 {
        const start = f.pos;
        while (f.pos < f.s.len) : (f.pos += 1) {
            const ch = f.s[f.pos];
            if (ch == ',' or ch == '[' or ch == ']' or ch == '{' or ch == '}') break;
            if (ch == '#' and f.pos > start and f.s[f.pos - 1] == ' ') break;
            if (ch == ':') {
                const next = if (f.pos + 1 < f.s.len) f.s[f.pos + 1] else ' ';
                if (next == ' ' or next == ',' or next == '}' or next == ']' or is_key) break;
            }
        }
        return std.mem.trim(u8, f.s[start..f.pos], " \t");
    }

    fn quoted(f: *Flow) Error![]const u8 {
        const q = f.s[f.pos];
        f.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        while (f.pos < f.s.len) {
            const ch = f.s[f.pos];
            f.pos += 1;
            if (ch == q) {
                if (q == '\'' and f.pos < f.s.len and f.s[f.pos] == '\'') {
                    f.pos += 1;
                    try out.append(f.p.a, '\'');
                    continue;
                }
                return out.items;
            }
            if (ch == '\\' and q == '"') {
                if (f.pos >= f.s.len) break;
                const e = f.s[f.pos];
                f.pos += 1;
                switch (e) {
                    'n' => try out.append(f.p.a, '\n'),
                    't' => try out.append(f.p.a, '\t'),
                    'r' => try out.append(f.p.a, '\r'),
                    '0' => try out.append(f.p.a, 0),
                    'e' => try out.append(f.p.a, 0x1b),
                    '"', '\\', '/', ' ' => try out.append(f.p.a, e),
                    'x', 'u', 'U' => {
                        const n: usize = switch (e) {
                            'x' => 2,
                            'u' => 4,
                            else => 8,
                        };
                        if (f.pos + n > f.s.len) return f.p.fail(f.num, "bad escape \\{c}", .{e});
                        const cp = std.fmt.parseInt(u21, f.s[f.pos .. f.pos + n], 16) catch
                            return f.p.fail(f.num, "bad escape \\{c}{s}", .{ e, f.s[f.pos .. f.pos + n] });
                        f.pos += n;
                        var buf: [4]u8 = undefined;
                        const len = std.unicode.utf8Encode(cp, &buf) catch return f.p.fail(f.num, "bad code point in escape", .{});
                        try out.appendSlice(f.p.a, buf[0..len]);
                    },
                    else => return f.p.fail(f.num, "unknown escape \\{c}", .{e}),
                }
                continue;
            }
            try out.append(f.p.a, ch);
        }
        return f.p.fail(f.num, "unterminated quoted string (multi-line quoted strings are not supported)", .{});
    }
};

fn isSeqItem(t: []const u8) bool {
    return t.len > 0 and t[0] == '-' and (t.len == 1 or t[1] == ' ');
}

/// Drops a trailing ` # comment` that is outside quotes.
fn stripComment(t: []const u8) []const u8 {
    var q: u8 = 0;
    for (t, 0..) |ch, i| {
        if (q != 0) {
            if (ch == q) q = 0;
        } else if (ch == '"' or ch == '\'') {
            q = ch;
        } else if (ch == '#' and (i == 0 or t[i - 1] == ' ' or t[i - 1] == '\t')) {
            return t[0..i];
        }
    }
    return t;
}

/// True once every `[` and `{` outside quotes is closed.
fn flowClosed(p: *Parser, num: usize, t: []const u8) Error!bool {
    var depth: usize = 0;
    var q: u8 = 0;
    for (t) |ch| {
        if (q != 0) {
            if (ch == q) q = 0;
            continue;
        }
        switch (ch) {
            '"', '\'' => q = ch,
            '[', '{' => depth += 1,
            ']', '}' => {
                if (depth == 0) return p.fail(num, "unbalanced '{c}'", .{ch});
                depth -= 1;
            },
            else => {},
        }
    }
    return depth == 0 and q == 0;
}

/// js-yaml's default schema for plain scalars.
fn resolvePlain(a: Allocator, s: []const u8) Error!Value {
    const eq = std.mem.eql;
    for ([_][]const u8{ "", "~", "null", "Null", "NULL" }) |n| if (eq(u8, s, n)) return .null;
    for ([_][]const u8{ "true", "True", "TRUE" }) |n| if (eq(u8, s, n)) return .{ .bool = true };
    for ([_][]const u8{ "false", "False", "FALSE" }) |n| if (eq(u8, s, n)) return .{ .bool = false };
    if (isInt(s)) {
        const base: u8 = if (std.mem.startsWith(u8, s, "0x")) 16 else if (std.mem.startsWith(u8, s, "0o")) 8 else 10;
        const digits = if (base == 10) s else s[2..];
        if (std.fmt.parseInt(i64, digits, base)) |n| return .{ .integer = n } else |_| return .{ .number_string = try a.dupe(u8, s) };
    }
    if (isFloat(s)) return .{ .float = std.fmt.parseFloat(f64, s) catch return .{ .string = s } };
    const t = if (s.len > 0 and (s[0] == '+' or s[0] == '-')) s[1..] else s;
    for ([_][]const u8{ ".inf", ".Inf", ".INF" }) |n| if (eq(u8, t, n)) return .{ .float = if (s[0] == '-') -std.math.inf(f64) else std.math.inf(f64) };
    for ([_][]const u8{ ".nan", ".NaN", ".NAN" }) |n| if (eq(u8, s, n)) return .{ .float = std.math.nan(f64) };
    return .{ .string = s };
}

fn isInt(s: []const u8) bool {
    if (s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'o')) {
        for (s[2..]) |ch| if (!(if (s[1] == 'x') std.ascii.isHex(ch) else ch >= '0' and ch <= '7')) return false;
        return true;
    }
    const d = if (s.len > 0 and (s[0] == '+' or s[0] == '-')) s[1..] else s;
    if (d.len == 0) return false;
    for (d) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn isFloat(s: []const u8) bool {
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    var digits: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    }
    if (digits == 0) return false;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const exp_start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == exp_start) return false;
    }
    return i == s.len;
}

pub fn parse(a: Allocator, text: []const u8, diag: *Diag) Error!Value {
    var lines: std.ArrayList(Line) = .empty;
    var started = false;
    var has_content = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    var num: usize = 0;
    while (it.next()) |raw0| {
        num += 1;
        const raw = std.mem.trimEnd(u8, raw0, "\r");
        var indent: usize = 0;
        while (indent < raw.len and raw[indent] == ' ') indent += 1;
        if (indent < raw.len and raw[indent] == '\t' and std.mem.trim(u8, raw, " \t").len > 0 and raw[indent..].len > 0 and std.mem.trim(u8, raw, " \t")[0] != '#') {
            diag.line = num;
            diag.msg = "tabs are not allowed for indentation";
            return error.Invalid;
        }
        if (indent == 0 and (std.mem.eql(u8, std.mem.trimEnd(u8, stripComment(raw), " "), "---") or std.mem.startsWith(u8, raw, "--- "))) {
            if (started or has_content) {
                diag.line = num;
                diag.msg = "multiple YAML documents are not supported";
                return error.Invalid;
            }
            started = true;
            const rest = std.mem.trim(u8, raw[3..], " ");
            if (rest.len > 0 and rest[0] != '#') try lines.append(a, .{ .num = num, .indent = 4, .raw = raw, .text = rest });
            continue;
        }
        if (indent == 0 and std.mem.eql(u8, raw, "...")) break;
        if (!started and !has_content and raw.len > 0 and raw[0] == '%') continue;
        const t = std.mem.trim(u8, raw, " \t");
        if (t.len > 0 and t[0] != '#') has_content = true;
        try lines.append(a, .{ .num = num, .indent = indent, .raw = raw, .text = raw[indent..] });
    }
    var p: Parser = .{ .a = a, .lines = lines.items, .diag = diag };
    const first = p.peek() orelse return .null;
    const root = try p.parseBlock(first.indent);
    if (p.peek()) |l| return p.fail(l.num, "bad indentation", .{});
    return root;
}

fn expectYaml(yaml: []const u8, json: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diag = .{};
    const got = parse(a, yaml, &diag) catch |e| {
        std.debug.print("line {d}: {s}\n", .{ diag.line, diag.msg });
        return e;
    };
    const want = try std.json.parseFromSliceLeaky(Value, a, json, .{});
    try std.testing.expectEqualStrings(
        try std.json.Stringify.valueAlloc(a, want, .{}),
        try std.json.Stringify.valueAlloc(a, got, .{}),
    );
}

fn expectYamlError(yaml: []const u8, line: usize, msg_part: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diag: Diag = .{};
    try std.testing.expectError(error.Invalid, parse(arena.allocator(), yaml, &diag));
    try std.testing.expectEqual(line, diag.line);
    try std.testing.expect(std.mem.find(u8, diag.msg, msg_part) != null);
}

test "pm2 ecosystem file" {
    try expectYaml(
        \\# ecosystem.yml
        \\---
        \\apps:
        \\  - name: web   # the API
        \\    script: ./server.js
        \\    args: ["--port", 8080, -v]
        \\    instances: 1
        \\    autorestart: false
        \\    max_memory_restart: 300M
        \\    env:
        \\      NODE_ENV: development
        \\      URL: http://localhost:3000/a#b
        \\      EMPTY:
        \\    env_production: {NODE_ENV: production, "PORT": 80}
        \\  - name: 'worker''s'
        \\    script: "python3 \"w.py\"\tx\u00e9"
        \\    watch:
        \\    - src
        \\    - lib
        \\    ignore_watch: [
        \\      node_modules,   # deps
        \\      "*.log",
        \\    ]
        \\    min_uptime: 1.5e3
        \\    restart_delay: 0x10
        \\    kill_timeout: ~
    ,
        \\{"apps":[
        \\ {"name":"web","script":"./server.js","args":["--port",8080,"-v"],"instances":1,
        \\  "autorestart":false,"max_memory_restart":"300M",
        \\  "env":{"NODE_ENV":"development","URL":"http://localhost:3000/a#b","EMPTY":null},
        \\  "env_production":{"NODE_ENV":"production","PORT":80}},
        \\ {"name":"worker's","script":"python3 \"w.py\"\tx\u00e9","watch":["src","lib"],
        \\  "ignore_watch":["node_modules","*.log"],"min_uptime":1500.0,"restart_delay":16,"kill_timeout":null}
        \\]}
    );
}

test "block scalars and nesting" {
    try expectYaml(
        \\script: |
        \\  echo one
        \\    indented # not a comment
        \\
        \\  echo two
        \\folded: >-
        \\  a long
        \\  line
        \\
        \\  next
        \\keep: |+
        \\  x
        \\
        \\nested:
        \\  - - 1
        \\    - 2
        \\  - k: v
        \\    k2:
        \\      - deep
        \\  -
        \\    lone: item
        \\plain: a plain
        \\  scalar continued
        \\str: "yes"
        \\yes: no
        \\neg: -12
    ,
        \\{"script":"echo one\n  indented # not a comment\n\necho two\n","folded":"a long line\nnext",
        \\ "keep":"x\n\n","nested":[[1,2],{"k":"v","k2":["deep"]},{"lone":"item"}],
        \\ "plain":"a plain scalar continued","str":"yes","yes":"no","neg":-12}
    );
    try expectYaml("[a, {b: 1}]", "[\"a\",{\"b\":1}]");
    try expectYaml("- x\n- y\n", "[\"x\",\"y\"]");
    try expectYaml("# only a comment\n", "null");
}

test "errors carry line numbers" {
    try expectYamlError("apps:\n  - name: a\n    name: b\n", 3, "duplicated mapping key");
    try expectYamlError("a: 1\n   b: 2\n", 2, "bad indentation");
    try expectYamlError("a: &x 1\n", 1, "anchors");
    try expectYamlError("a:\n\tb: 1\n", 2, "tabs");
    try expectYamlError("a: [1, 2\n", 1, "unterminated flow");
    try expectYamlError("a: \"open\n  close\"\n", 1, "unterminated quoted");
    try expectYamlError("a: 1\n---\nb: 2\n", 2, "multiple YAML documents");
    try expectYamlError("just text\nkey: v\n", 2, "bad indentation");
}

test "quoted keys, block scalar headers and scalar types as js-yaml reads them" {
    // Expected values from js-yaml 4, except where noted.
    try expectYaml("\"quoted: key\": 1\n'single': 2\nlast: 0o17\n", "{\"quoted: key\":1,\"single\":2,\"last\":15}");
    try expectYaml("a: |2\n    two extra\n  base\nb: >+\n  kept\n\n\nc: x\n", "{\"a\":\"  two extra\\nbase\\n\",\"b\":\"kept\\n\\n\\n\",\"c\":\"x\"}");
    try expectYaml("exp: 1e\nhex: 0xZZ\ndot: .5\n", "{\"exp\":\"1e\",\"hex\":\"0xZZ\",\"dot\":0.5}");
    try expectYaml("a: {b: 1, c}\nd: [1 2]\ns: [a, b\n  , c]\n", "{\"a\":{\"b\":1,\"c\":null},\"d\":[\"1 2\"],\"s\":[\"a\",\"b\",\"c\"]}");
    try expectYaml("a: \"\\u00e9\\x41\\\\\"\n", "{\"a\":\"éA\\\\\"}");
    try expectYaml("%YAML 1.2\n--- {a: 1}\n...\n", "{\"a\":1}");

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diag: Diag = .{};
    const v = try parse(arena.allocator(), "big: 99999999999999999999\ninf: -.inf\nnan: .NaN\n", &diag);
    // js-yaml makes the big integer a float; rtz keeps its digits for the JSON tree.
    try std.testing.expectEqualStrings("99999999999999999999", v.object.get("big").?.number_string);
    try std.testing.expect(std.math.isNegativeInf(v.object.get("inf").?.float));
    try std.testing.expect(std.math.isNan(v.object.get("nan").?.float));
}

test "flow and block scalar errors carry line numbers" {
    try expectYamlError("a: 1\nb: {c: 1 d: 2}\n", 2, "expected ',' or '}' in flow mapping");
    try expectYamlError("a: |x\n  t\n", 1, "invalid block scalar header");
    try expectYamlError("a: \"x\" y\n", 1, "unexpected text after value");
    try expectYamlError("a: [*x]\n", 1, "anchors, aliases and tags");
    try expectYamlError("a: [1, 2]]\n", 1, "unbalanced");
}

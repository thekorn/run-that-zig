//! A small JavaScript-style regular expression matcher for pm2's `/pattern/`
//! log targets. It answers `regex.test(s)` only: literals, `.`, `^`, `$`,
//! `\b`, `\B`, classes (`[a-z]`, `[^...]`, `\d \w \s` and their negations),
//! groups, `|`, and greedy or lazy `* + ? {n} {n,} {n,m}`. Bytes are matched
//! one by one. The pattern compiles to a small program run by a memoized
//! backtracking search, so matching takes time linear in program × input.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Set = std.bit_set.Static(256);

pub const Error = error{ Invalid, OutOfMemory };

const Inst = union(enum) {
    char: u8,
    any,
    class: Set,
    split: [2]usize,
    jmp: usize,
    bol,
    eol,
    word_b,
    not_word_b,
    match,
};

const Node = union(enum) {
    inst: Inst,
    concat: []const *const Node,
    alt: []const *const Node,
    repeat: struct { node: *const Node, min: u32, max: ?u32, greedy: bool },
};

pub const Regex = struct {
    prog: []const Inst,

    pub fn compile(a: Allocator, pattern: []const u8) Error!Regex {
        var p: Parser = .{ .a = a, .s = pattern };
        const root = try p.alternation();
        if (p.i != pattern.len) return error.Invalid;
        var prog: std.ArrayList(Inst) = .empty;
        try emit(a, &prog, root);
        try prog.append(a, .match);
        return .{ .prog = prog.items };
    }

    /// JavaScript's RegExp.prototype.test: a match anywhere in `s`.
    pub fn matches(re: Regex, a: Allocator, s: []const u8) bool {
        // A (pc, pos) pair that failed once fails again: there are no
        // captures or backreferences, so the memo is shared by every start.
        const seen = a.alloc(bool, re.prog.len * (s.len + 1)) catch return false;
        defer a.free(seen);
        @memset(seen, false);
        for (0..s.len + 1) |start| if (re.run(seen, s, 0, start)) return true;
        return false;
    }

    fn run(re: Regex, seen: []bool, s: []const u8, pc0: usize, pos0: usize) bool {
        var pc = pc0;
        var pos = pos0;
        while (true) {
            const key = pc * (s.len + 1) + pos;
            if (seen[key]) return false;
            seen[key] = true;
            switch (re.prog[pc]) {
                .match => return true,
                .char => |ch| {
                    if (pos >= s.len or s[pos] != ch) return false;
                    pos += 1;
                    pc += 1;
                },
                .any => {
                    if (pos >= s.len or s[pos] == '\n' or s[pos] == '\r') return false;
                    pos += 1;
                    pc += 1;
                },
                .class => |set| {
                    if (pos >= s.len or !set.isSet(s[pos])) return false;
                    pos += 1;
                    pc += 1;
                },
                .jmp => |t| pc = t,
                .split => |t| {
                    if (re.run(seen, s, t[0], pos)) return true;
                    pc = t[1];
                },
                .bol => {
                    if (pos != 0) return false;
                    pc += 1;
                },
                .eol => {
                    if (pos != s.len) return false;
                    pc += 1;
                },
                .word_b, .not_word_b => {
                    const before = pos > 0 and isWord(s[pos - 1]);
                    const after = pos < s.len and isWord(s[pos]);
                    if ((before != after) != (re.prog[pc] == .word_b)) return false;
                    pc += 1;
                },
            }
        }
    }
};

fn isWord(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// Programs larger than this are refused, so `a{1000}{1000}` cannot blow up.
const max_prog = 20_000;

fn emit(a: Allocator, prog: *std.ArrayList(Inst), n: *const Node) Error!void {
    if (prog.items.len > max_prog) return error.Invalid;
    switch (n.*) {
        .inst => |i| try prog.append(a, i),
        .concat => |list| for (list) |m| try emit(a, prog, m),
        .alt => |list| {
            var jumps: std.ArrayList(usize) = .empty;
            for (list, 0..) |m, k| {
                if (k + 1 < list.len) {
                    const split = prog.items.len;
                    try prog.append(a, .{ .split = .{ split + 1, 0 } });
                    try emit(a, prog, m);
                    try jumps.append(a, prog.items.len);
                    try prog.append(a, .{ .jmp = 0 });
                    prog.items[split].split[1] = prog.items.len;
                } else try emit(a, prog, m);
            }
            for (jumps.items) |j| prog.items[j] = .{ .jmp = prog.items.len };
        },
        .repeat => |r| {
            for (0..r.min) |_| try emit(a, prog, r.node);
            if (r.max) |max| {
                // Each optional copy jumps to the end when skipped.
                var splits: std.ArrayList(usize) = .empty;
                for (r.min..max) |_| {
                    try splits.append(a, prog.items.len);
                    try prog.append(a, .{ .split = .{ 0, 0 } });
                    try emit(a, prog, r.node);
                    if (prog.items.len > max_prog) return error.Invalid;
                }
                const end = prog.items.len;
                for (splits.items) |sp| prog.items[sp].split = if (r.greedy) .{ sp + 1, end } else .{ end, sp + 1 };
            } else {
                const loop = prog.items.len;
                try prog.append(a, .{ .split = .{ 0, 0 } });
                try emit(a, prog, r.node);
                try prog.append(a, .{ .jmp = loop });
                const end = prog.items.len;
                prog.items[loop].split = if (r.greedy) .{ loop + 1, end } else .{ end, loop + 1 };
            }
        },
    }
}

const Parser = struct {
    a: Allocator,
    s: []const u8,
    i: usize = 0,

    fn peek(p: *Parser) ?u8 {
        return if (p.i < p.s.len) p.s[p.i] else null;
    }

    fn node(p: *Parser, n: Node) Error!*const Node {
        const ptr = try p.a.create(Node);
        ptr.* = n;
        return ptr;
    }

    fn alternation(p: *Parser) Error!*const Node {
        var alts: std.ArrayList(*const Node) = .empty;
        try alts.append(p.a, try p.sequence());
        while (p.peek() == '|') {
            p.i += 1;
            try alts.append(p.a, try p.sequence());
        }
        return if (alts.items.len == 1) alts.items[0] else p.node(.{ .alt = alts.items });
    }

    fn sequence(p: *Parser) Error!*const Node {
        var items: std.ArrayList(*const Node) = .empty;
        while (p.peek()) |ch| {
            if (ch == '|' or ch == ')') break;
            var item = try p.atom();
            while (try p.quantifier()) |q| {
                if (item.* == .inst and (item.inst == .bol or item.inst == .eol)) return error.Invalid;
                item = try p.node(.{ .repeat = .{ .node = item, .min = q.min, .max = q.max, .greedy = q.greedy } });
            }
            try items.append(p.a, item);
        }
        return p.node(.{ .concat = items.items });
    }

    const Quant = struct { min: u32, max: ?u32, greedy: bool };

    fn quantifier(p: *Parser) Error!?Quant {
        const ch = p.peek() orelse return null;
        var q: Quant = switch (ch) {
            '*' => .{ .min = 0, .max = null, .greedy = true },
            '+' => .{ .min = 1, .max = null, .greedy = true },
            '?' => .{ .min = 0, .max = 1, .greedy = true },
            '{' => (try p.braces()) orelse return null,
            else => return null,
        };
        if (ch != '{') p.i += 1;
        if (p.peek() == '?') {
            q.greedy = false;
            p.i += 1;
        }
        if (q.max) |m| if (m < q.min) return error.Invalid;
        return q;
    }

    /// `{n}`, `{n,}` or `{n,m}`; anything else is a literal `{`, as in JS.
    fn braces(p: *Parser) Error!?Quant {
        const close = std.mem.findScalarPos(u8, p.s, p.i, '}') orelse return null;
        const body = p.s[p.i + 1 .. close];
        const comma = std.mem.findScalar(u8, body, ',');
        const lo = std.fmt.parseInt(u32, if (comma) |c| body[0..c] else body, 10) catch return null;
        var hi: ?u32 = lo;
        if (comma) |c| hi = if (c + 1 == body.len) null else std.fmt.parseInt(u32, body[c + 1 ..], 10) catch return null;
        if (lo > 1000 or (hi != null and hi.? > 1000)) return error.Invalid;
        p.i = close + 1;
        return .{ .min = lo, .max = hi, .greedy = true };
    }

    fn atom(p: *Parser) Error!*const Node {
        const ch = p.s[p.i];
        p.i += 1;
        return switch (ch) {
            '.' => p.node(.{ .inst = .any }),
            '^' => p.node(.{ .inst = .bol }),
            '$' => p.node(.{ .inst = .eol }),
            '*', '+', '?' => error.Invalid,
            '(' => blk: {
                if (std.mem.startsWith(u8, p.s[p.i..], "?:")) p.i += 2 else if (p.peek() == '?') return error.Invalid;
                const inner = try p.alternation();
                if (p.peek() != ')') return error.Invalid;
                p.i += 1;
                break :blk inner;
            },
            '[' => p.node(.{ .inst = .{ .class = try p.class() } }),
            '\\' => p.escape(),
            else => p.node(.{ .inst = .{ .char = ch } }),
        };
    }

    fn escape(p: *Parser) Error!*const Node {
        const ch = p.peek() orelse return error.Invalid;
        p.i += 1;
        if (ch == 'b') return p.node(.{ .inst = .word_b });
        if (ch == 'B') return p.node(.{ .inst = .not_word_b });
        if (shorthand(ch)) |set| return p.node(.{ .inst = .{ .class = set } });
        return p.node(.{ .inst = .{ .char = try p.escapedChar(ch) } });
    }

    fn escapedChar(p: *Parser, ch: u8) Error!u8 {
        return switch (ch) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'f' => 0x0c,
            'v' => 0x0b,
            '0' => 0,
            'x' => blk: {
                if (p.i + 2 > p.s.len) return error.Invalid;
                const v = std.fmt.parseInt(u8, p.s[p.i .. p.i + 2], 16) catch return error.Invalid;
                p.i += 2;
                break :blk v;
            },
            else => ch,
        };
    }

    fn class(p: *Parser) Error!Set {
        var set: Set = .empty;
        const negated = p.peek() == '^';
        if (negated) p.i += 1;
        var first = true;
        while (true) {
            const ch = p.peek() orelse return error.Invalid;
            p.i += 1;
            if (ch == ']' and !first) break;
            first = false;
            var lo = ch;
            if (ch == '\\') {
                const e = p.peek() orelse return error.Invalid;
                p.i += 1;
                if (shorthand(e)) |sh| {
                    set.setUnion(sh);
                    continue;
                }
                lo = if (e == 'b') 0x08 else try p.escapedChar(e);
            }
            if (p.peek() == '-' and p.i + 1 < p.s.len and p.s[p.i + 1] != ']') {
                p.i += 1;
                var hi = p.s[p.i];
                p.i += 1;
                if (hi == '\\') {
                    const e = p.peek() orelse return error.Invalid;
                    p.i += 1;
                    if (shorthand(e) != null) return error.Invalid;
                    hi = try p.escapedChar(e);
                }
                if (hi < lo) return error.Invalid;
                set.setRangeValue(.{ .start = lo, .end = @as(usize, hi) + 1 }, true);
            } else set.set(lo);
        }
        if (negated) set.toggleAll();
        return set;
    }
};

fn shorthand(ch: u8) ?Set {
    var set: Set = .empty;
    switch (std.ascii.toLower(ch)) {
        'd' => set.setRangeValue(.{ .start = '0', .end = '9' + 1 }, true),
        'w' => for (0..256) |b| {
            if (isWord(@intCast(b))) set.set(b);
        },
        's' => for (" \t\n\r\x0b\x0c") |b| set.set(b),
        else => return null,
    }
    if (std.ascii.isUpper(ch)) set.toggleAll();
    return set;
}

/// pm2's Log.parseRegexId: `/pattern/` as a regex, anything else null.
pub fn fromTarget(a: Allocator, id: []const u8) ?Regex {
    if (id.len < 3 or id[0] != '/' or id[id.len - 1] != '/') return null;
    return Regex.compile(a, id[1 .. id.len - 1]) catch null;
}

test "regex matches like JavaScript's test()" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "api", "my-api-1", true },
        .{ "^api", "my-api", false },
        .{ "^api-\\d+$", "api-12", true },
        .{ "^api-\\d+$", "api-12x", false },
        .{ "web|worker", "worker-2", true },
        .{ "^(web|db)-[a-c]$", "db-b", true },
        .{ "^(web|db)-[a-c]$", "db-d", false },
        .{ "^[^0-9]+$", "abc", true },
        .{ "^[^0-9]+$", "ab1", false },
        .{ "^a{2,3}$", "aaa", true },
        .{ "^a{2,3}$", "aaaa", false },
        .{ "^a{2}$", "aa", true },
        .{ "x{,2}", "x{,2}", true },
        .{ "^(a*)*b$", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaac", false },
        .{ "\\bapi\\b", "the api server", true },
        .{ "\\bapi\\b", "rapid", false },
        .{ "a.c", "abc", true },
        .{ "a\\.c", "abc", false },
        .{ "^$", "", true },
        .{ "^\\w+\\s\\S$", "ab c", true },
        .{ "[a\\-z]", "-", true },
        .{ "a+?b", "aab", true },
    };
    for (cases) |cs| {
        const re = try Regex.compile(a, cs[0]);
        std.testing.expectEqual(cs[2], re.matches(a, cs[1])) catch |e| {
            std.debug.print("/{s}/.test(\"{s}\")\n", .{ cs[0], cs[1] });
            return e;
        };
    }
    for ([_][]const u8{ "(", "a)", "[a", "*a", "a{3,2}", "(?=x)", "[z-a]", "a{2000}", "\\", "[\\" }) |bad|
        try std.testing.expectError(error.Invalid, Regex.compile(a, bad));
    try std.testing.expect(fromTarget(a, "/^ap/") != null);
    try std.testing.expect(fromTarget(a, "api") == null and fromTarget(a, "//") == null and fromTarget(a, "/(/") == null);
}

test "escapes, classes and quantifiers agree with JavaScript" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Expected results from node's RegExp.prototype.test.
    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "^\\x41\\x2d$", "A-", true },
        .{ "^[\\d\\s]+$", "1 2", true },
        .{ "^[\\d\\s]+$", "1a", false },
        .{ "^[\\x30-\\x39]$", "5", true },
        .{ "^[\\t-\\r]$", "\n", true },
        .{ "^[\\b]$", "\x08", true },
        .{ "^[^\\w]$", "_", false },
        .{ "^(?:ab)+$", "abab", true },
        .{ "^(?:ab)+$", "aba", false },
        .{ "^a{2,}?$", "aaaa", true },
        .{ "^a{2,}$", "a", false },
        .{ "^\\W\\D$", "-x", true },
        .{ "\\Bpi", "api", true },
        .{ "\\Bap", "api", false },
        .{ "^a??b$", "b", true },
        .{ "^.$", "\n", false },
        .{ "^\\n\\t\\0$", "\n\t\x00", true },
        .{ "^\\/x\\]$", "/x]", true },
        .{ "^[a-]$", "-", true },
        .{ "^ab|cd$", "abx", true },
        .{ "^(ab|cd)$", "abx", false },
        .{ "a{1,2}{", "aa{", true },
        .{ "^[\\d-z]+$", "1-z", true },
    };
    for (cases) |cs| {
        const re = try Regex.compile(a, cs[0]);
        std.testing.expectEqual(cs[2], re.matches(a, cs[1])) catch |e| {
            std.debug.print("/{s}/.test(\"{s}\")\n", .{ cs[0], cs[1] });
            return e;
        };
    }
}

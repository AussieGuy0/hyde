//! A small backtracking regex engine with Ruby (Onigmo) syntax, enough to
//! run Rouge's lexer rules unchanged: classes (with POSIX brackets and
//! \p{..}), groups, lookaround, atomic groups, lazy and possessive
//! quantifiers, anchors, and the i/m/x flags, inline or scoped.
//!
//! Matching is always anchored at a given position, as Rouge's
//! StringScanner#skip is. Unicode properties are approximated: any
//! non-ASCII code point outside the common punctuation and symbol blocks
//! counts as a letter.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Flags = packed struct {
    i: bool = false,
    m: bool = false,
    x: bool = false,
};

const ClassItem = union(enum) {
    range: struct { lo: u21, hi: u21 },
    prop: Prop,
    not_prop: Prop,
    sub: *Class,
};

const Class = struct {
    negated: bool = false,
    items: []ClassItem,
    /// Further classes the result must also be in (`&&`).
    intersect: ?*Class = null,
};

const Prop = enum { space, word, digit, hex, alpha, alnum, upper, lower, letter, letter_upper, letter_lower, letter_title, letter_mod, mark, number_letter, number_digit, connector, format, any, punct, print, graph, cntrl, xdigit, blank };

const Inst = union(enum) {
    char: struct { c: u21, i: bool },
    any: bool, // dot; true = matches newline
    class: struct { cls: *Class, i: bool },
    split: struct { x: usize, y: usize }, // prefer x
    jmp: usize,
    save: usize,
    bol,
    eol,
    start, // \A
    end, // \z
    end_nl, // \Z
    word_b,
    not_word_b,
    look: struct { prog: []Inst, ahead: bool, negate: bool, min: usize, max: ?usize },
    atomic: []Inst,
    mark: usize,
    check: usize,
    backref: struct { n: usize, i: bool },
    match,
};

pub const Regex = struct {
    prog: []Inst,
    ngroups: usize,
    nregs: usize,
};

pub const Error = error{ InvalidRegex, OutOfMemory };

// ---------------------------------------------------------------- parser

const Node = union(enum) {
    char: struct { c: u21, i: bool },
    any: bool,
    class: struct { cls: *Class, i: bool },
    seq: []Node,
    alt: []Node,
    group: struct { n: ?usize, body: *Node },
    repeat: struct { body: *Node, min: usize, max: ?usize, lazy: bool, possessive: bool },
    assert: std.meta.Tag(Inst),
    look: struct { body: *Node, ahead: bool, negate: bool },
    atomic: *Node,
    backref: struct { n: usize, i: bool },
};

const Parser = struct {
    a: Allocator,
    src: []const u8,
    pos: usize = 0,
    ngroups: usize = 0,
    nregs: usize = 0,

    fn peek(p: *Parser) ?u8 {
        return if (p.pos < p.src.len) p.src[p.pos] else null;
    }

    fn skipX(p: *Parser, f: Flags) void {
        if (!f.x) return;
        while (p.pos < p.src.len) {
            const c = p.src[p.pos];
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0b' or c == '\x0c') {
                p.pos += 1;
            } else if (c == '#') {
                while (p.pos < p.src.len and p.src[p.pos] != '\n') p.pos += 1;
            } else break;
        }
    }

    fn alt(p: *Parser, f_in: Flags) Error!Node {
        var f = f_in;
        var branches = std.ArrayList(Node).empty;
        while (true) {
            var items = std.ArrayList(Node).empty;
            while (true) {
                p.skipX(f);
                const c = p.peek() orelse break;
                if (c == '|' or c == ')') break;
                // Inline flags `(?i)` apply to the rest of the group.
                if (c == '(' and p.pos + 2 < p.src.len and p.src[p.pos + 1] == '?') {
                    if (p.inlineFlags(f)) |nf| {
                        f = nf;
                        continue;
                    }
                }
                var a_node = try p.atom(f);
                a_node = try p.quant(a_node, f);
                try items.append(p.a, a_node);
            }
            try branches.append(p.a, .{ .seq = items.items });
            if (p.peek() == @as(u8, '|')) {
                p.pos += 1;
                continue;
            }
            break;
        }
        if (branches.items.len == 1) return branches.items[0];
        return .{ .alt = branches.items };
    }

    /// `(?imx-imx)` with no body: returns the new flags and consumes it.
    fn inlineFlags(p: *Parser, f: Flags) ?Flags {
        var i = p.pos + 2;
        var nf = f;
        var on = true;
        while (i < p.src.len) : (i += 1) {
            switch (p.src[i]) {
                'i' => nf.i = on,
                'm' => nf.m = on,
                'x' => nf.x = on,
                '-' => on = false,
                ')' => {
                    if (i == p.pos + 2) return null;
                    p.pos = i + 1;
                    return nf;
                },
                else => return null,
            }
        }
        return null;
    }

    fn box(p: *Parser, n: Node) !*Node {
        const b = try p.a.create(Node);
        b.* = n;
        return b;
    }

    fn atom(p: *Parser, f: Flags) Error!Node {
        const c = p.src[p.pos];
        p.pos += 1;
        switch (c) {
            '.' => return .{ .any = f.m },
            '^' => return .{ .assert = .bol },
            '$' => return .{ .assert = .eol },
            '[' => return .{ .class = .{ .cls = try p.class(f), .i = f.i } },
            '\\' => return p.escape(f),
            '(' => return p.group(f),
            else => {
                p.pos -= 1;
                const cp = p.utf8();
                return .{ .char = .{ .c = cp, .i = f.i } };
            },
        }
    }

    fn utf8(p: *Parser) u21 {
        const len = std.unicode.utf8ByteSequenceLength(p.src[p.pos]) catch 1;
        const end = @min(p.pos + len, p.src.len);
        const cp = std.unicode.utf8Decode(p.src[p.pos..end]) catch p.src[p.pos];
        p.pos = end;
        return cp;
    }

    fn group(p: *Parser, f: Flags) Error!Node {
        if (p.peek() == @as(u8, '?')) {
            p.pos += 1;
            const k = p.peek() orelse return error.InvalidRegex;
            switch (k) {
                ':' => {
                    p.pos += 1;
                    return p.groupBody(f, null);
                },
                '=', '!' => {
                    p.pos += 1;
                    const body = try p.groupInner(f);
                    return .{ .look = .{ .body = body, .ahead = true, .negate = k == '!' } };
                },
                '>' => {
                    p.pos += 1;
                    return .{ .atomic = try p.groupInner(f) };
                },
                '<' => {
                    p.pos += 1;
                    const k2 = p.peek() orelse return error.InvalidRegex;
                    if (k2 == '=' or k2 == '!') {
                        p.pos += 1;
                        const body = try p.groupInner(f);
                        return .{ .look = .{ .body = body, .ahead = false, .negate = k2 == '!' } };
                    }
                    // Named group: numbered like any other here.
                    while (p.pos < p.src.len and p.src[p.pos] != '>') p.pos += 1;
                    p.pos += 1;
                    p.ngroups += 1;
                    return p.groupBody(f, p.ngroups);
                },
                '#' => {
                    while (p.pos < p.src.len and p.src[p.pos] != ')') p.pos += 1;
                    p.pos += 1;
                    return .{ .seq = &.{} };
                },
                else => {
                    // (?imx-imx:...)
                    var nf = f;
                    var on = true;
                    while (p.pos < p.src.len) : (p.pos += 1) {
                        switch (p.src[p.pos]) {
                            'i' => nf.i = on,
                            'm' => nf.m = on,
                            'x' => nf.x = on,
                            '-' => on = false,
                            ':' => {
                                p.pos += 1;
                                return p.groupBody(nf, null);
                            },
                            else => return error.InvalidRegex,
                        }
                    }
                    return error.InvalidRegex;
                },
            }
        }
        p.ngroups += 1;
        return p.groupBody(f, p.ngroups);
    }

    fn groupInner(p: *Parser, f: Flags) Error!*Node {
        const body = try p.alt(f);
        if (p.peek() != @as(u8, ')')) return error.InvalidRegex;
        p.pos += 1;
        return p.box(body);
    }

    fn groupBody(p: *Parser, f: Flags, n: ?usize) Error!Node {
        const body = try p.groupInner(f);
        return .{ .group = .{ .n = n, .body = body } };
    }

    fn quant(p: *Parser, atom_in: Node, f: Flags) Error!Node {
        var atom_node = atom_in;
        while (true) {
            p.skipX(f);
            const c = p.peek() orelse return atom_node;
            var min: usize = 0;
            var max: ?usize = null;
            switch (c) {
                '*' => p.pos += 1,
                '+' => {
                    p.pos += 1;
                    min = 1;
                },
                '?' => {
                    p.pos += 1;
                    max = 1;
                },
                '{' => {
                    const save = p.pos;
                    p.pos += 1;
                    const lo = p.number();
                    if (p.peek() == @as(u8, ',')) {
                        p.pos += 1;
                        max = p.number();
                    } else max = lo;
                    if (p.peek() != @as(u8, '}') or (lo == null and max == null)) {
                        // Not a quantifier: a literal brace.
                        p.pos = save;
                        return atom_node;
                    }
                    p.pos += 1;
                    min = lo orelse 0;
                },
                else => return atom_node,
            }
            var lazy = false;
            var possessive = false;
            if (p.peek() == @as(u8, '?')) {
                p.pos += 1;
                lazy = true;
            } else if (p.peek() == @as(u8, '+') and c != '{') {
                p.pos += 1;
                possessive = true;
            }
            const boxed = try p.box(atom_node);
            atom_node = .{ .repeat = .{ .body = boxed, .min = min, .max = max, .lazy = lazy, .possessive = possessive } };
        }
    }

    fn number(p: *Parser) ?usize {
        const start = p.pos;
        while (p.pos < p.src.len and std.ascii.isDigit(p.src[p.pos])) p.pos += 1;
        if (p.pos == start) return null;
        return std.fmt.parseInt(usize, p.src[start..p.pos], 10) catch null;
    }

    fn hex(p: *Parser, max_len: usize) u21 {
        var v: u21 = 0;
        var n: usize = 0;
        while (n < max_len and p.pos < p.src.len and std.ascii.isHex(p.src[p.pos])) : (n += 1) {
            v = v * 16 + @as(u21, @intCast(std.fmt.charToDigit(p.src[p.pos], 16) catch 0));
            p.pos += 1;
        }
        return v;
    }

    /// An escape after `\`, outside a class.
    fn escape(p: *Parser, f: Flags) Error!Node {
        const c = p.peek() orelse return error.InvalidRegex;
        switch (c) {
            'A' => {
                p.pos += 1;
                return .{ .assert = .start };
            },
            'z' => {
                p.pos += 1;
                return .{ .assert = .end };
            },
            'Z' => {
                p.pos += 1;
                return .{ .assert = .end_nl };
            },
            'b' => {
                p.pos += 1;
                return .{ .assert = .word_b };
            },
            'B' => {
                p.pos += 1;
                return .{ .assert = .not_word_b };
            },
            '1'...'9' => {
                const n = p.number().?;
                return .{ .backref = .{ .n = n, .i = f.i } };
            },
            else => {},
        }
        if (try p.classEscape()) |item| {
            const items = try p.a.alloc(ClassItem, 1);
            items[0] = item;
            const cls = try p.a.create(Class);
            cls.* = .{ .items = items };
            return .{ .class = .{ .cls = cls, .i = f.i } };
        }
        return .{ .char = .{ .c = p.escapeChar(), .i = f.i } };
    }

    /// `\s`, `\w`, `\p{..}` and the like, inside or outside a class.
    fn classEscape(p: *Parser) Error!?ClassItem {
        const c = p.src[p.pos];
        const item: ClassItem = switch (c) {
            's' => .{ .prop = .space },
            'S' => .{ .not_prop = .space },
            'w' => .{ .prop = .word },
            'W' => .{ .not_prop = .word },
            'd' => .{ .prop = .digit },
            'D' => .{ .not_prop = .digit },
            'h' => .{ .prop = .hex },
            'H' => .{ .not_prop = .hex },
            'p', 'P' => {
                p.pos += 1;
                if (p.peek() != @as(u8, '{')) return error.InvalidRegex;
                p.pos += 1;
                var neg = c == 'P';
                if (p.peek() == @as(u8, '^')) {
                    neg = !neg;
                    p.pos += 1;
                }
                const start = p.pos;
                while (p.pos < p.src.len and p.src[p.pos] != '}') p.pos += 1;
                const name = p.src[start..p.pos];
                p.pos += 1;
                const prop = propByName(name) orelse return error.InvalidRegex;
                return if (neg) .{ .not_prop = prop } else .{ .prop = prop };
            },
            else => return null,
        };
        p.pos += 1;
        return item;
    }

    fn escapeChar(p: *Parser) u21 {
        const c = p.src[p.pos];
        p.pos += 1;
        return switch (c) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'f' => '\x0c',
            'v' => '\x0b',
            'e' => '\x1b',
            'a' => '\x07',
            '0' => 0,
            'x' => p.hex(2),
            'u' => blk: {
                if (p.peek() == @as(u8, '{')) {
                    p.pos += 1;
                    const v = p.hex(6);
                    if (p.peek() == @as(u8, '}')) p.pos += 1;
                    break :blk v;
                }
                break :blk p.hex(4);
            },
            else => blk: {
                p.pos -= 1;
                break :blk p.utf8();
            },
        };
    }

    fn class(p: *Parser, f: Flags) Error!*Class {
        _ = f;
        const cls = try p.a.create(Class);
        cls.* = .{ .items = &.{} };
        var items = std.ArrayList(ClassItem).empty;
        if (p.peek() == @as(u8, '^')) {
            cls.negated = true;
            p.pos += 1;
        }
        var first = true;
        while (p.pos < p.src.len) {
            const c = p.src[p.pos];
            if (c == ']' and !first) {
                p.pos += 1;
                cls.items = items.items;
                return cls;
            }
            first = false;
            if (c == '[') {
                if (std.mem.startsWith(u8, p.src[p.pos..], "[:")) {
                    if (std.mem.indexOfPos(u8, p.src, p.pos, ":]")) |end| {
                        var name = p.src[p.pos + 2 .. end];
                        var neg = false;
                        if (name.len > 0 and name[0] == '^') {
                            neg = true;
                            name = name[1..];
                        }
                        if (posixByName(name)) |prop| {
                            p.pos = end + 2;
                            try items.append(p.a, if (neg) .{ .not_prop = prop } else .{ .prop = prop });
                            continue;
                        }
                    }
                }
                p.pos += 1;
                try items.append(p.a, .{ .sub = try p.class(.{}) });
                continue;
            }
            if (c == '&' and p.pos + 1 < p.src.len and p.src[p.pos + 1] == '&') {
                p.pos += 2;
                // The rest of the class (up to its `]`) is intersected.
                cls.items = items.items;
                cls.intersect = try p.class(.{});
                return cls;
            }
            var lo: u21 = undefined;
            if (c == '\\') {
                p.pos += 1;
                if (try p.classEscape()) |item| {
                    try items.append(p.a, item);
                    continue;
                }
                lo = p.escapeChar();
            } else lo = p.utf8();
            // A range?
            if (p.pos + 1 < p.src.len and p.src[p.pos] == '-' and p.src[p.pos + 1] != ']') {
                p.pos += 1;
                var hi: u21 = undefined;
                if (p.src[p.pos] == '\\') {
                    p.pos += 1;
                    hi = p.escapeChar();
                } else hi = p.utf8();
                try items.append(p.a, .{ .range = .{ .lo = lo, .hi = hi } });
            } else try items.append(p.a, .{ .range = .{ .lo = lo, .hi = lo } });
        }
        return error.InvalidRegex;
    }
};

fn propByName(name: []const u8) ?Prop {
    const map = .{
        .{ "L", .letter },         .{ "Lu", .letter_upper }, .{ "Ll", .letter_lower },
        .{ "Lt", .letter_title },  .{ "Lm", .letter_mod },   .{ "Lo", .letter },
        .{ "M", .mark },           .{ "Mn", .mark },         .{ "Mc", .mark },
        .{ "Nl", .number_letter }, .{ "Nd", .number_digit }, .{ "N", .number_digit },
        .{ "Pc", .connector },     .{ "Cf", .format },       .{ "Word", .word },
        .{ "Alpha", .alpha },      .{ "Alnum", .alnum },     .{ "Upper", .upper },
        .{ "Lower", .lower },      .{ "Digit", .digit },     .{ "Space", .space },
        .{ "Any", .any },          .{ "P", .punct },         .{ "Punct", .punct },
    };
    inline for (map) |e| if (std.mem.eql(u8, name, e[0])) return e[1];
    return null;
}

fn posixByName(name: []const u8) ?Prop {
    const map = .{
        .{ "alpha", .alpha }, .{ "alnum", .alnum }, .{ "upper", .upper }, .{ "lower", .lower },
        .{ "digit", .digit }, .{ "word", .word },   .{ "space", .space }, .{ "xdigit", .xdigit },
        .{ "punct", .punct }, .{ "print", .print }, .{ "graph", .graph }, .{ "cntrl", .cntrl },
        .{ "blank", .blank },
    };
    inline for (map) |e| if (std.mem.eql(u8, name, e[0])) return e[1];
    return null;
}

/// Non-ASCII code points that are not letters: punctuation, symbols,
/// spaces (an approximation of Unicode's categories).
fn nonAsciiLetter(c: u21) bool {
    if (c < 0x80) return false;
    if (c == 0xa0 or c == 0xad) return false;
    if (c >= 0xa1 and c <= 0xbf and c != 0xaa and c != 0xb5 and c != 0xba) return false;
    if (c == 0xd7 or c == 0xf7) return false;
    if (c >= 0x2000 and c <= 0x2bff) return false; // punctuation, symbols, arrows
    if (c >= 0x3000 and c <= 0x303f) return false;
    if (c >= 0xfe30 and c <= 0xfe4f) return false;
    if (c >= 0x1f000 and c <= 0x1faff) return false; // emoji
    if (c >= 0x0300 and c <= 0x036f) return false; // combining marks
    return true;
}

fn isUpperCp(c: u21) bool {
    if (c < 0x80) return c >= 'A' and c <= 'Z';
    if (c >= 0xc0 and c <= 0xde and c != 0xd7) return true;
    if (c >= 0x391 and c <= 0x3a9) return true;
    if (c >= 0x410 and c <= 0x42f) return true;
    if (c >= 0x100 and c <= 0x17f) return c % 2 == 0;
    return false;
}

fn isLowerCp(c: u21) bool {
    if (c < 0x80) return c >= 'a' and c <= 'z';
    return nonAsciiLetter(c) and !isUpperCp(c);
}

fn hasProp(prop: Prop, c: u21) bool {
    return switch (prop) {
        .space => c == ' ' or (c >= '\t' and c <= '\r'),
        .blank => c == ' ' or c == '\t',
        .word => (c < 0x80 and (std.ascii.isAlphanumeric(@intCast(c)) or c == '_')),
        .digit => c >= '0' and c <= '9',
        .hex, .xdigit => c < 0x80 and std.ascii.isHex(@intCast(c)),
        .alpha, .letter => (c < 0x80 and std.ascii.isAlphabetic(@intCast(c))) or nonAsciiLetter(c),
        .alnum => (c < 0x80 and std.ascii.isAlphanumeric(@intCast(c))) or nonAsciiLetter(c),
        .upper, .letter_upper => isUpperCp(c),
        .lower, .letter_lower => isLowerCp(c),
        .letter_title => c == 0x1c5 or c == 0x1c8 or c == 0x1cb or c == 0x1f2,
        .letter_mod => (c >= 0x2b0 and c <= 0x2ff),
        .mark => c >= 0x300 and c <= 0x36f,
        .number_letter => c >= 0x2160 and c <= 0x2188,
        .number_digit => c >= '0' and c <= '9',
        .connector => c == '_' or c == 0x203f or c == 0x2040,
        .format => c == 0xad or (c >= 0x200b and c <= 0x200f) or c == 0xfeff,
        .any => true,
        .punct => c < 0x80 and std.ascii.isPrint(@intCast(c)) and !std.ascii.isAlphanumeric(@intCast(c)) and c != ' ',
        .print => c >= 0x20 and c != 0x7f,
        .graph => c > 0x20 and c != 0x7f,
        .cntrl => c < 0x20 or c == 0x7f,
    };
}

/// Ruby's \w is ASCII-only, but [[:word:]] and \p{Word} are Unicode.
fn hasPropItem(prop: Prop, c: u21, posix_word: bool) bool {
    if (prop == .word and posix_word) return hasProp(.word, c) or nonAsciiLetter(c);
    return hasProp(prop, c);
}

fn classMatches(cls: *const Class, c: u21, i: bool) bool {
    var hit = false;
    for (cls.items) |item| {
        if (itemMatches(item, c, i)) {
            hit = true;
            break;
        }
    }
    if (hit) if (cls.intersect) |other| {
        hit = classMatches(other, c, i);
    };
    return hit != cls.negated;
}

fn itemMatches(item: ClassItem, c: u21, i: bool) bool {
    switch (item) {
        .range => |r| {
            if (c >= r.lo and c <= r.hi) return true;
            if (i and c < 0x80) {
                const l = std.ascii.toLower(@intCast(c));
                const u = std.ascii.toUpper(@intCast(c));
                return (l >= r.lo and l <= r.hi) or (u >= r.lo and u <= r.hi);
            }
            return false;
        },
        .prop => |p| return hasPropItem(p, c, true),
        .not_prop => |p| return !hasPropItem(p, c, true),
        .sub => |s| return classMatches(s, c, i),
    }
}

// --------------------------------------------------------------- compiler

const Compiler = struct {
    a: Allocator,
    prog: std.ArrayList(Inst) = .empty,
    nregs: *usize,

    fn emit(c: *Compiler, inst: Inst) !usize {
        try c.prog.append(c.a, inst);
        return c.prog.items.len - 1;
    }

    fn sub(c: *Compiler, n: *const Node) Error![]Inst {
        var inner = Compiler{ .a = c.a, .nregs = c.nregs };
        try inner.node(n);
        _ = try inner.emit(.match);
        return inner.prog.items;
    }

    fn node(c: *Compiler, n: *const Node) Error!void {
        switch (n.*) {
            .char => |ch| _ = try c.emit(.{ .char = .{ .c = ch.c, .i = ch.i } }),
            .any => |m| _ = try c.emit(.{ .any = m }),
            .class => |cl| _ = try c.emit(.{ .class = .{ .cls = cl.cls, .i = cl.i } }),
            .seq => |items| for (items) |*it| try c.node(it),
            .alt => |branches| {
                var jumps = std.ArrayList(usize).empty;
                for (branches, 0..) |*b, idx| {
                    if (idx + 1 < branches.len) {
                        const sp = try c.emit(.{ .split = .{ .x = 0, .y = 0 } });
                        c.prog.items[sp].split.x = sp + 1;
                        try c.node(b);
                        try jumps.append(c.a, try c.emit(.{ .jmp = 0 }));
                        c.prog.items[sp].split.y = c.prog.items.len;
                    } else try c.node(b);
                }
                for (jumps.items) |j| c.prog.items[j].jmp = c.prog.items.len;
            },
            .group => |g| {
                if (g.n) |num| _ = try c.emit(.{ .save = num * 2 });
                try c.node(g.body);
                if (g.n) |num| _ = try c.emit(.{ .save = num * 2 + 1 });
            },
            .assert => |t| _ = try c.emit(switch (t) {
                .bol => .bol,
                .eol => .eol,
                .start => .start,
                .end => .end,
                .end_nl => .end_nl,
                .word_b => .word_b,
                .not_word_b => .not_word_b,
                else => unreachable,
            }),
            .look => |l| {
                const prog = try c.sub(l.body);
                const w = width(l.body);
                _ = try c.emit(.{ .look = .{ .prog = prog, .ahead = l.ahead, .negate = l.negate, .min = w.min, .max = w.max } });
            },
            .atomic => |body| _ = try c.emit(.{ .atomic = try c.sub(body) }),
            .backref => |b| _ = try c.emit(.{ .backref = .{ .n = b.n, .i = b.i } }),
            .repeat => |r| {
                if (r.possessive) {
                    var plain = r;
                    plain.possessive = false;
                    const inner = Node{ .repeat = plain };
                    _ = try c.emit(.{ .atomic = try c.sub(&inner) });
                    return;
                }
                var k: usize = 0;
                while (k < r.min) : (k += 1) try c.node(r.body);
                if (r.max) |max| {
                    // Optional copies, nested: (x(x(x)?)?)?
                    var jumps = std.ArrayList(usize).empty;
                    while (k < max) : (k += 1) {
                        const sp = try c.emit(.{ .split = .{ .x = 0, .y = 0 } });
                        try jumps.append(c.a, sp);
                        try c.node(r.body);
                    }
                    const end = c.prog.items.len;
                    for (jumps.items) |sp| {
                        c.prog.items[sp].split = if (r.lazy) .{ .x = end, .y = sp + 1 } else .{ .x = sp + 1, .y = end };
                    }
                } else {
                    const reg = c.nregs.*;
                    c.nregs.* += 1;
                    const sp = try c.emit(.{ .split = .{ .x = 0, .y = 0 } });
                    _ = try c.emit(.{ .mark = reg });
                    try c.node(r.body);
                    _ = try c.emit(.{ .check = reg });
                    _ = try c.emit(.{ .jmp = sp });
                    const end = c.prog.items.len;
                    c.prog.items[sp].split = if (r.lazy) .{ .x = end, .y = sp + 1 } else .{ .x = sp + 1, .y = end };
                }
            },
        }
    }
};

const Width = struct { min: usize, max: ?usize };

/// The range of code points a node can match (for lookbehind).
fn width(n: *const Node) Width {
    return switch (n.*) {
        .char, .any, .class => .{ .min = 1, .max = 1 },
        .seq => |items| blk: {
            var w = Width{ .min = 0, .max = 0 };
            for (items) |*it| {
                const iw = width(it);
                w.min += iw.min;
                w.max = if (w.max != null and iw.max != null) w.max.? + iw.max.? else null;
            }
            break :blk w;
        },
        .alt => |bs| blk: {
            var w = Width{ .min = std.math.maxInt(usize), .max = 0 };
            for (bs) |*b| {
                const bw = width(b);
                w.min = @min(w.min, bw.min);
                w.max = if (w.max != null and bw.max != null) @max(w.max.?, bw.max.?) else null;
            }
            break :blk w;
        },
        .group => |g| width(g.body),
        .atomic => |b| width(b),
        .repeat => |r| blk: {
            const bw = width(r.body);
            break :blk .{ .min = bw.min * r.min, .max = if (r.max != null and bw.max != null) bw.max.? * r.max.? else null };
        },
        .assert, .look => .{ .min = 0, .max = 0 },
        .backref => .{ .min = 0, .max = null },
    };
}

pub fn compile(a: Allocator, pattern: []const u8, flags: Flags) Error!Regex {
    var p = Parser{ .a = a, .src = pattern };
    const root = try p.alt(flags);
    if (p.pos != pattern.len) return error.InvalidRegex;
    var nregs: usize = 0;
    var c = Compiler{ .a = a, .nregs = &nregs };
    try c.node(&root);
    _ = try c.emit(.match);
    return .{ .prog = c.prog.items, .ngroups = p.ngroups, .nregs = nregs };
}

// ---------------------------------------------------------------- matcher

pub const Match = struct {
    /// Byte offsets: caps[2n], caps[2n+1] for group n (group 0 is the
    /// whole match); null when the group did not take part.
    caps: []?usize,
    input: []const u8,

    pub fn group(m: Match, n: usize) ?[]const u8 {
        if (2 * n + 1 >= m.caps.len) return null;
        const s = m.caps[2 * n] orelse return null;
        const e = m.caps[2 * n + 1] orelse return null;
        return m.input[s..e];
    }

    pub fn text(m: Match) []const u8 {
        return m.group(0).?;
    }
};

fn decodeAt(s: []const u8, i: usize) struct { c: u21, len: usize } {
    const len = std.unicode.utf8ByteSequenceLength(s[i]) catch return .{ .c = s[i], .len = 1 };
    if (i + len > s.len) return .{ .c = s[i], .len = 1 };
    const c = std.unicode.utf8Decode(s[i .. i + len]) catch return .{ .c = s[i], .len = 1 };
    return .{ .c = c, .len = len };
}

fn prevStart(s: []const u8, i: usize) usize {
    var j = i - 1;
    while (j > 0 and (s[j] & 0xc0) == 0x80) j -= 1;
    return j;
}

fn isWordAt(s: []const u8, i: usize) bool {
    if (i >= s.len) return false;
    const d = decodeAt(s, i);
    return hasProp(.word, d.c) or nonAsciiLetter(d.c);
}

fn isWordBefore(s: []const u8, i: usize) bool {
    if (i == 0) return false;
    return isWordAt(s, prevStart(s, i));
}

const Frame = union(enum) {
    branch: struct { pc: usize, pos: usize },
    restore_cap: struct { slot: usize, old: ?usize },
    restore_reg: struct { slot: usize, old: ?usize },
};

const Vm = struct {
    a: Allocator,
    input: []const u8,
    caps: []?usize,
    regs: []?usize,
    stack: std.ArrayList(Frame) = .empty,
};

/// Runs `prog` from `start`; returns the end of the first match (in
/// priority order), leaving the captures in vm.caps.
fn run(vm: *Vm, prog: []const Inst, start: usize) Error!?usize {
    const base = vm.stack.items.len;
    defer vm.stack.shrinkRetainingCapacity(base);
    var pc: usize = 0;
    var pos = start;
    const s = vm.input;
    while (true) {
        const ok: bool = switch (prog[pc]) {
            .match => return pos,
            .char => |ch| blk: {
                if (pos >= s.len) break :blk false;
                const d = decodeAt(s, pos);
                const eq = d.c == ch.c or (ch.i and d.c < 0x80 and ch.c < 0x80 and std.ascii.toLower(@intCast(d.c)) == std.ascii.toLower(@intCast(ch.c)));
                if (!eq) break :blk false;
                pos += d.len;
                pc += 1;
                break :blk true;
            },
            .any => |nl| blk: {
                if (pos >= s.len) break :blk false;
                if (!nl and s[pos] == '\n') break :blk false;
                pos += decodeAt(s, pos).len;
                pc += 1;
                break :blk true;
            },
            .class => |cl| blk: {
                if (pos >= s.len) break :blk false;
                const d = decodeAt(s, pos);
                if (!classMatches(cl.cls, d.c, cl.i)) break :blk false;
                pos += d.len;
                pc += 1;
                break :blk true;
            },
            .split => |sp| blk: {
                try vm.stack.append(vm.a, .{ .branch = .{ .pc = sp.y, .pos = pos } });
                pc = sp.x;
                break :blk true;
            },
            .jmp => |t| blk: {
                pc = t;
                break :blk true;
            },
            .save => |slot| blk: {
                try vm.stack.append(vm.a, .{ .restore_cap = .{ .slot = slot, .old = vm.caps[slot] } });
                vm.caps[slot] = pos;
                pc += 1;
                break :blk true;
            },
            .mark => |r| blk: {
                try vm.stack.append(vm.a, .{ .restore_reg = .{ .slot = r, .old = vm.regs[r] } });
                vm.regs[r] = pos;
                pc += 1;
                break :blk true;
            },
            .check => |r| blk: {
                // A loop iteration that consumed nothing stops the loop.
                if (vm.regs[r] == pos) break :blk false;
                pc += 1;
                break :blk true;
            },
            .bol => cond(&pc, pos == 0 or s[pos - 1] == '\n'),
            .eol => cond(&pc, pos == s.len or s[pos] == '\n'),
            .start => cond(&pc, pos == 0),
            .end => cond(&pc, pos == s.len),
            .end_nl => cond(&pc, pos == s.len or (pos + 1 == s.len and s[pos] == '\n')),
            .word_b => cond(&pc, isWordBefore(s, pos) != isWordAt(s, pos)),
            .not_word_b => cond(&pc, isWordBefore(s, pos) == isWordAt(s, pos)),
            .backref => |b| blk: {
                const gs = vm.caps[2 * b.n] orelse break :blk false;
                const ge = vm.caps[2 * b.n + 1] orelse break :blk false;
                const want = s[gs..ge];
                if (pos + want.len > s.len) break :blk false;
                const have = s[pos .. pos + want.len];
                if (!(if (b.i) std.ascii.eqlIgnoreCase(have, want) else std.mem.eql(u8, have, want))) break :blk false;
                pos += want.len;
                pc += 1;
                break :blk true;
            },
            .look => |l| blk: {
                var found = false;
                if (l.ahead) {
                    const saved = try vm.a.dupe(?usize, vm.caps);
                    defer vm.a.free(saved);
                    found = (try run(vm, l.prog, pos)) != null;
                    if (l.negate or !found) @memcpy(vm.caps, saved);
                } else {
                    // Try each start that could end exactly here.
                    var back: usize = 0;
                    var st = pos;
                    while (true) {
                        if (back >= l.min) {
                            if (try runTo(vm, l.prog, st, pos)) {
                                found = true;
                                break;
                            }
                        }
                        if (st == 0) break;
                        if (l.max) |mx| if (back >= mx) break;
                        st = prevStart(s, st);
                        back += 1;
                    }
                }
                break :blk cond(&pc, found != l.negate);
            },
            .atomic => |sub| blk: {
                const end = (try run(vm, sub, pos)) orelse break :blk false;
                pos = end;
                pc += 1;
                break :blk true;
            },
        };
        if (ok) continue;
        // Backtrack.
        while (true) {
            if (vm.stack.items.len == base) return null;
            const f = vm.stack.pop().?;
            switch (f) {
                .restore_cap => |r| vm.caps[r.slot] = r.old,
                .restore_reg => |r| vm.regs[r.slot] = r.old,
                .branch => |b| {
                    pc = b.pc;
                    pos = b.pos;
                    break;
                },
            }
        }
    }
}

fn cond(pc: *usize, ok: bool) bool {
    if (ok) pc.* += 1;
    return ok;
}

/// Whether `prog` can match from `start` ending exactly at `end`.
fn runTo(vm: *Vm, prog: []const Inst, start: usize, end: usize) Error!bool {
    // Restrict the input so the match cannot run past `end`, then require
    // that it reached it.
    const full = vm.input;
    vm.input = full[0..end];
    defer vm.input = full;
    var sub = std.ArrayList(Inst).empty;
    defer sub.deinit(vm.a);
    try sub.appendSlice(vm.a, prog[0 .. prog.len - 1]);
    try sub.append(vm.a, .end);
    try sub.append(vm.a, .match);
    return (try run(vm, sub.items, start)) != null;
}

/// Reusable buffers for matching; a Match's captures live here until the
/// next match.
pub const Matcher = struct {
    a: Allocator,
    caps: std.ArrayList(?usize) = .empty,
    regs: std.ArrayList(?usize) = .empty,
    stack: std.ArrayList(Frame) = .empty,

    pub fn init(a: Allocator) Matcher {
        return .{ .a = a };
    }

    pub fn deinit(self: *Matcher) void {
        self.caps.deinit(self.a);
        self.regs.deinit(self.a);
        self.stack.deinit(self.a);
    }

    /// Matches `re` at exactly `pos` in `input`.
    pub fn matchAt(self: *Matcher, re: *const Regex, input: []const u8, pos: usize) Error!?Match {
        try self.caps.resize(self.a, (re.ngroups + 1) * 2);
        @memset(self.caps.items, null);
        try self.regs.resize(self.a, re.nregs);
        @memset(self.regs.items, null);
        var vm = Vm{ .a = self.a, .input = input, .caps = self.caps.items, .regs = self.regs.items, .stack = self.stack };
        defer self.stack = vm.stack;
        const end = (try run(&vm, re.prog, pos)) orelse return null;
        vm.caps[0] = pos;
        vm.caps[1] = end;
        return .{ .caps = vm.caps, .input = input };
    }

    /// Finds the first match of `re` at or after `pos`.
    pub fn search(self: *Matcher, re: *const Regex, input: []const u8, pos: usize) Error!?Match {
        var p = pos;
        while (p <= input.len) {
            if (try self.matchAt(re, input, p)) |m| return m;
            if (p == input.len) break;
            p += decodeAt(input, p).len;
        }
        return null;
    }
};

fn testMatch(pattern: []const u8, flags: Flags, input: []const u8) !?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const re = try compile(a, pattern, flags);
    var matcher = Matcher.init(a);
    const m = (try matcher.matchAt(&re, input, 0)) orelse return null;
    return input[0..m.caps[1].?];
}

test "regex" {
    const t = std.testing;
    try t.expectEqualStrings("abc", (try testMatch("abc", .{}, "abcd")).?);
    try t.expectEqualStrings("aaa", (try testMatch("a+", .{}, "aaab")).?);
    try t.expectEqualStrings("a", (try testMatch("a+?", .{}, "aaab")).?);
    try t.expectEqualStrings("//x", (try testMatch("//.*?$", .{}, "//x\ny")).?);
    try t.expectEqualStrings("/* a\n */", (try testMatch("/\\*.*?\\*/", .{ .m = true }, "/* a\n */ b */")).?);
    try t.expectEqualStrings("if", (try testMatch("(?:if|for)\\b", .{}, "if (")).?);
    try t.expect((try testMatch("(?:if|for)\\b", .{}, "iffy")) == null);
    try t.expectEqualStrings("Foo", (try testMatch("[[:upper:]][[:alnum:]]*\\b", .{}, "Foo bar")).?);
    try t.expectEqualStrings("0x1F", (try testMatch("0x(?i:[0-9a-f]_+[0-9a-f]|[0-9a-f])+", .{}, "0x1F")).?);
    try t.expectEqualStrings("\"a\\\"b\"", (try testMatch("\"(\\\\\\\\|\\\\\"|[^\"])*\"", .{}, "\"a\\\"b\" c")).?);
    try t.expectEqualStrings("ab", (try testMatch(" a b # comment\n", .{ .x = true }, "abc")).?);
    try t.expectEqualStrings("x", (try testMatch("x(?=y)", .{}, "xy")).?);
    try t.expect((try testMatch("x(?!y)", .{}, "xy")) == null);
    try t.expectEqualStrings("\"\"\"\n a\"\"\"", (try testMatch("\"\"\"\\s*\\n.*?(?<!\\\\)\"\"\"", .{ .m = true }, "\"\"\"\n a\"\"\"")).?);
    try t.expectEqualStrings("aaa", (try testMatch("a{2,3}", .{}, "aaaa")).?);
    try t.expectEqualStrings("ab", (try testMatch("[^\\S\\n]*ab", .{}, "ab")).?);
    try t.expect((try testMatch("a++a", .{}, "aaa")) == null);
    try t.expectEqualStrings("A_b", (try testMatch("[a-z_]+", .{ .i = true }, "A_b-")).?);
}

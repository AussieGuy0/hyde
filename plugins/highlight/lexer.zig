//! Rouge's RegexLexer in Zig: a lexer is a set of named states, each a list
//! of rules tried in order at the current position; the first rule whose
//! regex matches there yields tokens and may change the state stack. If no
//! rule matches, one character is yielded as an error. Consecutive tokens
//! of the same type are merged, as Rouge's Lexer#continue_lex does.
//!
//! As with Rouge's StringScanner, each regex sees the input from the
//! current position on: `\A` and lookbehind cannot see what came before,
//! and rules whose pattern starts with `^` are only tried at the start of a
//! line.
const std = @import("std");
const regex = @import("regex.zig");
const Allocator = std.mem.Allocator;
pub const Flags = regex.Flags;
pub const Match = regex.Match;

pub const Tok = enum {
    text,
    text_whitespace,
    escape,
    err,
    other,
    keyword,
    keyword_constant,
    keyword_declaration,
    keyword_namespace,
    keyword_pseudo,
    keyword_reserved,
    keyword_type,
    keyword_variable,
    name,
    name_attribute,
    name_builtin,
    name_builtin_pseudo,
    name_class,
    name_constant,
    name_decorator,
    name_entity,
    name_exception,
    name_function,
    name_function_magic,
    name_property,
    name_label,
    name_namespace,
    name_other,
    name_tag,
    name_variable,
    name_variable_class,
    name_variable_global,
    name_variable_instance,
    name_variable_magic,
    literal,
    literal_date,
    str,
    str_affix,
    str_backtick,
    str_char,
    str_delimiter,
    str_doc,
    str_double,
    str_escape,
    str_heredoc,
    str_interpol,
    str_other,
    str_regex,
    str_single,
    str_symbol,
    num,
    num_bin,
    num_float,
    num_hex,
    num_integer,
    num_integer_long,
    num_oct,
    num_other,
    operator,
    operator_word,
    punctuation,
    punctuation_indicator,
    comment,
    comment_hashbang,
    comment_doc,
    comment_multiline,
    comment_preproc,
    comment_preproc_file,
    comment_single,
    comment_special,
    generic,
    generic_deleted,
    generic_emph,
    generic_emph_strong,
    generic_error,
    generic_heading,
    generic_inserted,
    generic_lineno,
    generic_output,
    generic_prompt,
    generic_strong,
    generic_subheading,
    generic_traceback,

    pub fn shortname(t: Tok) []const u8 {
        return switch (t) {
            .text => "",
            .text_whitespace => "w",
            .escape => "esc",
            .err => "err",
            .other => "x",
            .keyword => "k",
            .keyword_constant => "kc",
            .keyword_declaration => "kd",
            .keyword_namespace => "kn",
            .keyword_pseudo => "kp",
            .keyword_reserved => "kr",
            .keyword_type => "kt",
            .keyword_variable => "kv",
            .name => "n",
            .name_attribute => "na",
            .name_builtin => "nb",
            .name_builtin_pseudo => "bp",
            .name_class => "nc",
            .name_constant => "no",
            .name_decorator => "nd",
            .name_entity => "ni",
            .name_exception => "ne",
            .name_function => "nf",
            .name_function_magic => "fm",
            .name_property => "py",
            .name_label => "nl",
            .name_namespace => "nn",
            .name_other => "nx",
            .name_tag => "nt",
            .name_variable => "nv",
            .name_variable_class => "vc",
            .name_variable_global => "vg",
            .name_variable_instance => "vi",
            .name_variable_magic => "vm",
            .literal => "l",
            .literal_date => "ld",
            .str => "s",
            .str_affix => "sa",
            .str_backtick => "sb",
            .str_char => "sc",
            .str_delimiter => "dl",
            .str_doc => "sd",
            .str_double => "s2",
            .str_escape => "se",
            .str_heredoc => "sh",
            .str_interpol => "si",
            .str_other => "sx",
            .str_regex => "sr",
            .str_single => "s1",
            .str_symbol => "ss",
            .num => "m",
            .num_bin => "mb",
            .num_float => "mf",
            .num_hex => "mh",
            .num_integer => "mi",
            .num_integer_long => "il",
            .num_oct => "mo",
            .num_other => "mx",
            .operator => "o",
            .operator_word => "ow",
            .punctuation => "p",
            .punctuation_indicator => "pi",
            .comment => "c",
            .comment_hashbang => "ch",
            .comment_doc => "cd",
            .comment_multiline => "cm",
            .comment_preproc => "cp",
            .comment_preproc_file => "cpf",
            .comment_single => "c1",
            .comment_special => "cs",
            .generic => "g",
            .generic_deleted => "gd",
            .generic_emph => "ge",
            .generic_emph_strong => "ges",
            .generic_error => "gr",
            .generic_heading => "gh",
            .generic_inserted => "gi",
            .generic_lineno => "gl",
            .generic_output => "go",
            .generic_prompt => "gp",
            .generic_strong => "gs",
            .generic_subheading => "gu",
            .generic_traceback => "gt",
        };
    }
};

pub const Callback = *const fn (lx: *Lex, m: Match) anyerror!void;

pub const Action = union(enum) {
    token: Tok,
    groups: []const Tok,
    callback: Callback,
};

pub const Next = union(enum) {
    none,
    pop,
    /// Push the state on top of the stack again.
    push_self,
    push: []const u8,
};

pub const Rule = union(enum) {
    rule: struct { re: []const u8, flags: Flags = .{}, action: Action, next: Next = .none },
    mixin: []const u8,
};

pub const State = struct {
    name: []const u8,
    rules: []const Rule,
};

pub const Def = struct {
    tag: []const u8,
    aliases: []const []const u8 = &.{},
    states: []const State,
    /// Runs when lexing starts (Rouge's `start` blocks).
    start: ?*const fn (lx: *Lex) anyerror!void = null,
    /// Replaces the state machine entirely (e.g. plain text).
    stream: ?*const fn (lx: *Lex, input: []const u8) anyerror!void = null,
    // Lexer-specific variables (`Lex.vars`) are set up by `start`.
};

// ------------------------------------------------------------ rule helpers

pub fn r(re: []const u8, tok: Tok) Rule {
    return .{ .rule = .{ .re = re, .action = .{ .token = tok } } };
}
pub fn rf(re: []const u8, flags: Flags, tok: Tok) Rule {
    return .{ .rule = .{ .re = re, .flags = flags, .action = .{ .token = tok } } };
}
pub fn rn(re: []const u8, tok: Tok, next: []const u8) Rule {
    return .{ .rule = .{ .re = re, .action = .{ .token = tok }, .next = .{ .push = next } } };
}
pub fn rfn(re: []const u8, flags: Flags, tok: Tok, next: []const u8) Rule {
    return .{ .rule = .{ .re = re, .flags = flags, .action = .{ .token = tok }, .next = .{ .push = next } } };
}
pub fn rp(re: []const u8, tok: Tok) Rule {
    return .{ .rule = .{ .re = re, .action = .{ .token = tok }, .next = .pop } };
}
pub fn rfp(re: []const u8, flags: Flags, tok: Tok) Rule {
    return .{ .rule = .{ .re = re, .flags = flags, .action = .{ .token = tok }, .next = .pop } };
}
pub fn rpush(re: []const u8, tok: Tok) Rule {
    return .{ .rule = .{ .re = re, .action = .{ .token = tok }, .next = .push_self } };
}
pub fn rg(re: []const u8, toks: []const Tok) Rule {
    return .{ .rule = .{ .re = re, .action = .{ .groups = toks } } };
}
pub fn rfg(re: []const u8, flags: Flags, toks: []const Tok) Rule {
    return .{ .rule = .{ .re = re, .flags = flags, .action = .{ .groups = toks } } };
}
pub fn rgn(re: []const u8, toks: []const Tok, next: []const u8) Rule {
    return .{ .rule = .{ .re = re, .action = .{ .groups = toks }, .next = .{ .push = next } } };
}
pub fn rgp(re: []const u8, toks: []const Tok) Rule {
    return .{ .rule = .{ .re = re, .action = .{ .groups = toks }, .next = .pop } };
}
pub fn rc(re: []const u8, cb: Callback) Rule {
    return .{ .rule = .{ .re = re, .action = .{ .callback = cb } } };
}
pub fn rfc(re: []const u8, flags: Flags, cb: Callback) Rule {
    return .{ .rule = .{ .re = re, .flags = flags, .action = .{ .callback = cb } } };
}
pub fn mixin(name: []const u8) Rule {
    return .{ .mixin = name };
}

pub const m_: Flags = .{ .m = true };
pub const x_: Flags = .{ .x = true };
pub const i_: Flags = .{ .i = true };
pub const mx_: Flags = .{ .m = true, .x = true };
pub const ix_: Flags = .{ .i = true, .x = true };
pub const im_: Flags = .{ .i = true, .m = true };

/// `(?:a|b|c)` from a word list, as Rouge's `#{words.join('|')}`.
pub fn alt(comptime words: []const []const u8) []const u8 {
    comptime {
        var s: []const u8 = "";
        for (words, 0..) |w, i| s = s ++ (if (i > 0) "|" else "") ++ w;
        return s;
    }
}

/// Regex.escape for a literal string.
pub fn escape(comptime s: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (s) |c| out = out ++ switch (c) {
            '.', '*', '?', '+', '^', '$', '|', '(', ')', '[', ']', '{', '}', '\\', '/', '-' => &[_]u8{ '\\', c },
            ' ' => "\\ ",
            '\n' => "\\n",
            '\t' => "\\t",
            else => &[_]u8{c},
        };
        return out;
    }
}

// ------------------------------------------------------------------ engine

/// Compiled regexes, by rule.
pub const Engine = struct {
    a: Allocator,
    cache: std.AutoHashMapUnmanaged(usize, regex.Regex) = .empty,

    fn compiled(e: *Engine, rule: *const Rule) !*const regex.Regex {
        const key = @intFromPtr(rule);
        const gop = try e.cache.getOrPut(e.a, key);
        if (!gop.found_existing) {
            const rr = rule.rule;
            gop.value_ptr.* = regex.compile(e.a, rr.re, rr.flags) catch |err| {
                std.debug.print("bad regex: {s}\n", .{rr.re});
                return err;
            };
        }
        return gop.value_ptr;
    }
};

pub const Token = struct { tok: Tok, text: []const u8 };

/// Collects tokens, merging consecutive ones of the same type.
pub const Output = struct {
    a: Allocator,
    tokens: std.ArrayList(Token) = .empty,

    pub fn yield(o: *Output, tok: Tok, text: []const u8) !void {
        if (text.len == 0) return;
        if (o.tokens.items.len > 0) {
            const last = &o.tokens.items[o.tokens.items.len - 1];
            if (last.tok == tok) {
                // Merge: the texts may not be adjacent in memory.
                if (last.text.ptr + last.text.len == text.ptr) {
                    last.text = last.text.ptr[0 .. last.text.len + text.len];
                } else {
                    last.text = try std.mem.concat(o.a, u8, &.{ last.text, text });
                }
                return;
            }
        }
        try o.tokens.append(o.a, .{ .tok = tok, .text = text });
    }
};

const max_null_scans = 5;

pub const Lex = struct {
    a: Allocator,
    engine: *Engine,
    def: *const Def,
    out: *Output,
    stack: std.ArrayList(*const State) = .empty,
    matcher: regex.Matcher,
    input: []const u8 = "",
    pos: usize = 0,
    /// Lexer-specific variables (a `def.Vars`), owned by the lexer.
    vars: ?*anyopaque = null,

    pub fn init(a: Allocator, engine: *Engine, def: *const Def, out: *Output) !*Lex {
        const lx = try a.create(Lex);
        lx.* = .{ .a = a, .engine = engine, .def = def, .out = out, .matcher = regex.Matcher.init(a) };
        try lx.reset();
        return lx;
    }

    /// The lexer's variables, created (zeroed) on first use.
    pub fn varsAs(lx: *Lex, comptime V: type) !*V {
        if (lx.vars) |v| return @ptrCast(@alignCast(v));
        const v = try lx.a.create(V);
        v.* = .{};
        lx.vars = v;
        return v;
    }

    pub fn reset(lx: *Lex) !void {
        lx.stack.clearRetainingCapacity();
        try lx.stack.append(lx.a, lx.findState("root"));
        if (lx.def.start) |s| try s(lx);
    }

    pub fn state(lx: *Lex) *const State {
        return lx.stack.items[lx.stack.items.len - 1];
    }

    pub fn token(lx: *Lex, tok: Tok, text: ?[]const u8) !void {
        if (text) |t| try lx.out.yield(tok, t);
    }

    pub fn groups(lx: *Lex, m: Match, toks: []const Tok) !void {
        for (toks, 0..) |t, i| try lx.token(t, m.group(i + 1));
    }

    pub fn push(lx: *Lex, name: []const u8) !void {
        try lx.stack.append(lx.a, lx.findState(name));
    }

    /// Push a state made at run time (Rouge's `push do ... end`).
    pub fn pushState(lx: *Lex, st: *const State) !void {
        try lx.stack.append(lx.a, st);
    }

    pub fn pushSelf(lx: *Lex) !void {
        try lx.stack.append(lx.a, lx.state());
    }

    pub fn pop(lx: *Lex, n: usize) void {
        var k: usize = 0;
        while (k < n and lx.stack.items.len > 0) : (k += 1) _ = lx.stack.pop();
    }

    pub fn goto(lx: *Lex, name: []const u8) void {
        lx.stack.items[lx.stack.items.len - 1] = lx.findState(name);
    }

    pub fn resetStack(lx: *Lex) !void {
        lx.stack.clearRetainingCapacity();
        try lx.push("root");
    }

    pub fn inState(lx: *Lex, name: []const u8) bool {
        for (lx.stack.items) |s| if (std.mem.eql(u8, s.name, name)) return true;
        return false;
    }

    pub fn isState(lx: *Lex, name: []const u8) bool {
        return std.mem.eql(u8, lx.state().name, name);
    }

    fn findState(lx: *Lex, name: []const u8) *const State {
        for (lx.def.states) |*s| if (std.mem.eql(u8, s.name, name)) return s;
        std.debug.panic("lexer {s}: no state {s}", .{ lx.def.tag, name });
    }

    /// Lexes `text` with a fresh lexer of another kind (Rouge's
    /// `delegate SomeLexer`).
    pub fn delegate(lx: *Lex, def: *const Def, text: ?[]const u8) !void {
        const t = text orelse return;
        const sub = try Lex.init(lx.a, lx.engine, def, lx.out);
        try sub.continueLex(t);
    }

    /// Lexes `text` with an existing lexer, keeping its state.
    pub fn delegateTo(lx: *Lex, sub: *Lex, text: ?[]const u8) !void {
        _ = lx;
        const t = text orelse return;
        try sub.continueLex(t);
    }

    /// The position in the input (for lookups like `beginning_of_line?`).
    pub fn atLineStart(lx: *Lex) bool {
        return lx.pos == 0 or lx.input[lx.pos - 1] == '\n';
    }

    pub fn continueLex(lx: *Lex, input: []const u8) anyerror!void {
        if (lx.def.stream) |s| return s(lx, input);
        const saved_input = lx.input;
        const saved_pos = lx.pos;
        defer {
            lx.input = saved_input;
            lx.pos = saved_pos;
        }
        lx.input = input;
        lx.pos = 0;
        var null_steps: usize = 0;
        while (lx.pos < input.len) {
            if (!try lx.step(lx.state(), &null_steps)) {
                const len = std.unicode.utf8ByteSequenceLength(input[lx.pos]) catch 1;
                const end = @min(lx.pos + len, input.len);
                try lx.out.yield(.err, input[lx.pos..end]);
                lx.pos = end;
            }
        }
    }

    fn step(lx: *Lex, st: *const State, null_steps: *usize) anyerror!bool {
        for (st.rules) |*rule| {
            switch (rule.*) {
                .mixin => |name| {
                    if (try lx.step(lx.findState(name), null_steps)) return true;
                },
                .rule => |rr| {
                    if (rr.re.len > 0 and rr.re[0] == '^' and !lx.atLineStart()) continue;
                    const re = try lx.engine.compiled(rule);
                    const rest = lx.input[lx.pos..];
                    const m0 = (try lx.matcher.matchAt(re, rest, 0)) orelse continue;
                    // Copy the captures: callbacks may match again.
                    const m = Match{ .caps = try lx.a.dupe(?usize, m0.caps), .input = rest };
                    const size = m.caps[1].?;
                    lx.pos += size;
                    switch (rr.action) {
                        .token => |t| try lx.token(t, m.text()),
                        .groups => |ts| try lx.groups(m, ts),
                        .callback => |cb| try cb(lx, m),
                    }
                    switch (rr.next) {
                        .none => {},
                        .pop => lx.pop(1),
                        .push_self => try lx.pushSelf(),
                        .push => |name| try lx.push(name),
                    }
                    if (size == 0) {
                        null_steps.* += 1;
                        if (null_steps.* > max_null_scans) return false;
                    } else null_steps.* = 0;
                    return true;
                },
            }
        }
        return false;
    }
};

/// Lexes `input` from the start with `def`.
pub fn lex(a: Allocator, engine: *Engine, def: *const Def, input: []const u8) ![]Token {
    var out = Output{ .a = a };
    const lx = try Lex.init(a, engine, def, &out);
    try lx.continueLex(input);
    return out.tokens.items;
}

/// Rouge's HTML formatter: a span per token, plain text bare.
pub fn formatHtml(a: Allocator, tokens: []const Token) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    for (tokens) |t| {
        if (t.tok != .text) try out.print(a, "<span class=\"{s}\">", .{t.tok.shortname()});
        for (t.text) |c| switch (c) {
            '&' => try out.appendSlice(a, "&amp;"),
            '<' => try out.appendSlice(a, "&lt;"),
            '>' => try out.appendSlice(a, "&gt;"),
            else => try out.append(a, c),
        };
        if (t.tok != .text) try out.appendSlice(a, "</span>");
    }
    return out.items;
}

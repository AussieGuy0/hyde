//! Rouge's Ruby lexer (rouge/lexers/ruby.rb).
const std = @import("std");
const l = @import("../lexer.zig");
const r = l.r;
const rf = l.rf;
const rn = l.rn;
const rp = l.rp;
const rfn = l.rfn;
const rfp = l.rfp;
const rg = l.rg;
const rgn = l.rgn;
const rc = l.rc;
const rfc = l.rfc;
const rpush = l.rpush;

const keywords = "BEGIN|END|alias|begin|break|case|defined\\?|do|else|elsif|end|ensure|for|if|in|next|redo|rescue|raise|retry|return|super|then|undef|unless|until|when|while|yield";
const keywords_pseudo = "loop|include|extend|raise|alias_method|attr|catch|throw|private|module_function|public|protected|true|false|nil|__FILE__|__LINE__";
const builtins_g = "attr_reader|attr_writer|attr_accessor|__id__|__send__|abort|ancestors|at_exit|autoload|binding|callcc|caller|catch|chomp|chop|class_eval|class_variables|clone|const_defined\\?|const_get|const_missing|const_set|constants|display|dup|eval|exec|exit|extend|fail|fork|format|freeze|getc|gets|global_variables|gsub|hash|id|included_modules|inspect|instance_eval|instance_method|instance_methods|instance_variable_get|instance_variable_set|instance_variables|lambda|load|local_variables|loop|method|method_missing|methods|module_eval|name|object_id|open|p|print|printf|private_class_method|private_instance_methods|private_methods|proc|protected_instance_methods|protected_methods|public_class_method|public_instance_methods|public_methods|putc|puts|raise|rand|readline|readlines|require|require_relative|scan|select|self|send|set_trace_func|singleton_methods|sleep|split|sprintf|srand|sub|syscall|system|taint|test|throw|to_a|to_s|trace_var|trap|untaint|untrace_var|warn";
const builtins_q = "autoload|block_given|const_defined|eql|equal|frozen|include|instance_of|is_a|iterator|kind_of|method_defined|nil|private_method_defined|protected_method_defined|public_method_defined|respond_to|tainted";
const builtins_b = "chomp|chop|exit|gsub|sub";

const decimal = "(?-mix:[\\d]+(?:_\\d+)*)";
const exp = "(?i-mx:e[+-]?\\d+)";

const Heredoc = struct { tolerant: bool, name: []const u8 };
const Vars = struct { queue: std.ArrayList(Heredoc) = .empty };

fn start(lx: *l.Lex) !void {
    try lx.push("expr_start");
    (try lx.varsAs(Vars)).queue = .empty;
}

/// Ruby's Regexp.escape.
fn rubyEscape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    for (s) |c| {
        switch (c) {
            '#', '$', '(', ')', '*', '+', '-', '.', '?', '[', '\\', ']', '^', '{', '|', '}' => try out.append(a, '\\'),
            ' ' => {
                try out.appendSlice(a, "\\ ");
                continue;
            },
            '\n' => {
                try out.appendSlice(a, "\\n");
                continue;
            },
            '\t' => {
                try out.appendSlice(a, "\\t");
                continue;
            },
            else => {},
        }
        try out.append(a, c);
    }
    return out.items;
}

fn sigil(lx: *l.Lex, m: l.Match) !void {
    const a = lx.a;
    const delim = m.group(2).?;
    const close_raw: []const u8 = if (std.mem.eql(u8, delim, "{")) "}" else if (std.mem.eql(u8, delim, "[")) "]" else if (std.mem.eql(u8, delim, "(")) ")" else if (std.mem.eql(u8, delim, "<")) ">" else delim;
    const open = try rubyEscape(a, delim);
    const close = try rubyEscape(a, close_raw);
    const kind = m.group(1);
    const interp = if (kind) |k| std.mem.indexOfScalar(u8, "rQWxI", k[0]) != null else true;
    var toktype: l.Tok = .str_other;
    if (kind != null and kind.?[0] == 'r') {
        toktype = .str_regex;
        try lx.push("regex_flags");
    }
    try lx.token(toktype, m.text());

    var uniq: []const u8 = if (std.mem.eql(u8, open, close)) open else try std.mem.concat(a, u8, &.{ open, close });
    if (std.mem.eql(u8, open, close) and std.mem.eql(u8, open, "\\#")) uniq = "";
    var rules = std.ArrayList(l.Rule).empty;
    try rules.append(a, r(try std.fmt.allocPrint(a, "\\\\[#{s}\\\\]", .{uniq}), .str_escape));
    if (!std.mem.eql(u8, open, close)) try rules.append(a, rpush(open, toktype));
    try rules.append(a, rp(close, toktype));
    if (interp) {
        try rules.append(a, l.mixin("string_intp_escaped"));
        try rules.append(a, r("#", toktype));
    } else try rules.append(a, r("[\\\\#]", toktype));
    try rules.append(a, rf(try std.fmt.allocPrint(a, "[^#{s}\\\\]+", .{uniq}), l.m_, toktype));
    const st = try a.create(l.State);
    st.* = .{ .name = "sigil", .rules = rules.items };
    try lx.pushState(st);
}

fn heredoc(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.operator, m.group(1));
    try lx.token(.name_constant, try std.mem.concat(lx.a, u8, &.{ m.group(2) orelse "", m.group(3) orelse "", m.group(4) orelse "" }));
    const op = m.group(1).?;
    const tolerant = std.mem.eql(u8, op, "<<-") or std.mem.eql(u8, op, "<<~");
    const v = try lx.varsAs(Vars);
    try v.queue.append(lx.a, .{ .tolerant = tolerant, .name = m.group(3) orelse "" });
    if (!lx.isState("heredoc_queue")) try lx.push("heredoc_queue");
}

fn emptyHeredoc(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.operator, m.group(1));
    try lx.token(.name_constant, try std.mem.concat(lx.a, u8, &.{ m.group(2) orelse "", m.group(3) orelse "" }));
    const op = m.group(1).?;
    const tolerant = std.mem.eql(u8, op, "<<-") or std.mem.eql(u8, op, "<<~");
    const v = try lx.varsAs(Vars);
    try v.queue.append(lx.a, .{ .tolerant = tolerant, .name = "" });
    if (!lx.isState("heredoc_queue")) try lx.push("heredoc_queue");
}

fn toResolve(lx: *l.Lex, m: l.Match) !void {
    _ = m;
    lx.goto("resolve_heredocs");
}

fn testHeredoc(lx: *l.Lex, m: l.Match) !void {
    const v = try lx.varsAs(Vars);
    const first = v.queue.items[0];
    const check = if (first.tolerant) std.mem.trim(u8, m.text(), " \t\r\n\x0b\x0c\x00") else std.mem.trimEnd(u8, m.text(), " \t\r\n\x0b\x0c\x00");
    if (std.mem.eql(u8, check, first.name)) {
        _ = v.queue.orderedRemove(0);
        if (v.queue.items.len == 0) lx.pop(1);
        try lx.token(.name_constant, m.text());
    } else try lx.token(.str_heredoc, m.text());
    lx.pop(1);
}

fn popOnly(lx: *l.Lex, m: l.Match) !void {
    _ = m;
    lx.pop(1);
}

fn funcname(lx: *l.Lex, m: l.Match) !void {
    try lx.groups(m, &.{ .name_class, .operator, .name_function });
    lx.pop(1);
}

fn classParen(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.punctuation, m.text());
    try lx.push("defexpr");
    try lx.push("expr_start");
}

fn classShift(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.operator, m.text());
    lx.goto("expr_start");
}

fn ternaryColonSpace(lx: *l.Lex, m: l.Match) !void {
    try lx.groups(m, &.{ .punctuation, .text });
    lx.goto("expr_start");
}

fn ternaryColon(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.punctuation, m.text());
    lx.goto("expr_start");
}

fn defexprClose(lx: *l.Lex, m: l.Match) !void {
    try lx.groups(m, &.{ .punctuation, .operator });
    lx.pop(1);
}

fn ternary(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.punctuation, m.text());
    try lx.push("ternary");
    try lx.push("expr_start");
}

fn methodCallOp(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.operator, m.text());
    lx.goto("expr_start");
}

fn toSpaced(lx: *l.Lex, m: l.Match) !void {
    _ = m;
    lx.goto("method_call_spaced");
}

fn toSlashRegex(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.str_regex, m.text());
    lx.goto("slash_regex");
}

fn spacedText(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.text, m.text());
    lx.goto("expr_start");
}

fn sigilOther(lx: *l.Lex, m: l.Match) !void {
    try lx.groups(m, &.{ .text, .str_other });
    lx.pop(1);
}

fn toRegexFlags(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.str_regex, m.text());
    lx.goto("regex_flags");
}

fn simple(comptime name: []const u8, comptime tok: l.Tok, comptime fin: []const u8) l.State {
    return .{ .name = "simple_" ++ name, .rules = &.{
        l.mixin("string_intp_escaped"),
        rf("[^\\\\" ++ fin ++ "#]+", l.m_, tok),
        r("[\\\\#]", tok),
        rp(fin, tok),
    } };
}

pub const def = l.Def{
    .tag = "ruby",
    .aliases = &.{"rb"},
    .start = start,
    .states = &.{
        .{ .name = "symbols", .rules = &.{
            rf(
                \\
                \\          :  # initial :
                \\          @{0,2} # optional ivar, for :@foo and :@@foo
                \\          [\p{Ll}_]\p{Word}*[!?]? # the symbol
                \\        
            , l.ix_, .str_symbol),
            r(":(?:\\*\\*|[-+]@|[/\\%&\\|^`~]|\\[\\]=?|<<|>>|<=?>|<=?|===?)", .str_symbol),
            r(":'(\\\\\\\\|\\\\'|[^'])*'", .str_symbol),
            rn(":\"", .str_symbol, "simple_sym"),
        } },
        .{ .name = "sigil_strings", .rules = &.{
            rc("%([rqswQWxiI])?([^\\p{Word}\\s])", sigil),
        } },
        .{ .name = "strings", .rules = &.{
            l.mixin("symbols"),
            rn("\\b[\\p{Ll}_]\\p{Word}*?[?!]?:\\s+", .str_symbol, "expr_start"),
            r("'(\\\\\\\\|\\\\'|[^'])*'", .str_single),
            rn("\"", .str_double, "simple_string"),
            rn("(?<!\\.)`", .str_backtick, "simple_backtick"),
        } },
        .{ .name = "regex_flags", .rules = &.{
            rp("[mixounse]*", .str_regex),
        } },
        simple("string", .str_double, "\""),
        simple("sym", .str_symbol, "\""),
        simple("backtick", .str_backtick, "`"),
        .{ .name = "whitespace", .rules = &.{
            l.mixin("inline_whitespace"),
            rfn("\\n\\s*", l.m_, .text, "expr_start"),
            r("#.*$", .comment_single),
            rf("=begin\\b.*?\\n=end\\b", l.m_, .comment_multiline),
        } },
        .{ .name = "inline_whitespace", .rules = &.{
            r("[ \\t\\r]+", .text),
        } },
        .{ .name = "root", .rules = &.{
            l.mixin("whitespace"),
            rn("__END__", .comment_preproc, "end_part"),
            r("0_?[0-7]+(?:_[0-7]+)*", .num_oct),
            r("0x[0-9A-Fa-f]+(?:_[0-9A-Fa-f]+)*", .num_hex),
            r("0b[01]+(?:_[01]+)*", .num_bin),
            r(decimal ++ "(?:\\." ++ decimal ++ exp ++ "?|" ++ exp ++ ")", .num_float),
            r(decimal, .num_integer),
            rf("@@[\\p{Ll}_]\\p{Word}*", l.i_, .name_variable_class),
            rf("@[\\p{Ll}_]\\p{Word}*", l.i_, .name_variable_instance),
            r("\\$\\p{Word}+", .name_variable_global),
            r("\\$[!@&`'+~=/\\\\,;.<>_*\\$?:\"]", .name_variable_global),
            r("\\$-[0adFiIlpvw]", .name_variable_global),
            r("::", .operator),
            l.mixin("strings"),
            rn("(?:" ++ keywords ++ ")(?=\\W|$)", .keyword, "expr_start"),
            rn("(?:" ++ keywords_pseudo ++ ")\\b", .keyword_pseudo, "expr_start"),
            rn("(not|and|or)\\b", .operator_word, "expr_start"),
            rfg_(
                \\
                \\          (module)
                \\          (\s+)
                \\          ([\p{L}_][\p{L}0-9_]*(::[\p{L}_][\p{L}0-9_]*)*)
                \\        
            ),
            rgn("(def\\b)(\\s*)", &.{ .keyword, .text }, "funcname"),
            rgn("(class\\b)(\\s*)", &.{ .keyword, .text }, "classname"),
            rn("(?:" ++ builtins_q ++ ")[?]", .name_builtin, "expr_start"),
            rn("(?:" ++ builtins_b ++ ")!", .name_builtin, "expr_start"),
            rn("(?<!\\.)(?:" ++ builtins_g ++ ")\\b", .name_builtin, "method_call"),
            l.mixin("has_heredocs"),
            rn("\\.{2,3}", .operator, "expr_start"),
            rn("[\\p{Lu}][\\p{L}0-9_]*", .name_constant, "method_call"),
            rgn("(\\.|::)(\\s*)([\\p{Ll}_]\\p{Word}*[!?]?|[*%&^`~+-\\/\\[<>=])", &.{ .punctuation, .text, .name_function }, "method_call"),
            rn("[\\p{L}_]\\p{Word}*[?!]", .name, "expr_start"),
            rn("[\\p{L}_]\\p{Word}*", .name, "method_call"),
            rn("\\*\\*|<<?|>>?|>=|<=|<=>|=~|={3}|!~|&&?|\\|\\||\\.", .operator, "expr_start"),
            rn("[-+\\/*%=<>&!^|~]=?", .operator, "expr_start"),
            rc("[?]", ternary),
            rn("[\\[({,:\\\\;/]", .punctuation, "expr_start"),
            r("[\\])}]", .punctuation),
        } },
        .{ .name = "has_heredocs", .rules = &.{
            rc("(?<!\\p{Word})(<<[-~]?)([\"`']?)([\\p{L}_]\\p{Word}*)(\\2)", heredoc),
            rc("(<<[-~]?)([\"'])(\\2)", emptyHeredoc),
        } },
        .{ .name = "heredoc_queue", .rules = &.{
            rc("(?=\\n)", toResolve),
            l.mixin("root"),
        } },
        .{ .name = "resolve_heredocs", .rules = &.{
            l.mixin("string_intp_escaped"),
            rn("\\n", .str_heredoc, "test_heredoc"),
            r("[#\\\\\\n]", .str_heredoc),
            r("[^#\\\\\\n]+", .str_heredoc),
        } },
        .{ .name = "test_heredoc", .rules = &.{
            rc("[^#\\\\\\n]*$", testHeredoc),
            rc("", popOnly),
        } },
        .{ .name = "funcname", .rules = &.{
            r("\\s+", .text),
            rn("\\(", .punctuation, "defexpr"),
            rfc(
                \\
                \\          (?:([\p{L}_]\p{Word}*)(\.))?
                \\          (
                \\            [\p{L}_]\p{Word}*[!?]? |
                \\            \*\*? | [-+]@? | [/%&\|^`~] | \[\]=? |
                \\            <=>? | <<? | >>? | >= | ===?
                \\          )
                \\        
            , l.x_, funcname),
            rc("", popOnly),
        } },
        .{ .name = "classname", .rules = &.{
            r("\\s+", .text),
            r("\\p{Word}+(::\\p{Word}+)+", .name_class),
            rc("\\(", classParen),
            rc("<<", classShift),
            rp("[\\p{Lu}_]\\p{Word}*", .name_class),
            rc("", popOnly),
        } },
        .{ .name = "ternary", .rules = &.{
            rc("(:)(\\s+)", ternaryColonSpace),
            rc(":(?![^#\\n]*?[:\\\\])", ternaryColon),
            l.mixin("root"),
        } },
        .{ .name = "defexpr", .rules = &.{
            rc("(\\))(\\.|::)?", defexprClose),
            rc("\\(", classParen),
            l.mixin("root"),
        } },
        .{ .name = "in_interp", .rules = &.{
            rp("}", .str_interpol),
            l.mixin("root"),
        } },
        .{ .name = "string_intp", .rules = &.{
            rn("[#][{]", .str_interpol, "in_interp"),
            rf("#(@@?|\\$)[\\p{Ll}_]\\p{Word}*", l.i_, .str_interpol),
        } },
        .{ .name = "string_intp_escaped", .rules = &.{
            l.mixin("string_intp"),
            r("\\\\([\\\\abefnrstv#\"']|x[a-fA-F0-9]{1,2}|[0-7]{1,3})", .str_escape),
            r("\\\\.", .str_escape),
        } },
        .{ .name = "method_call", .rules = &.{
            rc("/|%", methodCallOp),
            rc("(?=\\n)", popOnly),
            rc("", toSpaced),
        } },
        .{ .name = "method_call_spaced", .rules = &.{
            l.mixin("whitespace"),
            rc("[%/]=", methodCallOp),
            rc("(/)(?=\\S|\\s*/)", toSlashRegex),
            l.mixin("sigil_strings"),
            rc("(?=\\s*/)", popOnly),
            rc("\\s+", spacedText),
            rc("", popOnly),
        } },
        .{ .name = "expr_start", .rules = &.{
            l.mixin("inline_whitespace"),
            rc("/", toSlashRegex),
            rfp(
                \\
                \\          [?](\\[MC]-)*     # modifiers
                \\          (\\([\\abefnrstv\#"']|x[a-fA-F0-9]{1,2}|[0-7]{1,3})|\S)
                \\          (?!\p{Word})
                \\        
            , l.x_, .str_char),
            rc("(\\s*)(%[rqswQWxiI]? \\S* )", sigilOther),
            l.mixin("sigil_strings"),
            rc("", popOnly),
        } },
        .{ .name = "slash_regex", .rules = &.{
            l.mixin("string_intp"),
            r("\\\\\\\\", .str_regex),
            r("\\\\/", .str_regex),
            r("[\\\\#]", .str_regex),
            rf("[^\\\\/#]+", l.m_, .str_regex),
            rc("/", toRegexFlags),
        } },
        .{ .name = "end_part", .rules = &.{
            rfp(".+", l.m_, .comment_preproc),
        } },
    },
};

fn rfg_(comptime re: []const u8) l.Rule {
    return l.rfg(re, l.x_, &.{ .keyword, .text, .name_namespace });
}

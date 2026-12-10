//! Rouge's shell lexer (rouge/lexers/shell.rb).
const std = @import("std");
const l = @import("../lexer.zig");
const r = l.r;
const rn = l.rn;
const rp = l.rp;
const rg = l.rg;
const rc = l.rc;
const rpush = l.rpush;

const keywords = l.alt(&.{ "if", "fi", "else", "while", "do", "done", "for", "then", "return", "function", "select", "continue", "until", "esac", "elif", "in" });

const builtins = l.alt(&.{
    "alias",     "bg",        "bind",      "break",    "builtin", "caller",   "cd",       "command",  "compgen",
    "complete",  "declare",   "dirs",      "disown",   "enable",  "eval",     "exec",     "exit",     "export",
    "false",     "fc",        "fg",        "getopts",  "hash",    "help",     "history",  "jobs",     "let",
    "local",     "logout",    "mapfile",   "popd",     "pushd",   "pwd",      "read",     "readonly", "set",
    "shift",     "shopt",     "source",    "suspend",  "test",    "time",     "times",    "trap",     "true",
    "type",      "typeset",   "ulimit",    "umask",    "unalias", "unset",    "wait",     "cat",      "tac",
    "nl",        "od",        "base32",    "base64",   "fmt",     "pr",       "fold",     "head",     "tail",
    "split",     "csplit",    "wc",        "sum",      "cksum",   "b2sum",    "md5sum",   "sha1sum",  "sha224sum",
    "sha256sum", "sha384sum", "sha512sum", "sort",     "shuf",    "uniq",     "comm",     "ptx",      "tsort",
    "cut",       "paste",     "join",      "tr",       "expand",  "unexpand", "ls",       "dir",      "vdir",
    "dircolors", "cp",        "dd",        "install",  "mv",      "rm",       "shred",    "link",     "ln",
    "mkdir",     "mkfifo",    "mknod",     "readlink", "rmdir",   "unlink",   "chown",    "chgrp",    "chmod",
    "touch",     "df",        "du",        "stat",     "sync",    "truncate", "echo",     "printf",   "yes",
    "expr",      "tee",       "basename",  "dirname",  "pathchk", "mktemp",   "realpath", "pwd",      "stty",
    "printenv",  "tty",       "id",        "logname",  "whoami",  "groups",   "users",    "who",      "date",
    "arch",      "nproc",     "uname",     "hostname", "hostid",  "uptime",   "chcon",    "runcon",   "chroot",
    "env",       "nice",      "nohup",     "stdbuf",   "timeout", "kill",     "sleep",    "factor",   "numfmt",
    "seq",       "tar",       "grep",      "sudo",     "awk",     "sed",      "gzip",     "gunzip",
});

const Vars = struct { heredoc: []const u8 = "" };

fn heredocStart(lx: *l.Lex, m: l.Match) !void {
    try lx.groups(m, &.{ .operator, .text, .str_heredoc, .str_heredoc, .name_constant, .str_heredoc });
    (try lx.varsAs(Vars)).heredoc = m.group(5).?;
    try lx.push("heredoc");
}

fn heredocLine(lx: *l.Lex, m: l.Match) !void {
    if (std.mem.eql(u8, m.group(1).?, (try lx.varsAs(Vars)).heredoc)) {
        try lx.token(.name_constant, m.text());
        lx.pop(2);
    } else try lx.token(.str_heredoc, m.text());
}

fn popOnly(lx: *l.Lex, m: l.Match) !void {
    _ = m;
    lx.pop(1);
}

pub const def = l.Def{
    .tag = "shell",
    .aliases = &.{ "bash", "zsh", "ksh", "sh" },
    .states = &.{
        .{ .name = "basic", .rules = &.{
            r("#.*$", .comment),
            r("\\b(" ++ keywords ++ ")\\s*\\b", .keyword),
            rn("\\bcase\\b", .keyword, "case"),
            r("\\b(" ++ builtins ++ ")\\s*\\b(?!(\\.|-))", .name_builtin),
            r("[.](?=\\s)", .name_builtin),
            rg("(\\b\\w+)(=)", &.{ .name_variable, .operator }),
            r("[\\[\\]{}()!=>]", .operator),
            r("&&|\\|\\|", .operator),
            r("<<<", .operator),
            rc("(<<-?)(\\s*)(['\"]?)(\\\\?)(\\w+)(\\3)", heredocStart),
        } },
        .{ .name = "heredoc", .rules = &.{
            rn("\\n", .str_heredoc, "heredoc_nl"),
            r("[^$\\n\\\\]+", .str_heredoc),
            l.mixin("interp"),
            r("[$]", .str_heredoc),
        } },
        .{ .name = "heredoc_nl", .rules = &.{
            rc("\\s*(\\w+)\\s*\\n", heredocLine),
            rc("", popOnly),
        } },
        .{ .name = "double_quotes", .rules = &.{
            rp("(?:\\$#?)?\"", .str_double),
            l.mixin("interp"),
            r("[^\"`\\\\$]+", .str_double),
        } },
        .{ .name = "ansi_string", .rules = &.{
            r("\\\\.", .str_escape),
            r("[^\\\\']+", .str_single),
            l.mixin("single_quotes"),
        } },
        .{ .name = "single_quotes", .rules = &.{
            rp("'", .str_single),
            r("[^']+", .str_single),
        } },
        .{ .name = "data", .rules = &.{
            r("\\s+", .text),
            r("\\\\.", .str_escape),
            rn("\\$?\"", .str_double, "double_quotes"),
            rn("\\$'", .str_single, "ansi_string"),
            rn("'", .str_single, "single_quotes"),
            r("\\*", .keyword),
            r(";", .punctuation),
            r("--?[\\w-]+", .name_tag),
            r("[^=\\*\\s{}()$\"'`;\\\\<]+", .text),
            r("\\d+(?= |\\Z)", .num),
            r("<", .text),
            l.mixin("interp"),
        } },
        .{ .name = "curly", .rules = &.{
            rp("}", .keyword),
            r(":-", .keyword),
            r("[a-zA-Z0-9_]+", .name_variable),
            r("[^}:\"`'$]+", .punctuation),
            l.mixin("root"),
        } },
        .{ .name = "paren_interp", .rules = &.{
            rp("\\)", .str_interpol),
            rn("\\(", .operator, "paren_inner"),
            l.mixin("root"),
        } },
        .{ .name = "paren_inner", .rules = &.{
            rpush("\\(", .operator),
            rp("\\)", .operator),
            l.mixin("root"),
        } },
        .{ .name = "math", .rules = &.{
            rp("\\)\\)", .keyword),
            r("[-+*/%^|&!]|\\*\\*|\\|\\|", .operator),
            r("\\d+(#\\w+)?", .num),
            l.mixin("root"),
        } },
        .{ .name = "case", .rules = &.{
            rp("\\besac\\b", .keyword),
            r("\\|", .punctuation),
            rn("\\)", .punctuation, "case_stanza"),
            l.mixin("root"),
        } },
        .{ .name = "case_stanza", .rules = &.{
            rp(";;", .punctuation),
            l.mixin("root"),
        } },
        .{ .name = "backticks", .rules = &.{
            rp("`", .str_backtick),
            l.mixin("root"),
        } },
        .{ .name = "interp", .rules = &.{
            r("\\\\$", .str_escape),
            r("\\\\.", .str_escape),
            rn("\\$\\(\\(", .keyword, "math"),
            rn("\\$\\(", .str_interpol, "paren_interp"),
            rn("\\${#?", .keyword, "curly"),
            rn("`", .str_backtick, "backticks"),
            r("\\$#?(\\w+|.)", .name_variable),
            r("\\$[*@]", .name_variable),
        } },
        .{ .name = "root", .rules = &.{
            l.mixin("basic"),
            l.mixin("data"),
        } },
    },
};

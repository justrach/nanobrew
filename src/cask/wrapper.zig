// nanobrew — Homebrew `command_wrapper` scripts
//
// Generates the executable Homebrew writes under
// `.homebrew-command-wrappers/<name>` and links into prefix/bin.
const std = @import("std");
const PostField = @import("../api/cask.zig").PostField;
const paths = @import("../platform/paths.zig");

pub const dir_name = ".homebrew-command-wrappers";

pub const Wrapper = struct {
    name: []const u8,
    executable: []const u8,
    args: []const []const u8,
    env: []const PostField,
    content: []const u8,
};

pub fn relativePath(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_name, name });
}

/// Homebrew writes these scripts with `$HOMEBREW_PREFIX` and `$APPDIR` still
/// in the metadata. Expand them to nanobrew's prefix and /Applications.
pub fn rewritePlaceholders(alloc: std.mem.Allocator, text: []const u8, prefix: []const u8, appdir: []const u8) ![]u8 {
    const with_prefix = try replaceAll(alloc, text, "$HOMEBREW_PREFIX", prefix);
    defer alloc.free(with_prefix);
    return replaceAll(alloc, with_prefix, "$APPDIR", appdir);
}

pub fn render(alloc: std.mem.Allocator, wrapper: Wrapper, prefix: []const u8, appdir: []const u8) ![]u8 {
    if (!safeCommandName(wrapper.name)) return error.UnsafePath;
    if (wrapper.content.len > 0) {
        if (wrapper.executable.len > 0 or wrapper.args.len > 0 or wrapper.env.len > 0) return error.InvalidCommandWrapper;
        return rewritePlaceholders(alloc, wrapper.content, prefix, appdir);
    }
    if (wrapper.executable.len == 0) return error.InvalidCommandWrapper;
    for (wrapper.env) |pair| if (!safeEnvKey(pair.key)) return error.UnsafePath;

    const executable = try rewritePlaceholders(alloc, wrapper.executable, prefix, appdir);
    defer alloc.free(executable);
    const quoted_exe = try quoteDouble(alloc, executable);
    defer alloc.free(quoted_exe);

    var args: std.ArrayList(u8) = .empty;
    defer args.deinit(alloc);
    for (wrapper.args) |arg| {
        const rewritten = try rewritePlaceholders(alloc, arg, prefix, appdir);
        defer alloc.free(rewritten);
        const quoted = try quoteSingle(alloc, rewritten);
        defer alloc.free(quoted);
        try args.append(alloc, ' ');
        try args.appendSlice(alloc, quoted);
    }

    var env_export: std.ArrayList(u8) = .empty;
    defer env_export.deinit(alloc);
    for (wrapper.env) |pair| {
        const rewritten = try rewritePlaceholders(alloc, pair.value, prefix, appdir);
        defer alloc.free(rewritten);
        const quoted = try quoteDouble(alloc, rewritten);
        defer alloc.free(quoted);
        try env_export.appendSlice(alloc, pair.key);
        try env_export.appendSlice(alloc, "=");
        try env_export.appendSlice(alloc, quoted);
        try env_export.append(alloc, ' ');
    }

    return std.fmt.allocPrint(alloc, "#!/bin/bash\n{s}exec {s}{s} \"$@\"\n", .{
        env_export.items,
        quoted_exe,
        args.items,
    });
}

pub fn safeCommandName(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (std.mem.indexOfAny(u8, name, "/\\\x00") != null) return false;
    return true;
}

fn safeEnvKey(key: []const u8) bool {
    if (key.len == 0) return false;
    if (!std.ascii.isAlphabetic(key[0]) and key[0] != '_') return false;
    for (key[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

fn replaceAll(alloc: std.mem.Allocator, text: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    if (needle.len == 0 or std.mem.indexOf(u8, text, needle) == null) {
        return alloc.dupe(u8, text);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var rest = text;
    while (std.mem.indexOf(u8, rest, needle)) |idx| {
        try out.appendSlice(alloc, rest[0..idx]);
        try out.appendSlice(alloc, replacement);
        rest = rest[idx + needle.len ..];
    }
    try out.appendSlice(alloc, rest);
    return out.toOwnedSlice(alloc);
}

fn quoteDouble(alloc: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '"');
    for (value) |c| {
        switch (c) {
            '\\', '"', '$', '`' => try out.append(alloc, '\\'),
            else => {},
        }
        try out.append(alloc, c);
    }
    try out.append(alloc, '"');
    return out.toOwnedSlice(alloc);
}

fn quoteSingle(alloc: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '\'');
    for (value) |c| {
        if (c == '\'') {
            try out.appendSlice(alloc, "'\\''");
        } else {
            try out.append(alloc, c);
        }
    }
    try out.append(alloc, '\'');
    return out.toOwnedSlice(alloc);
}

const testing = std.testing;

test "render - executable with env (antigravity-cli)" {
    const script = try render(testing.allocator, .{
        .name = "agy",
        .executable = "$HOMEBREW_PREFIX/Caskroom/antigravity-cli/1.5.18,1/antigravity",
        .args = &.{},
        .env = &.{.{ .key = "AGY_CLI_DISABLE_AUTO_UPDATE", .value = "true" }},
        .content = "",
    }, paths.PREFIX, "/Applications");
    defer testing.allocator.free(script);
    try testing.expectEqualStrings(
        "#!/bin/bash\nAGY_CLI_DISABLE_AUTO_UPDATE=\"true\" exec \"/opt/nanobrew/prefix/Caskroom/antigravity-cli/1.5.18,1/antigravity\" \"$@\"\n",
        script,
    );
}

test "render - executable with args" {
    const script = try render(testing.allocator, .{
        .name = "prince",
        .executable = "$APPDIR/Prince.app/Contents/MacOS/prince",
        .args = &.{ "--no-network", "it's" },
        .env = &.{},
        .content = "",
    }, paths.PREFIX, "/Applications");
    defer testing.allocator.free(script);
    try testing.expectEqualStrings(
        "#!/bin/bash\nexec \"/Applications/Prince.app/Contents/MacOS/prince\" '--no-network' 'it'\\''s' \"$@\"\n",
        script,
    );
}

test "render - content is rewritten verbatim (gogs)" {
    const script = try render(testing.allocator, .{
        .name = "gogs",
        .executable = "",
        .args = &.{},
        .env = &.{},
        .content = "#!/bin/sh\ncd '$HOMEBREW_PREFIX/Caskroom/gogs/0.14.4/gogs' && ./gogs \"$@\"\n",
    }, paths.PREFIX, "/Applications");
    defer testing.allocator.free(script);
    try testing.expectEqualStrings(
        "#!/bin/sh\ncd '/opt/nanobrew/prefix/Caskroom/gogs/0.14.4/gogs' && ./gogs \"$@\"\n",
        script,
    );
}

test "render - rejects path-shaped names and mixed content/executable" {
    try testing.expectError(error.UnsafePath, render(testing.allocator, .{
        .name = "../agy",
        .executable = "/bin/true",
        .args = &.{},
        .env = &.{},
        .content = "",
    }, paths.PREFIX, "/Applications"));
    try testing.expectError(error.InvalidCommandWrapper, render(testing.allocator, .{
        .name = "agy",
        .executable = "/bin/true",
        .args = &.{},
        .env = &.{},
        .content = "#!/bin/sh\n",
    }, paths.PREFIX, "/Applications"));
}

test "relativePath matches Homebrew's wrapper layout" {
    const path = try relativePath(testing.allocator, "agy");
    defer testing.allocator.free(path);
    try testing.expectEqualStrings(".homebrew-command-wrappers/agy", path);
}

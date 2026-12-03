// nanobrew — Cask install/remove pipeline
//
// Handles downloading, mounting/extracting, and installing macOS .app/.dmg/.pkg bundles.
// Apps are installed to /Applications/, binaries symlinked to prefix/bin/.

const std = @import("std");
const Cask = @import("../api/cask.zig").Cask;
const Artifact = @import("../api/cask.zig").Artifact;
const PostField = @import("../api/cask.zig").PostField;
const DownloadFormat = @import("../api/cask.zig").DownloadFormat;
const paths = @import("../platform/paths.zig");
const fetch = @import("../net/fetch.zig");
const telemetry = @import("../telemetry/client.zig");
const ownedBinary = @import("upgrade.zig").ownedBinary;
const command_wrapper = @import("wrapper.zig");
const builtin = @import("builtin");

test {
    _ = command_wrapper;
}

const PREFIX = paths.PREFIX;
const CASKROOM_DIR = paths.CASKROOM_DIR;
const CACHE_TMP = paths.TMP_DIR;
const APPLICATIONS_DIR = "/Applications";
const ZIP_LIST_STDOUT_LIMIT = 8 * 1024 * 1024;
const CASK_DOWNLOAD_ATTEMPTS = 3;
const CASK_DOWNLOAD_RETRY_BASE_MS = 250;

// Darwin extended-attribute syscall used in place of spawning `/usr/bin/xattr`
// for the common non-recursive quarantine-removal path.
extern "c" fn removexattr(path: [*:0]const u8, name: [*:0]const u8, options: c_int) c_int;

pub const DestinationConflict = struct {
    kind: []const u8,
    path: []const u8,
};

pub fn firstAppInstallConflict(io: std.Io, cask: Cask) !?[]const u8 {
    return firstAppInstallConflictIn(io, APPLICATIONS_DIR, &cask);
}

pub fn firstInstallConflict(io: std.Io, cask: Cask, conflict_buf: []u8) !?DestinationConflict {
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else null;
    return firstInstallConflictIn(io, APPLICATIONS_DIR, home, &cask, conflict_buf);
}

/// The version of this cask's payload physically present under `caskroom_dir`
/// (a `<caskroom_dir>/<token>/<version>` directory), written into `result_buf`.
/// Prefers an exact match for `want_version`; otherwise returns the first
/// version directory found. Returns null when nanobrew owns no payload for the
/// token (i.e. a foreign, manually-installed app it must not adopt).
///
/// Used to recover an interrupted install (issue #302): when the destination
/// already exists and the DB lost the record, the caller adopts the payload
/// under its REAL on-disk version, never the freshly-fetched API version
/// (which may be newer and would freeze `nb upgrade` on a stale payload).
/// `caskroom_dir` may be absolute (production) or relative (tests); access
/// goes through the cwd handle, which accepts both.
/// Canonical cask identities from third-party taps can contain slashes, while
/// Caskroom always uses the final token component as its filesystem directory.
pub fn filesystemToken(token: []const u8) ?[]const u8 {
    const basename = if (std.mem.lastIndexOfScalar(u8, token, '/')) |idx|
        token[idx + 1 ..]
    else
        token;
    if (basename.len == 0 or std.mem.eql(u8, basename, ".") or std.mem.eql(u8, basename, "..")) return null;
    for (basename) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '@' and c != '+' and c != '_' and c != '.' and c != '-') return null;
    }
    return basename;
}

pub fn ownedCaskVersionOnDisk(
    io: std.Io,
    caskroom_dir: []const u8,
    token: []const u8,
    want_version: []const u8,
    result_buf: *[256]u8,
) ?[]const u8 {
    // Third-party tap tokens may contain slashes ("indaco/tap/sley"); the
    // Caskroom dir uses only the basename, matching installCask above.
    const safe_token = filesystemToken(token) orelse return null;

    // Exact version match first (the common adopt case).
    var exact_buf: [1024]u8 = undefined;
    if (std.fmt.bufPrint(&exact_buf, "{s}/{s}/{s}", .{ caskroom_dir, safe_token, want_version })) |exact| {
        if (std.Io.Dir.cwd().access(io, exact, .{})) |_| {
            if (want_version.len <= result_buf.len) {
                @memcpy(result_buf[0..want_version.len], want_version);
                return result_buf[0..want_version.len];
            }
        } else |_| {}
    } else |_| {}

    // Otherwise adopt whatever version directory is physically present.
    var token_buf: [1024]u8 = undefined;
    const token_dir = std.fmt.bufPrint(&token_buf, "{s}/{s}", .{ caskroom_dir, safe_token }) catch return null;
    var dir = std.Io.Dir.cwd().openDir(io, token_dir, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (entry.name.len > result_buf.len) continue;
        @memcpy(result_buf[0..entry.name.len], entry.name);
        return result_buf[0..entry.name.len];
    }
    return null;
}

/// The `<Caskroom>/<token>/<version>` dir an install writes into.
/// Paths may be absolute (production) or relative (tests).
const CaskroomEntry = struct {
    token_dir: []const u8,
    version_dir: []const u8,
    /// False when the version dir already held an earlier install's payload.
    disposable: bool,

    fn open(io: std.Io, token_dir: []const u8, version_dir: []const u8) !CaskroomEntry {
        const cwd = std.Io.Dir.cwd();
        cwd.createDir(io, token_dir, .default_dir) catch {};
        cwd.access(io, token_dir, .{ .write = true }) catch return error.CaskroomUnavailable;
        const created = if (cwd.createDir(io, version_dir, .default_dir)) |_| true else |_| false;
        const entry: CaskroomEntry = .{
            .token_dir = token_dir,
            .version_dir = version_dir,
            // An empty leftover (a failed install from before this cleanup
            // existed) holds no payload, so it is safe to remove as well.
            .disposable = created or dirIsEmpty(io, version_dir),
        };
        errdefer entry.discard(io);
        cwd.access(io, version_dir, .{ .write = true }) catch return error.CaskroomUnavailable;
        return entry;
    }

    /// Undo a failed install. ownedCaskVersionOnDisk takes any version dir as
    /// proof that nanobrew installed the app, so a failure must not leave one.
    fn discard(self: CaskroomEntry, io: std.Io) void {
        if (!self.disposable) return;
        std.Io.Dir.cwd().deleteTree(io, self.version_dir) catch {};
        std.Io.Dir.cwd().deleteDir(io, self.token_dir) catch {}; // only when empty
    }

    fn dirIsEmpty(io: std.Io, path: []const u8) bool {
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return false;
        defer dir.close(io);
        var iter = dir.iterate();
        return (iter.next(io) catch return false) == null;
    }
};

pub fn installCask(alloc: std.mem.Allocator, io: std.Io, cask: Cask) !void {
    const lib_io = io;

    if (comptime builtin.os.tag == .linux) {
        std.Io.File.stderr().writeStreamingAll(lib_io, "nb: casks are not supported on Linux yet\n") catch {};
        return error.CaskNotSupported;
    }

    const trace_enabled = caskTraceEnabled();
    const total_timer = TraceTimer.start(trace_enabled);

    var conflict_buf: [1024]u8 = undefined;
    if (try firstInstallConflict(lib_io, cask, &conflict_buf)) |conflict| {
        writeDestinationConflict(lib_io, conflict.kind, conflict.path);
        return error.DestinationAlreadyExists;
    }

    // For third-party taps, cask.token may contain slashes (e.g. "indaco/tap/sley").
    // Use only the basename for filesystem paths to avoid creating nested directories.
    const safe_token = filesystemToken(cask.token) orelse return error.UnsafeToken;

    // 1. Download artifact
    const format = cask.downloadFormat();
    const ext: []const u8 = switch (format) {
        .dmg => ".dmg",
        .zip => ".zip",
        .pkg => ".pkg",
        .tar_gz => ".tar.gz",
        .tar_xz => ".tar.xz",
        .shell_script => ".sh",
        .binary => "",
        .unknown => ".dmg", // try dmg as default
    };
    var dl_buf: [512]u8 = undefined;
    const dl_path = std.fmt.bufPrint(&dl_buf, "{s}/{s}{s}", .{ CACHE_TMP, safe_token, ext }) catch return error.PathTooLong;

    var phase_timer = TraceTimer.start(trace_enabled);
    var telemetry_event = telemetry.DownloadEvent.start(.cask, cask.token);
    const downloaded = downloadArtifact(alloc, io, cask.url, dl_path, cask) catch |err| {
        telemetry_event.fail();
        return err;
    };
    if (downloaded) telemetry_event.succeed(telemetry.fileSize(dl_path));
    traceCaskPhase(trace_enabled, cask.token, "download", phase_timer.read());

    // 2. Create Caskroom entry
    phase_timer = TraceTimer.start(trace_enabled);
    var caskroom_buf: [512]u8 = undefined;
    const caskroom_path = cask.caskroomPath(&caskroom_buf);
    std.Io.Dir.createDirAbsolute(lib_io, CASKROOM_DIR, .default_dir) catch {};
    std.Io.Dir.accessAbsolute(lib_io, CASKROOM_DIR, .{ .write = true }) catch return error.CaskroomUnavailable;
    var token_dir_buf: [512]u8 = undefined;
    const token_dir = std.fmt.bufPrint(&token_dir_buf, "{s}/{s}", .{ CASKROOM_DIR, safe_token }) catch return error.PathTooLong;
    const caskroom_entry = try CaskroomEntry.open(lib_io, token_dir, caskroom_path);
    errdefer caskroom_entry.discard(lib_io);
    traceCaskPhase(trace_enabled, cask.token, "caskroom", phase_timer.read());

    // 3. Mount/extract based on format
    var mount_point_buf: [512]u8 = undefined;
    var mount_point: ?[]const u8 = null;
    var temp_extract_dir: ?[]const u8 = null;
    var temp_extract_buf: [512]u8 = undefined;

    defer {
        const cleanup_timer = TraceTimer.start(trace_enabled);
        // Cleanup: unmount dmg
        if (mount_point) |mp| {
            unmountDmg(alloc, io, mp);
        }
        // Cleanup: remove temp extract dir
        if (temp_extract_dir) |td| {
            std.Io.Dir.cwd().deleteTree(lib_io, td) catch {};
        }
        // Cleanup: remove downloaded file
        std.Io.Dir.deleteFileAbsolute(lib_io, dl_path) catch {};
        traceCaskPhase(trace_enabled, cask.token, "cleanup", cleanup_timer.read());
        traceCaskPhase(trace_enabled, cask.token, "installer_total", total_timer.read());
    }

    switch (format) {
        .dmg => {
            phase_timer = TraceTimer.start(trace_enabled);
            // Remove Gatekeeper quarantine from .dmg before mounting
            if (comptime builtin.os.tag == .macos) {
                clearQuarantineIfPresent(alloc, lib_io, dl_path, false);
            }
            mount_point = try mountDmg(alloc, io, dl_path, &mount_point_buf);
            traceCaskPhase(trace_enabled, cask.token, "mount_dmg", phase_timer.read());
        },
        .unknown => {
            if (comptime builtin.os.tag == .macos) {
                clearQuarantineIfPresent(alloc, lib_io, dl_path, false);
            }
            phase_timer = TraceTimer.start(trace_enabled);
            mount_point = mountDmg(alloc, io, dl_path, &mount_point_buf) catch null;
            traceCaskPhase(trace_enabled, cask.token, if (mount_point != null) "mount_dmg" else "probe_dmg", phase_timer.read());
            if (mount_point == null) {
                const tmp_dir = std.fmt.bufPrint(&temp_extract_buf, "{s}/{s}-extract", .{ CACHE_TMP, safe_token }) catch return error.PathTooLong;
                try std.Io.Dir.cwd().deleteTree(lib_io, tmp_dir);
                try std.Io.Dir.createDirAbsolute(lib_io, tmp_dir, .default_dir);
                temp_extract_dir = tmp_dir;
                phase_timer = TraceTimer.start(trace_enabled);
                extractZip(alloc, io, dl_path, tmp_dir) catch {
                    std.Io.Dir.cwd().deleteTree(lib_io, tmp_dir) catch {};
                    return error.UnsupportedArchive;
                };
                traceCaskPhase(trace_enabled, cask.token, "extract_zip", phase_timer.read());
            }
        },
        .zip => {
            const tmp_dir = std.fmt.bufPrint(&temp_extract_buf, "{s}/{s}-extract", .{ CACHE_TMP, safe_token }) catch return error.PathTooLong;
            try std.Io.Dir.cwd().deleteTree(lib_io, tmp_dir);
            try std.Io.Dir.createDirAbsolute(lib_io, tmp_dir, .default_dir);
            temp_extract_dir = tmp_dir;
            phase_timer = TraceTimer.start(trace_enabled);
            try extractZip(alloc, io, dl_path, tmp_dir);
            traceCaskPhase(trace_enabled, cask.token, "extract_zip", phase_timer.read());
        },
        .tar_gz => {
            const tmp_dir = std.fmt.bufPrint(&temp_extract_buf, "{s}/{s}-extract", .{ CACHE_TMP, safe_token }) catch return error.PathTooLong;
            try std.Io.Dir.cwd().deleteTree(lib_io, tmp_dir);
            try std.Io.Dir.createDirAbsolute(lib_io, tmp_dir, .default_dir);
            temp_extract_dir = tmp_dir;
            phase_timer = TraceTimer.start(trace_enabled);
            try extractTarGz(alloc, io, dl_path, tmp_dir);
            traceCaskPhase(trace_enabled, cask.token, "extract_tar_gz", phase_timer.read());
        },
        .tar_xz => {
            const tmp_dir = std.fmt.bufPrint(&temp_extract_buf, "{s}/{s}-extract", .{ CACHE_TMP, safe_token }) catch return error.PathTooLong;
            try std.Io.Dir.cwd().deleteTree(lib_io, tmp_dir);
            try std.Io.Dir.createDirAbsolute(lib_io, tmp_dir, .default_dir);
            temp_extract_dir = tmp_dir;
            phase_timer = TraceTimer.start(trace_enabled);
            try extractTarXz(alloc, io, dl_path, tmp_dir);
            traceCaskPhase(trace_enabled, cask.token, "extract_tar_xz", phase_timer.read());
        },
        .pkg => {}, // standalone, handled directly in artifact processing
        .shell_script => {}, // standalone installer script
        .binary => {}, // direct executable download, handled as a binary artifact
    }

    // Commit the complete extracted package before activating its artifacts.
    // Binary stanzas describe public links, not a manifest of runtime files.
    var staged_archive = false;
    if (temp_extract_dir) |extracted| {
        for (cask.artifacts) |artifact| {
            switch (artifact) {
                .binary => |bin| {
                    if (!std.mem.startsWith(u8, bin.source, "/") and !std.mem.startsWith(u8, bin.source, "$")) {
                        try prepareStagedBinary(lib_io, extracted, bin.source);
                    }
                },
                else => {},
            }
        }
        try commitStagedArchive(lib_io, extracted, caskroom_path);
        temp_extract_dir = null;
        staged_archive = true;
    }
    const source_dir: []const u8 = if (staged_archive) caskroom_path else mount_point orelse CACHE_TMP;

    var any_artifact_failed = false;

    phase_timer = TraceTimer.start(trace_enabled);
    for (cask.artifacts) |art| {
        switch (art) {
            .app => |app_name| {
                // Validate app name: must end with .app, no path traversal (#45)
                if (std.mem.indexOf(u8, app_name, "..") != null or
                    !std.mem.endsWith(u8, app_name, ".app"))
                {
                    var _b: [512]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: skipping unsafe app artifact: {s}\n", .{app_name}) catch "nb: skipping unsafe app artifact\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    continue;
                }
                var src_buf: [1024]u8 = undefined;
                const src = std.fmt.bufPrint(&src_buf, "{s}/{s}", .{ source_dir, app_name }) catch continue;
                var dst_buf: [512]u8 = undefined;
                const dst = appDestinationPath(APPLICATIONS_DIR, app_name, &dst_buf) catch continue;

                // Verify source app exists before attempting copy (#60)
                std.Io.Dir.accessAbsolute(lib_io, src, .{}) catch {
                    var _b: [512]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: error: {s} not found in {s} — DMG may not have mounted correctly\n", .{ app_name, source_dir }) catch "nb: error: app not found\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    any_artifact_failed = true;
                    continue;
                };

                if (appDestinationExists(lib_io, dst) catch |err| {
                    var _b: [512]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: could not inspect app destination {s}: {}\n", .{ dst, err }) catch "nb: could not inspect app destination\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    any_artifact_failed = true;
                    continue;
                }) {
                    var _b: [768]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: refusing to overwrite existing app at {s}\n", .{dst}) catch "nb: refusing to overwrite existing app\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    any_artifact_failed = true;
                    continue;
                }

                // cp -R source to /Applications/
                const cp_result = std.process.run(alloc, lib_io, .{
                    .argv = &.{ "cp", "-R", src, dst },
                }) catch {
                    var _b: [512]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: failed to copy {s} to /Applications/\n", .{app_name}) catch "nb: failed to copy app\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    any_artifact_failed = true;
                    continue;
                };
                alloc.free(cp_result.stdout);
                alloc.free(cp_result.stderr);
                const cp_exit_code: u8 = switch (cp_result.term) {
                    .exited => |code| code,
                    else => 1,
                };
                if (cp_exit_code != 0) {
                    var _b: [512]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: cp failed for {s} (exit code {d})\n", .{ app_name, cp_exit_code }) catch "nb: cp failed\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    any_artifact_failed = true;
                    continue;
                }

                // Remove Gatekeeper quarantine so the app can launch without warning
                if (comptime builtin.os.tag == .macos) {
                    clearQuarantineIfPresent(alloc, lib_io, dst, true);
                }
            },
            .binary => |bin| {
                // Validate bin.target: no path traversal, no slashes (#45)
                if (std.mem.indexOf(u8, bin.target, "..") != null or
                    std.mem.indexOf(u8, bin.target, "/") != null)
                {
                    var _b: [512]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: skipping unsafe binary target: {s}\n", .{bin.target}) catch "nb: skipping unsafe binary target\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    continue;
                }
                var resolved_buf: [1024]u8 = undefined;
                var source: []const u8 = undefined;

                if (std.mem.startsWith(u8, bin.source, "$APPDIR")) {
                    // $APPDIR expansion for app-bundled binaries
                    source = std.fmt.bufPrint(&resolved_buf, "/Applications{s}", .{bin.source["$APPDIR".len..]}) catch continue;
                } else if (std.mem.startsWith(u8, bin.source, "$HOMEBREW_PREFIX/")) {
                    source = std.fmt.bufPrint(&resolved_buf, "{s}/{s}", .{ PREFIX, bin.source["$HOMEBREW_PREFIX/".len..] }) catch continue;
                } else if (std.mem.startsWith(u8, bin.source, "/")) {
                    // Absolute path
                    source = bin.source;
                } else if (staged_archive) {
                    if (!safeRelativePath(bin.source)) return error.UnsafePath;
                    source = std.fmt.bufPrint(&resolved_buf, "{s}/{s}", .{ caskroom_path, bin.source }) catch return error.PathTooLong;
                } else {
                    // Relative path — binary is in the extract/mount dir.
                    // Copy to Caskroom, then symlink from there.
                    var src_buf2: [1024]u8 = undefined;
                    const extract_src = if (format == .binary)
                        dl_path
                    else
                        std.fmt.bufPrint(&src_buf2, "{s}/{s}", .{ source_dir, bin.source }) catch continue;
                    var caskroom_bin_buf: [1024]u8 = undefined;
                    const caskroom_bin = std.fmt.bufPrint(&caskroom_bin_buf, "{s}/{s}", .{ caskroom_path, bin.target }) catch continue;

                    // Copy binary to Caskroom without spawning cp/chmod.
                    std.Io.Dir.copyFileAbsolute(extract_src, caskroom_bin, lib_io, .{
                        .permissions = .executable_file,
                    }) catch {
                        var _b: [512]u8 = undefined;
                        const _m = std.fmt.bufPrint(&_b, "nb: failed to copy binary {s}\n", .{bin.source}) catch "nb: failed to copy binary\n";
                        std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                        any_artifact_failed = true;
                        continue;
                    };

                    source = std.fmt.bufPrint(&resolved_buf, "{s}", .{caskroom_bin}) catch continue;
                }

                // Security: validate resolved source path to prevent symlink escape
                // Reject paths containing ".." components
                if (std.mem.indexOf(u8, source, "..") != null) {
                    var _b: [512]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: refusing to symlink binary with path traversal: {s}\n", .{bin.source}) catch "nb: refusing to symlink binary\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    continue;
                }
                // Source must start with /Applications, the Caskroom, or be within extract dir
                const is_app_path = std.mem.startsWith(u8, source, "/Applications");
                const is_caskroom_path = std.mem.startsWith(u8, source, paths.CASKROOM_DIR);
                const is_extract_path = std.mem.startsWith(u8, source, source_dir);
                const is_prefix_path = std.mem.startsWith(u8, source, PREFIX);
                if (!is_app_path and !is_caskroom_path and !is_extract_path and !is_prefix_path) {
                    var _b: [512]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: refusing to symlink binary outside allowed directories: {s}\n", .{bin.source}) catch "nb: refusing to symlink binary\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    continue;
                }

                // Don't leave a dangling symlink: the source must exist by now.
                // Casks list their app/suite payload before the $APPDIR binaries
                // that point into it, so the bundle is already in place here; if
                // it is not, fail loudly instead of recording a broken link (#303).
                std.Io.Dir.accessAbsolute(lib_io, source, .{}) catch {
                    var _b: [1024]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: binary source {s} not found (app payload missing?); skipping {s}\n", .{ source, bin.target }) catch "nb: binary source not found\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    any_artifact_failed = true;
                    continue;
                };

                var link_buf: [512]u8 = undefined;
                const link_path = std.fmt.bufPrint(&link_buf, "{s}/bin/{s}", .{ PREFIX, bin.target }) catch continue;

                ensureDestinationAvailable(lib_io, link_path) catch |err| {
                    if (err == error.DestinationAlreadyExists) {
                        writeDestinationConflict(lib_io, "binary link", link_path);
                    } else {
                        var _b: [512]u8 = undefined;
                        const _m = std.fmt.bufPrint(&_b, "nb: could not inspect binary link {s}: {}\n", .{ link_path, err }) catch "nb: could not inspect binary link\n";
                        std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    }
                    any_artifact_failed = true;
                    continue;
                };
                std.Io.Dir.symLinkAbsolute(lib_io, source, link_path, .{}) catch |err| {
                    var _b: [512]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: symlink failed for {s}: {}\n", .{ bin.target, err }) catch "nb: symlink failed\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    any_artifact_failed = true;
                };
            },
            .pkg => |pkg_name| {
                // Validate pkg name: no path traversal, no absolute paths (#Task8)
                if (std.mem.indexOf(u8, pkg_name, "..") != null or
                    (pkg_name.len > 0 and pkg_name[0] == '/'))
                {
                    var _b: [512]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: skipping unsafe pkg artifact: {s}\n", .{pkg_name}) catch "nb: skipping unsafe pkg artifact\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    continue;
                }
                var pkg_buf: [1024]u8 = undefined;
                const pkg_path = if (format == .pkg)
                    dl_path // standalone .pkg download
                else
                    std.fmt.bufPrint(&pkg_buf, "{s}/{s}", .{ source_dir, pkg_name }) catch continue;

                // Remove Gatekeeper quarantine from the .pkg before installing
                if (comptime builtin.os.tag == .macos) {
                    clearQuarantineIfPresent(alloc, lib_io, pkg_path, false);
                }

                if (std.c.geteuid() != 0) {
                    var _b: [768]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: {s} requires elevated privileges; rerun with: sudo nb install --cask {s}\n", .{ pkg_name, cask.token }) catch "nb: this pkg cask requires elevated privileges; rerun with sudo\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    any_artifact_failed = true;
                    continue;
                }

                const result = std.process.run(alloc, lib_io, .{
                    .argv = &.{ "/usr/sbin/installer", "-pkg", pkg_path, "-target", "/" },
                    .stdout_limit = .limited(64 * 1024),
                    .stderr_limit = .limited(64 * 1024),
                }) catch |err| {
                    var _b: [512]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: could not launch installer for {s}: {}\n", .{ pkg_name, err }) catch "nb: could not launch pkg installer\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    any_artifact_failed = true;
                    continue;
                };
                defer alloc.free(result.stdout);
                defer alloc.free(result.stderr);
                if (switch (result.term) {
                    .exited => |c| c != 0,
                    else => true,
                }) {
                    var _b: [512]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: installer failed for {s} ({})\n", .{ pkg_name, result.term }) catch "nb: installer failed\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    if (result.stderr.len > 0) {
                        std.Io.File.stderr().writeStreamingAll(lib_io, result.stderr) catch {};
                        std.Io.File.stderr().writeStreamingAll(lib_io, "\n") catch {};
                    } else if (result.stdout.len > 0) {
                        std.Io.File.stderr().writeStreamingAll(lib_io, result.stdout) catch {};
                        std.Io.File.stderr().writeStreamingAll(lib_io, "\n") catch {};
                    }
                    any_artifact_failed = true;
                }
            },
            .font => |font_path| {
                if (!safeRelativePath(font_path)) {
                    writeArtifactWarning(lib_io, "nb: skipping unsafe font artifact\n");
                    continue;
                }
                const home = std.c.getenv("HOME") orelse {
                    writeArtifactWarning(lib_io, "nb: HOME is not set; skipping font artifact\n");
                    continue;
                };
                const home_slice = std.mem.span(home);
                var src_buf: [1024]u8 = undefined;
                const src = std.fmt.bufPrint(&src_buf, "{s}/{s}", .{ source_dir, font_path }) catch continue;
                var font_dir_buf: [1024]u8 = undefined;
                const font_dir = std.fmt.bufPrint(&font_dir_buf, "{s}/Library/Fonts", .{home_slice}) catch continue;
                std.Io.Dir.createDirAbsolute(lib_io, font_dir, .default_dir) catch {};
                var dst_buf: [1024]u8 = undefined;
                const dst = std.fmt.bufPrint(&dst_buf, "{s}/{s}", .{ font_dir, std.fs.path.basename(font_path) }) catch continue;
                ensureDestinationAvailable(lib_io, dst) catch |err| {
                    if (err == error.DestinationAlreadyExists) {
                        writeDestinationConflict(lib_io, "font", dst);
                    } else {
                        var _b: [512]u8 = undefined;
                        const _m = std.fmt.bufPrint(&_b, "nb: could not inspect font destination {s}: {}\n", .{ dst, err }) catch "nb: could not inspect font destination\n";
                        std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    }
                    any_artifact_failed = true;
                    continue;
                };
                std.Io.Dir.copyFileAbsolute(src, dst, lib_io, .{}) catch {
                    writeArtifactWarning(lib_io, "nb: failed to install font artifact\n");
                    any_artifact_failed = true;
                };
            },
            .artifact => |artifact_rule| {
                installGenericArtifact(alloc, lib_io, source_dir, artifact_rule.source, artifact_rule.target) catch {
                    writeArtifactWarning(lib_io, "nb: failed to install artifact\n");
                    any_artifact_failed = true;
                };
            },
            .suite => |suite| {
                installGenericArtifact(alloc, lib_io, source_dir, suite.source, suite.target) catch {
                    writeArtifactWarning(lib_io, "nb: failed to install suite artifact\n");
                    any_artifact_failed = true;
                };
            },
            .installer_script => |script| {
                runInstallerScript(alloc, lib_io, format, dl_path, source_dir, script.executable, script.args) catch {
                    writeArtifactWarning(lib_io, "nb: installer script failed\n");
                    any_artifact_failed = true;
                };
            },
            .uninstall => {}, // only used during removal
            .command_wrapper => |wrap| {
                const wrapper_path = writeCommandWrapper(alloc, lib_io, caskroom_path, wrap) catch {
                    writeArtifactWarning(lib_io, "nb: failed to write command_wrapper script\n");
                    any_artifact_failed = true;
                    continue;
                };
                defer alloc.free(wrapper_path);
                if (wrap.executable.len > 0) {
                    const executable = command_wrapper.rewritePlaceholders(alloc, wrap.executable, PREFIX, APPLICATIONS_DIR) catch {
                        any_artifact_failed = true;
                        continue;
                    };
                    defer alloc.free(executable);
                    std.Io.Dir.accessAbsolute(lib_io, executable, .{}) catch {
                        var _b: [1024]u8 = undefined;
                        const _m = std.fmt.bufPrint(&_b, "nb: command_wrapper executable {s} not found; skipping {s}\n", .{ executable, wrap.name }) catch "nb: command_wrapper executable not found\n";
                        std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                        any_artifact_failed = true;
                        continue;
                    };
                }
                var link_buf: [512]u8 = undefined;
                const link_path = std.fmt.bufPrint(&link_buf, "{s}/bin/{s}", .{ PREFIX, wrap.name }) catch continue;
                ensureDestinationAvailable(lib_io, link_path) catch |err| {
                    if (err == error.DestinationAlreadyExists) {
                        writeDestinationConflict(lib_io, "binary link", link_path);
                    } else {
                        var _b: [512]u8 = undefined;
                        const _m = std.fmt.bufPrint(&_b, "nb: could not inspect binary link {s}: {}\n", .{ link_path, err }) catch "nb: could not inspect binary link\n";
                        std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    }
                    any_artifact_failed = true;
                    continue;
                };
                std.Io.Dir.symLinkAbsolute(lib_io, wrapper_path, link_path, .{}) catch |err| {
                    var _b: [512]u8 = undefined;
                    const _m = std.fmt.bufPrint(&_b, "nb: symlink failed for {s}: {}\n", .{ wrap.name, err }) catch "nb: symlink failed\n";
                    std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
                    any_artifact_failed = true;
                };
            },
        }
    }

    traceCaskPhase(trace_enabled, cask.token, "artifacts", phase_timer.read());
    if (any_artifact_failed) return error.ArtifactFailed;
}

/// Stage a rollback-capable replacement without touching active destinations.
/// The complete archive tree remains intact, including runtime companions.
pub fn stageUpgrade(alloc: std.mem.Allocator, io: std.Io, cask: Cask, directory: []const u8, download: []const u8) !void {
    _ = try downloadArtifact(alloc, io, cask.url, download, cask);
    try stageUpgradeArchive(alloc, io, cask, directory, download);
}

pub fn stageUpgradeArchive(alloc: std.mem.Allocator, io: std.Io, cask: Cask, directory: []const u8, download: []const u8) !void {
    // Also verify cache hits: cached bytes must not bypass artifact integrity.
    if (cask.sha256.len > 0 and !std.mem.eql(u8, cask.sha256, "no_check")) {
        var expected: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&expected, cask.sha256) catch return error.InvalidChecksum;
        if (cask.sha256.len != 64) return error.InvalidChecksum;
        const file = try std.Io.Dir.openFileAbsolute(io, download, .{});
        defer file.close(io);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        var buffer: [65536]u8 = undefined;
        var offset: u64 = 0;
        while (true) {
            const n = try file.readPositionalAll(io, &buffer, offset);
            if (n == 0) break;
            hash.update(buffer[0..n]);
            offset += n;
        }
        if (!std.mem.eql(u8, &hash.finalResult(), &expected)) return error.ChecksumMismatch;
    }
    try std.Io.Dir.createDirAbsolute(io, directory, .default_dir);
    switch (cask.downloadFormat()) {
        .dmg => try stageDmg(alloc, io, cask, directory, download),
        .zip => try extractZip(alloc, io, download, directory),
        .tar_gz => try extractTarGz(alloc, io, download, directory),
        .tar_xz => try extractTarXz(alloc, io, download, directory),
        .binary => {
            for (cask.artifacts) |art| if (art == .binary) {
                const target = try std.fs.path.join(alloc, &.{ directory, art.binary.source });
                defer alloc.free(target);
                try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(target).?);
                try std.Io.Dir.copyFileAbsolute(download, target, io, .{ .permissions = .executable_file });
            };
        },
        else => return error.UnsupportedCaskUpgrade,
    }
    for (cask.artifacts) |art| if (art == .binary and !std.mem.startsWith(u8, art.binary.source, "$APPDIR/")) {
        try prepareStagedBinary(io, directory, art.binary.source);
    };
}

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

/// `hdiutil detach -force` can still fail while the system briefly holds the
/// fresh volume (seen on CI runners); a failed detach used to be ignored and
/// left the image attached. Retry; the caller decides what to report.
fn detachStagedDmg(alloc: std.mem.Allocator, io: std.Io, volume: []const u8) bool {
    var attempt: i64 = 0;
    while (attempt < 4) : (attempt += 1) {
        if (attempt > 0) std.Io.sleep(io, .fromMilliseconds(500 * attempt), .awake) catch {};
        if (commandSucceeded(alloc, io, &.{ "hdiutil", "detach", "-force", "-quiet", volume })) return true;
    }
    return false;
}

fn warnStillAttached(io: std.Io, what: []const u8) void {
    var buf: [std.fs.max_path_bytes + 128]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "nb: warning: could not detach the disk image at {s}; run `hdiutil detach -force {s}`\n", .{ what, what }) catch return;
    std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
}

/// `hdiutil attach` also fails transiently on CI runners right after other
/// images were detached (seen as MountFailed twice in a row of DMG cases).
/// Attach is retried with a fresh mount point; every failure's hdiutil output
/// is kept and printed if the last attempt fails too.
const dmg_attach_attempts = 3;

/// Attach `download` read-only at `volume`. Null on success, otherwise the
/// caller owns hdiutil's combined output (possibly empty).
fn attachDmg(alloc: std.mem.Allocator, io: std.Io, volume: []const u8, download: []const u8) error{OutOfMemory}!?[]u8 {
    const result = std.process.run(alloc, io, .{ .argv = &.{ "hdiutil", "attach", "-nobrowse", "-noautoopen", "-noverify", "-noautofsck", "-readonly", "-mountpoint", volume, download } }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return try std.fmt.allocPrint(alloc, "could not run hdiutil: {s}", .{@errorName(err)});
    };
    defer alloc.free(result.stdout);
    if (result.term == .exited and result.term.exited == 0) {
        alloc.free(result.stderr);
        return null;
    }
    return result.stderr;
}

/// After a failed attach: an empty, unmounted mount point is simply removed;
/// anything else (a partly attached image) is detached first.
fn releaseFailedMount(alloc: std.mem.Allocator, io: std.Io, volume: []const u8, download: []const u8) void {
    var detached = true;
    std.Io.Dir.deleteDirAbsolute(io, volume) catch {
        detached = detachStagedDmg(alloc, io, volume);
    };
    // A failed attach can still leave the image's device attached with no
    // volume mounted; that is invisible at the mount point.
    finishDetach(alloc, io, volume, download, detached);
    std.Io.Dir.deleteDirAbsolute(io, volume) catch {};
}

/// Detach the staged volume, then make sure no device of this image is still
/// attached: a detach by mount point does not cover a device whose volume was
/// never mounted or was already unmounted, and `hdiutil info` is the record
/// of what is actually attached.
fn releaseImage(alloc: std.mem.Allocator, io: std.Io, volume: []const u8, download: []const u8) void {
    finishDetach(alloc, io, volume, download, detachStagedDmg(alloc, io, volume));
}

/// Sweep this image's devices and warn only if something is really left:
/// a device `hdiutil info` still lists, or, when info is unavailable, a
/// mount point whose detach failed.
fn finishDetach(alloc: std.mem.Allocator, io: std.Io, volume: []const u8, download: []const u8, volume_detached: bool) void {
    var dev_buf: [32]u8 = undefined;
    switch (detachImageDevices(alloc, io, download, &dev_buf)) {
        .clear => {},
        .attached => |dev| warnStillAttached(io, dev),
        .unknown => if (!volume_detached) warnStillAttached(io, volume),
    }
}

const SweepResult = union(enum) { clear, unknown, attached: []const u8 };

/// Detach every device `hdiutil info` lists for the image at `download`,
/// retrying like detachStagedDmg. `.attached` names a device still listed
/// after the last attempt; `.unknown` means `hdiutil info` did not run.
fn detachImageDevices(alloc: std.mem.Allocator, io: std.Io, download: []const u8, dev_buf: *[32]u8) SweepResult {
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real: []const u8 = if (std.Io.Dir.cwd().realPathFile(io, download, &real_buf)) |n| real_buf[0..n] else |_| download;
    var attempt: i64 = 0;
    while (true) : (attempt += 1) {
        if (attempt > 0) std.Io.sleep(io, .fromMilliseconds(500 * attempt), .awake) catch {};
        const result = std.process.run(alloc, io, .{ .argv = &.{ "hdiutil", "info" } }) catch return .unknown;
        defer alloc.free(result.stdout);
        defer alloc.free(result.stderr);
        if (!(result.term == .exited and result.term.exited == 0)) return .unknown;
        var devices: [8][]const u8 = undefined;
        const n = imageDevices(result.stdout, download, real, &devices);
        if (n == 0) return .clear;
        if (attempt == 4) {
            const len = @min(devices[0].len, dev_buf.len);
            @memcpy(dev_buf[0..len], devices[0][0..len]);
            return .{ .attached = dev_buf[0..len] };
        }
        // Only the first: it is the image's own disk. An APFS image also
        // lists the synthesized container disk under the same image, which
        // goes away with it, so detaching that one too is a redundant call.
        // Anything still listed is retried on the next round.
        _ = commandSucceeded(alloc, io, &.{ "hdiutil", "detach", "-force", "-quiet", devices[0] });
    }
}

/// From `hdiutil info` text, the whole-disk devices (`/dev/diskN`) of the
/// image whose `image-path` is `path` or `real`. Sections are separated by
/// lines of `=`; device lines start with `/dev/disk`.
fn imageDevices(info: []const u8, path: []const u8, real: []const u8, out: *[8][]const u8) usize {
    var count: usize = 0;
    var matches = false;
    var lines = std.mem.splitScalar(u8, info, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "====")) {
            matches = false;
            continue;
        }
        if (std.mem.startsWith(u8, line, "image-path")) {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            matches = std.mem.eql(u8, value, path) or std.mem.eql(u8, value, real);
            continue;
        }
        if (!matches or !std.mem.startsWith(u8, line, "/dev/disk")) continue;
        const end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
        var dev = line[0..end];
        // /dev/disk4s1 -> /dev/disk4: detaching the whole disk detaches all.
        if (std.mem.indexOfScalarPos(u8, dev, "/dev/disk".len, 's')) |cut| dev = dev[0..cut];
        const dup = for (out[0..count]) |seen| {
            if (std.mem.eql(u8, seen, dev)) break true;
        } else false;
        if (!dup and count < out.len) {
            out[count] = dev;
            count += 1;
        }
    }
    return count;
}

test "imageDevices finds the whole-disk device of one image in hdiutil info" {
    const info = "framework       : 671.100.2\n" ++
        "================================================\n" ++
        "image-path      : /Users/me/other.dmg\n" ++
        "image-type      : read-only disk image\n" ++
        "/dev/disk5\tGUID_partition_scheme\t\n" ++
        "/dev/disk5s1\tApple_HFS\t/Volumes/Other\n" ++
        "================================================\n" ++
        "image-path      : /private/var/folders/x/T/blob.dmg\n" ++
        "image-type      : read-only disk image\n" ++
        "/dev/disk4\tGUID_partition_scheme\t\n" ++
        "/dev/disk4s1\tApple_HFS\t\n";
    var out: [8][]const u8 = undefined;
    const n = imageDevices(info, "/var/folders/x/T/blob.dmg", "/private/var/folders/x/T/blob.dmg", &out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("/dev/disk4", out[0]);
    try std.testing.expectEqual(@as(usize, 0), imageDevices(info, "/nope.dmg", "/nope.dmg", &out));
    // APFS: the image's disk is listed first, then the synthesized
    // container disk (with the volume) under the same image.
    const apfs = "================================================\n" ++
        "image-path      : /private/var/folders/x/T/fixture.dmg\n" ++
        "/dev/disk4\tGUID_partition_scheme\t\n" ++
        "/dev/disk4s1\tApple_APFS\t\n" ++
        "/dev/disk5\tEF57347C-0000-11AA-AA11-0030654\t\n" ++
        "/dev/disk5s1\t41504653-0000-11AA-AA11-0030654\t/tmp/nb-dmg-abc\n";
    try std.testing.expectEqual(@as(usize, 2), imageDevices(apfs, "/var/folders/x/T/fixture.dmg", "/private/var/folders/x/T/fixture.dmg", &out));
    try std.testing.expectEqualStrings("/dev/disk4", out[0]);
    try std.testing.expectEqualStrings("/dev/disk5", out[1]);
    // An unmounted device (no mount point column) still counts.
    try std.testing.expectEqual(@as(usize, 1), imageDevices(info, "/Users/me/other.dmg", "/Users/me/other.dmg", &out));
    try std.testing.expectEqualStrings("/dev/disk5", out[0]);
}

/// Like installCask, take only the declared artifacts out of the image.
fn stageDmg(alloc: std.mem.Allocator, io: std.Io, cask: Cask, directory: []const u8, download: []const u8) !void {
    clearQuarantineIfPresent(alloc, io, download, false);
    // Private mount point outside the journal: if this process dies while
    // mounted, recovery never has to delete a read-only volume.
    var template: [18:0]u8 = undefined;
    var attempt: usize = 0;
    const volume = while (true) : (attempt += 1) {
        if (attempt > 0) std.Io.sleep(io, .fromMilliseconds(@intCast(500 * attempt)), .awake) catch {};
        template = "/tmp/nb-dmg-XXXXXX".*;
        const candidate = std.mem.span(mkdtemp(&template) orelse return error.MountFailed);
        const failure = (attachDmg(alloc, io, candidate, download) catch {
            releaseFailedMount(alloc, io, candidate, download);
            return error.MountFailed;
        }) orelse break candidate;
        defer alloc.free(failure);
        releaseFailedMount(alloc, io, candidate, download);
        if (attempt + 1 == dmg_attach_attempts) {
            const trimmed = std.mem.trim(u8, failure, " \t\r\n");
            var buf: [std.fs.max_path_bytes + 1024]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "nb: could not attach the disk image {s} after {d} attempts: {s}\n", .{
                download, dmg_attach_attempts, if (trimmed.len == 0) "hdiutil gave no message" else trimmed[0..@min(trimmed.len, 512)],
            }) catch "nb: could not attach the disk image\n";
            std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
            return error.MountFailed;
        }
    };
    defer std.Io.Dir.deleteDirAbsolute(io, volume) catch {};
    // Synchronous, so the mount point can be removed; the copies are complete.
    defer releaseImage(alloc, io, volume, download);
    for (cask.artifacts) |art| if (art == .app) {
        if (!std.mem.endsWith(u8, art.app, ".app")) return error.ArtifactFailed;
        try copyFromVolume(alloc, io, volume, directory, art.app);
    };
    // After the apps: a binary inside a bundle must not pre-create that bundle.
    for (cask.artifacts) |art| if (art == .binary and !std.mem.startsWith(u8, art.binary.source, "$APPDIR/")) {
        try copyFromVolume(alloc, io, volume, directory, art.binary.source);
    };
}

fn copyFromVolume(alloc: std.mem.Allocator, io: std.Io, volume: []const u8, directory: []const u8, relative: []const u8) !void {
    if (!safeRelativePath(relative)) return error.ArtifactFailed;
    const source = try std.fs.path.join(alloc, &.{ volume, relative });
    defer alloc.free(source);
    std.Io.Dir.accessAbsolute(io, source, .{}) catch return error.ArtifactFailed;
    // The image's own symlinks must not lead the copy out of the volume
    // (for example `dir -> /Applications` with an artifact `dir/Other.app`).
    var source_buf: [std.fs.max_path_bytes]u8 = undefined;
    const source_len = std.Io.Dir.cwd().realPathFile(io, source, &source_buf) catch return error.ArtifactFailed;
    var volume_buf: [std.fs.max_path_bytes]u8 = undefined;
    const volume_len = std.Io.Dir.cwd().realPathFile(io, volume, &volume_buf) catch return error.ArtifactFailed;
    const real_source = source_buf[0..source_len];
    const real_volume = volume_buf[0..volume_len];
    if (!(real_source.len > real_volume.len and std.mem.startsWith(u8, real_source, real_volume) and real_source[real_volume.len] == '/'))
        return error.ArtifactFailed;
    const target = try std.fs.path.join(alloc, &.{ directory, relative });
    defer alloc.free(target);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(target).?);
    // cp -R keeps code signatures and extended attributes, as installCask does.
    if (!commandSucceeded(alloc, io, &.{ "/bin/cp", "-R", source, target })) return error.ArtifactFailed;
}

fn commandSucceeded(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) bool {
    const result = std.process.run(alloc, io, .{ .argv = argv }) catch return false;
    alloc.free(result.stdout);
    alloc.free(result.stderr);
    return result.term == .exited and result.term.exited == 0;
}

pub fn removeCask(
    _: std.mem.Allocator,
    io: std.Io,
    token: []const u8,
    version: []const u8,
    apps: []const []const u8,
    binaries: []const []const u8,
    fonts: []const []const u8,
) !void {
    const lib_io = io;
    const safe_token = filesystemToken(token) orelse return error.UnsafeToken;

    // 1. Delete apps from /Applications/
    try removeAppsIn(lib_io, "/Applications", apps);

    // 2. Delete the recorded fonts from ~/Library/Fonts/ (installCask put them there)
    if (fonts.len > 0) {
        const home = std.c.getenv("HOME") orelse return error.HomeNotSet;
        var fonts_dir_buf: [1024]u8 = undefined;
        const fonts_dir = std.fmt.bufPrint(&fonts_dir_buf, "{s}/Library/Fonts", .{std.mem.span(home)}) catch return error.PathTooLong;
        try removeFontsIn(lib_io, fonts_dir, fonts);
    }

    var caskroom_buf: [512]u8 = undefined;
    const ver_dir = std.fmt.bufPrint(&caskroom_buf, "{s}/Caskroom/{s}/{s}", .{ PREFIX, safe_token, version }) catch return;

    // 3. Delete binary symlinks from prefix/bin/
    removeBinariesIn(lib_io, PREFIX ++ "/bin", ver_dir, "/Applications", apps, binaries);

    // 4. Delete Caskroom entry
    std.Io.Dir.cwd().deleteTree(lib_io, ver_dir) catch {};

    // Try to remove parent dir if empty
    var parent_buf: [512]u8 = undefined;
    const parent = std.fmt.bufPrint(&parent_buf, "{s}/Caskroom/{s}", .{ PREFIX, safe_token }) catch return;
    std.Io.Dir.deleteDirAbsolute(lib_io, parent) catch {};
}

/// Try to delete every app, then fail if any is still there so the caller
/// keeps the cask record (and Caskroom) for a retry.
fn removeAppsIn(io: std.Io, applications_dir: []const u8, apps: []const []const u8) !void {
    var failed = false;
    for (apps) |app| {
        var buf: [512]u8 = undefined;
        // Install copies `app "Sub/Foo.app"` to Foo.app; older records keep "Sub/Foo.app".
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ applications_dir, std.fs.path.basename(app) }) catch continue;
        std.Io.Dir.cwd().deleteTree(io, path) catch |err| {
            var _b: [512]u8 = undefined;
            const _m = std.fmt.bufPrint(&_b, "nb: could not remove {s}: {}\n", .{ app, err }) catch "nb: could not remove app\n";
            std.Io.File.stderr().writeStreamingAll(io, _m) catch {};
            failed = true;
        };
    }
    if (failed) return error.AppRemovalFailed;
}

/// The record lists every binary name, including ones install skipped, so a
/// name may now be another package's link: delete only links into this cask.
fn removeBinariesIn(io: std.Io, bin_dir: []const u8, payload: []const u8, applications_dir: []const u8, apps: []const []const u8, binaries: []const []const u8) void {
    for (binaries) |bin| {
        var buf: [512]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ bin_dir, bin }) catch continue;
        if (ownedBinary(io, path, apps, payload, applications_dir)) {
            std.Io.Dir.deleteFileAbsolute(io, path) catch {};
        } else if (std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |_| {
            var _b: [1024]u8 = undefined;
            const _m = std.fmt.bufPrint(&_b, "nb: leaving {s}: it does not link into this cask\n", .{path}) catch "nb: leaving a binary link this cask does not own\n";
            std.Io.File.stderr().writeStreamingAll(io, _m) catch {};
        } else |_| {}
    }
}

/// Delete only the font files the cask record lists, then fail if any is still
/// there so the caller keeps the cask record (and Caskroom) for a retry.
fn removeFontsIn(io: std.Io, fonts_dir: []const u8, fonts: []const []const u8) !void {
    var failed = false;
    for (fonts) |font| {
        // Records hold basenames; never follow one out of the fonts dir.
        if (font.len == 0 or std.mem.eql(u8, font, ".") or std.mem.eql(u8, font, "..") or
            std.mem.indexOfAny(u8, font, "/\x00") != null) continue;
        var buf: [1024]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ fonts_dir, font }) catch continue;
        std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => {
                var _b: [1024]u8 = undefined;
                const _m = std.fmt.bufPrint(&_b, "nb: could not remove font {s}: {}\n", .{ path, err }) catch "nb: could not remove font\n";
                std.Io.File.stderr().writeStreamingAll(io, _m) catch {};
                failed = true;
            },
        };
    }
    if (failed) return error.FontRemovalFailed;
}

fn downloadArtifact(alloc: std.mem.Allocator, io: std.Io, url: []const u8, dest: []const u8, cask: Cask) !bool {
    const lib_io = io;
    const use_cache = caskBlobCacheEnabled(cask.sha256);

    if (use_cache) {
        var cached_buf: [512]u8 = undefined;
        const cached_path = std.fmt.bufPrint(&cached_buf, "{s}/{s}", .{ paths.BLOBS_DIR, cask.sha256 }) catch return error.PathTooLong;
        const cache_available = blk: {
            std.Io.Dir.accessAbsolute(lib_io, cached_path, .{}) catch break :blk false;
            break :blk true;
        };
        if (cache_available) copy_cached: {
            std.Io.Dir.copyFileAbsolute(cached_path, dest, lib_io, .{}) catch {
                std.Io.Dir.deleteFileAbsolute(lib_io, cached_path) catch {};
                break :copy_cached;
            };
            return false;
        }
    }

    // Native HTTP download (no curl dependency)
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();

    // Some casks (e.g. segger-jlink) require an HTTP POST with a form body to
    // accept a license before the real payload is served (#305). Build the
    // x-www-form-urlencoded body once; null means a plain GET.
    const post_body: fetch.PostBody = if (cask.isPostDownload())
        try buildFormBody(alloc, cask.post_data)
    else
        null;
    defer if (post_body) |b| alloc.free(b);

    // Build request headers from the cask's url_specs (user_agent/referer/
    // cookies/header), falling back to the default UA. Some downloads gate on
    // these (#305 follow-up).
    var header_storage = try buildCaskHeaders(alloc, cask);
    defer header_storage.deinit(alloc);
    const req_headers = header_storage.headers;

    // Verify SHA256 if available
    if (cask.sha256.len == 0 or std.mem.eql(u8, cask.sha256, "no_check")) {
        var attempt: usize = 0;
        while (attempt < CASK_DOWNLOAD_ATTEMPTS) : (attempt += 1) {
            fetch.downloadWithClientHeadersBody(&client, url, dest, req_headers, post_body) catch |err| {
                std.Io.Dir.deleteFileAbsolute(lib_io, dest) catch {};
                if (shouldRetryDownload(err, attempt)) {
                    writeDownloadRetryWarning(lib_io, cask, attempt);
                    sleepBeforeDownloadRetry(lib_io, attempt);
                    continue;
                }
                writeDownloadError(lib_io, cask, err);
                return err;
            };
            break;
        }
        var _b: [512]u8 = undefined;
        const _m = std.fmt.bufPrint(&_b, "nb: warning: skipping SHA256 verification for {s} (no checksum available)\n", .{cask.token}) catch "nb: warning: skipping SHA256 verification\n";
        std.Io.File.stderr().writeStreamingAll(lib_io, _m) catch {};
        return true;
    }

    var attempt: usize = 0;
    while (attempt < CASK_DOWNLOAD_ATTEMPTS) : (attempt += 1) {
        fetch.downloadWithClientSha256HeadersBody(&client, url, dest, cask.sha256, req_headers, post_body) catch |err| {
            std.Io.Dir.deleteFileAbsolute(lib_io, dest) catch {};
            if (shouldRetryDownload(err, attempt)) {
                writeDownloadRetryWarning(lib_io, cask, attempt);
                sleepBeforeDownloadRetry(lib_io, attempt);
                continue;
            }
            writeDownloadError(lib_io, cask, err);
            return err;
        };
        break;
    }

    if (use_cache) {
        std.Io.Dir.createDirAbsolute(lib_io, paths.BLOBS_DIR, .default_dir) catch {};
        var cached_buf: [512]u8 = undefined;
        const cached_path = std.fmt.bufPrint(&cached_buf, "{s}/{s}", .{ paths.BLOBS_DIR, cask.sha256 }) catch return true;
        std.Io.Dir.copyFileAbsolute(dest, cached_path, lib_io, .{}) catch {};
    }
    return true;
}

/// Owns the request-header slice (and the joined Cookie string it may point
/// into) built from a cask's url_specs for one download.
const CaskHeaders = struct {
    headers: []std.http.Header,
    cookie_value: ?[]u8 = null,

    fn deinit(self: *CaskHeaders, alloc: std.mem.Allocator) void {
        alloc.free(self.headers);
        if (self.cookie_value) |c| alloc.free(c);
    }
};

/// Assemble the HTTP headers for a cask download: the User-Agent (cask override
/// or our default), plus any Referer / Cookie / custom header entries declared
/// in the cask's url_specs (#305 follow-up). Header name/value slices borrow the
/// cask's own strings; only the joined Cookie value is allocated here.
fn buildCaskHeaders(alloc: std.mem.Allocator, cask: Cask) !CaskHeaders {
    var list: std.ArrayList(std.http.Header) = .empty;
    errdefer list.deinit(alloc);

    try list.append(alloc, .{
        .name = "User-Agent",
        .value = cask.user_agent orelse "Homebrew/4 (nanobrew)",
    });
    if (cask.referer) |r| try list.append(alloc, .{ .name = "Referer", .value = r });

    var cookie_value: ?[]u8 = null;
    errdefer if (cookie_value) |c| alloc.free(c);
    if (cask.cookies.len > 0) {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(alloc);
        for (cask.cookies, 0..) |c, i| {
            if (i > 0) try buf.appendSlice(alloc, "; ");
            try buf.appendSlice(alloc, c.key);
            try buf.append(alloc, '=');
            try buf.appendSlice(alloc, c.value);
        }
        cookie_value = try buf.toOwnedSlice(alloc);
        try list.append(alloc, .{ .name = "Cookie", .value = cookie_value.? });
    }

    // Each header entry is "Name: Value"; split on the first ':' (value's
    // leading space trimmed). Slices borrow the cask's string.
    for (cask.headers) |h| {
        const colon = std.mem.indexOfScalar(u8, h, ':') orelse continue;
        const name = std.mem.trim(u8, h[0..colon], " ");
        const value = std.mem.trim(u8, h[colon + 1 ..], " ");
        if (name.len == 0) continue;
        try list.append(alloc, .{ .name = name, .value = value });
    }

    return .{ .headers = try list.toOwnedSlice(alloc), .cookie_value = cookie_value };
}

/// Build an `application/x-www-form-urlencoded` body from a cask's POST data
/// fields (#305). Caller owns the returned slice.
fn buildFormBody(alloc: std.mem.Allocator, fields: []const PostField) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    for (fields, 0..) |field, i| {
        if (i > 0) try buf.append(alloc, '&');
        try appendFormEncoded(alloc, &buf, field.key);
        try buf.append(alloc, '=');
        try appendFormEncoded(alloc, &buf, field.value);
    }
    return buf.toOwnedSlice(alloc);
}

/// Percent-encode `s` per application/x-www-form-urlencoded rules (spaces as
/// '+', unreserved chars verbatim, everything else %HH).
fn appendFormEncoded(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try buf.append(alloc, c);
        } else if (c == ' ') {
            try buf.append(alloc, '+');
        } else {
            try buf.append(alloc, '%');
            try buf.append(alloc, hex[c >> 4]);
            try buf.append(alloc, hex[c & 0x0f]);
        }
    }
}

fn shouldRetryDownload(err: anyerror, attempt: usize) bool {
    return err == error.FetchFailed and attempt + 1 < CASK_DOWNLOAD_ATTEMPTS;
}

fn sleepBeforeDownloadRetry(io: std.Io, attempt: usize) void {
    const delay_ms: i64 = @as(i64, @intCast(attempt + 1)) * CASK_DOWNLOAD_RETRY_BASE_MS;
    std.Io.sleep(io, .fromMilliseconds(delay_ms), .awake) catch {};
}

fn writeDownloadRetryWarning(io: std.Io, cask: Cask, attempt: usize) void {
    var _b: [512]u8 = undefined;
    const _m = std.fmt.bufPrint(
        &_b,
        "nb: warning: retrying download for {s} (attempt {d}/{d})\n",
        .{ cask.token, attempt + 2, CASK_DOWNLOAD_ATTEMPTS },
    ) catch "nb: warning: retrying download\n";
    std.Io.File.stderr().writeStreamingAll(io, _m) catch {};
}

fn writeDownloadError(io: std.Io, cask: Cask, err: anyerror) void {
    var _b: [512]u8 = undefined;
    const _m = if (err == error.ChecksumMismatch)
        std.fmt.bufPrint(&_b, "nb: error: SHA256 verification failed for {s}\n", .{cask.token}) catch "nb: error: SHA256 verification failed\n"
    else
        std.fmt.bufPrint(&_b, "nb: error: download failed for {s}\n", .{cask.token}) catch "nb: error: download failed\n";
    std.Io.File.stderr().writeStreamingAll(io, _m) catch {};
}

fn caskBlobCacheEnabled(sha256: []const u8) bool {
    if (std.c.getenv("NANOBREW_DISABLE_CASK_BLOB_CACHE") != null) return false;
    if (sha256.len != 64) return false;
    for (sha256) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

fn mountDmg(alloc: std.mem.Allocator, io: std.Io, dmg_path: []const u8, out_buf: []u8) ![]const u8 {
    const lib_io = io;
    const result = std.process.run(alloc, lib_io, .{
        .argv = &.{ "hdiutil", "attach", "-nobrowse", "-noautoopen", "-noverify", "-noautofsck", "-readonly", "-plist", dmg_path },
        .stdout_limit = .limited(64 * 1024),
    }) catch return error.MountFailed;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    if (switch (result.term) {
        .exited => |c| c != 0,
        else => true,
    }) return error.MountFailed;

    // Parse mount point from hdiutil output — look for /Volumes/ path
    if (std.mem.indexOf(u8, result.stdout, "/Volumes/")) |start| {
        // Find end of path (newline, < for plist, or end of string)
        var end = start;
        while (end < result.stdout.len) : (end += 1) {
            if (result.stdout[end] == '\n' or result.stdout[end] == '<' or result.stdout[end] == '\t') break;
        }
        // Trim trailing whitespace
        while (end > start and (result.stdout[end - 1] == ' ' or result.stdout[end - 1] == '\r')) {
            end -= 1;
        }
        const mount = result.stdout[start..end];
        @memcpy(out_buf[0..mount.len], mount);
        return out_buf[0..mount.len];
    }

    return error.MountFailed;
}

fn unmountDmg(alloc: std.mem.Allocator, io: std.Io, mount_point: []const u8) void {
    _ = alloc;
    // Background detach: spawn `hdiutil detach` and drop the Child handle.
    // The volume unmounts while `nb` is already returning to the user; the
    // kernel reaps the still-running child when this process exits.
    _ = std.process.spawn(io, .{
        .argv = &.{ "hdiutil", "detach", "-force", "-quiet", mount_point },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
}

fn prepareStagedBinary(io: std.Io, staged: []const u8, relative: []const u8) !void {
    if (!safeRelativePath(relative)) return error.UnsafePath;
    var source_buf: [std.fs.max_path_bytes]u8 = undefined;
    const source = std.fmt.bufPrint(&source_buf, "{s}/{s}", .{ staged, relative }) catch return error.PathTooLong;
    var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPathFile(io, source, &resolved_buf);
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const r = try std.Io.Dir.cwd().realPathFile(io, staged, &root_buf);
    if (n <= r or !std.mem.startsWith(u8, resolved_buf[0..n], root_buf[0..r]) or resolved_buf[r] != '/') return error.UnsafePath;
    const file = try std.Io.Dir.openFileAbsolute(io, source, .{});
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.ArtifactFailed;
    // ZIP creators sometimes omit Unix execute bits. Keep the old binary
    // artifact permission contract without flattening the package layout.
    if (std.c.fchmod(file.handle, 0o755) != 0) return error.ArtifactFailed;
}

pub fn writeCommandWrapper(alloc: std.mem.Allocator, io: std.Io, caskroom_path: []const u8, wrap: @import("../api/cask.zig").CommandWrapper) ![]u8 {
    const script = try command_wrapper.render(alloc, .{
        .name = wrap.name,
        .executable = wrap.executable,
        .args = wrap.args,
        .env = wrap.env,
        .content = wrap.content,
    }, PREFIX, APPLICATIONS_DIR);
    defer alloc.free(script);
    const dir = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ caskroom_path, command_wrapper.dir_name });
    defer alloc.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, wrap.name });
    errdefer alloc.free(path);
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{ .permissions = .executable_file });
    defer file.close(io);
    try file.writeStreamingAll(io, script);
    if (std.c.fchmod(file.handle, 0o555) != 0) return error.ArtifactFailed;
    return path;
}

fn commitStagedArchive(io: std.Io, extracted: []const u8, destination: []const u8) !void {
    // rename replaces only an empty destination directory. A populated version
    // is never merged, which prevents mixed-version helpers on reinstall.
    try std.Io.Dir.renameAbsolute(extracted, destination, io);
}

const TraceTimer = struct {
    enabled: bool,
    start_ns: u64,

    fn start(enabled: bool) TraceTimer {
        return .{
            .enabled = enabled,
            .start_ns = if (enabled) traceMonoNs() else 0,
        };
    }

    fn read(self: TraceTimer) u64 {
        if (!self.enabled) return 0;
        return traceMonoNs() - self.start_ns;
    }
};

pub fn caskTraceEnabled() bool {
    const value = std.c.getenv("NANOBREW_CASK_TRACE") orelse return false;
    const span = std.mem.span(value);
    return span.len == 0 or !std.mem.eql(u8, span, "0");
}

pub fn traceCaskPhase(enabled: bool, token: []const u8, phase: []const u8, elapsed_ns: u64) void {
    if (!enabled) return;
    const elapsed_ms = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0;
    std.debug.print("[nb-cask-trace] token={s} phase={s} ms={d:.2}\n", .{ token, phase, elapsed_ms });
}

fn traceMonoNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn firstAppInstallConflictIn(io: std.Io, applications_dir: []const u8, cask: *const Cask) !?[]const u8 {
    for (cask.artifacts) |artifact| {
        switch (artifact) {
            .app => |app_name| {
                var dst_buf: [512]u8 = undefined;
                const dst = try appDestinationPath(applications_dir, app_name, &dst_buf);
                if (try appDestinationExists(io, dst)) return app_name;
            },
            else => {},
        }
    }
    return null;
}

fn firstInstallConflictIn(
    io: std.Io,
    applications_dir: []const u8,
    home_dir: ?[]const u8,
    cask: *const Cask,
    conflict_buf: []u8,
) !?DestinationConflict {
    for (cask.artifacts) |artifact| {
        switch (artifact) {
            .app => |app_name| {
                var dst_buf: [512]u8 = undefined;
                const dst = try appDestinationPath(applications_dir, app_name, &dst_buf);
                if (try pathExistsNoFollow(io, dst)) {
                    return try destinationConflict("app", dst, conflict_buf);
                }
            },
            .binary => |bin| {
                if (std.mem.indexOf(u8, bin.target, "..") != null or
                    std.mem.indexOfScalar(u8, bin.target, '/') != null)
                {
                    return error.UnsafePath;
                }
                var dst_buf: [512]u8 = undefined;
                const dst = std.fmt.bufPrint(&dst_buf, "{s}/bin/{s}", .{ PREFIX, bin.target }) catch return error.PathTooLong;
                if (try pathExistsNoFollow(io, dst)) {
                    return try destinationConflict("binary link", dst, conflict_buf);
                }
            },
            .font => |font_path| {
                if (!safeRelativePath(font_path)) return error.UnsafePath;
                const home = home_dir orelse continue;
                var dst_buf: [1024]u8 = undefined;
                const dst = fontDestinationPath(home, font_path, &dst_buf) catch |err| switch (err) {
                    error.UnsafePath => return err,
                    else => return error.PathTooLong,
                };
                if (try pathExistsNoFollow(io, dst)) {
                    return try destinationConflict("font", dst, conflict_buf);
                }
            },
            .artifact => |artifact_rule| {
                var dst_buf: [1024]u8 = undefined;
                if (try genericConflictDest(applications_dir, artifact_rule.target, &dst_buf)) |dst| {
                    if (try pathExistsNoFollow(io, dst)) {
                        return try destinationConflict("artifact", dst, conflict_buf);
                    }
                }
            },
            .suite => |suite| {
                var dst_buf: [1024]u8 = undefined;
                if (try genericConflictDest(applications_dir, suite.target, &dst_buf)) |dst| {
                    if (try pathExistsNoFollow(io, dst)) {
                        return try destinationConflict("suite", dst, conflict_buf);
                    }
                }
            },
            .pkg, .installer_script, .uninstall => {},
            .command_wrapper => |wrap| {
                if (std.mem.indexOf(u8, wrap.name, "..") != null or
                    std.mem.indexOfScalar(u8, wrap.name, '/') != null)
                {
                    return error.UnsafePath;
                }
                var dst_buf: [512]u8 = undefined;
                const dst = std.fmt.bufPrint(&dst_buf, "{s}/bin/{s}", .{ PREFIX, wrap.name }) catch return error.PathTooLong;
                if (try pathExistsNoFollow(io, dst)) {
                    return try destinationConflict("binary link", dst, conflict_buf);
                }
            },
        }
    }
    return null;
}

fn destinationConflict(kind: []const u8, path: []const u8, conflict_buf: []u8) !DestinationConflict {
    if (path.len > conflict_buf.len) return error.PathTooLong;
    @memcpy(conflict_buf[0..path.len], path);
    return .{ .kind = kind, .path = conflict_buf[0..path.len] };
}

fn appDestinationPath(applications_dir: []const u8, app_name: []const u8, buf: []u8) ![]const u8 {
    if (std.mem.indexOf(u8, app_name, "..") != null or
        !std.mem.endsWith(u8, app_name, ".app"))
    {
        return error.UnsafePath;
    }
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ applications_dir, std.fs.path.basename(app_name) }) catch error.PathTooLong;
}

fn appDestinationExists(io: std.Io, dst: []const u8) !bool {
    return pathExistsNoFollow(io, dst);
}

fn pathExistsNoFollow(io: std.Io, dst: []const u8) !bool {
    std.Io.Dir.access(.cwd(), io, dst, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn ensureDestinationAvailable(io: std.Io, dst: []const u8) !void {
    if (try pathExistsNoFollow(io, dst)) return error.DestinationAlreadyExists;
}

fn writeDestinationConflict(io: std.Io, kind: []const u8, path: []const u8) void {
    var _b: [1024]u8 = undefined;
    const _m = std.fmt.bufPrint(&_b, "nb: refusing to overwrite existing {s} at {s}\n", .{ kind, path }) catch "nb: refusing to overwrite existing destination\n";
    std.Io.File.stderr().writeStreamingAll(io, _m) catch {};
}

fn fontDestinationPath(home_dir: []const u8, font_path: []const u8, buf: []u8) ![]const u8 {
    if (!safeRelativePath(font_path)) return error.UnsafePath;
    return std.fmt.bufPrint(buf, "{s}/Library/Fonts/{s}", .{ home_dir, std.fs.path.basename(font_path) }) catch error.PathTooLong;
}

fn genericArtifactDestinationPath(target_path: []const u8, buf: []u8) ![]const u8 {
    if (std.mem.indexOf(u8, target_path, "..") != null) return error.UnsafePath;
    if (std.mem.startsWith(u8, target_path, "$HOMEBREW_PREFIX/")) {
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ PREFIX, target_path["$HOMEBREW_PREFIX/".len..] }) catch error.PathTooLong;
    }
    if (!std.mem.startsWith(u8, target_path, PREFIX)) return error.UnsafePath;
    if (target_path.len > buf.len) return error.PathTooLong;
    @memcpy(buf[0..target_path.len], target_path);
    return buf[0..target_path.len];
}

fn writeArtifactWarning(io: std.Io, message: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, message) catch {};
}

fn clearQuarantineIfPresent(alloc: std.mem.Allocator, io: std.Io, path: []const u8, recursive: bool) void {
    if (builtin.os.tag != .macos) return;
    if (!quarantineClearingEnabled()) return;

    if (!recursive) {
        // Direct removexattr syscall: skips two `/usr/bin/xattr` subprocess
        // spawns (~20 ms each) per non-recursive call. The probe-then-remove
        // pattern that lived here before was redundant — removexattr returns
        // -1 with errno=ENOATTR when the attribute is absent, which is the
        // common case and is silently ignored.
        if (path.len >= 1024) return;
        var path_z: [1024]u8 = undefined;
        @memcpy(path_z[0..path.len], path);
        path_z[path.len] = 0;
        _ = removexattr(@ptrCast(&path_z), "com.apple.quarantine", 0);
        return;
    }

    // Recursive case (newly-copied .app bundle): keep the subprocess for the
    // recursive walk, but drop the prior `xattr -p` pre-check. `xattr -dr`
    // is a silent no-op when the attribute is absent, so probing first was
    // an unnecessary fork+exec.
    const clear = std.process.run(alloc, io, .{
        .argv = &.{ "xattr", "-dr", "com.apple.quarantine", path },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    }) catch return;
    alloc.free(clear.stdout);
    alloc.free(clear.stderr);
}

fn quarantineClearingEnabled() bool {
    const value = std.c.getenv("NANOBREW_CASK_CLEAR_QUARANTINE") orelse return false;
    const span = std.mem.span(value);
    return span.len == 0 or !std.mem.eql(u8, span, "0");
}

fn safeRelativePath(path: []const u8) bool {
    return path.len > 0 and
        !std.mem.startsWith(u8, path, "/") and
        std.mem.indexOf(u8, path, "..") == null;
}

test "buildCaskHeaders includes UA override, referer, joined cookies, and split headers (#305)" {
    const cookies = [_]PostField{
        .{ .key = "a", .value = "1" },
        .{ .key = "b", .value = "2" },
    };
    const hdrs = [_][]const u8{ "X-One: foo", "X-Two: bar" };
    var cask = std.mem.zeroInit(Cask, .{});
    cask.user_agent = "Custom/9";
    cask.referer = "https://ref.example";
    cask.cookies = &cookies;
    cask.headers = &hdrs;

    var built = try buildCaskHeaders(std.testing.allocator, cask);
    defer built.deinit(std.testing.allocator);

    var ua: ?[]const u8 = null;
    var referer: ?[]const u8 = null;
    var cookie: ?[]const u8 = null;
    var x_one: ?[]const u8 = null;
    for (built.headers) |h| {
        if (std.mem.eql(u8, h.name, "User-Agent")) ua = h.value;
        if (std.mem.eql(u8, h.name, "Referer")) referer = h.value;
        if (std.mem.eql(u8, h.name, "Cookie")) cookie = h.value;
        if (std.mem.eql(u8, h.name, "X-One")) x_one = h.value;
    }
    try std.testing.expectEqualStrings("Custom/9", ua.?);
    try std.testing.expectEqualStrings("https://ref.example", referer.?);
    try std.testing.expectEqualStrings("a=1; b=2", cookie.?);
    try std.testing.expectEqualStrings("foo", x_one.?);
}

test "buildCaskHeaders defaults the User-Agent when the cask sets none" {
    const cask = std.mem.zeroInit(Cask, .{});
    var built = try buildCaskHeaders(std.testing.allocator, cask);
    defer built.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), built.headers.len);
    try std.testing.expectEqualStrings("User-Agent", built.headers[0].name);
    try std.testing.expectEqualStrings("Homebrew/4 (nanobrew)", built.headers[0].value);
}

test "buildFormBody encodes fields as x-www-form-urlencoded (#305)" {
    const fields = [_]PostField{
        .{ .key = "accept_license_agreement", .value = "accepted" },
        .{ .key = "submit", .value = "Download software" },
    };
    const body = try buildFormBody(std.testing.allocator, &fields);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings(
        "accept_license_agreement=accepted&submit=Download+software",
        body,
    );
}

test "firstAppInstallConflictIn detects existing app destination" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDir(std.testing.io, "Google Chrome.app", .default_dir);

    var applications_buf: [std.fs.max_path_bytes]u8 = undefined;
    const applications_dir = try std.fmt.bufPrint(&applications_buf, ".zig-cache/tmp/{s}", .{tmp_dir.sub_path[0..]});
    const artifacts = [_]Artifact{.{ .app = "Google Chrome.app" }};
    const cask = Cask{
        .token = "google-chrome",
        .name = "Google Chrome",
        .version = "1.0.0",
        .url = "https://example.test/googlechrome.dmg",
        .sha256 = "no_check",
        .homepage = "https://example.test",
        .desc = "Web browser",
        .auto_updates = true,
        .artifacts = &artifacts,
        .min_macos = null,
    };

    const conflict = try firstAppInstallConflictIn(std.testing.io, applications_dir, &cask);
    try std.testing.expect(conflict != null);
    try std.testing.expectEqualStrings("Google Chrome.app", conflict.?);
}

test "firstAppInstallConflictIn ignores absent app destination" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var applications_buf: [std.fs.max_path_bytes]u8 = undefined;
    const applications_dir = try std.fmt.bufPrint(&applications_buf, ".zig-cache/tmp/{s}", .{tmp_dir.sub_path[0..]});
    const artifacts = [_]Artifact{.{ .app = "Google Chrome.app" }};
    const cask = Cask{
        .token = "google-chrome",
        .name = "Google Chrome",
        .version = "1.0.0",
        .url = "https://example.test/googlechrome.dmg",
        .sha256 = "no_check",
        .homepage = "https://example.test",
        .desc = "Web browser",
        .auto_updates = true,
        .artifacts = &artifacts,
        .min_macos = null,
    };

    const conflict = try firstAppInstallConflictIn(std.testing.io, applications_dir, &cask);
    try std.testing.expect(conflict == null);
}

test "firstInstallConflictIn detects existing font destination" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(std.testing.io, "Library/Fonts");
    try tmp_dir.dir.writeFile(std.testing.io, .{
        .sub_path = "Library/Fonts/Example.ttf",
        .data = "existing font",
    });

    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home_dir = try std.fmt.bufPrint(&home_buf, ".zig-cache/tmp/{s}", .{tmp_dir.sub_path[0..]});
    const artifacts = [_]Artifact{.{ .font = "fonts/Example.ttf" }};
    const cask = Cask{
        .token = "example-font",
        .name = "Example Font",
        .version = "1.0.0",
        .url = "https://example.test/example.zip",
        .sha256 = "no_check",
        .homepage = "https://example.test",
        .desc = "Font",
        .auto_updates = false,
        .artifacts = &artifacts,
        .min_macos = null,
    };

    var conflict_buf: [1024]u8 = undefined;
    const conflict = try firstInstallConflictIn(std.testing.io, "/Applications", home_dir, &cask, &conflict_buf);
    try std.testing.expect(conflict != null);
    try std.testing.expectEqualStrings("font", conflict.?.kind);
    try std.testing.expect(std.mem.endsWith(u8, conflict.?.path, "/Library/Fonts/Example.ttf"));
}

test "copyPath refuses to overwrite existing destination" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(std.testing.io, .{
        .sub_path = "source.txt",
        .data = "new",
    });
    try tmp_dir.dir.writeFile(std.testing.io, .{
        .sub_path = "dest.txt",
        .data = "old",
    });

    var src_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src = try std.fmt.bufPrint(&src_buf, ".zig-cache/tmp/{s}/source.txt", .{tmp_dir.sub_path[0..]});
    var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dst = try std.fmt.bufPrint(&dst_buf, ".zig-cache/tmp/{s}/dest.txt", .{tmp_dir.sub_path[0..]});

    try std.testing.expectError(error.DestinationAlreadyExists, copyPath(std.testing.allocator, std.testing.io, src, dst));
}

fn expandInstallPath(alloc: std.mem.Allocator, value: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, value, "$HOMEBREW_PREFIX/")) {
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ PREFIX, value["$HOMEBREW_PREFIX/".len..] });
    }
    return alloc.dupe(u8, value);
}

fn parentPath(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse "/";
}

fn copyPath(alloc: std.mem.Allocator, io: std.Io, src: []const u8, dst: []const u8) !void {
    try ensureDestinationAvailable(io, dst);

    const parent = parentPath(dst);
    const mkdir = try std.process.run(alloc, io, .{ .argv = &.{ "mkdir", "-p", parent } });
    defer alloc.free(mkdir.stdout);
    defer alloc.free(mkdir.stderr);
    if (switch (mkdir.term) {
        .exited => |c| c != 0,
        else => true,
    }) return error.CopyFailed;

    try ensureDestinationAvailable(io, dst);

    const cp = try std.process.run(alloc, io, .{ .argv = &.{ "cp", "-R", src, dst } });
    defer alloc.free(cp.stdout);
    defer alloc.free(cp.stderr);
    if (switch (cp.term) {
        .exited => |c| c != 0,
        else => true,
    }) return error.CopyFailed;
}

fn copyGenericArtifact(
    alloc: std.mem.Allocator,
    io: std.Io,
    source_dir: []const u8,
    source_path: []const u8,
    target_path: []const u8,
) !void {
    if (!safeRelativePath(source_path) or std.mem.indexOf(u8, target_path, "..") != null) {
        return error.UnsafePath;
    }
    const expanded_target = try expandInstallPath(alloc, target_path);
    defer alloc.free(expanded_target);
    if (!std.mem.startsWith(u8, expanded_target, PREFIX)) return error.UnsafePath;

    var src_buf: [1024]u8 = undefined;
    const src = std.fmt.bufPrint(&src_buf, "{s}/{s}", .{ source_dir, source_path }) catch return error.PathTooLong;
    try copyPath(alloc, io, src, expanded_target);
}

/// Where a suite/artifact `target` maps on disk. nanobrew only ever writes a
/// cask payload under its own prefix or into /Applications; anything else
/// (e.g. /Library/Application Support) is skipped rather than failed (#303).
const GenericTargetKind = enum { prefix, applications, skip };

fn classifyGenericTarget(target_path: []const u8) GenericTargetKind {
    if (std.mem.indexOf(u8, target_path, "..") != null) return .skip;
    if (std.mem.startsWith(u8, target_path, "$HOMEBREW_PREFIX/")) return .prefix;
    if (std.mem.startsWith(u8, target_path, PREFIX)) return .prefix;
    if (std.mem.eql(u8, target_path, APPLICATIONS_DIR)) return .applications;
    if (std.mem.startsWith(u8, target_path, APPLICATIONS_DIR ++ "/")) return .applications;
    return .skip;
}

/// True when a suite/artifact `target` installs its payload into /Applications,
/// so the DB-record side (main.zig) and the install side agree on what landed.
pub fn artifactInstallsToApplications(target_path: []const u8) bool {
    return classifyGenericTarget(target_path) == .applications;
}

/// Resolve where a suite/artifact would be placed (for conflict detection), or
/// null when it targets neither the prefix nor /Applications (skipped).
fn genericConflictDest(applications_dir: []const u8, target_path: []const u8, buf: []u8) !?[]const u8 {
    return switch (classifyGenericTarget(target_path)) {
        .prefix => try genericArtifactDestinationPath(target_path, buf),
        .applications => std.fmt.bufPrint(buf, "{s}/{s}", .{ applications_dir, std.fs.path.basename(target_path) }) catch error.PathTooLong,
        .skip => null,
    };
}

/// Install a `suite`/`artifact` payload. /Applications targets go through the
/// same hardened cp -R + quarantine path as `app` artifacts; prefix targets use
/// the generic copy; everything else is skipped with a warning (not a failure).
fn installGenericArtifact(
    alloc: std.mem.Allocator,
    io: std.Io,
    source_dir: []const u8,
    source_path: []const u8,
    target_path: []const u8,
) !void {
    switch (classifyGenericTarget(target_path)) {
        .prefix => try copyGenericArtifact(alloc, io, source_dir, source_path, target_path),
        .applications => try installApplicationsArtifact(alloc, io, source_dir, source_path, target_path),
        .skip => {
            var _b: [1024]u8 = undefined;
            const _m = std.fmt.bufPrint(&_b, "nb: skipping artifact targeting {s} (outside nanobrew prefix and /Applications)\n", .{target_path}) catch "nb: skipping artifact outside managed directories\n";
            std.Io.File.stderr().writeStreamingAll(io, _m) catch {};
        },
    }
}

/// Copy a suite/artifact payload to /Applications/<basename(target)>. Mirrors the
/// `app` artifact safety model: relative source only, basename-only destination,
/// refuse to overwrite, clear Gatekeeper quarantine.
fn installApplicationsArtifact(
    alloc: std.mem.Allocator,
    io: std.Io,
    source_dir: []const u8,
    source_path: []const u8,
    target_path: []const u8,
) !void {
    if (!safeRelativePath(source_path)) return error.UnsafePath;
    const base = std.fs.path.basename(target_path);
    if (base.len == 0 or std.mem.indexOf(u8, base, "..") != null) return error.UnsafePath;

    var dst_buf: [512]u8 = undefined;
    const dst = std.fmt.bufPrint(&dst_buf, "{s}/{s}", .{ APPLICATIONS_DIR, base }) catch return error.PathTooLong;
    var src_buf: [1024]u8 = undefined;
    const src = std.fmt.bufPrint(&src_buf, "{s}/{s}", .{ source_dir, source_path }) catch return error.PathTooLong;

    std.Io.Dir.accessAbsolute(io, src, .{}) catch return error.SourceNotFound;
    if (try pathExistsNoFollow(io, dst)) return error.DestinationAlreadyExists;

    const cp = try std.process.run(alloc, io, .{ .argv = &.{ "cp", "-R", src, dst } });
    alloc.free(cp.stdout);
    alloc.free(cp.stderr);
    if (switch (cp.term) {
        .exited => |c| c != 0,
        else => true,
    }) return error.CopyFailed;

    if (comptime builtin.os.tag == .macos) {
        clearQuarantineIfPresent(alloc, io, dst, true);
    }
}

fn runInstallerScript(
    alloc: std.mem.Allocator,
    io: std.Io,
    format: DownloadFormat,
    dl_path: []const u8,
    source_dir: []const u8,
    executable: []const u8,
    args: []const []const u8,
) !void {
    if (!safeRelativePath(executable)) return error.UnsafePath;
    const exe_path = if (format == .shell_script) blk: {
        const chmod = try std.process.run(alloc, io, .{ .argv = &.{ "chmod", "+x", dl_path } });
        alloc.free(chmod.stdout);
        alloc.free(chmod.stderr);
        break :blk dl_path;
    } else blk: {
        var exe_buf: [1024]u8 = undefined;
        break :blk std.fmt.bufPrint(&exe_buf, "{s}/{s}", .{ source_dir, executable }) catch return error.PathTooLong;
    };

    var argv = try alloc.alloc([]const u8, args.len + 1);
    defer alloc.free(argv);
    argv[0] = exe_path;
    for (args, 0..) |arg, i| {
        argv[i + 1] = try expandInstallPath(alloc, arg);
    }
    defer {
        for (argv[1..]) |arg| alloc.free(arg);
    }

    const result = try std.process.run(alloc, io, .{ .argv = argv });
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (switch (result.term) {
        .exited => |c| c != 0,
        else => true,
    }) return error.InstallerFailed;
}

fn extractZip(alloc: std.mem.Allocator, io: std.Io, zip_path: []const u8, dest: []const u8) !void {
    const lib_io = io;
    try ensureZipSafe(alloc, lib_io, zip_path);

    // On macOS, Apple's `ditto` goes first, as in Homebrew. It folds AppleDouble
    // `._*` entries back into extended attributes. BSD `unzip` exits 0 but
    // writes them into the bundle as plain files, which breaks the app's code
    // signature (#425). ditto also reads zip variants unzip rejects (#224).
    if (comptime builtin.os.tag == .macos) {
        if (try runExtractor(alloc, lib_io, &.{ "ditto", "-x", "-k", zip_path, dest })) return;
    }
    // Elsewhere, or if ditto failed: BSD/Info-ZIP `unzip`.
    if (!try runExtractor(alloc, lib_io, &.{ "unzip", "-o", "-q", zip_path, "-d", dest })) return error.ExtractFailed;
}

/// Runs an archive extractor; true when it exited 0.
fn runExtractor(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) !bool {
    const result = std.process.run(alloc, io, .{
        .argv = argv,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(16 * 1024),
    }) catch return error.ExtractFailed;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    return switch (result.term) {
        .exited => |c| c == 0,
        else => false,
    };
}

fn ensureZipSafe(alloc: std.mem.Allocator, io: std.Io, zip_path: []const u8) !void {
    try ensureZipEntriesSafe(alloc, io, &.{ "unzip", "-Z1", zip_path });
    try ensureNoEntryUnderSymlink(alloc, io, zip_path);
}

/// Refuse a zip that stores a symlink and then an entry below it
/// (`link -> ../../x`, `link/file`). Whether such an entry is written through
/// the link depends on the extractor; `ditto` now goes first on macOS (#425).
/// Info-ZIP refuses it, and nanobrew refuses it for every extractor.
fn ensureNoEntryUnderSymlink(alloc: std.mem.Allocator, io: std.Io, zip_path: []const u8) !void {
    const res = std.process.run(alloc, io, .{
        .argv = &.{ "unzip", "-Z", zip_path },
        .stdout_limit = .limited(ZIP_LIST_STDOUT_LIMIT),
        .stderr_limit = .limited(16 * 1024),
    }) catch return error.ExtractFailed;
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    if (switch (res.term) {
        .exited => |code| code != 0,
        else => true,
    }) return error.ExtractFailed;
    if (zipEntryUnderSymlink(res.stdout)) return error.UnsafePath;
}

/// Entry name and type from one `unzip -Z` line
/// ("perms ver os size type method date time name"), or null for headers.
fn zipListingEntry(line: []const u8) ?struct { name: []const u8, symlink: bool } {
    var rest = std.mem.trimEnd(u8, line, "\r");
    var fields: [8][]const u8 = undefined;
    for (&fields) |*field| {
        rest = std.mem.trimStart(u8, rest, " ");
        const end = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
        field.* = rest[0..end];
        rest = rest[end..];
    }
    // The version column ("2.0", "3.0") tells entry lines from the summary lines.
    if (std.mem.indexOfScalar(u8, fields[1], '.') == null or !std.ascii.isDigit(fields[1][0])) return null;
    const name = std.mem.trimStart(u8, rest, " ");
    if (name.len == 0) return null;
    return .{ .name = name, .symlink = fields[0][0] == 'l' };
}

fn zipEntryUnderSymlink(listing: []const u8) bool {
    var links = std.mem.splitScalar(u8, listing, '\n');
    while (links.next()) |link_line| {
        const link = zipListingEntry(link_line) orelse continue;
        if (!link.symlink) continue;
        const prefix = std.mem.trimEnd(u8, link.name, "/");
        var entries = std.mem.splitScalar(u8, listing, '\n');
        while (entries.next()) |line| {
            const entry = zipListingEntry(line) orelse continue;
            if (entry.name.len > prefix.len and std.mem.startsWith(u8, entry.name, prefix) and entry.name[prefix.len] == '/') return true;
        }
    }
    return false;
}

fn ensureZipEntriesSafe(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    // Pre-list selected ZIP contents and check for path traversal.
    const list_result = std.process.run(alloc, io, .{
        .argv = argv,
        .stdout_limit = .limited(ZIP_LIST_STDOUT_LIMIT),
        .stderr_limit = .limited(16 * 1024),
    }) catch return error.ExtractFailed;
    defer alloc.free(list_result.stdout);
    defer alloc.free(list_result.stderr);
    if (switch (list_result.term) {
        .exited => |code| code != 0,
        else => true,
    }) return error.ExtractFailed;

    var saw_entry = false;
    var lines = std.mem.splitScalar(u8, list_result.stdout, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0) continue;
        saw_entry = true;
        if (std.mem.startsWith(u8, trimmed, "/") or
            std.mem.indexOf(u8, trimmed, "../") != null or
            std.mem.indexOf(u8, trimmed, "/..") != null)
        {
            return error.UnsafePath;
        }
    }
    if (!saw_entry) return error.ExtractFailed;
}

fn extractTarGz(alloc: std.mem.Allocator, io: std.Io, tar_path: []const u8, dest: []const u8) !void {
    const lib_io = io;
    const result = std.process.run(alloc, lib_io, .{
        .argv = &.{ "tar", "-xzf", tar_path, "--no-same-permissions", "-C", dest },
        .stdout_limit = .limited(4096),
    }) catch return error.ExtractFailed;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    if (switch (result.term) {
        .exited => |c| c != 0,
        else => true,
    }) return error.ExtractFailed;
}

fn extractTarXz(alloc: std.mem.Allocator, io: std.Io, tar_path: []const u8, dest: []const u8) !void {
    const lib_io = io;
    const result = std.process.run(alloc, lib_io, .{
        .argv = &.{ "tar", "-xJf", tar_path, "--no-same-permissions", "-C", dest },
        .stdout_limit = .limited(4096),
    }) catch return error.ExtractFailed;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    if (switch (result.term) {
        .exited => |c| c != 0,
        else => true,
    }) return error.ExtractFailed;
}

test "classifyGenericTarget routes prefix, applications, and skip" {
    try std.testing.expectEqual(GenericTargetKind.applications, classifyGenericTarget("/Applications/KiCad"));
    try std.testing.expectEqual(GenericTargetKind.applications, classifyGenericTarget(APPLICATIONS_DIR));
    try std.testing.expectEqual(GenericTargetKind.prefix, classifyGenericTarget("$HOMEBREW_PREFIX/etc/x"));
    try std.testing.expectEqual(GenericTargetKind.prefix, classifyGenericTarget(PREFIX ++ "/etc/x"));
    try std.testing.expectEqual(GenericTargetKind.skip, classifyGenericTarget("/Library/Application Support/kicad/demos"));
    try std.testing.expectEqual(GenericTargetKind.skip, classifyGenericTarget("/Applications/../etc/evil"));
}

test "artifactInstallsToApplications only true for /Applications targets" {
    try std.testing.expect(artifactInstallsToApplications("/Applications/KiCad"));
    try std.testing.expect(!artifactInstallsToApplications(PREFIX ++ "/share/foo"));
    try std.testing.expect(!artifactInstallsToApplications("/Library/Foo"));
    try std.testing.expect(!artifactInstallsToApplications("/Applications/../etc/evil"));
}

test "ownedCaskVersionOnDisk adopts the exact on-disk version" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "firefox/120.0");

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const caskroom_dir = try std.fmt.bufPrint(&root_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    var ver_buf: [256]u8 = undefined;
    const v = ownedCaskVersionOnDisk(std.testing.io, caskroom_dir, "firefox", "120.0", &ver_buf);
    try std.testing.expect(v != null);
    try std.testing.expectEqualStrings("120.0", v.?);
}

test "ownedCaskVersionOnDisk recovers an older payload when the API moved on" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // An interrupted run left 119.0 on disk; the API has since advanced to 120.0.
    try tmp.dir.createDirPath(std.testing.io, "firefox/119.0");

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const caskroom_dir = try std.fmt.bufPrint(&root_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    // Must report the REAL on-disk version so `nb upgrade` brings it current,
    // not the freshly-fetched 120.0 that was never installed.
    var ver_buf: [256]u8 = undefined;
    const v = ownedCaskVersionOnDisk(std.testing.io, caskroom_dir, "firefox", "120.0", &ver_buf);
    try std.testing.expect(v != null);
    try std.testing.expectEqualStrings("119.0", v.?);
}

test "ownedCaskVersionOnDisk returns null for a foreign app (no Caskroom payload)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // No token directory created: nanobrew owns nothing here, so a pre-existing
    // /Applications app must stay refused rather than adopted.

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const caskroom_dir = try std.fmt.bufPrint(&root_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    var ver_buf: [256]u8 = undefined;
    const v = ownedCaskVersionOnDisk(std.testing.io, caskroom_dir, "firefox", "120.0", &ver_buf);
    try std.testing.expect(v == null);
}

test "ownedCaskVersionOnDisk uses the basename for third-party tap tokens" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sley/1.2.3");

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const caskroom_dir = try std.fmt.bufPrint(&root_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    var ver_buf: [256]u8 = undefined;
    const v = ownedCaskVersionOnDisk(std.testing.io, caskroom_dir, "indaco/tap/sley", "1.2.3", &ver_buf);
    try std.testing.expect(v != null);
    try std.testing.expectEqualStrings("1.2.3", v.?);
}

/// Opens and discards a Caskroom entry for foo 1.0 under `tmp`, as
/// installCask's errdefer does when a later step fails.
fn failCaskInstallIn(io: std.Io, tmp: std.testing.TmpDir, caskroom_buf: *[std.fs.max_path_bytes]u8) ![]const u8 {
    const caskroom_dir = try std.fmt.bufPrint(caskroom_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var token_buf: [std.fs.max_path_bytes]u8 = undefined;
    const token_dir = try std.fmt.bufPrint(&token_buf, "{s}/foo", .{caskroom_dir});
    var version_buf: [std.fs.max_path_bytes]u8 = undefined;
    const version_dir = try std.fmt.bufPrint(&version_buf, "{s}/foo/1.0", .{caskroom_dir});
    const entry = try CaskroomEntry.open(io, token_dir, version_dir);
    entry.discard(io);
    return caskroom_dir;
}

test "failed cask install leaves no Caskroom entry for adoption (#451)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var caskroom_buf: [std.fs.max_path_bytes]u8 = undefined;
    const caskroom_dir = try failCaskInstallIn(io, tmp, &caskroom_buf);

    // Otherwise a hand-installed Foo.app would be adopted, and `nb remove` would delete it.
    var ver_buf: [256]u8 = undefined;
    try std.testing.expect(ownedCaskVersionOnDisk(io, caskroom_dir, "foo", "1.0", &ver_buf) == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "foo", .{}));
}

test "failed cask install removes an empty leftover version dir (#451)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "foo/1.0");

    var caskroom_buf: [std.fs.max_path_bytes]u8 = undefined;
    const caskroom_dir = try failCaskInstallIn(io, tmp, &caskroom_buf);

    var ver_buf: [256]u8 = undefined;
    try std.testing.expect(ownedCaskVersionOnDisk(io, caskroom_dir, "foo", "1.0", &ver_buf) == null);
}

test "failed cask install keeps the Caskroom payload of an earlier install (#451)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "foo/1.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "foo/1.0/foo-cli", .data = "payload" });

    var caskroom_buf: [std.fs.max_path_bytes]u8 = undefined;
    const caskroom_dir = try failCaskInstallIn(io, tmp, &caskroom_buf);

    var ver_buf: [256]u8 = undefined;
    const v = ownedCaskVersionOnDisk(io, caskroom_dir, "foo", "1.0", &ver_buf);
    try std.testing.expect(v != null);
    try std.testing.expectEqualStrings("1.0", v.?);
    try tmp.dir.access(io, "foo/1.0/foo-cli", .{});
}

test "writeCommandWrapper emits Homebrew's wrapper layout and script (#552)" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..n];
    try tmp.dir.writeFile(io, .{ .sub_path = "antigravity", .data = "#!/bin/sh\necho agy\n" });

    const wrap = @import("../api/cask.zig").CommandWrapper{
        .name = "agy",
        .executable = "$HOMEBREW_PREFIX/Caskroom/antigravity-cli/1.0/antigravity",
        .args = &.{},
        .env = &.{.{ .key = "AGY_CLI_DISABLE_AUTO_UPDATE", .value = "true" }},
        .content = "",
    };
    const path = try writeCommandWrapper(a, io, root, wrap);
    defer a.free(path);
    try tmp.dir.access(io, ".homebrew-command-wrappers/agy", .{});
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var buf: [512]u8 = undefined;
    const got = buf[0..try file.readPositionalAll(io, &buf, 0)];
    try std.testing.expect(std.mem.indexOf(u8, got, "AGY_CLI_DISABLE_AUTO_UPDATE=\"true\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "exec \"/opt/nanobrew/prefix/Caskroom/antigravity-cli/1.0/antigravity\"") != null);
}

test "archive staging preserves helpers resources and literal font names (#371 #373 #376)" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..n];
    const setup = try std.process.run(a, io, .{
        .argv = &.{ "sh", "-eu", "-c", "mkdir -p payload/bin payload/resources payload/platform-tools payload/fonts staging version; " ++
            "printf helper > payload/bin/host; printf metadata > payload/package.json; " ++
            "printf resource > payload/resources/data; printf adb > payload/platform-tools/adb; " ++
            "printf variable > 'payload/fonts/Mono[wght].ttf'; " ++
            "printf '#!/bin/sh\ncd \"$(dirname \"$0\")/..\"\ncat bin/host package.json resources/data\n' > payload/bin/cli; " ++
            "chmod +x payload/bin/cli; tar -czf fixture.tar.gz -C payload .; " ++
            "cd payload; zip -qr ../fixture.zip ." },
        .cwd = .{ .path = root },
    });
    defer a.free(setup.stdout);
    defer a.free(setup.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, setup.term);
    const tar = try std.fmt.allocPrint(a, "{s}/fixture.tar.gz", .{root});
    defer a.free(tar);
    const zip = try std.fmt.allocPrint(a, "{s}/fixture.zip", .{root});
    defer a.free(zip);
    const stage = try std.fmt.allocPrint(a, "{s}/staging", .{root});
    defer a.free(stage);
    const version = try std.fmt.allocPrint(a, "{s}/version", .{root});
    defer a.free(version);
    try extractTarGz(a, io, tar, stage);
    try prepareStagedBinary(io, stage, "bin/cli");
    try std.testing.expectError(error.UnsafePath, prepareStagedBinary(io, stage, "../fixture.zip"));
    try commitStagedArchive(io, stage, version);
    const cli = try std.fmt.allocPrint(a, "{s}/bin/cli", .{version});
    defer a.free(cli);
    const run = try std.process.run(a, io, .{ .argv = &.{cli} });
    defer a.free(run.stdout);
    defer a.free(run.stderr);
    try std.testing.expectEqualStrings("helpermetadataresource", run.stdout);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
    try std.Io.Dir.createDirAbsolute(io, stage, .default_dir);
    try extractZip(a, io, zip, stage);
    const font = try std.fmt.allocPrint(a, "{s}/fonts/Mono[wght].ttf", .{stage});
    defer a.free(font);
    try std.Io.Dir.accessAbsolute(io, font, .{});
    const adb = try std.fmt.allocPrint(a, "{s}/platform-tools/adb", .{stage});
    defer a.free(adb);
    try std.Io.Dir.accessAbsolute(io, adb, .{});
    // An existing version cannot absorb another package tree.
    if (commitStagedArchive(io, stage, version)) |_| return error.TestExpectedError else |_| {}
}

test "removeAppsIn reports apps it could not delete" {
    const io = std.testing.io;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(io, "Locked.app/Contents");
    var applications_buf: [std.fs.max_path_bytes]u8 = undefined;
    const applications_dir = try std.fmt.bufPrint(&applications_buf, ".zig-cache/tmp/{s}", .{tmp_dir.sub_path[0..]});
    var locked_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const locked = try std.mem.printSentinel(&locked_buf, "{s}/Locked.app", .{applications_dir}, 0);
    // Read-only bundle: its contents cannot be unlinked, like an app owned by
    // another user or protected by SIP.
    _ = std.c.chmod(locked, 0o555);
    defer _ = std.c.chmod(locked, 0o755);

    try removeAppsIn(io, applications_dir, &.{"Gone.app"});
    try std.testing.expectError(error.AppRemovalFailed, removeAppsIn(io, applications_dir, &.{ "Locked.app", "Gone.app" }));
}

test "removeAppsIn removes the installed app when the record keeps its subfolder" {
    const io = std.testing.io;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var applications_buf: [std.fs.max_path_bytes]u8 = undefined;
    const applications_dir = try std.fmt.bufPrint(&applications_buf, ".zig-cache/tmp/{s}", .{tmp_dir.sub_path[0..]});
    // `app "Sub/Foo.app"` installs to <applications>/Foo.app, but records
    // written by v0.1.214 and older keep "Sub/Foo.app".
    var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dst = try appDestinationPath(applications_dir, "Sub/Foo.app", &dst_buf);
    try std.Io.Dir.cwd().createDirPath(io, dst);

    try removeAppsIn(io, applications_dir, &.{"Sub/Foo.app"});
    try std.testing.expect(!try pathExistsNoFollow(io, dst));
}

test "removeBinariesIn keeps recorded binary links the cask does not own" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bin");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var bufs: [5][std.fs.max_path_bytes]u8 = undefined;
    const bin_dir = try std.fmt.bufPrint(&bufs[0], "{s}/bin", .{root});
    const payload = try std.fmt.bufPrint(&bufs[1], "{s}/Caskroom/tool/1.0", .{root});
    const applications = try std.fmt.bufPrint(&bufs[2], "{s}/Applications", .{root});
    const payload_bin = try std.fmt.bufPrint(&bufs[3], "{s}/tool", .{payload});
    const app_bin = try std.fmt.bufPrint(&bufs[4], "{s}/Tool.app/Contents/MacOS/tool-app", .{applications});
    try tmp.dir.symLink(io, payload_bin, "bin/tool", .{});
    try tmp.dir.symLink(io, app_bin, "bin/tool-app", .{});
    // Install skipped `mono` but recorded it; a formula linked bin/mono later.
    try tmp.dir.symLink(io, "../Cellar/mono/6.12/bin/mono", "bin/mono", .{});

    removeBinariesIn(io, bin_dir, payload, applications, &.{"Tool.app"}, &.{ "tool", "tool-app", "mono", "never-linked" });

    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "bin/tool", .{ .follow_symlinks = false }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "bin/tool-app", .{ .follow_symlinks = false }));
    _ = try tmp.dir.statFile(io, "bin/mono", .{ .follow_symlinks = false });
}

test "removeFontsIn deletes only recorded fonts inside the fonts dir" {
    const io = std.testing.io;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(io, "Fonts");
    for ([_][]const u8{ "Fonts/FiraCode-Regular.ttf", "Fonts/FiraCode-Bold.ttf", "Fonts/FiraCode-Light.ttf", "Fonts/UserFont.ttf", "outside.ttf" }) |name| {
        try tmp_dir.dir.writeFile(io, .{ .sub_path = name, .data = "font" });
    }
    var fonts_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const fonts_dir = try std.mem.printSentinel(&fonts_buf, ".zig-cache/tmp/{s}/Fonts", .{tmp_dir.sub_path[0..]}, 0);

    try removeFontsIn(io, fonts_dir, &.{ "FiraCode-Regular.ttf", "FiraCode-Bold.ttf", "Missing.ttf", "../outside.ttf", ".." });
    try std.testing.expectError(error.FileNotFound, tmp_dir.dir.access(io, "Fonts/FiraCode-Regular.ttf", .{}));
    try std.testing.expectError(error.FileNotFound, tmp_dir.dir.access(io, "Fonts/FiraCode-Bold.ttf", .{}));
    try tmp_dir.dir.access(io, "Fonts/UserFont.ttf", .{});
    try tmp_dir.dir.access(io, "outside.ttf", .{});

    // A font that cannot be deleted keeps the cask record for a retry.
    _ = std.c.chmod(fonts_dir, 0o555);
    defer _ = std.c.chmod(fonts_dir, 0o755);
    try std.testing.expectError(error.FontRemovalFailed, removeFontsIn(io, fonts_dir, &.{"FiraCode-Light.ttf"}));
}

test "zip listing parser finds entries stored below a symlink (#425)" {
    const listing =
        \\Archive:  fixture.zip
        \\Zip file size: 354 bytes, number of entries: 4
        \\lrwxr-xr-x  3.0 unx       13 bx stor 26-Jan-01 00:00 App.app/evil
        \\-rw-r--r--  3.0 unx        6 tx defN 26-Jan-01 00:00 App.app/evil/pwned
        \\lrwxr-xr-x  3.0 unx       24 bx stor 26-Jan-01 00:00 App.app/Contents/Frameworks/A.framework/Current
        \\-rw-r--r--  3.0 unx        6 tx defN 26-Jan-01 00:00 App.app/Contents/My File.txt
        \\4 files, 49 bytes uncompressed, 49 bytes compressed:  0.0%
        \\
    ;
    try std.testing.expect(zipEntryUnderSymlink(listing));
    const e = zipListingEntry("-rw-r--r--  3.0 unx        6 tx defN 26-Jan-01 00:00 App.app/Contents/My File.txt").?;
    try std.testing.expectEqualStrings("App.app/Contents/My File.txt", e.name);
    try std.testing.expect(!e.symlink);
    try std.testing.expect(zipListingEntry("Zip file size: 354 bytes, number of entries: 4") == null);
    // Framework-style symlinks with nothing stored below them are fine.
    try std.testing.expect(!zipEntryUnderSymlink(
        \\lrwxr-xr-x  3.0 unx       24 bx stor 26-Jan-01 00:00 App.app/Contents/Frameworks/A.framework/Current
        \\-rw-r--r--  3.0 unx        6 tx defN 26-Jan-01 00:00 App.app/Contents/Frameworks/A.framework/Versions/A/A
        \\-rw-r--r--  3.0 unx        6 tx defN 26-Jan-01 00:00 App.app/Contents/Frameworks/A.framework/CurrentX
        \\
    ));
}

test "extractZip refuses an entry stored below a symlink, whatever the extractor (#425)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // App.app/evil -> ../../escaped, then App.app/evil/pwned.
    try tmp.dir.writeFile(io, .{ .sub_path = "symlink-escape.zip", .data = @embedFile("testdata/symlink-escape.zip") });
    try tmp.dir.createDirPath(io, "escaped");
    try tmp.dir.createDirPath(io, "stage");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const zip = try std.fs.path.join(a, &.{ root, "symlink-escape.zip" });
    defer a.free(zip);
    const stage = try std.fs.path.join(a, &.{ root, "stage" });
    defer a.free(stage);
    try std.testing.expectError(error.UnsafePath, extractZip(a, io, zip, stage));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "escaped/pwned", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "stage/App.app", .{}));
}

// nanobrew — Installation state database
//
// Lightweight file-based database (JSON for v0).
// Tracks installed kegs, store references, and linked files.
// File: /opt/nanobrew/db/state.json

const std = @import("std");
const paths = @import("../platform/paths.zig");

const DB_PATH = paths.DB_PATH;

const LoadProblem = enum { too_large, read, parse };

/// The load warning for the file that was opened, not the default path (#473).
fn loadWarning(buf: []u8, problem: LoadProblem, path: []const u8) []const u8 {
    const text = switch (problem) {
        .too_large => "warning: nanobrew database is too large to load; it will not be modified: ",
        .read => "warning: nanobrew database read failed; it will not be modified: ",
        .parse => "warning: nanobrew database parse failed; it will not be modified until repaired or removed: ",
    };
    return std.fmt.bufPrint(buf, "{s}{s}\n", .{ text, path }) catch text;
}

fn warnLoad(problem: LoadProblem, path: []const u8) void {
    var buf: [std.fs.max_path_bytes + 128]u8 = undefined;
    std.Io.File.stderr().writeStreamingAll(paths.safe_io, loadWarning(&buf, problem, path)) catch {};
}

pub const Keg = struct {
    name: []const u8,
    source_token: ?[]const u8 = null,
    version: []const u8,
    sha256: []const u8 = "",
    pinned: bool = false,
    installed_at: i64 = 0,
    probe_success: bool = false,
    probed_at: i64 = 0,
    probe_schema: u32 = 0,
    probe_platform: u32 = 0,

    pub fn lookupToken(self: Keg) []const u8 {
        return self.source_token orelse self.name;
    }

    pub fn matchesName(self: Keg, name: []const u8) bool {
        return std.mem.eql(u8, self.name, name) or std.mem.eql(u8, self.lookupToken(), name);
    }

    fn deinit(self: Keg, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
        alloc.free(self.version);
        alloc.free(self.sha256);
        if (self.source_token) |token| alloc.free(token);
    }
};

pub const InstallAction = enum { install, keep, keep_pinned };

/// How `nb install` treats a resolved formula. `recorded` is its DB record,
/// `keg_ver` the Cellar keg found for the resolved version (null if none),
/// `sha256` the resolved artifact digest, and `explicit_version` is set for a
/// `name@version` / `name@trusted` request.
pub fn installAction(recorded: ?Keg, keg_ver: ?[]const u8, sha256: []const u8, explicit_version: bool) InstallAction {
    const keg = recorded orelse return if (keg_ver == null) .install else .keep;
    const same_keg = if (keg_ver) |ver| std.mem.eql(u8, keg.version, ver) else false;
    const artifact_changed = same_keg and sha256.len > 0 and
        keg.sha256.len > 0 and !std.mem.eql(u8, keg.sha256, sha256);
    // A pin holds the recorded keg against newer versions and rebuilt bottles,
    // also when it is only a dependency of what the user asked for.
    if (keg.pinned and !explicit_version and (!same_keg or artifact_changed)) return .keep_pinned;
    return if (keg_ver == null or artifact_changed) .install else .keep;
}

pub const CaskRecord = struct {
    token: []const u8,
    canonical_token: []const u8 = "",
    version: []const u8,
    sha256: []const u8 = "",
    apps: []const []const u8,
    binaries: []const []const u8,
    /// Font file names copied into ~/Library/Fonts, so removal can delete them.
    fonts: []const []const u8 = &.{},
    probe_success: bool = false,
    probed_at: i64 = 0,
    probe_schema: u32 = 0,
    probe_platform: u32 = 0,
};

pub const HistoryEntry = struct {
    version: []const u8,
    source_token: ?[]const u8 = null,
    sha256: []const u8,
    installed_at: i64,
};

pub const DebRecord = struct {
    name: []const u8,
    version: []const u8,
    files: []const []const u8,
    sha256: []const u8 = "",
    installed_at: i64 = 0,
};

pub const Database = struct {
    alloc: std.mem.Allocator,
    path: []const u8 = DB_PATH,
    kegs: std.ArrayList(Keg),
    casks: std.ArrayList(CaskRecord),
    debs: std.ArrayList(DebRecord),
    history: std.StringHashMap(std.ArrayList(HistoryEntry)),
    dirty: bool = false,
    loaded_mtime_ns: ?i96 = null,
    /// The file exists but could not be read or parsed. Saving would replace
    /// every record with whatever this run added, so save() refuses.
    unreadable: bool = false,

    pub const MAX_DB_SIZE: usize = 16 * 1024 * 1024;

    pub fn open(alloc: std.mem.Allocator) !Database {
        return openAt(alloc, DB_PATH);
    }

    pub fn openAt(alloc: std.mem.Allocator, path: []const u8) !Database {
        var db = Database{
            .alloc = alloc,
            .path = path,
            .kegs = .empty,
            .casks = .empty,
            .debs = .empty,
            .history = std.StringHashMap(std.ArrayList(HistoryEntry)).init(alloc),
        };

        const lib_io = paths.safe_io;
        const file = std.Io.Dir.openFileAbsolute(lib_io, path, .{}) catch return db;
        defer file.close(lib_io);

        const max_state_bytes = MAX_DB_SIZE;
        const st = file.stat(lib_io) catch return db;
        db.loaded_mtime_ns = st.mtime.nanoseconds;
        if (st.size > max_state_bytes) {
            warnLoad(.too_large, path);
            db.unreadable = true;
            return db;
        }
        const contents = alloc.alloc(u8, st.size) catch {
            db.unreadable = true;
            return db;
        };
        const n_read = file.readPositionalAll(lib_io, contents, 0) catch {
            alloc.free(contents);
            warnLoad(.read, path);
            db.unreadable = true;
            return db;
        };
        defer alloc.free(contents);
        const data = contents[0..n_read];
        if (data.len == 0) return db;

        const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch {
            warnLoad(.parse, path);
            db.unreadable = true;
            return db;
        };
        defer parsed.deinit();
        if (parsed.value == .object) {
            if (parsed.value.object.get("kegs")) |kegs_val| {
                if (kegs_val == .array) {
                    for (kegs_val.array.items) |item| {
                        if (item == .object) {
                            const kname = getStr(item.object, "name") orelse continue;
                            const kver = getStr(item.object, "version") orelse continue;
                            const ksha = getStr(item.object, "sha256") orelse "";
                            const kpinned = getBool(item.object, "pinned");
                            const kinst = getInt(item.object, "installed_at");
                            const kprobe = getBool(item.object, "probe_success");
                            const kprobed = getInt(item.object, "probed_at");
                            const kprobe_schema = getU32(item.object, "probe_schema");
                            const kprobe_platform = getU32(item.object, "probe_platform");
                            // All-or-nothing: free any prior dupes if a
                            // later alloc or append fails so we never
                            // leak a partial Keg on OOM.
                            const k_name = alloc.dupe(u8, kname) catch continue;
                            const k_ver = alloc.dupe(u8, kver) catch {
                                alloc.free(k_name);
                                continue;
                            };
                            const k_sha = alloc.dupe(u8, ksha) catch {
                                alloc.free(k_name);
                                alloc.free(k_ver);
                                continue;
                            };
                            const k_source = dupeSourceToken(alloc, getStr(item.object, "source_token")) catch {
                                alloc.free(k_name);
                                alloc.free(k_ver);
                                alloc.free(k_sha);
                                continue;
                            };
                            const keg: Keg = .{
                                .name = k_name,
                                .source_token = k_source,
                                .version = k_ver,
                                .sha256 = k_sha,
                                .pinned = kpinned,
                                .installed_at = kinst,
                                .probe_success = kprobe,
                                .probed_at = kprobed,
                                .probe_schema = kprobe_schema,
                                .probe_platform = kprobe_platform,
                            };
                            db.kegs.append(alloc, keg) catch keg.deinit(alloc);
                        }
                    }
                }
            }
            if (parsed.value.object.get("casks")) |casks_val| {
                if (casks_val == .array) {
                    for (casks_val.array.items) |item| {
                        if (item != .object) continue;
                        const ctoken = getStr(item.object, "token") orelse continue;
                        const ccanonical = getStr(item.object, "canonical_token") orelse ctoken;
                        const cver = getStr(item.object, "version") orelse continue;
                        const csha = getStr(item.object, "sha256") orelse "";
                        const cprobe = getBool(item.object, "probe_success");
                        const cprobed = getInt(item.object, "probed_at");
                        const cprobe_schema = getU32(item.object, "probe_schema");
                        const cprobe_platform = getU32(item.object, "probe_platform");

                        var capps: std.ArrayList([]const u8) = .empty;
                        if (item.object.get("apps")) |apps_val| {
                            if (apps_val == .array) {
                                for (apps_val.array.items) |a| {
                                    if (a == .string) {
                                        capps.append(alloc, alloc.dupe(u8, a.string) catch continue) catch {};
                                    }
                                }
                            }
                        }

                        var cbins: std.ArrayList([]const u8) = .empty;
                        if (item.object.get("binaries")) |bins_val| {
                            if (bins_val == .array) {
                                for (bins_val.array.items) |b| {
                                    if (b == .string) {
                                        cbins.append(alloc, alloc.dupe(u8, b.string) catch continue) catch {};
                                    }
                                }
                            }
                        }

                        // Absent in records written before fonts were tracked.
                        var cfonts: std.ArrayList([]const u8) = .empty;
                        if (item.object.get("fonts")) |fonts_val| {
                            if (fonts_val == .array) {
                                for (fonts_val.array.items) |f| {
                                    if (f == .string) {
                                        cfonts.append(alloc, alloc.dupe(u8, f.string) catch continue) catch {};
                                    }
                                }
                            }
                        }

                        const c_token = alloc.dupe(u8, ctoken) catch continue;
                        const c_canonical = alloc.dupe(u8, ccanonical) catch {
                            alloc.free(c_token);
                            continue;
                        };
                        const c_ver = alloc.dupe(u8, cver) catch {
                            alloc.free(c_token);
                            alloc.free(c_canonical);
                            continue;
                        };
                        const c_sha = alloc.dupe(u8, csha) catch {
                            alloc.free(c_token);
                            alloc.free(c_canonical);
                            alloc.free(c_ver);
                            continue;
                        };
                        const c_apps = capps.toOwnedSlice(alloc) catch {
                            alloc.free(c_token);
                            alloc.free(c_canonical);
                            alloc.free(c_ver);
                            alloc.free(c_sha);
                            continue;
                        };
                        const c_bins = cbins.toOwnedSlice(alloc) catch {
                            alloc.free(c_token);
                            alloc.free(c_canonical);
                            alloc.free(c_ver);
                            alloc.free(c_sha);
                            for (c_apps) |s| alloc.free(s);
                            alloc.free(c_apps);
                            continue;
                        };
                        const c_fonts = cfonts.toOwnedSlice(alloc) catch {
                            alloc.free(c_token);
                            alloc.free(c_canonical);
                            alloc.free(c_ver);
                            alloc.free(c_sha);
                            for (c_apps) |s| alloc.free(s);
                            alloc.free(c_apps);
                            for (c_bins) |s| alloc.free(s);
                            alloc.free(c_bins);
                            continue;
                        };
                        db.casks.append(alloc, .{
                            .token = c_token,
                            .canonical_token = c_canonical,
                            .version = c_ver,
                            .sha256 = c_sha,
                            .apps = c_apps,
                            .binaries = c_bins,
                            .fonts = c_fonts,
                            .probe_success = cprobe,
                            .probed_at = cprobed,
                            .probe_schema = cprobe_schema,
                            .probe_platform = cprobe_platform,
                        }) catch {
                            alloc.free(c_token);
                            alloc.free(c_canonical);
                            alloc.free(c_ver);
                            alloc.free(c_sha);
                            for (c_apps) |s| alloc.free(s);
                            alloc.free(c_apps);
                            for (c_bins) |s| alloc.free(s);
                            alloc.free(c_bins);
                            for (c_fonts) |s| alloc.free(s);
                            alloc.free(c_fonts);
                        };
                    }
                }
            }
            if (parsed.value.object.get("history")) |hist_val| {
                if (hist_val == .object) {
                    var hist_iter = hist_val.object.iterator();
                    while (hist_iter.next()) |entry| {
                        const pkg_name = alloc.dupe(u8, entry.key_ptr.*) catch continue;
                        var entries: std.ArrayList(HistoryEntry) = .empty;
                        if (entry.value_ptr.* == .array) {
                            for (entry.value_ptr.array.items) |h_item| {
                                if (h_item != .object) continue;
                                const hver = getStr(h_item.object, "version") orelse continue;
                                const hsha = getStr(h_item.object, "sha256") orelse "";
                                const hinst = getInt(h_item.object, "installed_at");
                                const h_ver_s = alloc.dupe(u8, hver) catch continue;
                                const h_sha_s = alloc.dupe(u8, hsha) catch {
                                    alloc.free(h_ver_s);
                                    continue;
                                };
                                const h_source_s = dupeSourceToken(alloc, getStr(h_item.object, "source_token")) catch {
                                    alloc.free(h_ver_s);
                                    alloc.free(h_sha_s);
                                    continue;
                                };
                                entries.append(alloc, .{
                                    .version = h_ver_s,
                                    .source_token = h_source_s,
                                    .sha256 = h_sha_s,
                                    .installed_at = hinst,
                                }) catch {
                                    alloc.free(h_ver_s);
                                    alloc.free(h_sha_s);
                                    if (h_source_s) |token| alloc.free(token);
                                };
                            }
                        }
                        db.history.put(pkg_name, entries) catch {};
                    }
                }
            }
            if (parsed.value.object.get("deb_packages")) |debs_val| {
                if (debs_val == .array) {
                    for (debs_val.array.items) |item| {
                        if (item != .object) continue;
                        const dname = getStr(item.object, "name") orelse continue;
                        const dver = getStr(item.object, "version") orelse continue;
                        const dsha = getStr(item.object, "sha256") orelse "";
                        const dinst = getInt(item.object, "installed_at");

                        var dfiles: std.ArrayList([]const u8) = .empty;
                        if (item.object.get("files")) |files_val| {
                            if (files_val == .array) {
                                for (files_val.array.items) |f| {
                                    if (f == .string) {
                                        dfiles.append(alloc, alloc.dupe(u8, f.string) catch continue) catch {};
                                    }
                                }
                            }
                        }

                        const d_name = alloc.dupe(u8, dname) catch continue;
                        const d_ver = alloc.dupe(u8, dver) catch {
                            alloc.free(d_name);
                            continue;
                        };
                        const d_files = dfiles.toOwnedSlice(alloc) catch {
                            alloc.free(d_name);
                            alloc.free(d_ver);
                            continue;
                        };
                        const d_sha = alloc.dupe(u8, dsha) catch {
                            alloc.free(d_name);
                            alloc.free(d_ver);
                            for (d_files) |s| alloc.free(s);
                            alloc.free(d_files);
                            continue;
                        };
                        db.debs.append(alloc, .{
                            .name = d_name,
                            .version = d_ver,
                            .files = d_files,
                            .sha256 = d_sha,
                            .installed_at = dinst,
                        }) catch {
                            alloc.free(d_name);
                            alloc.free(d_ver);
                            for (d_files) |s| alloc.free(s);
                            alloc.free(d_files);
                            alloc.free(d_sha);
                        };
                    }
                }
            }
        }

        return db;
    }

    pub fn close(self: *Database) void {
        self.save() catch |err| {
            var _warn_buf: [256]u8 = undefined;
            const _warn_msg = std.fmt.bufPrint(&_warn_buf, "nb: WARNING: failed to save package database: {}\n", .{err}) catch "nb: WARNING: failed to save package database\n";
            std.Io.File.stderr().writeStreamingAll(paths.safe_io, _warn_msg) catch {};
        };
        for (self.kegs.items) |keg| keg.deinit(self.alloc);
        self.kegs.deinit(self.alloc);
        for (self.casks.items) |c| {
            self.alloc.free(c.token);
            self.alloc.free(c.canonical_token);
            self.alloc.free(c.version);
            self.alloc.free(c.sha256);
            for (c.apps) |a| self.alloc.free(a);
            self.alloc.free(c.apps);
            for (c.binaries) |b| self.alloc.free(b);
            self.alloc.free(c.binaries);
            for (c.fonts) |f| self.alloc.free(f);
            self.alloc.free(c.fonts);
        }
        self.casks.deinit(self.alloc);
        for (self.debs.items) |d| {
            self.alloc.free(d.name);
            self.alloc.free(d.version);
            self.alloc.free(d.sha256);
            for (d.files) |f| self.alloc.free(f);
            self.alloc.free(d.files);
        }
        self.debs.deinit(self.alloc);
        var hist_it = self.history.iterator();
        while (hist_it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            for (entry.value_ptr.items) |h| {
                self.alloc.free(h.version);
                self.alloc.free(h.sha256);
                if (h.source_token) |token| self.alloc.free(token);
            }
            entry.value_ptr.deinit(self.alloc);
        }
        self.history.deinit();
    }

    fn nowUnix() i64 {
        const io = paths.safe_io;
        const now = std.Io.Timestamp.now(io, .real);
        return @as(i64, @truncate(@divTrunc(now.nanoseconds, std.time.ns_per_s)));
    }

    pub fn recordInstall(self: *Database, name: []const u8, version: []const u8, sha256: []const u8) !void {
        return self.recordInstallWithSource(name, version, sha256, null);
    }

    pub fn recordInstallWithSource(self: *Database, name: []const u8, version: []const u8, sha256: []const u8, source_token: ?[]const u8) !void {
        // Duplicate borrowed fields before freeing any old record.
        const own_name = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(own_name);
        const own_version = try self.alloc.dupe(u8, version);
        errdefer self.alloc.free(own_version);
        const own_sha = try self.alloc.dupe(u8, sha256);
        errdefer self.alloc.free(own_sha);
        const own_source = try dupeSourceToken(self.alloc, source_token);
        errdefer if (own_source) |token| self.alloc.free(token);
        try self.kegs.ensureUnusedCapacity(self.alloc, 1);

        var pinned = false;
        var i: usize = 0;
        while (i < self.kegs.items.len) {
            if (std.mem.eql(u8, self.kegs.items[i].name, own_name)) {
                const old = self.kegs.items[i];
                pinned = pinned or old.pinned;
                self.pushHistory(own_name, old) catch {};
                old.deinit(self.alloc);
                _ = self.kegs.orderedRemove(i);
            } else {
                i += 1;
            }
        }

        self.kegs.appendAssumeCapacity(.{
            .name = own_name,
            .version = own_version,
            .sha256 = own_sha,
            .source_token = own_source,
            .pinned = pinned,
            .installed_at = nowUnix(),
        });
        self.dirty = true;
    }

    /// Fill in a legacy keg's source without replacing it or changing its evidence.
    pub fn repairKegSource(self: *Database, name: []const u8, version: []const u8, source_token: []const u8) !void {
        for (self.kegs.items) |*keg| {
            if (!std.mem.eql(u8, keg.name, name) or !std.mem.eql(u8, keg.version, version)) continue;
            if (keg.source_token != null) return;
            keg.source_token = try self.alloc.dupe(u8, source_token);
            self.dirty = true;
            return;
        }
    }

    pub fn recordKegProbe(
        self: *Database,
        name: []const u8,
        version: []const u8,
        sha256: []const u8,
        success: bool,
        schema: u32,
        platform: u32,
    ) !void {
        for (self.kegs.items) |*keg| {
            if (!std.mem.eql(u8, keg.name, name) or
                !std.mem.eql(u8, keg.version, version) or
                !std.mem.eql(u8, keg.sha256, sha256)) continue;
            keg.probe_success = success;
            keg.probed_at = nowUnix();
            keg.probe_schema = schema;
            keg.probe_platform = platform;
            self.dirty = true;
            return;
        }
        return error.IdentityChanged;
    }

    fn pushHistory(self: *Database, name: []const u8, old: Keg) !void {
        const gop = try self.history.getOrPut(name);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.alloc.dupe(u8, name);
            gop.value_ptr.* = .empty;
        }
        // All-or-nothing: if append fails we must free both dupes, and
        // if the second dupe fails we must free the first. `catch ""`
        // on a leaked dupe would silently leak on OOM.
        const ver_owned = try self.alloc.dupe(u8, old.version);
        errdefer self.alloc.free(ver_owned);
        const sha_owned = try self.alloc.dupe(u8, old.sha256);
        errdefer self.alloc.free(sha_owned);
        const source_owned = try dupeSourceToken(self.alloc, old.source_token);
        errdefer if (source_owned) |token| self.alloc.free(token);
        try gop.value_ptr.append(self.alloc, .{
            .version = ver_owned,
            .sha256 = sha_owned,
            .source_token = source_owned,
            .installed_at = old.installed_at,
        });
    }

    pub fn recordRemoval(self: *Database, name: []const u8, alloc: std.mem.Allocator) !void {
        _ = alloc;
        var i: usize = 0;
        while (i < self.kegs.items.len) {
            if (std.mem.eql(u8, self.kegs.items[i].name, name)) {
                self.kegs.items[i].deinit(self.alloc);
                _ = self.kegs.orderedRemove(i);
            } else {
                i += 1;
            }
        }
        self.dirty = true;
    }

    pub fn findKeg(self: *Database, name: []const u8) ?Keg {
        for (self.kegs.items) |keg| {
            if (std.mem.eql(u8, keg.name, name)) return keg;
        }
        return null;
    }

    pub fn findKegForUpdate(self: *Database, token: []const u8) ?Keg {
        for (self.kegs.items) |keg| {
            if (keg.matchesName(token)) return keg;
        }
        return null;
    }

    pub fn listInstalled(self: *Database, alloc: std.mem.Allocator) ![]Keg {
        const result = try alloc.alloc(Keg, self.kegs.items.len);
        @memcpy(result, self.kegs.items);
        return result;
    }

    pub fn recordCaskInstall(self: *Database, token: []const u8, canonical_token: []const u8, version: []const u8, sha256: []const u8, apps: []const []const u8, binaries: []const []const u8, fonts: []const []const u8) !void {
        // Build the replacement first: callers may pass fields borrowed from
        // the existing record, and allocation failure must preserve that record.
        const replacement = try dupeCaskRecord(self.alloc, .{ .token = token, .canonical_token = canonical_token, .version = version, .sha256 = sha256, .apps = apps, .binaries = binaries, .fonts = fonts });
        errdefer freeCaskRecord(self.alloc, replacement);
        try self.casks.ensureUnusedCapacity(self.alloc, 1);
        var i: usize = 0;
        while (i < self.casks.items.len) {
            const existing = self.casks.items[i];
            if (std.mem.eql(u8, existing.token, replacement.token) or
                std.mem.eql(u8, existing.canonical_token, replacement.canonical_token))
            {
                freeCaskRecord(self.alloc, existing);
                _ = self.casks.orderedRemove(i);
            } else i += 1;
        }
        self.casks.appendAssumeCapacity(replacement);
        self.dirty = true;
    }

    pub fn recordCaskProbe(
        self: *Database,
        canonical_token: []const u8,
        version: []const u8,
        sha256: []const u8,
        success: bool,
        schema: u32,
        platform: u32,
    ) !void {
        for (self.casks.items) |*cask| {
            if (!std.mem.eql(u8, cask.canonical_token, canonical_token) or
                !std.mem.eql(u8, cask.version, version) or
                !std.mem.eql(u8, cask.sha256, sha256)) continue;
            cask.probe_success = success;
            cask.probed_at = nowUnix();
            cask.probe_schema = schema;
            cask.probe_platform = platform;
            self.dirty = true;
            return;
        }
        return error.IdentityChanged;
    }

    /// Persist the database to disk now if there are unsaved changes, without
    /// closing it. close() still flushes implicitly; this lets a long-running
    /// multi-item install checkpoint progress so an interrupted run does not
    /// lose records for items that already completed (issue #302).
    pub fn flush(self: *Database) !void {
        return self.save();
    }

    pub fn recordCaskRemoval(self: *Database, token: []const u8, alloc: std.mem.Allocator) !void {
        _ = alloc;
        var i: usize = 0;
        while (i < self.casks.items.len) {
            const existing = self.casks.items[i];
            if (std.mem.eql(u8, existing.token, token) or
                std.mem.eql(u8, existing.canonical_token, token))
            {
                const old_cask = existing;
                self.alloc.free(old_cask.token);
                self.alloc.free(old_cask.canonical_token);
                self.alloc.free(old_cask.version);
                self.alloc.free(old_cask.sha256);
                for (old_cask.apps) |a| self.alloc.free(a);
                self.alloc.free(old_cask.apps);
                for (old_cask.binaries) |b| self.alloc.free(b);
                self.alloc.free(old_cask.binaries);
                for (old_cask.fonts) |f| self.alloc.free(f);
                self.alloc.free(old_cask.fonts);
                _ = self.casks.orderedRemove(i);
            } else {
                i += 1;
            }
        }
        self.dirty = true;
    }

    pub fn findCask(self: *Database, token: []const u8) ?CaskRecord {
        for (self.casks.items) |c| {
            if (std.mem.eql(u8, c.token, token) or
                std.mem.eql(u8, c.canonical_token, token)) return c;
        }
        return null;
    }

    pub const CaskLookup = union(enum) {
        none,
        found: CaskRecord,
        /// The short name matches more than one installed tap cask.
        ambiguous: usize,
    };

    /// `findCask`, plus an unambiguous tap short name: `nanobrew-ui` resolves
    /// to an installed `Rex57/tap/nanobrew-ui` only when no other installed
    /// tap cask has that short name (#495). Names containing `/` must match
    /// exactly.
    pub fn lookupCask(self: *Database, name: []const u8) CaskLookup {
        if (name.len == 0) return .none;
        if (self.findCask(name)) |c| return .{ .found = c };
        if (std.mem.indexOfScalar(u8, name, '/') != null) return .none;
        var hit: ?CaskRecord = null;
        var count: usize = 0;
        for (self.casks.items) |c| {
            if (!std.mem.eql(u8, tapShortName(c.token), name) and
                !std.mem.eql(u8, tapShortName(c.canonical_token), name)) continue;
            count += 1;
            hit = c;
        }
        if (count == 1) return .{ .found = hit.? };
        if (count > 1) return .{ .ambiguous = count };
        return .none;
    }

    fn tapShortName(token: []const u8) []const u8 {
        const slash = std.mem.lastIndexOfScalar(u8, token, '/') orelse return "";
        return token[slash + 1 ..];
    }

    pub fn listInstalledCasks(self: *Database, alloc: std.mem.Allocator) ![]CaskRecord {
        const result = try alloc.alloc(CaskRecord, self.casks.items.len);
        @memcpy(result, self.casks.items);
        return result;
    }

    pub fn setPinned(self: *Database, name: []const u8, pinned: bool) !void {
        for (self.kegs.items) |*keg| {
            if (std.mem.eql(u8, keg.name, name)) {
                keg.pinned = pinned;
                self.dirty = true;
                return;
            }
        }
        return error.NotFound;
    }

    pub fn getHistory(self: *Database, name: []const u8) []const HistoryEntry {
        if (self.history.get(name)) |list| {
            return list.items;
        }
        return &.{};
    }

    /// Keep only the `keep` most recent history entries per package (#554).
    /// `nb cleanup` treats every history SHA as live, so dropping the oldest
    /// entries is what lets the following orphan sweep reclaim their
    /// `store/<sha>` payloads. At least one entry is always retained, because
    /// `nb rollback` resolves the previous version from the newest entry with a
    /// different version. Returns the number of entries dropped (or, in
    /// dry-run mode, that would be dropped).
    pub fn pruneHistory(self: *Database, keep: usize, dry_run: bool) usize {
        const target = @max(keep, 1);
        var dropped: usize = 0;
        var it = self.history.iterator();
        while (it.next()) |entry| {
            const list = entry.value_ptr;
            if (list.items.len <= target) continue;
            const remove_count = list.items.len - target;
            dropped += remove_count;
            if (dry_run) continue;
            for (list.items[0..remove_count]) |old| {
                self.alloc.free(old.version);
                self.alloc.free(old.sha256);
                if (old.source_token) |token| self.alloc.free(token);
            }
            std.mem.copyForwards(HistoryEntry, list.items[0..target], list.items[remove_count..]);
            list.shrinkRetainingCapacity(target);
        }
        if (dropped > 0 and !dry_run) self.dirty = true;
        return dropped;
    }

    pub fn recordDebInstall(self: *Database, name: []const u8, version: []const u8, sha256: []const u8, files: []const []const u8) !void {
        var ts_now: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.REALTIME, &ts_now);
        const now: i64 = ts_now.sec;

        var i: usize = 0;
        while (i < self.debs.items.len) {
            if (std.mem.eql(u8, self.debs.items[i].name, name)) {
                const old_deb = self.debs.items[i];
                self.alloc.free(old_deb.name);
                self.alloc.free(old_deb.version);
                self.alloc.free(old_deb.sha256);
                for (old_deb.files) |f| self.alloc.free(f);
                self.alloc.free(old_deb.files);
                _ = self.debs.orderedRemove(i);
            } else {
                i += 1;
            }
        }

        const dfiles = try self.alloc.alloc([]const u8, files.len);
        for (files, 0..) |f, idx| dfiles[idx] = try self.alloc.dupe(u8, f);

        try self.debs.append(self.alloc, .{
            .name = try self.alloc.dupe(u8, name),
            .version = try self.alloc.dupe(u8, version),
            .files = dfiles,
            .sha256 = try self.alloc.dupe(u8, sha256),
            .installed_at = now,
        });
        self.dirty = true;
    }

    pub fn recordDebRemoval(self: *Database, name: []const u8) !void {
        var i: usize = 0;
        while (i < self.debs.items.len) {
            if (std.mem.eql(u8, self.debs.items[i].name, name)) {
                const old_deb = self.debs.items[i];
                self.alloc.free(old_deb.name);
                self.alloc.free(old_deb.version);
                self.alloc.free(old_deb.sha256);
                for (old_deb.files) |f| self.alloc.free(f);
                self.alloc.free(old_deb.files);
                _ = self.debs.orderedRemove(i);
            } else {
                i += 1;
            }
        }
        self.dirty = true;
    }

    pub fn findDeb(self: *Database, name: []const u8) ?DebRecord {
        for (self.debs.items) |d| {
            if (std.mem.eql(u8, d.name, name)) return d;
        }
        return null;
    }

    pub fn listInstalledDebs(self: *Database, alloc: std.mem.Allocator) ![]DebRecord {
        const result = try alloc.alloc(DebRecord, self.debs.items.len);
        @memcpy(result, self.debs.items);
        return result;
    }

    fn writeJsonEscapedFallible(writer: anytype, s: []const u8) !void {
        for (s) |c| {
            switch (c) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                else => {
                    if (c < 0x20) {
                        const hex = "0123456789abcdef";
                        try writer.writeAll("\\u00");
                        try writer.writeAll(&.{ hex[c >> 4], hex[c & 0x0f] });
                    } else {
                        try writer.writeAll(&.{c});
                    }
                },
            }
        }
    }

    pub fn writeJsonEscaped(writer: anytype, s: []const u8) void {
        writeJsonEscapedFallible(writer, s) catch {};
    }

    fn writeJsonStringFallible(writer: anytype, s: []const u8) !void {
        try writer.writeAll("\"");
        try writeJsonEscapedFallible(writer, s);
        try writer.writeAll("\"");
    }

    fn writeSourceToken(writer: anytype, source_token: ?[]const u8) !void {
        if (source_token) |token| {
            try writer.writeAll(",\"source_token\":");
            try writeJsonStringFallible(writer, token);
        }
    }

    pub fn writeJsonString(writer: anytype, s: []const u8) void {
        writeJsonStringFallible(writer, s) catch {};
    }

    fn dbMtimeNs(self: *Database) ?i96 {
        const io = paths.safe_io;
        const file = std.Io.Dir.openFileAbsolute(io, self.path, .{}) catch return null;
        defer file.close(io);
        const st = file.stat(io) catch return null;
        return st.mtime.nanoseconds;
    }

    fn save(self: *Database) !void {
        if (!self.dirty) return;
        if (self.unreadable) return error.DatabaseUnreadable;
        const lib_io = paths.safe_io;
        const lock_path = try std.fmt.allocPrint(self.alloc, "{s}.lock", .{self.path});
        defer self.alloc.free(lock_path);
        const lock_file = try std.Io.Dir.createFileAbsolute(lib_io, lock_path, .{
            .truncate = false,
            .lock = .exclusive,
        });
        defer lock_file.close(lib_io);
        var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
        const tmp_path = std.fmt.bufPrint(&tmp_buf, "{s}.tmp.{d}.{d}", .{
            self.path, std.c.getpid(), std.Thread.getCurrentId(),
        }) catch return error.PathTooLong;
        try self.writeSnapshot(tmp_path);
        errdefer std.Io.Dir.deleteFileAbsolute(lib_io, tmp_path) catch {};

        // Optimistic concurrency guard: never replace state that changed since
        // this Database snapshot was opened. Process-unique temp paths prevent
        // concurrent writers from corrupting each other's staging files.
        const current_mtime = self.dbMtimeNs();
        const unchanged = if (self.loaded_mtime_ns) |loaded|
            if (current_mtime) |current| current == loaded else false
        else
            current_mtime == null;
        if (!unchanged) {
            std.Io.Dir.deleteFileAbsolute(lib_io, tmp_path) catch {};
            return error.ConcurrentModification;
        }

        try std.Io.Dir.renameAbsolute(tmp_path, self.path, lib_io);
        self.loaded_mtime_ns = self.dbMtimeNs();
        self.dirty = false;
    }
    /// Serialize a candidate without publishing it or changing this snapshot's
    /// persistence state. Cask transactions activate this file with the payload.
    pub fn writeSnapshot(self: *Database, snapshot_path: []const u8) !void {
        const lib_io = paths.safe_io;
        const file = try std.Io.Dir.createFileAbsolute(lib_io, snapshot_path, .{});
        errdefer std.Io.Dir.deleteFileAbsolute(lib_io, snapshot_path) catch {};

        var file_open = true;
        errdefer if (file_open) file.close(lib_io);
        var write_buf: [65536]u8 = undefined;
        var writer = file.writer(lib_io, &write_buf);
        try writer.interface.writeAll("{\"kegs\":[");
        for (self.kegs.items, 0..) |keg, i| {
            if (i > 0) try writer.interface.writeAll(",");
            try writer.interface.writeAll("{\"name\":");
            try writeJsonStringFallible(&writer.interface, keg.name);
            try writer.interface.writeAll(",\"version\":");
            try writeJsonStringFallible(&writer.interface, keg.version);
            try writer.interface.writeAll(",\"sha256\":");
            try writeJsonStringFallible(&writer.interface, keg.sha256);
            try writeSourceToken(&writer.interface, keg.source_token);
            try writer.interface.print(",\"pinned\":{s},\"installed_at\":{d},\"probe_success\":{s},\"probed_at\":{d},\"probe_schema\":{d},\"probe_platform\":{d}}}", .{
                if (keg.pinned) "true" else "false",
                keg.installed_at,
                if (keg.probe_success) "true" else "false",
                keg.probed_at,
                keg.probe_schema,
                keg.probe_platform,
            });
        }
        try writer.interface.writeAll("],\"casks\":[");
        for (self.casks.items, 0..) |c, i| {
            if (i > 0) try writer.interface.writeAll(",");
            try writer.interface.writeAll("{\"token\":");
            try writeJsonStringFallible(&writer.interface, c.token);
            try writer.interface.writeAll(",\"canonical_token\":");
            try writeJsonStringFallible(&writer.interface, c.canonical_token);
            try writer.interface.writeAll(",\"version\":");
            try writeJsonStringFallible(&writer.interface, c.version);
            try writer.interface.writeAll(",\"sha256\":");
            try writeJsonStringFallible(&writer.interface, c.sha256);
            try writer.interface.print(",\"probe_success\":{s},\"probed_at\":{d},\"probe_schema\":{d},\"probe_platform\":{d}", .{
                if (c.probe_success) "true" else "false",
                c.probed_at,
                c.probe_schema,
                c.probe_platform,
            });
            try writer.interface.writeAll(",\"apps\":[");
            for (c.apps, 0..) |a, j| {
                if (j > 0) try writer.interface.writeAll(",");
                try writeJsonStringFallible(&writer.interface, a);
            }
            try writer.interface.writeAll("],\"binaries\":[");
            for (c.binaries, 0..) |b, j| {
                if (j > 0) try writer.interface.writeAll(",");
                try writeJsonStringFallible(&writer.interface, b);
            }
            try writer.interface.writeAll("],\"fonts\":[");
            for (c.fonts, 0..) |f, j| {
                if (j > 0) try writer.interface.writeAll(",");
                try writeJsonStringFallible(&writer.interface, f);
            }
            try writer.interface.writeAll("]}");
        }
        try writer.interface.writeAll("],\"history\":{");
        var hist_iter = self.history.iterator();
        var hist_first = true;
        while (hist_iter.next()) |entry| {
            if (!hist_first) try writer.interface.writeAll(",");
            hist_first = false;
            try writeJsonStringFallible(&writer.interface, entry.key_ptr.*);
            try writer.interface.writeAll(":[");
            for (entry.value_ptr.items, 0..) |h, hi| {
                if (hi > 0) try writer.interface.writeAll(",");
                try writer.interface.writeAll("{\"version\":");
                try writeJsonStringFallible(&writer.interface, h.version);
                try writer.interface.writeAll(",\"sha256\":");
                try writeJsonStringFallible(&writer.interface, h.sha256);
                try writeSourceToken(&writer.interface, h.source_token);
                try writer.interface.print(",\"installed_at\":{d}}}", .{h.installed_at});
            }
            try writer.interface.writeAll("]");
        }
        try writer.interface.writeAll("},\"deb_packages\":[");
        for (self.debs.items, 0..) |d, i| {
            if (i > 0) try writer.interface.writeAll(",");
            try writer.interface.writeAll("{\"name\":");
            try writeJsonStringFallible(&writer.interface, d.name);
            try writer.interface.writeAll(",\"version\":");
            try writeJsonStringFallible(&writer.interface, d.version);
            try writer.interface.writeAll(",\"sha256\":");
            try writeJsonStringFallible(&writer.interface, d.sha256);
            try writer.interface.print(",\"installed_at\":{d},\"files\":[", .{d.installed_at});
            for (d.files, 0..) |f, j| {
                if (j > 0) try writer.interface.writeAll(",");
                try writeJsonStringFallible(&writer.interface, f);
            }
            try writer.interface.writeAll("]}");
        }
        try writer.interface.writeAll("]}");
        try writer.interface.flush();
        try file.sync(lib_io);
        file.close(lib_io);
        file_open = false;
    }
};

fn dupeSourceToken(alloc: std.mem.Allocator, source_token: ?[]const u8) !?[]const u8 {
    const token = source_token orelse return null;
    if (token.len == 0) return null;
    return try alloc.dupe(u8, token);
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |val| {
        if (val == .string) return val.string;
    }
    return null;
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) bool {
    if (obj.get(key)) |val| {
        if (val == .bool) return val.bool;
    }
    return false;
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) i64 {
    if (obj.get(key)) |val| {
        if (val == .integer) return val.integer;
    }
    return 0;
}

fn getU32(obj: std.json.ObjectMap, key: []const u8) u32 {
    const value = getInt(obj, key);
    if (value < 0 or value > std.math.maxInt(u32)) return 0;
    return @intCast(value);
}

const testing = std.testing;

const TestBufWriter = struct {
    buf: [20480]u8 = undefined,
    pos: usize = 0,
    pub fn writeAll(self: *@This(), bytes: []const u8) anyerror!void {
        @memcpy(self.buf[self.pos..][0..bytes.len], bytes);
        self.pos += bytes.len;
    }
    pub fn written(self: *const @This()) []const u8 {
        return self.buf[0..self.pos];
    }
    pub fn reset(self: *@This()) void {
        self.pos = 0;
    }
};

test "writeJsonEscaped escapes double quotes" {
    var w: TestBufWriter = .{};
    Database.writeJsonEscaped(&w, "hello\"world");
    try testing.expectEqualStrings("hello\\\"world", w.written());
}

test "writeJsonEscaped escapes backslashes" {
    var w: TestBufWriter = .{};
    Database.writeJsonEscaped(&w, "path\\to\\file");
    try testing.expectEqualStrings("path\\\\to\\\\file", w.written());
}

test "writeJsonEscaped escapes newlines and tabs" {
    var w: TestBufWriter = .{};
    Database.writeJsonEscaped(&w, "line1\nline2\ttab");
    try testing.expectEqualStrings("line1\\nline2\\ttab", w.written());
}

test "writeJsonEscaped escapes control characters" {
    var w: TestBufWriter = .{};
    Database.writeJsonEscaped(&w, "null\x00byte");
    try testing.expectEqualStrings("null\\u0000byte", w.written());
}

test "writeJsonEscaped passes normal text through" {
    var w: TestBufWriter = .{};
    Database.writeJsonEscaped(&w, "normal-package_1.2.3");
    try testing.expectEqualStrings("normal-package_1.2.3", w.written());
}

test "writeJsonString produces valid JSON string" {
    var w: TestBufWriter = .{};
    Database.writeJsonString(&w, "test\"pkg");
    try testing.expectEqualStrings("\"test\\\"pkg\"", w.written());
}

test "writeJsonEscaped blocks JSON injection payload" {
    var w: TestBufWriter = .{};
    const malicious = "evil\",\"pinned\":true,\"x\":\"";
    Database.writeJsonEscaped(&w, malicious);
    const escaped = w.written();
    var unescaped_quotes: usize = 0;
    for (escaped, 0..) |c, i| {
        if (c == '"' and (i == 0 or escaped[i - 1] != '\\')) {
            unescaped_quotes += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), unescaped_quotes);
}

test "pruneHistory keeps the newest versions and frees the rest (#554)" {
    const a = testing.allocator;
    var db: Database = .{
        .alloc = a,
        .kegs = .empty,
        .casks = .empty,
        .debs = .empty,
        .history = std.StringHashMap(std.ArrayList(HistoryEntry)).init(a),
    };
    defer {
        db.dirty = false; // never write the real database from a test
        db.close();
    }

    const versions = [_][]const u8{ "1.0", "1.1", "1.2", "1.3", "1.4" };
    for (versions, 0..) |v, i| {
        var sha_buf: [16]u8 = undefined;
        const sha = try std.fmt.bufPrint(&sha_buf, "sha-{d}", .{i});
        try db.pushHistory("pkg", .{
            .name = "pkg",
            .version = v,
            .sha256 = sha,
            .source_token = if (i == 0) "user/tap/pkg" else null,
        });
    }
    try testing.expectEqual(@as(usize, 5), db.getHistory("pkg").len);
    try testing.expectEqualStrings("user/tap/pkg", db.getHistory("pkg")[0].source_token.?);

    // A dry run reports what it would drop without mutating or dirtying the DB.
    try testing.expectEqual(@as(usize, 3), db.pruneHistory(2, true));
    try testing.expectEqual(@as(usize, 5), db.getHistory("pkg").len);
    try testing.expect(!db.dirty);

    try testing.expectEqual(@as(usize, 3), db.pruneHistory(2, false));
    const kept = db.getHistory("pkg");
    try testing.expectEqual(@as(usize, 2), kept.len);
    try testing.expectEqualStrings("1.3", kept[0].version);
    try testing.expectEqualStrings("sha-3", kept[0].sha256);
    try testing.expectEqualStrings("1.4", kept[1].version);
    try testing.expect(kept[0].source_token == null);
    try testing.expect(db.dirty);

    // A second pass has nothing left to drop.
    try testing.expectEqual(@as(usize, 0), db.pruneHistory(2, false));
    try testing.expectEqual(@as(usize, 2), db.getHistory("pkg").len);
}

test "pruneHistory always keeps one rollback entry and skips short histories (#554)" {
    const a = testing.allocator;
    var db: Database = .{
        .alloc = a,
        .kegs = .empty,
        .casks = .empty,
        .debs = .empty,
        .history = std.StringHashMap(std.ArrayList(HistoryEntry)).init(a),
    };
    defer {
        db.dirty = false;
        db.close();
    }

    for ([_][]const u8{ "1.0", "1.1" }) |v| {
        try db.pushHistory("kept", .{ .name = "kept", .version = v, .sha256 = "sha" });
    }
    try db.pushHistory("short", .{ .name = "short", .version = "9.9", .sha256 = "sha-short" });

    // A zero retention window still keeps one entry: `nb rollback` needs it.
    try testing.expectEqual(@as(usize, 1), db.pruneHistory(0, false));
    try testing.expectEqual(@as(usize, 1), db.getHistory("kept").len);
    try testing.expectEqualStrings("1.1", db.getHistory("kept")[0].version);
    // A history shorter than the window is untouched.
    try testing.expectEqual(@as(usize, 1), db.getHistory("short").len);
    try testing.expectEqualStrings("9.9", db.getHistory("short")[0].version);
}

test "legacy records default to unknown probe evidence" {
    const keg: Keg = .{ .name = "pkg", .version = "1.0" };
    try testing.expect(!keg.probe_success);
    try testing.expectEqual(@as(i64, 0), keg.probed_at);
    try testing.expectEqual(@as(u32, 0), keg.probe_schema);
    try testing.expectEqual(@as(u32, 0), keg.probe_platform);

    const cask: CaskRecord = .{
        .token = "app",
        .version = "1.0",
        .apps = &.{},
        .binaries = &.{},
    };
    try testing.expect(!cask.probe_success);
    try testing.expectEqual(@as(i64, 0), cask.probed_at);
    try testing.expectEqual(@as(u32, 0), cask.probe_schema);
    try testing.expectEqual(@as(u32, 0), cask.probe_platform);
}

test "recordInstall keeps an existing pin" {
    var db: Database = .{
        .alloc = testing.allocator,
        .kegs = .empty,
        .casks = .empty,
        .debs = .empty,
        .history = std.StringHashMap(std.ArrayList(HistoryEntry)).init(testing.allocator),
    };
    defer {
        db.dirty = false;
        db.close();
    }

    try db.recordInstall("pkg", "1.0", "abc");
    try db.setPinned("pkg", true);
    try db.recordInstall("pkg", "1.1", "def");
    try testing.expect(db.findKeg("pkg").?.pinned);
    try db.recordInstall("other", "1.0", "abc");
    try testing.expect(!db.findKeg("other").?.pinned);
}

test "tap source repair preserves legacy evidence, and source survives replacement and reopen (#548)" {
    const io = testing.io;
    const alloc = testing.allocator;
    const path = try std.fmt.allocPrint(alloc, "/tmp/nb-test-db-tap-{d}.json", .{std.c.getpid()});
    defer alloc.free(path);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const lock = try std.fmt.allocPrint(alloc, "{s}.lock", .{path});
    defer alloc.free(lock);
    defer std.Io.Dir.deleteFileAbsolute(io, lock) catch {};
    const token = "owner/tap/pkg";

    {
        var db = try Database.openAt(alloc, path);
        defer db.close();
        try db.recordInstall("pkg", "1.0", "abc");
        try db.setPinned("pkg", true);
        try db.recordKegProbe("pkg", "1.0", "abc", true, 7, 8);
        try db.flush();
    }
    {
        var db = try Database.openAt(alloc, path);
        defer db.close();
        const legacy = db.findKeg("pkg").?;
        try testing.expectEqualStrings("pkg", legacy.lookupToken());
        try testing.expect(db.findKegForUpdate(token) == null);
        try db.repairKegSource("pkg", "2.0", "another/tap/pkg");
        try db.repairKegSource("pkg", "1.0", token);
        try db.repairKegSource("pkg", "1.0", "another/tap/pkg");
        const repaired = db.findKegForUpdate(token).?;
        try testing.expectEqualStrings("pkg", repaired.name);
        try testing.expectEqualStrings("abc", repaired.sha256);
        try testing.expect(repaired.pinned and repaired.probe_success);
        try testing.expectEqual(legacy.installed_at, repaired.installed_at);
        try testing.expectEqual(legacy.probed_at, repaired.probed_at);
        try testing.expectEqual(legacy.probe_schema, repaired.probe_schema);
        try testing.expectEqual(legacy.probe_platform, repaired.probe_platform);
        try testing.expectEqual(@as(usize, 0), db.getHistory("pkg").len);
        try db.flush();
    }
    {
        var db = try Database.openAt(alloc, path);
        defer db.close();
        const keg = db.findKeg("pkg").?;
        try testing.expectEqualStrings(token, keg.lookupToken());
        try db.recordInstallWithSource(keg.name, "2.0", "def", keg.source_token);
        try db.flush();
    }
    {
        var db = try Database.openAt(alloc, path);
        defer db.close();
        const current = db.findKegForUpdate(token).?;
        try testing.expectEqualStrings("2.0", current.version);
        try testing.expect(current.pinned);
        const previous = db.getHistory("pkg")[0];
        try testing.expectEqualStrings(token, previous.source_token.?);
        try db.recordInstallWithSource(current.name, previous.version, previous.sha256, previous.source_token);
        try testing.expectEqualStrings("1.0", db.findKegForUpdate(token).?.version);
        try db.flush();
    }
}

test "a pin set after the last flush is lost when the process exits without close()" {
    const io = testing.io;
    const path = try std.fmt.allocPrint(testing.allocator, "/tmp/nb-test-db-pin-{d}.json", .{std.c.getpid()});
    defer testing.allocator.free(path);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const lock_path = try std.fmt.allocPrint(testing.allocator, "{s}.lock", .{path});
    defer testing.allocator.free(lock_path);
    defer std.Io.Dir.deleteFileAbsolute(io, lock_path) catch {};

    // runInstall on a failed batch: flush, then std.process.exit (no close()).
    {
        var db = try Database.openAt(testing.allocator, path);
        try db.recordInstall("before", "1.0", "abc");
        try db.recordInstall("after", "1.0", "abc");
        try db.setPinned("before", true);
        try db.flush();
        try db.setPinned("after", true);
        db.dirty = false; // std.process.exit skips close()'s save
        db.close();
    }

    var db = try Database.openAt(testing.allocator, path);
    defer db.close();
    try testing.expect(db.findKeg("before").?.pinned);
    try testing.expect(!db.findKeg("after").?.pinned);
}

test "installAction keeps a pinned keg" {
    const old: Keg = .{ .name = "openssl@3", .version = "3.3.0", .sha256 = "aaa" };
    var pinned = old;
    pinned.pinned = true;
    var pinned_new = pinned;
    pinned_new.version = "3.4.0";

    // Unpinned kegs follow the resolved formula.
    try testing.expectEqual(InstallAction.install, installAction(old, null, "bbb", false));
    try testing.expectEqual(InstallAction.install, installAction(old, "3.3.0", "bbb", false));
    try testing.expectEqual(InstallAction.keep, installAction(old, "3.3.0", "aaa", false));
    try testing.expectEqual(InstallAction.keep, installAction(null, "3.4.0", "bbb", false));

    // A pinned keg is never replaced as a newer version or a rebuilt bottle.
    try testing.expectEqual(InstallAction.keep_pinned, installAction(pinned, null, "bbb", false));
    try testing.expectEqual(InstallAction.keep_pinned, installAction(pinned, "3.4.0", "bbb", false));
    try testing.expectEqual(InstallAction.keep_pinned, installAction(pinned, "3.3.0", "bbb", false));
    try testing.expectEqual(InstallAction.keep, installAction(pinned, "3.3.0", "aaa", false));
    try testing.expectEqual(InstallAction.keep, installAction(pinned_new, "3.4.0", "", false));

    // `name@version` is an explicit request that overrides the pin.
    try testing.expectEqual(InstallAction.install, installAction(pinned, null, "bbb", true));
}

test "unparseable state.json is never overwritten" {
    const io = testing.io;
    const path = try std.fmt.allocPrint(testing.allocator, "/tmp/nb-test-db-corrupt-{d}.json", .{std.c.getpid()});
    defer testing.allocator.free(path);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const lock_path = try std.fmt.allocPrint(testing.allocator, "{s}.lock", .{path});
    defer testing.allocator.free(lock_path);
    defer std.Io.Dir.deleteFileAbsolute(io, lock_path) catch {};

    const original = "{\"kegs\":[{\"name\":\"pkg\",\"version\":\"1.0\"";
    {
        const f = try std.Io.Dir.createFileAbsolute(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, original);
    }

    var db = try Database.openAt(testing.allocator, path);
    try db.recordInstall("other", "2.0", "abc");
    try testing.expectError(error.DatabaseUnreadable, db.save());
    db.close();

    var buf: [256]u8 = undefined;
    const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    const n = try f.readPositionalAll(io, &buf, 0);
    try testing.expectEqualStrings(original, buf[0..n]);
}

test "probe results persist against current package records" {
    var db: Database = .{
        .alloc = testing.allocator,
        .kegs = .empty,
        .casks = .empty,
        .debs = .empty,
        .history = std.StringHashMap(std.ArrayList(HistoryEntry)).init(testing.allocator),
    };
    defer {
        // This is an in-memory unit fixture; prevent close() from writing the
        // process-wide production DB path.
        db.dirty = false;
        db.close();
    }

    try db.recordInstall("pkg", "1.0", "abc");
    try db.recordKegProbe("pkg", "1.0", "abc", true, 7, 8);
    var keg = db.findKeg("pkg").?;
    try testing.expect(keg.probe_success);
    try testing.expect(keg.probed_at > 0);
    try testing.expectEqual(@as(u32, 7), keg.probe_schema);
    try testing.expectEqual(@as(u32, 8), keg.probe_platform);

    try testing.expectError(error.IdentityChanged, db.recordKegProbe("pkg", "2.0", "abc", false, 7, 8));
    try db.recordKegProbe("pkg", "1.0", "abc", false, 9, 10);
    keg = db.findKeg("pkg").?;
    try testing.expect(!keg.probe_success);
    try testing.expectEqual(@as(u32, 9), keg.probe_schema);
    try testing.expectEqual(@as(u32, 10), keg.probe_platform);

    try db.recordCaskInstall("alias", "canonical", "2.0", "def", &.{"App.app"}, &.{}, &.{});
    try db.recordCaskProbe("canonical", "2.0", "def", true, 11, 12);
    var cask = db.findCask("canonical").?;
    try testing.expect(cask.probe_success);
    try testing.expect(cask.probed_at > 0);
    try testing.expectEqual(@as(u32, 11), cask.probe_schema);
    try testing.expectEqual(@as(u32, 12), cask.probe_platform);

    try testing.expectError(error.IdentityChanged, db.recordCaskProbe("canonical", "3.0", "def", false, 11, 12));
    try db.recordCaskProbe("canonical", "2.0", "def", false, 13, 14);
    cask = db.findCask("canonical").?;
    try testing.expect(!cask.probe_success);
    try testing.expectEqual(@as(u32, 13), cask.probe_schema);
    try testing.expectEqual(@as(u32, 14), cask.probe_platform);
}

test "cask font records survive a reload and legacy records load without them" {
    const io = testing.io;
    const path = try std.fmt.allocPrint(testing.allocator, "/tmp/nb-test-db-fonts-{d}.json", .{std.c.getpid()});
    defer testing.allocator.free(path);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const snapshot = try std.fmt.allocPrint(testing.allocator, "{s}.snapshot", .{path});
    defer testing.allocator.free(snapshot);
    defer std.Io.Dir.deleteFileAbsolute(io, snapshot) catch {};
    {
        const f = try std.Io.Dir.createFileAbsolute(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\{"casks":[{"token":"font-fira-code","version":"6.2","apps":[],"binaries":[],"fonts":["FiraCode-Regular.ttf"]},
            \\{"token":"legacy","version":"1.0","apps":["Legacy.app"],"binaries":[]}]}
        );
    }

    var db = try Database.openAt(testing.allocator, path);
    defer db.close();
    try db.writeSnapshot(snapshot);

    var buf: [2048]u8 = undefined;
    const f = try std.Io.Dir.openFileAbsolute(io, snapshot, .{});
    defer f.close(io);
    const written = buf[0..try f.readPositionalAll(io, &buf, 0)];
    try testing.expect(std.mem.indexOf(u8, written, "\"binaries\":[],\"fonts\":[\"FiraCode-Regular.ttf\"]}") != null);
    try testing.expect(std.mem.indexOf(u8, written, "\"apps\":[\"Legacy.app\"],\"binaries\":[],\"fonts\":[]}") != null);
}

fn dupeStrings(alloc: std.mem.Allocator, strings: []const []const u8) ![]const []const u8 {
    const result = try alloc.alloc([]const u8, strings.len);
    var count: usize = 0;
    errdefer {
        for (result[0..count]) |s| alloc.free(s);
        alloc.free(result);
    }
    for (strings, 0..) |s, i| {
        result[i] = try alloc.dupe(u8, s);
        count += 1;
    }
    return result;
}

fn dupeCaskRecord(alloc: std.mem.Allocator, c: CaskRecord) !CaskRecord {
    const token = try alloc.dupe(u8, c.token);
    errdefer alloc.free(token);
    const canonical = try alloc.dupe(u8, c.canonical_token);
    errdefer alloc.free(canonical);
    const version = try alloc.dupe(u8, c.version);
    errdefer alloc.free(version);
    const sha = try alloc.dupe(u8, c.sha256);
    errdefer alloc.free(sha);
    const apps = try dupeStrings(alloc, c.apps);
    errdefer {
        for (apps) |s| alloc.free(s);
        alloc.free(apps);
    }
    const bins = try dupeStrings(alloc, c.binaries);
    errdefer {
        for (bins) |s| alloc.free(s);
        alloc.free(bins);
    }
    const fonts = try dupeStrings(alloc, c.fonts);
    return .{ .token = token, .canonical_token = canonical, .version = version, .sha256 = sha, .apps = apps, .binaries = bins, .fonts = fonts };
}

fn freeCaskRecord(alloc: std.mem.Allocator, c: CaskRecord) void {
    alloc.free(c.token);
    alloc.free(c.canonical_token);
    alloc.free(c.version);
    alloc.free(c.sha256);
    for (c.apps) |s| alloc.free(s);
    alloc.free(c.apps);
    for (c.binaries) |s| alloc.free(s);
    alloc.free(c.binaries);
    for (c.fonts) |s| alloc.free(s);
    alloc.free(c.fonts);
}

test "cask replacement preserves borrowed fields and is allocation atomic" {
    try testing.checkAllAllocationFailures(testing.allocator, testCaskReplacementAllocation, .{});
}

fn testCaskReplacementAllocation(alloc: std.mem.Allocator) !void {
    var db: Database = .{
        .alloc = alloc,
        .kegs = .empty,
        .casks = .empty,
        .debs = .empty,
        .history = std.StringHashMap(std.ArrayList(HistoryEntry)).init(alloc),
    };
    defer {
        db.dirty = false;
        db.close();
    }
    try db.recordCaskInstall("alias", "canonical", "1", "old-sha", &.{"App.app"}, &.{"tool"}, &.{"Font.ttf"});
    const old = db.findCask("alias").?;
    db.recordCaskInstall(old.token, old.canonical_token, "2", "new-sha", old.apps, old.binaries, old.fonts) catch |err| {
        try testing.expectEqualStrings("1", db.findCask("alias").?.version);
        try testing.expectEqualStrings("old-sha", db.findCask("alias").?.sha256);
        return err;
    };
    const new = db.findCask("canonical").?;
    try testing.expectEqualStrings("alias", new.token);
    try testing.expectEqualStrings("2", new.version);
    try testing.expectEqualStrings("App.app", new.apps[0]);
    try testing.expectEqualStrings("tool", new.binaries[0]);
    try testing.expectEqualStrings("Font.ttf", new.fonts[0]);
}

test "lookupCask resolves only unambiguous tap short names (#495)" {
    const a = testing.allocator;
    var db: Database = .{
        .alloc = a,
        .kegs = .empty,
        .casks = .empty,
        .debs = .empty,
        .history = std.StringHashMap(std.ArrayList(HistoryEntry)).init(a),
    };
    defer {
        db.casks.deinit(a);
        db.history.deinit();
    }
    try db.casks.append(a, .{ .token = "Rex57/tap/nanobrew-ui", .canonical_token = "Rex57/tap/nanobrew-ui", .version = "1", .apps = &.{}, .binaries = &.{} });
    try db.casks.append(a, .{ .token = "firefox", .version = "1", .apps = &.{}, .binaries = &.{} });

    try testing.expectEqualStrings("Rex57/tap/nanobrew-ui", db.lookupCask("nanobrew-ui").found.token);
    try testing.expectEqualStrings("Rex57/tap/nanobrew-ui", db.lookupCask("Rex57/tap/nanobrew-ui").found.token);
    try testing.expectEqualStrings("firefox", db.lookupCask("firefox").found.token);
    try testing.expect(db.lookupCask("other/tap/nanobrew-ui") == .none);
    try testing.expect(db.lookupCask("tap/nanobrew-ui") == .none);
    try testing.expect(db.lookupCask("nanobrew") == .none);
    try testing.expect(db.lookupCask("") == .none);

    try db.casks.append(a, .{ .token = "someone/apps/nanobrew-ui", .version = "2", .apps = &.{}, .binaries = &.{} });
    try testing.expectEqual(@as(usize, 2), db.lookupCask("nanobrew-ui").ambiguous);
    // An exact token still wins over the ambiguous short name.
    try testing.expectEqualStrings("someone/apps/nanobrew-ui", db.lookupCask("someone/apps/nanobrew-ui").found.token);
}

test "database load warnings name the file that was opened (#473)" {
    var buf: [std.fs.max_path_bytes + 128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "warning: nanobrew database parse failed; it will not be modified until repaired or removed: /tmp/other.json\n",
        loadWarning(&buf, .parse, "/tmp/other.json"),
    );
    try std.testing.expect(std.mem.endsWith(u8, loadWarning(&buf, .read, "/x/state.json"), "will not be modified: /x/state.json\n"));
    try std.testing.expect(std.mem.endsWith(u8, loadWarning(&buf, .too_large, "/y.json"), "/y.json\n"));
}

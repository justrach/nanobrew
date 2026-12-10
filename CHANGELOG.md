# Changelog

All notable changes to nanobrew are documented here.

## [Unreleased]

### Added
- `nb install --cask user/tap/name` also finds a cask in the `user/tap` repository itself (`Casks/name.rb`) when `homebrew-tap` has none, as `brew tap user/tap https://github.com/user/tap` does. `homebrew-tap` is still looked up first; only a definite 404 moves on, so a rate limit, refused request or network failure is reported as such instead of "not found". Tap names that could change the URL path are refused.

### Fixed
- Casks that expose their CLI through Homebrew's `command_wrapper` stanza now generate the wrapper under `.homebrew-command-wrappers/` and link it into `prefix/bin`, so commands such as `agy` from `antigravity-cli` are installed. Unrecognized artifact stanzas are warned about instead of being dropped silently; an install that records no activatable artifacts after dropping some now fails. Reported by @StayBlue. (#552)

## [0.1.217] - 2026-11-23

### Added
- Upgrade the build and CI toolchain to Zig 0.17.1. (#459)
- Add schema-1 JSON output for read-only CLI commands and retain tap-qualified cask identity through upgrades. (#495, #548)

### Fixed
- Resolve tap formula Git tags for archive installs and preserve safe verified bottle fallback. (#549)
- Run only supported, constrained native post-install actions; unsupported script actions remain intentionally skipped. (#493)
- Recover checksum-invalid Windows archive caches by downloading and verifying a replacement before use. (#469)
- Bound installer downloads and clarify supported Intel binary, bottle, and Monterey coverage. (#412, #388)

## [0.1.216] - 2026-11-07

### Added
- `--json` on `nb list`, `nb outdated` (also with `--cask`, `--deb`, `--versions` and package names), `nb info` (formula and `--cask`), `nb search`, `nb leaves [--tree]`, `nb deps [--tree]`, `nb services list` and `nb where` prints one schema-1 JSON document instead of text. `nb outdated --json` also reports whether `nb upgrade` can replace each package and, when it cannot, the reason it would print. `nb upgrade --cask` and `nb outdated` accept an installed tap cask by its short name (`nanobrew-ui` for `Rex57/tap/nanobrew-ui`) when no other installed tap cask shares it. The text output is unchanged. See `docs/json-output.md`. Requested by @Rex57. (#495)
- `nb upgrade --cask` upgrades DMG casks through the same staged, journaled transaction as zip and tar casks, so they are no longer skipped with "this download format does not support staged upgrades yet". The verified image is attached read-only at a private mount point. Only the declared `app` artifacts and relative binary sources are copied out (a symlink in the image that leads outside the volume is refused), and the image is detached before activation. If nb is killed while the image is attached, it stays mounted under `/tmp/nb-dmg-*` until it is detached or the Mac restarts; recovery does not depend on it. Proposed and first implemented by @Rex57. (#491)

### Fixed
- `nb upgrade --cask` retries `hdiutil attach` with a fresh mount point (3 attempts) when staging from a DMG, after CI runners twice failed a mount transiently. If every attempt fails, nb prints hdiutil's own message with the `MountFailed` error instead of failing silently. After staging, or after a failed attempt, nb also detaches the image's own disk if `hdiutil info` still lists it (an APFS image's synthesized container disk goes with it), so an image whose volume never mounted (or whose mount point would not detach) is not left attached; it warns only if a device really remains. (#491 follow-up)
- The upstream-registry caches (GitHub release JSON and resolved upstream formulas) are now written to a private temp file and renamed into place, like the API cache. Read-only commands share the operation lock since #503, so two of them refreshing the same entry could let one read an empty or partly written file; a torn release JSON failed the command instead of refetching. (#503 follow-up)
- Tap formulas that build their download URL from class constants now install, for example `telepresenceio/telepresence/telepresence-oss`. nanobrew reads constants that are string literals (also `.freeze`) or `OS.mac?`/`OS.linux?`/`Hardware::CPU.arm?`/`Hardware::CPU.intel?` ternaries, and interpolates them and `#{version}` into `url` and `bin.install`. It picks the source `sha256` whose postfix `if`/`unless` platform condition matches. `bin.install "src" => "dest"` now installs under `dest`. A download with no archive suffix whose bytes are not an archive is staged as a raw file, as with `using: :nounzip`. Nothing is evaluated as Ruby: any other `#{...}`, constant or checksum condition stops the install before the download (`UnsupportedRubyExpression`), and a formula with conditional checksums but none for this OS/CPU stops with `NoChecksumForPlatform` instead of downloading something it cannot verify. Reported by @rirze. (#499)
- The post-install step now fetches a `lib*` formula's Ruby source from homebrew-core's `Formula/lib/` folder. Before, it used `Formula/l/` (a 404), and the step was skipped with no message. A failed fetch now prints the `post-install script failed` warning. Fix by @Rex57. (#471)
- Bottle maintenance: `nb_bottles.py revoke` no longer falls back to a version an earlier revoke marked, from registry history or from upstream releases, and no longer strips that marker. `--fallback-version` refuses a revoked version. A version that was revoked and then unrevoked can still be chosen. Reported by @Rex57. (#431)
- Bottle maintenance: `nb_bottles.py repackage` writes a fixed gzip timestamp, so a rerun for the same version builds the same digest and can finish a partly pushed version instead of stopping with "refusing to overwrite tag". Reported by @Rex57. (#455)
- Bottle maintenance: `nb_bottles.py scan --all` keeps going when one package gets an HTTP error (for example a GHCR 404 or 5xx). That package gets a `SCAN-ERROR` entry and still fails the gate; the packages after it are scanned and `dist/scan/summary.json` is written. Reported by @Rex57. (#453)
- HTTP requests made with Zig's built-in client (API index, cask and formula metadata, `nb outdated`) now give up on a connect after 30 s, the same limit the curl paths use with `--connect-timeout 30`, instead of hanging until the OS gives up (minutes) or forever on a network that drops packets. When a host has both IPv6 and IPv4 addresses, the losing attempt is now canceled within 25 ms of the winner connecting, so a dropped IPv6 route no longer holds up a working IPv4 one. `nb outdated` now names each package it could not check instead of silently leaving it out. The connect limit is Linux and macOS only; Windows connects as before. Read-only commands (`list`, `leaves`, `info`, `search`, `where`, `outdated`, `deps`, `services list`) now share the operation lock, so one slow read no longer blocks the others; every command that changes state still takes it exclusively and waits for readers, and a reader that finds an interrupted cask upgrade takes the exclusive lock to recover it first. Reported by @Rex57. (#503)
- `nb upgrade --cask` retries `hdiutil detach` when it fails right after staging from a DMG, instead of ignoring the failure and leaving the image attached. If the image still cannot be detached, nb prints the command to finish it. (#491 follow-up)
- Active probes no longer leave helper processes running. Each probed command runs in its own process group, and a timeout kills the whole group. A Ctrl-C, SIGTERM or SIGHUP during a probe also kills the probe's group before nb exits. A cask binary that is its app's main executable (`<app>/Contents/MacOS/<CFBundleExecutable>`) is no longer run with `--version`: the app's codesign check covers it. For example, `electerm --version` starts the whole GUI and never exits. (#494)
- On macOS, cask zip archives are now extracted with `ditto -x -k` first, as Homebrew does, with `unzip` as the fallback. Before, BSD `unzip` wrote AppleDouble `._*` entries into app bundles as plain files, which broke the code signature ("app is damaged"), for example with hiddenbar. The zip path-traversal pre-check and the checksum check are unchanged, and a zip that stores an entry below one of its own symlinks is now refused before any extractor runs. (#425)
- `nb outdated`/`nb upgrade` no longer downgrade an `auto_updates` cask whose app already updated itself. If `CFBundleShortVersionString` in the installed app's `Info.plist` is at or past the published version, the cask is skipped with a note. If the plist cannot be read, the recorded version decides as before. (#449)
- `nb upgrade --cask` no longer fails with `DestinationAlreadyExists` when the new version drops a binary whose `bin/` link the user has replaced with their own file or link. Only the cask's own link is removed; the user's file is left alone and is not put in the upgrade journal. (#467)
- `nb remove --cask` now deletes the font files a cask installed into `~/Library/Fonts`, so removing and then reinstalling a font cask no longer fails with "refusing to overwrite existing font". The cask record gains a `fonts` list; records without it still load, and only the listed file names are deleted from that folder. If a font cannot be deleted the record is kept for a retry. Fonts of casks installed before this change are not tracked and must be removed by hand. (#479)
- `nb remove --cask` deletes a recorded `bin/` link only when it points into that cask's Caskroom payload or one of its apps, the same ownership rule `nb upgrade --cask` uses. A name the cask recorded but never linked (for example a binary install refused) is left alone when another package now owns it, and nanobrew says so. (#477)
- `nb remove --cask` now removes an app the cask names inside a subfolder (`app "Sub/Foo.app"`). Install copies it to `/Applications/Foo.app`; the record and the post-install probe now use that basename, and removal also handles records written by older versions. (#433)
- `nb install` runs post-install and the active probe after every install worker has finished, in dependency order. A small keg such as wget no longer gets probed before its dependency's `opt/` link exists, which used to produce a false "probe warning" and `probe_success=false`. (#461)
- `nb install --shims` links its dependencies' `lib`, `include`, `share` and `etc` into the prefix again. Only their executables stay out of `prefix/bin`, as documented. Since v0.1.203 the fast linker removed every link of a private dependency. (#435)
- `nb upgrade fortune` across a revision bump (for example `9708` -> `9708_1`) no longer deletes the new `bin/fortune` link. The old keg's unlink step now removes the link only when it points at that keg's own wrapper. (#443)
- When several APT sources list the same package, `nb install --deb`, `nb outdated` and deb upgrades now use the newest version (dpkg ordering), as APT does with default priorities, and the first source listed on a tie. Before, the source listed last won, so on stock Ubuntu `-security` could hide a newer `-updates` build. Pin priorities are still not read. Reported by @Rex57. (#457)
- The database load warnings (too large, read failed, parse failed) now name the file that was opened instead of always `/opt/nanobrew/db/state.json`, so a corrupt temporary or test database no longer reports the real one as corrupt. Reported by @Rex57. (#473)
- `nb switch` with several specs now saves the new version of each package that switched, even when another spec fails. Before, `state.json` kept the old version while the links pointed at the new keg. (#475)
- `nb install name@version` now saves the pin even when another package in the same command fails. "Pinned" prints only when the pin was written. A pinned package whose own install failed is not pinned at its older keg. (#429)
- `nb install`/`nb upgrade` no longer replace a pinned formula that is pulled in as a dependency, whether by a newer version or a rebuilt bottle. They keep the pinned keg, its links and its database record, and print a note. An explicit `name@version` request still overrides the pin. (#439)
- `nb upgrade` no longer stops at the first keg that fails to install. It tries the remaining kegs, prints the summary, and exits 1. An upgrade that installs a version newer than the cached index advertised now counts as upgraded instead of failed. (#445)
- `nb remove` (also `--cask` and `--deb`), `nb pin`/`nb unpin`, `nb info` (also `--cask`) and `nb bundle install` now exit 1 when a named package, cask or file is missing or its removal fails. Removals and pins that succeeded in the same command are still saved. `nb reinstall` of a package that is not installed still installs it. (#463)
- `nb reinstall <formula>` no longer removes the keg and its record first: a failed lookup or download leaves the installed keg, its links and its pin as they were. A newer version's keg replaces the old one only after it is installed. (#441)
- A same-version reinstall copies the new keg beside the old one and swaps it in; the old keg is kept until the install finishes and put back if any step fails. (#489)
- `nb install`/`nb deps` no longer drop a dependency whose formula fetch timed out or got a 5xx and then report success. Only an HTTP 404/410 counts as "not a formula" (for example a `uses_from_macos` system library). Any other fetch error stops resolution and names the formula. The dependency resolver tests now run in `zig build test`. (#447)
- A binary the relocator could not open, read or write back is now counted as incomplete, so the install fails and the keg is not cached instead of silently shipping a half-rewritten binary. `zig build test` now also runs the ELF (Linux) and Mach-O (macOS) relocator tests. (#465)
- A bottle is extracted into a private staging directory and published as `store/<sha256>` with one rename, so an interrupted or concurrent install can no longer leave a half-extracted store entry that later installs link as complete. (#437)
- `zig build test` also compiles and runs the tests in `src/main.zig` (not on Windows, where `src/windows_main.zig` is the exe root). (#481)

### Changed
- Removed internal modules that nothing used: the exec thread pool and directory queue (#483), the SIMD scanner and mmap reader (#485) and the scratch arena (#487). No change in behavior.

Items #429, #431, #433, #435, #437, #439, #441, #443, #445, #447, #449, #453, #455, #457, #461, #463, #465, #467, #471, #473, #475, #477, #479, #481, #483, #485, #487, #489, #491, #494, #495 and #503 were reported or proposed by @Rex57, #425 by @ferntheplant and #499 by @rirze. #495's requested output is complete, but the issue stays open for a separate question. Partial work on running the API's `post_install_steps` (#493) is not in this release.

## [0.1.215] - 2026-11-02

### Fixed
- `nb rollback` restores the previous keg before it removes the current one. It refuses, and leaves the current version installed, when the previous version's payload is gone; it exits 1 on any failure instead of printing "Rolled back". (#427)
- A failed `nb install --cask` removes the Caskroom version dir it created, so a later install can no longer adopt a hand-installed app that `nb remove --cask` would then delete. (#451)

### Changed
- `SECURITY.md` and `CONTRIBUTING.md` give one instruction for security reports: GitHub private vulnerability reporting, now enabled. (#426)

v0.1.213 and v0.1.214 were tagged but not published as GitHub Releases; this is the first published release that includes their changes. Items #426, #427 and #451 were reported by @Rex57.

## [0.1.214] - 2026-10-14

### Fixed
- Cached bottle blobs are re-hashed against their SHA-256 before extraction; a mismatching cache entry is deleted and downloaded again. (#416)
- A `state.json` that cannot be read or parsed is never overwritten with an almost empty database; nanobrew warns and leaves it untouched. (#415)
- Upgrades and reinstalls keep a keg's pin. (#414)
- The upstream registry cache is written to a temp file and renamed into place, so an interrupted or concurrent refresh can no longer leave a truncated cache that silently drops revocations. (#417)
- Version comparison treats `-` as a separator, and `.deb` upgrades/outdated checks use dpkg ordering (epochs, `~`, revisions). (#419)
- `nb remove --cask` keeps the cask record when an app in `/Applications` could not be deleted, instead of forgetting an app that is still installed. (#420)
- Trust evidence publishing skips expired attestations instead of failing the weekly run. (#413)
- Install script: curl calls time out instead of hanging (e.g. in `docker build`), root installs no longer need `sudo`, and the fallback release is used when the GitHub API fails. `/version` and the install-script fallback track the latest published release. (#422, #418, #412)

### Changed
- README: corrected Homebrew comparisons, documented that `post_install` hooks are not run, added a "Relationship with Homebrew" section, and the benchmark times `brew install --skip-post-install`. (#421, #411)

Items #413–#420 were reported privately by @Rex57.

## [0.1.213] - 2026-10-05

### Added
- Opt-in Monterey Intel Git publish job: dispatch-gated syft/grype scan gate, immutable GHCR bottles with anonymous pull verification, a rewritten `registry-monterey.json`, and a prerelease. Companion Rosetta and Linux smoke jobs exercise the same stack under translation and from the default Linux catalog. (#388)

### Fixed
- `nb upgrade` no longer deletes the new keg's `opt/<name>` link when it unlinks the old version, which left dependents failing with dyld `Library not loaded`. `nb doctor` now repairs missing or stale `opt/` links on installed kegs. Reported and root-caused by @Rex57. (#407)
- Honor pax extended `path`/`linkpath` headers in the native tar fallback so bottles with long paths + hardlinks (gcc 16.2.0) extract correctly. (#403)
- Create the `/opt/nb` and `/opt/homebrew` symlinks during installation by running `nb init` from both installers, and print the absolute nb path in `sudo … init` hints so they work under sudo's secure_path. (#399)
- `nb doctor` now checks (and creates when possible) the `/opt/nb` short-prefix symlink; `nb install` warns before downloading when it is unavailable. (#399)

## [0.1.212] - 2026-09-17

### Added
- Native Intel and Apple Silicon catalog updates for ripgrep 15.2.0, just 1.58.0, fd 10.5.0, and Git LFS 3.8.0, including fd's missing Intel entry. Expanded install checks cover seven tools, exact checksums, native architecture, and functional probes. (#396)
- Updated core-library catalog and GitHub-hosted Intel source bottles, plus current gh, uv, and oras pins. (#392, #393, #394, #395)

### Fixed
- Preserve declared upstream binaries across Homebrew-only packaging revisions and rebuilds. Previously, a same-version Homebrew ripgrep rebuild could replace the working upstream Intel executable with a bottle that failed to load PCRE2. Actual newer software versions still trigger freshness fallback. (#396)


## [0.1.211] - 2026-09-11

### Added
- Transactional cask upgrades for ZIP, tar.gz, tar.xz, and direct binary downloads containing app or binary artifacts. Preserve companion resources, roll back failed activation, and recover interrupted upgrades before the next state command. DMG, package installers, and script-based upgrades remain explicitly skipped. (#387)
- `nb outdated [pkg...]` now honors package names and `--cask`/`--deb` filters, with errors for unknown flags, conflicting filters, and missing packages.

### Fixed
- Allow a single cask executable up to ten seconds for cold startup, while retaining two-second slices for multi-binary casks. Report timeout, launch, and exit failures distinctly, and bound probes even when a process closes its output streams before hanging. (#386)
- Keep unsupported cask upgrades outside the actionable plan and restrict `nb upgrade --cask` to casks.
- Reject oversized transaction journals before publication so every accepted journal remains readable during recovery, and use syncable directory handles on Linux.
- Kill and reap timed-out probes, including processes that ignore SIGTERM.
- Check recovery-journal existence with filesystem metadata so Linux emulation does not reject state commands on unsupported access-check syscalls.
- Stream Debian parity setup/install progress and fail immediately on command errors.

## [0.1.210] - 2026-09-09

### Added
- Signed, expiring trust evidence tied to package version, platform, checksum, and probe schema, with weekly native CI collection and maintainer attestations. `nb info` displays published evidence and `nb trust attest`, `record`, and `verify` support the evidence workflow. (#380, #381, #382)
- `nb install --trusted-only`, `min_trust` configuration, and `pkg@trusted` resolution, including dependency checks and fallback from versions with published failure evidence to eligible trusted versions. (#380)
- Explicitly opt-in, anonymous install/probe outcome reporting with bounded delivery, deduplication, failure tracking, and expiring field aggregates. (#380)
- Standard proxy environment support, HTTPS CONNECT, and NO_PROXY handling through curl when proxy settings are present. (#379)
- Opt-in daily `nb autoupdate` scheduling through user launchd agents or systemd timers, and `--version`, `-v`, and `version` aliases. (#379)

### Fixed
- Select Homebrew's native `arm64_linux` bottles on Linux ARM64 and never fall back to Intel bottles. Real jq and ripgrep installs and probes pass on both Linux architectures. (#383)
- Preserve Git template discovery through `GIT_TEMPLATE_DIR` in package shims. (#379)
- Scan bottles containing absolute symlinks without extracting unsafe links, and include useful diagnostics when bottle scanning fails. (#379)

### Validation
- Native macOS/Linux, Windows build/smoke, cross-compilation, proxy, scheduler, trust CLI, and outcome reporting checks pass.
- Real Linux sandbox validation covers active probes, attestations, `jq@trusted`, and `--trusted-only`.
- The published feed contains eight native CI results and two sandbox attestations. Intel macOS ripgrep 15.2.0 fails its active probe and is correctly recorded as failure evidence, not promoted to trusted.

## [0.1.209] - 2026-09-09

### Fixed
- Preserve the complete staged package for archive-backed casks, including Codex helpers, package metadata, and runtime resources. Declared binaries link to their original staged paths, and populated versions cannot absorb another archive tree. (#376)
- Install nested archive binaries such as Android platform-tools from their preserved Caskroom paths. (#373)
- Install variable fonts with literal bracketed filenames such as `JetBrainsMono[wght].ttf`. (#371)
- Follow chained symlinks when validating launchd executables, while rejecting missing targets and paths that resolve outside the Cellar. (#374)
- Parse literal tap `VERSION` constants and interpolate source and bottle URLs. Keep the selected bottle platform and checksum together. (#370)
- Build OpenSSL sources through Perl `Configure`, `make`, and the software/configuration install targets instead of copying an uncompiled source tree into the Cellar. (#375)
- Reject non-root Debian installs before fetching packages, propagate extraction write/link failures, and return a failure status for incomplete installs. (#367)

### Validation
- 303 unit tests passed; two optional tests skipped.
- Live archive-cask install/remove fixtures passed for gzip, xz, and ZIP, including companion resources, nested executable links, and literal variable-font filenames.
- Linux container verification confirms non-root Debian installation exits 1 without package state or payload files.
- The live anylinuxfs tap resolves to its published bottle; OpenSSL 3.6.4 builds and runs from its verified source archive.

The broader published trust-evidence and field-telemetry roadmap in #317 remains open.

## [0.1.208] - 2026-08-15

### Added
- **`nb --deb` honours the system APT configuration** (first half of #245): `install --deb`, `upgrade --deb`, and the deb section of `outdated` now parse `/etc/apt/sources.list` and `/etc/apt/sources.list.d/*` (both one-line lists with `[arch=... signed-by=...]` option blocks and deb822 `.sources` stanzas, including `Enabled: no` and the cartesian product of multi-valued `URIs:`/`Suites:`), filter rows by the host architecture, and fetch every discovered index. Debian/Ubuntu derivatives stop asking the wrong upstream archive for their codename, and third-party repositories (Docker, NodeSource, PPAs, internal mirrors) become installable. Every parsed package is tagged with the mirror it came from so downloads route to the correct repository when several sources merge into one index, and the on-disk index cache format is versioned (NBIX v3) so pre-existing caches rebuild instead of misparsing. `--repo <spec>` still overrides discovery, and systems with no usable APT config keep the distro-default fallback. Verified live on Debian 13: the stock deb822 config plus a legacy `docker.list` produced four sources and `nb install --deb docker-ce-cli` installed 29.7.2 from download.docker.com, a package the Debian archive does not carry. The seven parser tests the contribution shipped were silently excluded from the suite (imported but never referenced in the test-discovery block); they are wired into the all-in-one suite and a new `test-deb-sources` per-module step. (#267)

### Performance
- **Linux installs no longer fork `cp` per package**: the `cellar.materialize` copy fallback is an in-process walker that tries `ioctl(FICLONE)` per file (instant copy-on-write on btrfs/xfs, exactly what `cp --reflink=auto` does) and falls back to `copy_file_range`-backed `copyFile`, recreating directories, symlinks, and permission bits; any walker failure still falls back to the historical `cp` subprocess so exotic filesystems never regress. Verified on Debian 13 with `/usr/bin/cp` removed from the box: installs succeed and every keg is byte-, permission-, and symlink-identical to its store source. (#266)

## [0.1.207] - 2026-08-15

### Fixed
- **Revision double-counted in keg version for pre-suffixed registry pins** (`nb install rustup` failed with `materialize failed: error.CopyFailed`): six registry records (rustup, mysql, lcov, aria2, httpie, poetry) baked the revision into `resolved.version` while also carrying `revision > 0`, and `effectiveVersion` appended `_<revision>` again, producing keg paths like `1.29.0_2_2` that the bottle does not contain. `effectiveVersion` is now idempotent and both the repo and embedded registries are normalized to base version + revision field. Verified: `nb install rustup` materializes and links `1.29.0_2`. (#354)
- **`@@HOMEBREW_JAVA@@` is now relocated** (Maven ran only with a caller-supplied `JAVA_HOME`): the text placeholder pass resolves the token per keg to the formula's `openjdk`/`openjdk@N` dependency's JDK home (plain `openjdk` fallback for rollback/switch re-pours without a dependency list). Supplementary text passes without formula context leave the token alone so the deps-aware pass cannot be pre-empted with a wrong default. Probed binaries are also scanned for any unreplaced `@@HOMEBREW_*@@` token. (#358)
- **Tap formulas with `using: :nounzip` no longer fed raw executables to tar** (`can1357/tap/omp`): the parser captures `using: :nounzip` and the `bin.install Dir["<glob>"].first => "<dest>"` install shape; the source pipeline stages raw assets under their upstream basename and installs the first glob match as `bin/<dest>` with the executable bit set. `nb install` also exits nonzero when any package in the pipeline fails instead of reporting failure text with exit 0. (#361)
- **Static `.a` archives are relocated**: ar archives were excluded from both the Mach-O relocator and the text walker, so their members kept Homebrew compile-time paths (openssl@3's `OPENSSLDIR`, engine/module dirs, ...) and statically linked programs inherited `/opt/homebrew`. The length-preserving `/opt/nb` byte pass now runs inside archives (no member offset or symbol-table entry shifts; nothing to re-sign), and `nb doctor --probe` flags archives that still carry a foreign prefix as repairable by reinstall. (#357)
- **Known-incomplete relocation fails the install instead of warning and continuing**: when `/opt/nb` is unavailable, files that keep foreign runtime paths (`.rodata` fallback, skipped archives, patchelf-only ELF fixes) are counted, the affected package fails with a `sudo nb init` remediation, the partial keg is removed, and nothing is snapshot-cached — a keg that silently borrows Homebrew's modules (perl loading Brew's `Config.pm` and XS bundles) can no longer be reported as installed. (#355)
- **Relocated-snapshot cache is versioned and validated**: `store-relocated` entries now carry a relocation schema marker; marker-less or old-schema snapshots (including poisoned pre-v0.1.204 ones) are treated as absent and replaced on the next save, so reinstalling after `sudo nb init` repairs instead of perpetuating foreign-prefix kegs. Cached-reinstall fast paths run the post-install probe. (#356)
- **Post-install probe false positives** (`git`, `perl`): each executable now gets its own 2s slice under a 10s package cap (exhaustion skips instead of failing), restricted login shells like `git-shell` are skipped, and in discovery mode unresponsive extras (perl's interactive `cpan`, `instmodsh`) are informational — the verdict fails on an unresponsive primary or declared binary, or when nothing answers. Verified: `nb doctor --probe git perl` both pass. (#317 field notes)
- **llama.cpp on macOS**: not reproducible after the relocation fixes above — fresh install registers the Metal and Accelerate backends and runs inference end to end; the reported `no backends are loaded` failure matches the cross-prefix contamination class fixed by #355/#356/#357. Upgrade, then `nb reinstall llama.cpp ggml` to repair an affected install. (#360)

## [0.1.206] - 2026-08-15

### Fixed
- **False `circular dependency detected` from a stale verified-upstream pin**: Homebrew can drop a formula's `depends_on` edge without bumping version, revision, or rebuild (webp 1.6.0 dropped libtiff this way), and the registry freshness gate only compared those three fields, so the stale pinned `webp -> libtiff` edge survived every resolve and paired with the live `libtiff -> webp` edge into a two-node cycle that doesn't exist upstream. The resolver then skipped installs and upgrades for anything transitively touching the edge (mpv, libtiff, libheif, poppler, imagemagick, openjdk, tesseract, emscripten, ...). The freshness gate now also defers to live metadata when the pin lists a dependency the live formula no longer has at all. The check is deliberately one-directional: `uses_from_macos`-merged live extras never demote a verified pin. (#359, #362)

## [0.1.205] - 2026-07-21

### Fixed
- **Read-only bottle payload now relocates**: perl's bottle ships `bin/perl` (0555) and `libperl.dylib` (0444) without the owner-write bit, and both relocators opened files read-write eagerly, took `EACCES`, and silently skipped them, so a fresh perl install died in dyld (`Symbol not found: _PL_csighandlerp`) with its `@@HOMEBREW_PREFIX@@` load command intact; the ELF relocator had the identical silent skip on Linux. Both now probe read-only (stat + magic), lift the owner-write bit via `fchmod` for confirmed binaries only, and restore the original mode after the pass (before `install_name_tool` in the Mach-O fallback so the renamed file inherits it, after `patchelf` on the ELF side). Verified: fresh perl runs `use strict` with a fully relocated `@INC` and keeps its 0555/0444 modes. Caught by the CI perl smoke test. This supersedes v0.1.204, which shipped the byte pass with this regression and is marked as a prerelease. (#347)

## [0.1.204] - 2026-07-21

### Fixed
- **Mach-O relocation rewrites compile-time paths, not just load commands**: Homebrew bottles bake literal `/opt/homebrew/...` defaults into `.rodata` (OpenSSL `OPENSSLDIR`/`ENGINESDIR`/`MODULESDIR`, git `--html-path`/`--man-path`, `GIT_CONFIG_SYSTEM`/`GIT_ATTR_SYSTEM`), and the old macOS pass only rewrote load commands via `install_name_tool`, so installed packages kept reporting non-existent Homebrew runtime paths. Relocation now mirrors the ELF relocator's native-first design: one whole-file byte pass rewrites `@@HOMEBREW_*@@` placeholders plus literal `/opt/homebrew/`, `/usr/local/Cellar/`, and `/usr/local/opt/` prefixes to the strictly-shorter, slash-padded `/opt/nb` form across `.rodata`, load-command dylib IDs/rpaths, and every fat slice, followed by a batch re-sign; `nb init` creates the `/opt/nb` symlink on macOS as well now. Verified end to end on fresh pours: `openssl version -a` reports the nanobrew `OPENSSLDIR`, node's default OpenSSL CA store serves HTTPS without `NODE_EXTRA_CA_CERTS`, git's html/man/system-config paths resolve under the nanobrew prefix, and whole-keg sweeps of openssl@3, node, and git find no `/opt/homebrew` bytes left in any loadable file. (#347)
- **Bottle `.bottle/etc` payloads are linked into the shared prefix**: bottles stage mutable runtime config (`openssl.cnf`, `gitconfig`, fontconfig's `fonts.conf`, openldap schemas, ...) under `<keg>/.bottle/etc/` rather than the keg root, and the keg linker never processed that prefix, so directories like `prefix/etc/openssl@3` were missing entirely after install. The linker now maps `<keg>/.bottle/etc` into `<prefix>/etc` through the existing bucket logic on both fast and slow link paths (a graceful no-op for kegs without the payload), and unlink stays target-checked so postinstall-added non-keg symlinks such as `etc/openssl@3/cert.pem -> ca-certificates` survive unlink/relink. `git config --system` reads the bottle-shipped `gitconfig` instead of dying on a missing Homebrew path. (#347)

## [0.1.203] - 2026-07-19

### Performance
- **Big-keg install/remove/link are 1.4–2.4x faster** — on a 7,616-file keg (`openssl@3`), measured interleaved medians on a loaded M-series machine: `nb link` 355 ms → 179 ms (**2.0x**), `nb remove` 608 ms → 258 ms (**2.4x**), warm `nb install` 390 ms → 278 ms (**1.4x**); small packages are unchanged (tree warm install 19 ms → 19 ms). Three changes in `src/linker/linker.zig` + `src/platform/purge.zig`: (1) the keg link walk now scans the tree once, creates destination dirs serially, and runs the per-file `readlink probe + unlink + symlink` work on a 4-worker pool with a dirfd per work chunk (basename-only `*at` syscalls instead of deep absolute paths); leaf work is symlink-first so clean installs pay one syscall per file, with the EEXIST probe preserving the exact conflict/`etc`-preserve/clobber semantics of the serial walker. (2) `unlinkKeg` mirrors only keg-shaped destination dirs instead of scanning the whole shared prefix tree. (3) `nb remove` and the reinstall path no longer pay a serial `deleteTree` per keg: the tree is atomically renamed into `Cellar/.purge/` and a detached reaper empties it after the command returns (same model as the background DMG detach). Worker count is tunable via `NB_LINK_WORKERS` (default min(4, cores)); `NB_BENCH=1` now reports materialize/link/postinstall timings on the relocated-snapshot fast path as well.
- **Large installed-package inventories stay in the low single-digit milliseconds** — on a real 207-package macOS state, warm `nb outdated` dropped from 221.8 ms to 3.4 ms (**64.8x**) and `nb leaves` from 227.8 ms to 3.3 ms (**68.9x**). Both commands use one validated, atomically written bulk sidecar; targeted version maps retain only installed names, and the formula sidecar carries platform-aware dependency lists so `leaves` no longer parses hundreds of per-package JSON files. Verified-upstream-only misses no longer pay a redundant live Homebrew request, while an unavailable or invalid index still preserves the normal freshness check.
- **`nb info` is read-only and evidence-driven** — it no longer launches every installed executable to recompute trust on each invocation. Exact version/checksum/platform/probe-schema results are persisted by installs or explicit `nb doctor --probe`; `info` performs cheap current artifact/link-ownership checks. A matching 43-binary `ffmpeg` case with a recorded failed probe fell from 3.271 s to 4.2 ms (**773x faster**), while three-name metadata lookup improved from ~14 ms to ~5 ms by sharing one registry, database snapshot, and HTTP client.
- **Output-only commands never run the unrelated daily update request** — help, info, search, where, doctor, deps, completions, and other local/read-only paths now exit immediately after their requested work.
- **`nb list --versions` ~2.2x faster on long upgrade histories** — per-row switchability checks used to pay one `access(2)`/`readdir` syscall per history row (~900 rows on a real 207-package state). The store's blob names are now read into a set once, each keg's version dirs are read once (not once per row), and the checks run on a small worker pool with output order unchanged: 8.3 ms → 3.5 ms.
- **Upstream-registry lookups are O(1) per process** — every per-formula registry lookup used to open + read + needle-scan the ~650KB registry snapshot, and tokens absent from the registry (most formulae) re-paid that miss path in every process. A process-wide memo now shares one snapshot plus a token→record-range map, backed by a small validated on-disk sidecar index so later processes skip the structural pass entirely. `nb doctor`'s revoked-pin sweep parses only records that actually carry a revocation instead of the whole registry.
- **Index sidecar reads skip the writer lock and validate in SIMD** — `nb search`/`where`/`outdated`/`leaves` no longer take an exclusive file lock on the read path (sidecars are published by atomic rename and re-validated per read), and sidecar validation is two `std.mem.count` passes instead of a per-line loop. Repeated per-name formula lookups in one process share one memoized index read with O(1) entry lookups.
- **`nb doctor` broken-link scan is parallel and single-syscall** — 800+ symlinks in `prefix/bin` now take one `access(2)` each on a worker pool (`readlink` only runs for the links that are actually broken), instead of serial `readlink`+`access` per link.

### Fixed
- **Shell completion on an empty installation** — generated ZSH completion no longer raises `bad substitution`, and ZSH/Bash/Fish now consume `nb list --names` so the human-readable empty-state message is never offered as a package name. (#340)
- **Version-scoped local trust evidence** — `nb info` only reports `install-verified` when canonical identity, effective version/revision, artifact checksum, platform, probe schema, and current artifact/link structure all match recorded evidence. Active probes execute the exact Cellar/Caskroom-owned target rather than a replaceable public link, enforce one absolute two-second process budget, and cannot claim executable evidence when no executable or signed app was checked. Cask state preserves requested aliases and canonical identities; third-party tap Caskroom paths consistently use the filesystem token basename. (#317)
- **Correct Homebrew Cellar version identity** — formula revisions now append the `_N` Cellar suffix, while bottle rebuild numbers identify bottle artifacts without changing the installed version or Cellar path. Install/no-op checks, verified-upstream freshness, search, `outdated`, and `upgrade` are revision-aware; revoked fallbacks retain their own historical revision/rebuild identity. The upgrade coordinator no longer overwrites `runInstall`'s freshly recorded artifact SHA/evidence with an old, stale database snapshot.
- **Concurrent database updates fail safely** — state writes use process-unique temporary files and an optimistic mtime guard, so a long explicit probe or another command cannot silently replace package state that changed after its snapshot was opened.

## [0.1.202] - 2026-07-11

### Performance
- Read-only inventory commands no longer wait on unrelated update checks, multi-root dependency resolution is batched, dependency frontier membership is O(1), and Linux relocation probes ELF magic before reading full files.
- Zig 0.17.0-dev builds improve measured `nb list` latency by about 7% on macOS and 10% on Linux while retaining Zig 0.16 test compatibility.

### Fixed
- Formula upgrades verify and persist the installed version; cask upgrades preserve the working installation until atomic replacement is available. (#348, #349)
- `nb leaves`, `nb list`, and `nb outdated` exit without a trailing remote update wait. (#350)
- Homebrew migration ignores `.metadata`, Intel cask update checks use architecture-aware metadata, failed source builds remove empty staged kegs, autotools configure launchers regain executable mode, and pkg-backed casks report actionable elevation and installer errors. (#341, #342, #343, #344, #345, #346)
- Empty ZSH installed-package completion sets no longer raise an error.

### Build
- Migrated source and build tooling to Zig 0.17.0-dev.813 while retaining the Zig 0.16 validation path and macOS/Linux/Windows cross-target builds.

## [0.1.201] - 2026-06-26

### Added
- **Windows registry is now data-driven and has `nb info` metadata lookup** — the Windows build embeds and validates `registry/windows.json` at build/runtime instead of carrying a duplicated hardcoded package table in Zig source.
- **Windows native package set now includes `uv`, `yq`, `just`, `hyperfine`, `fzf`, `starship`, `eza`, `delta`, `dust`, `bottom`, `zoxide`, `sd`, `hexyl`, `dua`, `procs`, `bun`, `deno`, `gh`, `watchexec`, `pastel`, `xsv`, `yazi`, `oh-my-posh`, `kubectl`, `terraform`, `helm`, `k9s`, `lazygit`, `lazydocker`, `rclone`, `age`, `sops`, `hugo`, and `neovim`** — each downloads verified upstream x86_64 Windows portable assets and links executables into `%LOCALAPPDATA%\nanobrew\bin`.
- **Windows UX polish** — `nb search` reports no-match results clearly and `nb doctor` now tells users whether nanobrew's `bin` directory is on the current PATH.

### Fixed
- **macOS ImageMagick/libheif and Lima compatibility** — ImageMagick wrappers now export the correct module/config paths for HEIC support, and Mach-O relocation no longer re-signs untouched skip-relocation binaries so upstream entitlements are preserved.
- **Local trust probes** — `nb doctor --probe` executes linked formula binaries, probes cask app/binary payloads, and surfaces cask local trust evidence in `nb info`.

## [0.1.200] - 2026-06-25

### Added
- **Native Windows portable package manager** — the Windows build now owns `%LOCALAPPDATA%\nanobrew` with a Cellar, cache, db, and bin directory. It downloads verified upstream portable assets directly, extracts/copies them into Cellar, and links executables into `bin` without WinGet/Scoop/Chocolatey. Initial registry: `ripgrep`, `fd`, `bat`, and `jq`. Supports `init`, `search`, `install`, `upgrade`, `remove`, `list`, `doctor`, and `version`. (#336)
- **`zig build windows`** convenience target for producing the x86_64 Windows executable. (#336)

## [0.1.199] - 2026-06-25

### Security
- **Bumped the pinned GitHub CLI (`gh`) registry entry to 2.93.0** with official upstream checksums, clearing the weekly bottle scan finding against 2.91.0. (#334)
- **Bottle scans now fail with actionable evidence instead of empty issues**: per-record scan crashes are captured as gated `SCAN-ERROR` findings so the issue body tells maintainers what failed. (#334)

### Fixed
- **Finished the #314 update hardening follow-ups**: POST redirect handling no longer leaks synthetic form `Content-Type` after POST→GET redirects, 307/308 POST redirects get a distinct unsupported error, self-update accepts only expected release binary names, extracted update binaries are checked for Mach-O/ELF magic before replacement, and `update-registry` now reports cache write failures. (#314)
- **Native Linux builds link libc explicitly**, matching the test and cross-build modules.
- **Cask recovery and fonts**: font cask artifacts are parsed, and interrupted cask installs can be recovered from their real on-disk Caskroom payload version.

### Added
- **Local trust probe slice**: `nb doctor --probe [pkg...]` probes installed formula kegs, installs run a warning-only local probe after post-install, and `nb info` surfaces a local trust tier (`checksum-verified`, `source-verified`, or `install-verified`). (#317)

## [0.1.198] - 2026-06-12

### Security
- **Bottle vulnerability scanning + CVE revocation with version fallback** — `nb_bottles.py scan` extracts each pinned bottle (all four platforms), SBOMs it with syft, matches with grype, and exits non-zero at/above `--gate` (default high); the first full run caught a real finding (gh 2.91.0 ships Go 1.26.2 stdlib HIGH CVEs). `revoke`/`unrevoke` mark a CVE'd pin revoked and record the previous known-good version as `resolved.fallback`. The `nb` resolver installs a revoked pin's fallback with a warning naming the advisory (revoked without fallback fails closed); the live-API freshness override is disabled for fallbacks so it can't silently undo the deliberate downgrade. Revocations propagate via the remote registry (6h TTL) — no binary release needed. `push-evidence` attaches SBOM + scan report to the bottle's GHCR manifest as OCI referrer artifacts, and `bottles.yml` rescans every pinned bottle weekly against fresh CVE data, auto-opening a security-labeled issue on a gate hit.
- **`nb doctor` flags installed revoked versions** — kegs whose registry pin has since been revoked are reported with the advisory and the exact fix (remove + reinstall lands on the safe fallback), covering machines that installed before the revocation. Verified live against CVE-2026-33814 on gh 2.91.0.
- **Immutable version tags on the bottle registry** — `push_manifest` refuses to re-tag a different blob under an existing version tag (same-digest re-pushes stay idempotent); version tags are what humans audit, so bumps are new tags.
- **`nb_bottles.py attest` verifies provenance of pinned upstream assets** — ranks each release asset by the strongest upstream vouching available (`github-attestation` via sigstore/gh CLI > `checksum-file` > `pin-only`), dies on any disagreement between our pin and upstream's published checksums, and `--require` gates CI on a minimum level.

### Performance

| Operation | Before | After | Speedup |
|---|---:|---:|---:|
| ELF relocate phase (Linux) | 4,777 ms | 6 ms | **~800x** |
| Cached-bottle reinstall (macOS) | 534 ms | 4 ms | **~130x** |
| Warm `nb install` resolve | 147 ms | 1.8 ms | **~80x** |
| Linux cold install, fresh machine (hexyl) | 5,876 ms | 1,110 ms | **~5x** |

- **Linux cold installs ~5x faster on fresh machines (hexyl 5,876 ms → 1,110 ms; relocate phase 4,777 ms → 6 ms)** — ELF relocation is now native and in-place instead of shelling out to patchelf. A `/opt/nb → <prefix>` short symlink (created by `nb init` and lazily by the relocator) makes every `@@HOMEBREW_*@@` replacement strictly shorter than its placeholder, so RPATH/RUNPATH, DT_NEEDED, PT_INTERP, and `.rodata` strings are all rewritten in one read+write pass with '/' padding at the path boundary (valid for C-string and length-delimited consumers alike — perl bakes @INC entries with compile-time lengths, so NUL padding would corrupt them) — no section resizing, no subprocesses, and no `apt-get install patchelf` bootstrap (which alone cost ~4.8 s on every fresh machine and made installs *fail* where no package manager was available). PT_INTERP repair (missing glibc keg → system loader) is also native. patchelf remains only as a fallback when `/opt/nb` can't be created (non-root upgrades of old installs), bootstrapped lazily on first need. Also fixes a latent bug where only the first of several placeholders inside one colon-separated rpath string was rewritten.
- **Warm `nb install` ~80x faster (147 ms → 1.8 ms)** — resolving any package that isn't in the verified-upstream registry (the vast majority) re-downloaded the ~650 KB registry from GitHub on every resolve. Two fixes in `loadRecordWithOptions`: a fresh registry cache is now authoritative for misses too (no remote refetch inside the 6h TTL), and a fetched remote registry is cached even when the requested token isn't in it — previously the cache was only written on a token hit, so after TTL expiry every resolve of a non-registry token re-paid the remote fetch forever. Multi-dependency cold installs save one ~650 KB round trip per dep token.
- **Cached-bottle reinstalls no longer pay a GHCR token round trip (macOS reinstall 534 ms → 4 ms)** — the batch-shared bearer token was fetched whenever any package had a ghcr.io bottle URL, even when every blob was already in the local cache; it's now fetched only when at least one bottle actually needs downloading.
- `NB_BENCH=1` now reports per-phase timings (extract / materialize / relocate / placeholders+seal / snapshot / link / postinstall) for each package, not just download.

### Fixed
- **TLS works out of the box for brewed openssl/gnutls (Linux especially)** — Homebrew wires `<prefix>/etc/ca-certificates/cert.pem` (the path baked into openssl@3's OPENSSLDIR, curl's `--with-ca-bundle`, and gnutls' default trust store) in Ruby `post_install` blocks that nanobrew's heuristic script parser couldn't execute, so the file never existed and anything linking brewed TLS failed certificate verification on fresh machines. A native post-install step (`src/build/certs.zig`) now creates the symlinks itself: `etc/ca-certificates/cert.pem` → the ca-certificates keg's `cacert.pem` (or the system CA bundle when the keg isn't installed), and `etc/openssl@N|gnutls|libressl/cert.pem` → that shared store. Idempotent and converging — a later ca-certificates install repoints the store at the keg bundle; a user-placed regular `cert.pem` is never overwritten.
- **`@@HOMEBREW_PERL@@` shebangs are now relocated** — autoconf (and any formula whose scripts run under brewed perl) installed with a literal `#!@@HOMEBREW_PERL@@` interpreter line, which made the binary fail with "bad interpreter". The placeholder now maps to `<prefix>/opt/perl/bin/perl` in both text relocation passes. Known limitation surfaced while testing: on Macs with a real Homebrew install at `/opt/homebrew`, baked `.rodata` paths (e.g. perl's `@INC`) resolve into the real Homebrew because the compat symlink can't exist — fixing that needs the `/opt/nb` short-prefix rewrite on macOS plus re-codesigning, tracked as follow-up work.
- **Download retry classification hardened (#314)** — a transient failure during the GHCR token fetch no longer turns into a permanent `AuthFailed` (the 401-with-no-token case is now retried, re-fetching the token each attempt); `isRetryable` switched from `else => true` to an explicit transient whitelist, so deterministic failures (OOM, bad paths, rename `AccessDenied`, checksum mismatch) stop wasting 2 retries + 750 ms of backoff; a path-format failure after a successful download no longer drops the started telemetry event.
- **Parallel downloads of the same blob no longer corrupt each other (#314)** — two workers fetching the same sha shared one tmp path (`<sha>.dl`) and interleaved writes surfaced as a hard `ChecksumMismatch`; tmp files now carry a per-worker pid+tid suffix with the same atomic rename (first writer wins), and failed renames clean up their tmp file.
- **Env-shim kegs no longer relink on every install (#314)** — kegs linked through wrapper shims in global mode (e.g. git, whose wrapper sets `GIT_EXEC_PATH`) permanently failed `needsLinkRepair`'s check because the link targets `.nb-wrappers/…`, not the keg binary, so every `nb install` run relinked the whole keg. The repair check now mirrors the linker's env-shim detection and compares against the wrapper target it actually creates.

### Added
- **`scripts/bottles/nb_bottles.py` + `manage.md` + `bottles.yml` workflow** — nanobrew's own GHCR bottle registry (`ghcr.io/justrach/nb-bottles/<name>`): Tier-1 digest-preserving mirror of the pinned `homebrew_bottle` registry entries (instant OCI cross-repo mounts), Tier-2 repackaging of `github_release` binaries into bottles, publish/verify/record management verbs, and a weekly CI mirror cron. Consumed via `NANOBREW_BOTTLE_DOMAIN` or per-package registry records; verified end-to-end (anonymous pulls, digest match with Homebrew's pins, real `nb install` from the mirror).
- **37 new verified-upstream packages with pinned bottle digests for all four platforms** — bash, zsh, nginx, qemu, colima, postgresql@14/16/18, mysql, node@24, rustup, gradle, poetry, fastlane, tailscale, mkcert, sops, gitleaks, httpie, eza, btop, direnv, aria2, rsync, telnet, automake, expat, lcov, composer, ghostscript, hexyl, kubeconform, xclogparser, xcresultparser, flyctl, whisper-cpp, and summarize — mirrored into the embedded default registry.

## [0.1.197] - 2026-06-12

### Performance
- **`nb outdated` ~1,170x faster (3,640 ms → 3.1 ms), `nb leaves` ~1,140x faster (4,690 ms → 4.1 ms), `nb search` ~30x faster (93 ms → 3.1 ms)** — a TSV index sidecar (`name`, `version`, `desc`, plus entry byte offsets) is built once per bulk-list cache refresh (1h TTL) and replaces both the per-installed-package API round trips (`outdated`/`upgrade` checks, `leaves`) and the 46 MB JSON re-scan per `search`. Packages outside the bulk lists (taps, upstream-only) still use the parallel per-name fetch fallback.
- **Cold dependency resolution ~7x faster (1,077 ms → 150 ms for ffmpeg's graph)** — formula and cask metadata fetches slice the package's full API object out of the fresh bulk cache via one `pread` (using the sidecar's byte offsets) instead of a network round trip, then warm the per-name cache. `nb install` resolve, `nb info`, and the upstream freshness checks all ride this path; outputs verified byte-identical to network fetches.

### Added
- **`nb switch <pkg>@<version>`** — reactivate a previously-installed version. Instant when the keg is still in the Cellar (switch keeps the outgoing version on disk, unlike `rollback`); otherwise re-materializes from the content-addressed store, and suggests `nb install pkg@version` when the payload is gone. `nb list --versions` shows each package's install history with the switchable versions marked.

### Fixed
- **Failed installs no longer leave phantom DB entries, and downloads retry transient failures** — a package whose download/extract failed used to be recorded in the database at its declared version, tripping `nb doctor` and blocking reinstalls. Installs now only record kegs that actually landed in the Cellar, bottle downloads retry network blips/5xx/429 with linear backoff (checksum mismatches and 404/auth are not retried), and the install summary prints *why* each package failed instead of a bare ✗. (#311)
- **Intel casks read `version` from the same arch `variations` block as `url`/`sha256`** — previously the root (arm64) version leaked into artifact paths on Intel, breaking Caskroom paths and symlinks for casks like `gcc-arm-embedded`; the root version baked into artifact paths is rewritten (token-bounded) to the arch version. (#307)
- **Casks with `using: :post` download correctly** — `url_specs` (`data:`, `referer:`, `user_agent:`, `cookies:`, `header:`) are parsed and replayed, so license-gated casks like `segger-jlink` get the real payload instead of an HTML page that fails the checksum. (#305)
- **Stale verified-upstream pins no longer downgrade installs** — the registry pin is cross-checked against the live Homebrew API and the newer version wins (falling back to the pin offline); `python3` resolves 3.14.5 instead of the embedded 3.14.4, `claude-code` resolves latest instead of 2.1.109. Opt out with `NANOBREW_DISABLE_UPSTREAM_FRESHNESS=1`. The registry itself is refreshable via `nb update` / `nb update-registry`. (#308, #310)
- **`bin.install` parsing is strict** — `bin.install_symlink` is no longer mistaken for `bin.install`, and non-literal arguments (`#{version}` interpolation, `Dir[...]` globs, keg-rooted paths) drop the declared-binaries list so the source build keeps its generic whole-payload copy instead of failing.
- **Interrupted cask installs are only re-adopted at the exact on-disk version** — adoption no longer records the API's current version for a payload installed at an older one, which froze `nb upgrade` on a stale app. (#302 follow-up)

### CI
- **`zig build test` now actually runs `search.zig`'s tests** — the root test aggregation was silently skipping them; they're included, and the search/bulk-index tests run in CI.

## [0.1.196] - 2026-06-02

### Performance
- **Cask DMG mount ~23x faster on cold mounts** — `hdiutil attach` now runs with `-noverify -noautofsck -readonly`. The download path already SHA256-verifies the DMG bytes, so hdiutil's per-attach checksum was duplicate work that dominated cold-mount time on large DMGs (the deficits called out in #259: `bruno` -2123 ms, `raycast` -1858 ms, `orbstack` -691 ms). Measured on a 350 MB DMG: cold mount went 4983 ms → 215 ms. `hdiutil detach` also gets `-force` so a stuck handle on the mount can't hang cleanup. Refs #259.
- **DMG detach no longer blocks install return** — `hdiutil detach` is now spawned in the background and not awaited. The volume unmounts while `nb` is already returning to the user; the kernel reaps the still-running child on `nb` exit. Eliminates a 200–500 ms stall from the `cleanup` phase on every DMG cask.
- **Quarantine clear uses `removexattr(2)` directly on the non-recursive path** — the .dmg and .pkg quarantine-removal paths used to fork+exec `/usr/bin/xattr -p` to probe and then `/usr/bin/xattr -d` to remove, a 2-subprocess pattern that fired up to four times per cask. Replaced with a direct `removexattr` syscall, with the recursive .app path keeping the subprocess but dropping the redundant probe. Cuts ~40–60 ms per DMG cask off the `mount_dmg` and `artifacts` phases.
- **Batch installs share one HTTP client and GHCR token** — install workers now borrow a batch-wide `std.http.Client` (one TLS connection pool, no per-package handshake) and a single anonymous GHCR pull token fetched once per batch. The 16-slot install window also reclaims any finished worker slot instead of always joining the oldest, so a long source build scheduled first no longer stalls the pipeline. (#36)

### Fixed
- **Tap formulas with `def install / bin.install` now symlink correctly** — `parseRubyFormula` now extracts binaries named in a Ruby `def install` block and surfaces them via `Formula.install_binaries`. Previously, prebuilt-tarball tap formulas (e.g. `neurosnap/tap/zmx`, `steipete/tap/sag`) installed into the keg root with no `prefix/bin` symlink, so the binary was missing from `PATH`. Source-build now feeds these names through `installDeclaredBinaries` into `keg/bin/`, where the existing linker picks them up. (#286)
- **Casks installed via `nb bundle install` were missing from `nb list`** — the install now persists the database after each cask, and a cask whose payload is already on disk (e.g. from an interrupted run) is re-adopted into the database instead of silently skipped, so `nb list`, `nb bundle dump`, and `nb upgrade` stay in sync with the Caskroom. (#302)
- **Casks delivered via a `suite`/`artifact` stanza (e.g. KiCad) now install correctly** — the cask parser handles `suite` and `artifact` artifacts (previously dropped), `/Applications` payloads are copied and de-quarantined like `app` artifacts, and a `binary` symlink is no longer created when its source is absent — so a failed cask reports an error instead of falsely succeeding with broken symlinks. (#303)

## [0.1.195] - 2026-06-02

### Added
- **`nb install <pkg>@<version>`** — versioned installs resolved from GHCR/OCI bottle tags, with automatic pinning and an "offer latest" fallback when the requested version has no bottle for the current platform. (#300)

### Fixed
- **Post-install SIGSEGV on versioned install** — the daily update check now runs on a dedicated single-threaded HTTP client and `nb` exits cleanly, eliminating the crash during runtime teardown. (#298)
- **Relocate literal Homebrew paths in Mach-O binaries** — embedded `/opt/homebrew` and `/usr/local` paths are rewritten so relocated kegs work outside the default prefix, fixing packages such as imagemagick and libheif. (#297)
- **Misnamed binary inside release tarballs** — the notarize/packaging step stages the binary as `nb`, and the install / `nb update` paths fall back to an `nb-<arch>` entry when present. (#293, #296)
- **Linker shim promotion** — kegs that ship `libexec/git-core` are auto-promoted to a shim wrapper.

### Performance
- **GHCR pull token fetched once per versioned install** — a single anonymous pull token is reused across tag listing, manifest, and blob download, removing two cold round-trips per versioned install.

### Docs
- Documented the package-manager CLI policy in the upstream registry docs. (#253)

## [0.1.194] - 2026-05-25

### Fixed
- Tap symlink creation, the update banner, the `git` shim, and Linux CI. (#292)
- `nb update` now falls back to curl/wget for the SHA256 download when the primary fetch fails.

## [0.1.193] - 2026-05-11

### Added
- **`nb cleanup --prune-kegs`** — new flag that drops phantom DB entries pointing at kegs that no longer exist on disk, with a hint when the 256-entry batch cap is hit so users know to re-run. (#279)
- **Verified upstream speed registry path** — nanobrew can now resolve selected formulae and casks from a curated verified upstream registry before falling back to Homebrew metadata. GitHub Release formulae install through the native source-archive path with declared binary artifacts, Homebrew bottle formula locks install through the native bottle path, and GitHub/vendor casks reuse the native cask install pipeline. The registry is loaded from a local cache, then the hosted registry, then the embedded fallback.
- **Seeded upstream coverage** — embedded registry now includes 256 formula records (GitHub Release binaries, resolved vendor binaries, and generated Homebrew bottle locks) and 103 cask records. The current registry covers 100/100 Homebrew top formulae and 100/100 top casks for the April 25, 2026 analytics snapshot.
- **Programmatic upstream seeding tools** — added seeders for popular formulae and casks using Homebrew analytics, Homebrew bottle URL/SHA locks, dependency lists, optional formula dependency-closure seeding, GitHub release assets, pinned vendor URLs, direct binary downloads, checksums, platform matching, binary-only cask handling, Caskroom-relative binary normalization, cask binary target preservation, and artifact inference.
- **Coverage and benchmark tooling** — added scripts to report top-N upstream registry coverage, compare metadata resolution, and benchmark actual `nb install` wall time for verified upstream versus Homebrew fallback.
- **GitHub Actions install benchmarks for native upstream paths** — the upstream tooling workflow now benchmarks actual installs on macOS runners, uploads JSON artifacts for formula and cask install timings, and records cask phase traces for metadata, download, mount/extract, artifact copy, cleanup, and total command time.
- **Top-100 upstream gap report** — added `scripts/upstream-gap-report.mjs` to classify every unseeded top-N formula and cask by Homebrew rank, install count, current seeder skip bucket, artifact/source shape, likely resolver class, and checksum availability. The current top-100 gap report returns zero formula gaps and zero cask gaps.
- **Broader native cask artifacts** — verified upstream casks now support platform-specific artifact lists, pkg records, font installs, copied artifacts/suites, installer scripts, `.tar.xz` archives, extensionless pinned vendor URLs, and reviewed `no_check` vendor URL records.
- **Shimmed formula installs** — added `nb install --shims <formula>` and `NANOBREW_SHIMS=1` for packages such as `yt-dlp` that need dependency executables at runtime but should not expose those tools globally. The requested formula is linked through wrapper shims in `prefix/bin`, while dependency executables such as `deno` and `python3.14` stay private and are only added to the wrapper's `PATH`.
- **Anonymous download telemetry controls** — added best-effort, non-blocking download timing telemetry for formulae, casks, source archives, self-updates, and native Linux package downloads, plus `nb telemetry status`, `nb telemetry off`, and `nb telemetry on` controls. Events include package-like target name, operation kind, duration, byte count, OS, architecture, RAM, CPU count, and success, and exclude URLs, paths, usernames, hostnames, user IDs, full package lists, and command history.
- **Sandboxed package-manager comparison CI** — added an on-demand macOS Actions benchmark that compares `yt-dlp` across current nanobrew, nanobrew v0.1.191, Homebrew, and the pinned zerobrew v0.2.1 binary. Zerobrew runs under a short `/tmp/zbp` prefix so Mach-O rewriting remains valid without touching the runner's normal package-manager prefixes.
- **Upstream promotion gate** — added `scripts/upstream-promotion-check.mjs` to gate registry expansion batches against coverage deltas, registry shape validation, `no_check` review policy, and saved install benchmark JSON with a minimum speedup threshold.
- **Offline upstream tooling fixtures** — added deterministic fixtures and `scripts/test-upstream-tooling.mjs` covering coverage math, top-100 gap classification, release DB generation, formula seeder helper behavior, and promotion checks without live Homebrew or GitHub calls.

### Performance
- **Native upstream formula installs are faster for self-contained binaries** — cold package-cache install benchmarks show `actionlint` installing in 728 ms through verified upstream vs 4665 ms through Homebrew fallback (6.41x faster), and `fd` in 623 ms vs 1703 ms (2.74x faster).
- **Formula benchmark is faster for 6/7 expanded formulae locally after native `starship` promotion** — the current ReleaseFast local matrix covers `actionlint`, `fd`, `ripgrep`, `uv`, `starship`, `zoxide`, and `yq`. Verified upstream is faster for 6/7 formulae with a weighted speedup of 1.56x; `starship` now installs through its 3.9 MB GitHub release archive instead of the Homebrew bottle and measures 369 ms vs 518 ms in the matrix, with a focused 3-iteration run at 368 ms vs 636 ms (1.73x). `yq` remains bottle-backed until formula binary target/rename support lands.
- **CI cask benchmark now passes with 24 actual casks** — the latest macOS Actions cask run covers `iterm2`, `codex`, `font-hack-nerd-font`, `visual-studio-code`, `cursor`, `raycast`, `postman`, `firefox`, `google-chrome`, `brave-browser`, `orbstack`, `alacritty`, `alt-tab`, `maccy`, `rectangle`, `stats`, `ghostty`, `zed`, `obsidian`, `bitwarden`, `bruno`, `github`, `slack`, and `telegram`. Verified upstream is faster for 14/24 casks, averages 1.02x, and is effectively parity weighted at 0.99x while preserving per-phase timing data for the slower cases.
- **Verified source archive cache** — source-archive installs now reuse an existing cached archive when its SHA256 matches the resolved metadata, avoiding repeated downloads for verified upstream formula reinstalls.
- **Warm upstream formula reinstalls use cached metadata** — verified upstream binary and bottle formulae cache their resolved formula metadata per registry channel. Binary formulae also save and restore relocated keg snapshots keyed by source SHA256. Warm beta-registry reinstall benchmarks improved from `fd` losing to Homebrew (118 ms vs 22 ms) to `fd` slightly ahead (19.64 ms vs 21.45 ms), while `actionlint` improved to 19.74 ms vs 153.79 ms. Generated bottle formula smoke benchmarks now show `hello` at 453.57 ms vs 460.54 ms cold package cache and 19.57 ms vs 19.91 ms warm cache.
- **Shimmed `yt-dlp` installs benchmark faster than Homebrew, zerobrew, and prior nanobrew** — local same-path testing with Homebrew auto-update disabled measured cached reinstall of `nb install --shims yt-dlp` at 423.7 ms versus `brew install yt-dlp` at 18.901 s, or 44.61x faster. The already-installed no-op path now averages 41.4 ms over 10 runs versus Homebrew at 930.3 ms, about 22.5x faster. The sandboxed macOS Actions manager comparison measured current nanobrew v0.1.192 at 48.8 ms target reinstall / 5.8 ms no-op, nanobrew v0.1.191 at 3385.2 ms / 3183.7 ms, Homebrew 5.1.7 at 5827.7 ms / 916.9 ms, and zerobrew v0.2.1 at 1830.7 ms / 1083.2 ms.
- **Formula dependency resolution avoids full registry parses** — upstream formula lookup now scans the active registry JSON for the requested token and parses only that record, then caches the resolved formula. With generated dependency-closure records, `nb deps node` improved to 0.47 s on first upstream-cache fill and 0.03 s warm, versus 0.85 s for the Homebrew metadata fallback in the local comparison.

### Changed
- **Upstream registry scaling direction** — documented the speed-first registry shape: hosted resolved install locks, Zig local caching, and fallback to live metadata only when a token is not covered.
- **Beta-safe rollout policy** — documented stable vs beta binary and registry channels so experimental resolver work can soak without changing behavior for regular users.
- **Top-100 expansion workflow** — documented the methodical path to 100/100 coverage: measure coverage, classify gaps, implement one resolver class, generate records, smoke test through a beta registry URL, benchmark actual installs, run the promotion gate, then promote stable.

### Fixed
- **Cask install failures now fail the command and CI benchmark** — `nb install --cask ...` now exits non-zero when cask metadata fetch, database open, unsupported-platform, or cask payload install fails instead of allowing benchmark runs to count failed installs as successes.
- **Transient native cask download failures are retried** — cask artifact downloads now retry bounded `FetchFailed` errors before failing, while checksum mismatches still fail immediately. Download errors are reported separately from SHA256 verification errors.
- **Formula seeder no longer misses single-file release archives** — release assets containing one top-level binary, such as `starship`, are preserved instead of being mistaken for a common root directory. The seeder also avoids auto-promoting platform-suffixed single binaries such as `yq_darwin_arm64` until formula artifact target names are supported.
- **Already-installed formula installs avoid full relocation work** — no-op `nb install` runs now check whether public links need repair before relinking, instead of rerunning relocation, text placeholder scans, framework sealing, and link writes for every installed dependency.
- **Relocated-store reinstalls preserve actual bottle revision directories** — fast reinstalls now detect the real version directory from the raw store entry before cloning a relocated snapshot, fixing packages whose formula version differs from the bottle directory, such as `yt-dlp` `2026.3.17_1`.
- **`nb remove --deb` is now cwd-independent** — deb removal stores absolute paths in `state.json`, and tolerates older databases that recorded relative paths by prepending `/` when reading. Previously, removing from a directory other than `/` would silently no-op.
- **Process-wide threadsafe Io accessor** — call sites that previously reached for `std.Io.Threaded.global_single_threaded.io()` now share a process-wide threadsafe accessor seeded from `main`, fixing intermittent races during parallel extract/store operations. The default initializer falls back to the singleton so tests and pre-`main` use still see a valid Io.
- **Five correctness fixes in the apt-replacement path**, including: native xz decompression that releases its `Decompress` buffer through `deinit` rather than the original pointer; threading the caller's `Io` into postinst execution so subprocess spawns use the initialized IO instead of the failing global allocator; serialized `patchelf` auto-install across parallel workers; an `apt-get update` before patchelf auto-install; and repair of literal `/home/linuxbrew/` paths plus a symlinked `etc/` for #269.
- **DB parser partial-allocation leaks** — `pushHistory`, the DB parser, and several install paths now cascade-free already-successful dupes when a later step fails, preventing slow leaks during retries.
- **`@@HOMEBREW_*@@` relocation for files >1 MiB and locale directories** — the placeholder rewriter no longer skips large files or locale subtrees that previously slipped through.
- **`nb upgrade` rejects unknown flags and uninstalled package names** instead of silently no-op'ing.
- **`nb services list` memory leaks plugged**.
- **`nb install` thread io through the install path** to fix Linux `CopyFailed` (#276).
- **HTTP User-Agent override** — nanobrew now overrides Zig's default User-Agent instead of appending to it, so requests no longer leak `zig/0.16.0 (std.http)` to upstreams (#258).

### Known issues
- **`nb install --deb` exits with status 139 (SIGSEGV) on Linux even though files install correctly** — pre-existing since v0.1.190 and tracked under CI's `continue-on-error: true # Known Zig std.http.Client + musl TLS segfault`. The crash is in runtime/libc teardown after `main()` returns; install/extract/postinst all complete and files are present on disk. Reproducible cleanly under Apple `container`; usually masked in `tests/deb-parity.sh` by piping `nb` output through `tail`, which absorbs the signal. Tracked as a release-blocker for the next cycle. Workaround for Dockerfile users: pipe through `tail` or wrap in `( … ) || true` so a downstream `RUN` step doesn't fail.

### Release artifacts
- **macOS arm64 + x86_64 tarballs are signed (Developer ID Application: Rachit Pradhan, WWP9DLJ27P), hardened-runtime, and notarized via Apple's notary service.** Notary submission IDs `aa0dfb8f-47d1-4079-bff4-4907352cc116` (arm64) and `782b6fa4-03e5-4e50-8b95-2a95d75abc0c` (x86_64). Gatekeeper fetches the notarization ticket online on first run, so browser downloads no longer prompt as "unidentified developer".

### Coverage Planning
- **Top-100 formula and cask coverage completed** — generated and curated resolved records move formulae from 11/100 to 100/100 covered and casks from 18/100 to 100/100 covered. The latest local coverage run reports 5,125,336 / 5,125,336 formula installs and 1,609,375 / 1,609,375 cask installs covered in the top-100 30-day analytics sets.
- **Tap/manual gap closure** — the final top-100 formula gaps are covered by resolved records for `anomalyco/tap/opencode`, `hashicorp/tap/terraform`, `norwoodj/tap/helm-docs`, `steipete/tap/gogcli`, and `wix/brew/applesimutils`; the final cask gaps are covered by generated artifact support plus curated resolved tap records.

## [0.1.192] - 2026-04-21

### Fixed
- **Cask DMG installs failed with `error.MountFailed` / `error.ExtractFailed` after download** — the cask installer used Zig's static `std.Io.Threaded.global_single_threaded.io()` for `hdiutil`, `cp`, `unzip`, `tar`, checksum reads, and cask downloads. On Zig 0.16 that global IO is backed by a failing allocator, so `std.process.run` could fail before spawning `hdiutil` and surface as `error.MountFailed`. Cask install/remove now receive the initialized process IO from `main`, and cask downloads use the same IO-backed HTTP client. Verified with Raycast, Google Chrome, and Firefox casks. (#242)
- **Intel macOS release smoke coverage** — the v0.1.191 x86_64 release artifact could segfault at startup after hardened-runtime signing, and it was built with `minos 13.0` despite a macOS 12.7.6 report. The macOS release path now builds x86_64 as `x86_64-macos.12.0`, rejects newer x86 deployment targets, and runs the signed x86 usage path through Rosetta before packaging. (#243)

## [0.1.191] - 2026-04-20

### Added
- **macOS release notarization** — release tarballs for `darwin-arm64` and `darwin-x86_64` are now signed with a Developer ID Application certificate under the hardened runtime and notarized by Apple. Gatekeeper fetches the notarization ticket online on first run, so downloads via browser no longer prompt as "unidentified developer". Closes #118 for macOS consumers (Sigstore/cosign remains a separate option for cross-platform provenance). (#118, #228)
- **`nb where <pattern>`** — new diagnostic subcommand that aggregates three views for a given pattern: installed kegs/casks/debs that match, files in `$PREFIX/{bin,lib,opt}` that match, and Homebrew index hits. Replaces the common `nb list | grep X; ls $PREFIX/lib/ | grep X; nb search X` pipeline. (#228)
- **`scripts/notarize-macos.sh`** — local notarization helper that uses the `codedb-notary` keychain profile. Used for one-off releases and for reproducing CI behavior locally when CI secrets are unavailable. (#228)
- **`nb info <formula>` — rich output** — formula info now prints description, homepage, license, bottle/source URL + sha256, dependencies, build dependencies, and caveats (mirroring `nb info --cask`). Bottled formulae are tagged `(bottled)`; source-only formulae tag the URL as `(source)`. `Formula` struct gains `homepage` and `license` fields parsed from the Homebrew API. (#230, #231)

### Fixed
- **Python (and other framework-bundled formulae) crashed on `dlopen` with `Invalid Page` / `Code Signature Invalid`** — the Mach-O relocator only re-signed binaries it rewrote with `install_name_tool`, leaving every other Mach-O with whatever (often broken) signature the upstream bottle shipped. `install_name_tool` removes signatures unconditionally on invocation, and `*.framework` bundles carry a sealed-resource hash that invalidates on any nested file change. Additionally, the batch `codesign` call had a 4 KiB stdout capture limit that SIGPIPEd the subprocess mid-batch on packages with many Mach-O files (e.g. `python@3.14`'s 76 `.so` plugins), leaving most files unsigned. Now every Mach-O file in a keg is ad-hoc re-signed after relocation, and every `*.framework` bundle gets a final `codesign --deep` pass after `replaceKegPlaceholders` finishes all text-file rewrites. Fresh cold install of `python@3.14` went from **60/76 broken `.so`** + invalid framework + SIGKILL on `import sqlite3` to **0/76 broken** + valid framework + all imports succeed. (#239)
- **`nb outdated` and `nb upgrade` leaked heap memory every run** — `getOutdatedPackages` duped three per-item strings (`name`, `old_ver`, `new_ver`) without ever freeing them, and the chained `alloc.dupe … catch continue` construction could leak earlier allocations when a later dupe or the final `result.append` failed. `Outdated` struct gains a `deinit` method; both callers now free each item before freeing the list; partial-allocation failure paths cascade-free already-successful dupes. (#234, #236)
- **`nb info <alias>` leaked the parsed `Formula` on every invocation** — `runInfo` captured the `fetchFormula` result but never called `deinit`, so every field duped by `parseFormulaJson` (`bottle_url`, `bottle_sha256`, `dependencies`, `caveats`, …) leaked on exit. `defer f.deinit(alloc)` added immediately after the fetch; `nb info python` went from 22 DebugAllocator leaks to 0. New regression tests cover the alias parse + deinit round-trip under the leak-detecting `testing.allocator`. (#235, #237)

### Performance
- **`nb leaves` 10 s → under 1 s** on a typical developer install with ~100 packages. The command was issuing sequential `fetchFormula` calls per installed keg with no shared HTTP client, plus doing O(n³) membership scans via nested `for (kegs) |other|` loops. Now uses a bounded work-stealing thread pool (`@min(kegs.len, 8)` workers, each owning a persistent `std.http.Client`) for parallel metadata fetch, and a `StringHashMap(Keg)` for O(1) membership lookups. Output order preserved. (#232, #238)
- **Streaming JSON parse for search + alias lookup** — `nb search` and formula alias resolution use `std.json.Scanner` with `skipValue()` on ignored keys instead of materializing the full 29.5 MB `formula.json` / 14.2 MB `cask.json` into a `std.json.Value` tree. `nb search curl` drops from 190 ms to 106 ms (1.80×); `nb info python` drops from 168 ms to 100 ms (1.68×). No behavior change. (#229)
- **Dependency resolver reuses one HTTP client per worker thread** — the BFS parallel branch in `DepResolver` previously spawned one thread per frontier item, each creating a throwaway `std.http.Client`. Now runs a bounded work-stealing pool (`@min(batch_size, 8)` threads) where each worker keeps a persistent `std.http.Client` and pulls items via an atomic index. Cold `nb install graphviz` (15 deps): resolver phase drops from ~3123 ms to ~1766 ms (~43% faster). Improvement scales with frontier size. (#233, #240)

### Changed
- **Dependency resolver wording** — release copy now says `O(1) resolver queue` instead of implying whole-graph dependency resolution is constant time.

## [0.1.082] - 2026-04-01

### Fixed
- **macOS self-update downloads** — `nb update` now requests the actual macOS release asset names (`nb-<arch>-apple-darwin.tar.gz`) instead of the non-existent `...-darwin.tar.gz` variant. This fixes checksum-download failures on released macOS builds. (#99)

### Changed
- Release notes and landing-page version metadata were rolled forward for the self-update patch release.

## [0.1.081] - 2026-04-01

### Fixed
- **Installed-state drift** — `nb install <formula>` now reconciles already-present kegs back into `state.json`, including the fully-up-to-date path where nothing new is installed. This fixes cases where a package existed in `Cellar` but `nb list` / `nb remove` still treated it as missing. (#97)

## [0.1.080] - 2026-04-01

### Fixed
- **Tap cask installs from third-party repos** — `nb install --cask user/tap/cask` now resolves and parses casks directly from tap repositories. (#92)
- **Tap formulas stored at repo root** — third-party taps that place formula `.rb` files at the repository root now work in addition to `Formula/` layouts. (#94)
- **Linux ELF interpreter relocation** — placeholder interpreters like `@@HOMEBREW_PREFIX@@/lib/ld.so` now resolve to the real path before falling back to architecture-based system linker detection. (#89)
- **Homebrew formula checksum drift** — release formula checksums were corrected to match the live `v0.1.079` release assets. (#93)
- **macOS script package installs** — runtime dependencies from `uses_from_macos` are now resolved on macOS, fixing Python-backed installs like `awscli` in smoke tests.
- **Test runner coverage** — `zig build test` now completes and exercises the full root test set instead of silently missing API coverage.

### Changed
- Release branch now carries the current `codedb.snapshot` alongside the integrated issue-fix set.
- Smoke integration checks now print actionable diagnostics when a script-package install fails on CI.

## [0.1.076] - 2026-03-27

### Fixed
- **Python framework dylib crash** — Mach-O relocator now resolves symlinks in `Python.framework/`, fixing `_Py_Initialize symbol not found` for all Python-dependent packages (gyb, aws, pip3, etc.). (#65)
- **Third-party tap installs** — `nb install mongodb/brew/mongodb-community` now works: added `Hardware::CPU.intel?`/`else`/`end` parsing, filename version extraction (`-8.2.6.tgz`), and `prefix.install Dir["*"]` semantics for pre-built packages. (#68)
- **`--casks` silently ignored** — `--casks` (plural, Homebrew convention) now accepted as alias for `--cask`. Unknown flags error instead of being silently dropped. (#71)
- **`nb update` failed** — v0.1.075 release was missing build artifacts; now uploaded with SHA256 checksums. (#66)
- **Tap formula silent success** — `nb install user/tap/formula` now errors clearly when formula not found, instead of "Already installed (0 packages)". (#68)

### Added
- **`nb reinstall <pkg>`** — removes then reinstalls a package. (#73)
- **`NANOBREW_BOTTLE_DOMAIN`** / **`NANOBREW_API_DOMAIN`** env vars — override bottle and API mirrors for users behind proxies or in regions with limited GitHub access. Also supports `HOMEBREW_BOTTLE_DOMAIN` / `HOMEBREW_API_DOMAIN`. (#74)
- **Linux migrate path** — `nb migrate` now searches `/home/linuxbrew/.linuxbrew/` on Linux. (#72)
- **`:recommended` / `:optional` deps skipped** — tap formula parser no longer treats recommended dependencies as required.

## [0.1.075] - 2026-03-26

### Fixed
- **`nb install r` broken** — placeholder walker skipped symlinked scripts (e.g. `bin/r` → `bin/R`), leaving `@@HOMEBREW_CELLAR@@` unreplaced. Walker now resolves and processes symlink targets. (#62)
- **Cask install silent failure** — `nb install --cask firefox` reported success but left empty directories. Installer now validates the `.app` exists in the mounted DMG before copying and returns `error.ArtifactFailed` instead of silently continuing. (#60)
- **Placeholder early-exit bug** — probe check used fixed `512` instead of actual bytes read, risking skipped files on short reads.

## [0.1.067] - 2026-02-16

### Added
- **`nb nuke`** — completely uninstall nanobrew and all installed packages. Removes `/opt/nanobrew` and `~/.local/bin/nb`. Requires typing `yes` to confirm (or `--yes` to skip). Also available as `nb uninstall-self`.
- **Tap-aware `nb remove`** — `nb remove steipete/tap/sag` now works (resolves the tap ref to the short package name automatically).

## [0.1.065] - 2026-02-16

### Added
- **Third-party tap support** — `nb install user/tap/formula` now works. nanobrew is the only fast Homebrew client that supports third-party taps. Example: `nb install steipete/tap/sag` installs in ~2s.
- **Ruby formula parser** (`src/api/tap.zig`) — line-by-line parser for `.rb` formula files. Extracts version, url, sha256, dependencies, bottle blocks, and handles `#{version}` interpolation and `on_macos`/`on_linux` platform conditionals.
- **Tap formula fetching** — fetches formulas directly from `raw.githubusercontent.com/<user>/homebrew-<tap>/HEAD/Formula/<name>.rb`. Falls back to `Formula/<letter>/<name>.rb` for sharded repos.
- **Pre-built binary detection** — when a tap formula has no build system (common for pre-built binary taps), nanobrew scans the extracted tarball for executables and copies them to the keg `bin/` directory.
- **Native HTTP everywhere** — replaced all remaining curl subprocess calls with Zig's native `std.http.Client`. Zero external dependencies for network operations. Shared HTTP client in dependency resolver for TLS connection reuse.

### Changed
- Dependency resolver now shares a single HTTP client across all API fetches for TLS connection reuse, reducing resolve time for multi-dep packages.
- `fetchFormulaWithClient` routes tap refs (names with 2 slashes) to the Ruby formula pipeline automatically — no special flags needed.

## [0.1.06] - 2026-02-16

### Added
- **Linux support** — nanobrew now runs natively on Linux (x86_64 and aarch64). Same 1.2 MB static binary.
- **`nb install --deb <pkg>`** — Install packages from Ubuntu repositories. Native `.deb` extraction without `dpkg`, `ar`, or `zstd` binaries — only needs `tar`. 2.8x faster than `apt-get install` in Docker containers.
- **Platform abstraction layer** (`src/platform/`) — centralized path constants, comptime platform detection, COW copy abstraction (`clonefile` on macOS, `cp --reflink=auto` on Linux).
- **ELF relocator** (`src/elf/relocate.zig`) — detects ELF binaries, parses headers, uses `patchelf` for RPATH/interpreter fixups, replaces `@@HOMEBREW_PREFIX@@` placeholders in `.pc`/`.cmake`/`.la` config files.
- **Deb package index parser** (`src/deb/index.zig`) — native RFC 822-style parser for Ubuntu `Packages.gz` indices.
- **Deb dependency resolver** (`src/deb/resolver.zig`) — BFS + topological sort with support for alternatives and virtual packages.
- **Native ar + decompression** (`src/deb/extract.zig`) — parses ar archive headers, decompresses `data.tar` with Zig's native zstd and gzip decompressors.
- **Native HTTP for deb downloads** — `std.http.Client` with connection reuse across all package downloads. Streaming SHA256 verification in a single pass.
- **Content-addressable deb cache** — downloaded `.deb` files cached by SHA256 hash. Warm installs skip download entirely.
- **systemd service management** (`src/services/systemd.zig`) — discovers `.service` files in Cellar, wraps `systemctl start/stop/restart`.
- **Comptime bottle tags** for Linux — `x86_64_linux` and `aarch64_linux` bottle selection in `formula.zig`.
- **Cross-compilation targets** — `zig build linux` and `zig build linux-arm` in `build.zig`.
- **Deb parity test** (`tests/deb-parity.sh`) — Docker-based integration test verifying byte-identical extraction vs `dpkg-deb` across 5 test categories.
- **Linux CI** — `build-linux` job with deb parity test, cross-compile job for both architectures.
- **Deb benchmark workflow** — automated `nb --deb` vs `apt-get` benchmarks in CI, auto-updates README.

### Changed
- `install.sh` detects OS and uses `.bashrc` on Linux.
- Services dispatcher now routes to launchd (macOS) or systemd (Linux) at comptime.
- Cask commands show a clear error on Linux (casks are macOS-only).
- Mach-O relocator refactored to share placeholder logic with ELF relocator.
- `tar` extraction uses `--skip-old-files` for safe overlay in Docker containers.

### Fixed
- **zstd decompression for large packages** — buffer sized at `default_window_len + block_size_max` (8MB + 128KB). Previously failed on packages like libc6.
- **HTTP connection reuse failures** — retry with fresh client after ~20 sequential downloads.

## [0.1.052] - 2026-02-16

### Added
- **Update checker** — `nb` now checks for new versions once per day (via Cloudflare edge cache) and shows a colored banner when an update is available.
- **Version display** — `nb help` header shows the current version.
- **Cloudflare `/version` endpoint** — Worker returns latest release version with 5-min CF cache, so the Zig client never hits GitHub directly.
- **GitHub Actions benchmark workflow** — Weekly CI job benchmarks `nb install` vs `brew install` for tree, wget, ffmpeg and auto-updates the README table.

### Fixed
- Release workflow no longer generates duplicate `license` lines in Formula.

## [0.1.05] - 2026-02-16

### Added
- **`nb doctor`** — Health check that scans for broken symlinks, missing Cellar dirs, orphaned store entries, and permission issues. Alias: `nb dr`.
- **`nb cleanup`** — Removes expired API/token caches, temp files, and orphaned blobs/store entries. Supports `--dry-run` to preview and `--all` to include history-referenced entries.
- **`nb outdated`** — Lists packages with newer versions available. Shows `[pinned]` tag for pinned packages.
- **`nb pin <pkg>` / `nb unpin <pkg>`** — Pin a package to prevent `nb upgrade` from touching it.
- **`nb rollback <pkg>`** — Revert a package to its previous version using the install history. Alias: `nb rb`.
- **`nb bundle dump`** — Export all installed kegs and casks to a Brewfile-compatible `Nanobrew` file.
- **`nb bundle install [file]`** — Install everything listed in a bundle file. Defaults to `./Nanobrew`.
- **`nb deps [--tree] <formula>`** — Show dependencies. `--tree` renders an ASCII dependency tree with box-drawing characters.
- **`nb services [list|start|stop|restart] [name]`** — Discover and control launchctl services from installed packages. Scans Cellar for `homebrew.mxcl.*.plist` files.
- **`nb completions [zsh|bash|fish]`** — Print shell completion scripts to stdout.
- **Pinned packages** — `pinned` field added to database. Pinned packages are skipped by `nb upgrade` and tagged `[pinned]` in `nb list` and `nb outdated`.
- **Install history** — Database now tracks previous versions of each package. Used by `nb rollback` and protected by `nb cleanup`.

### Changed
- `nb list` now shows `[pinned]` tag for pinned packages.
- `nb upgrade` skips pinned packages (use `nb unpin` first).
- `nb cleanup` protects store entries referenced by install history.
- Extracted `getOutdatedPackages` helper used by both `nb upgrade` and `nb outdated`.
- Database schema extended with `pinned`, `installed_at`, and `history` fields (backward-compatible with older `state.json` files).

## [0.1.03] - 2026-02-16

### Added
- **Source builds** — Formulae without pre-built bottles are now compiled from source automatically. Supports cmake, autotools, meson, and make build systems. Source tarballs are SHA256-verified before building.
- **`nb search <query>`** — Search across all Homebrew formulae and casks. Case-insensitive substring matching on name and description. Results show version, `[installed]` status, and `(cask)` tag. Alias: `nb s`.
- **`nb upgrade`** — Upgrade outdated packages. Compares installed versions against the Homebrew API and reinstalls any that are behind. Works with both kegs and casks.
  - `nb upgrade` — upgrade all outdated packages
  - `nb upgrade <name>` — upgrade a specific package
  - `nb upgrade --cask` — upgrade all casks
  - `nb upgrade --cask <name>` — upgrade a specific cask
- **Post-install scripts** — Common Ruby post-install patterns (`system`, `mkdir_p`, `ln_sf`) are parsed from Homebrew formula source and executed after install.
- **Caveat display** — Formulae with caveats (e.g. postgresql, openssh) now display their instructions after installation with an `==> Caveats` header.

### Changed
- Formula parser now reads `urls.stable.url`, `urls.stable.checksum`, `build_dependencies`, `caveats`, and `post_install_defined` from the Homebrew API.
- Install pipeline gracefully falls back to source build when no arm64 bottle exists, instead of failing with `NoArm64Bottle`.
- Search results are cached for 1 hour to avoid repeated large API fetches.

## [0.1.02] - 2025-06-15

### Added
- **Cask support** — `nb install --cask <app>` installs macOS applications from .dmg, .zip, .pkg, and .tar.gz bundles. `nb remove --cask <app>` uninstalls them.
- Cask tracking in database (apps, binaries, version).
- `nb list` now shows installed casks alongside kegs.

## [0.1.01] - 2025-06-14

### Added
- `nb update` / `nb self-update` — Self-update nanobrew to the latest release.
- Error logging throughout the install pipeline.
- Unit tests for all pure functions.

## [0.1.00] - 2025-06-13

### Added
- Initial release.
- BFS parallel dependency resolution with topological sort.
- Parallel bottle download with streaming SHA256 verification.
- Content-addressable store with APFS clonefile materialization.
- Native Mach-O relocation (no otool subprocess).
- Batched codesign per keg.
- Symlink management for bin/ and opt/.
- JSON-based install state database.
- Commands: `init`, `install`, `remove`, `list`, `info`, `help`.
- Warm installs in under 4ms.

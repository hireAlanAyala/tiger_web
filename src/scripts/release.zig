// cp-discipline: cp from tigerbeetle@5d934474eac1c0e7bb975b9a3f23dff1b5166c55:
// src/scripts/release.zig. Phase 5a of docs/plans/release.md.
//
// Stage 1 (commit 44a7eab): verbatim cp.
// Stage 2 (this commit): adapt with named-justification trims +
// per-trim permission gate. Applied (two distinct substitutions —
// must stay distinct, do NOT merge into a single sed):
//   - Project name (paths, binary names, package names, dist subdirs):
//     TigerBeetle → TigerWeb (CamelCase),
//     tigerbeetle → tigerweb (lowercase, e.g. "zig-out/dist/tigerweb",
//     "tigerweb-x86_64-linux.zip", "tigerweb-node").
//   - GitHub org/repo (URL contexts ONLY: github.com/..., ghcr.io/...,
//     git@github.com:...): tigerbeetle/tigerbeetle → hireAlanAyala/tiger_web.
//     Never applied to filesystem paths or binary identifiers.
//   - Email/domain placeholder: tigerbeetle.com → tigerweb.dev.
//   - Drop dotnet/java/python build_/publish_ functions + dispatch
//     arms (Principled — no adapter package on multi-language-adapters.md
//     roadmap). Same Principled rationale drops their lines from the
//     GitHub release-notes block in publish() (only Node.js remains).
//   - Drop build_vortex_driver_target + dispatch (Principled — no Vortex
//     analog in TigerWeb).
//   - Drop publish_docs + dispatch (Principled — no separate docs repo;
//     docs live in docs/ of the main repo).
//   - Adapt Language enum to { go, node, rust, zig, docker } with go/rust
//     as disabled-noop matching TB's pattern for unactivated languages.
// Multi-language orchestration shape kept verbatim (recycled per
// docs/plans/release.md locked decision).

//! Orchestrates building and publishing a distribution of tigerweb --- a collection of (source
//! and binary) artifacts which constitutes a release and which we upload to various registries.
//!
//! Concretely, the artifacts are:
//!
//! - TigerWeb binary build for all supported architectures
//! - TigerWeb clients build for all supported languages
//!
//! This is implemented as a standalone zig script, rather as a step in build.zig, because this is
//! a "meta" build system --- we need to orchestrate `zig build`, `go build`, `npm publish` and
//! friends, and treat them as peers.
//!
//! Note on verbosity: to ease debugging, try to keep the output to O(1) lines per command. The idea
//! here is that, if something goes wrong, you can see _what_ goes wrong and easily copy-paste
//! specific commands to your local terminal, but, at the same time, you don't want to sift through
//! megabytes of info-level noise first.

const builtin = @import("builtin");
const std = @import("std");
const stdx = @import("stdx");
const log = std.log;
const assert = std.debug.assert;

const Shell = @import("../shell.zig");
const multiversion = @import("../framework/multiversion.zig");
const changelog = @import("./changelog.zig");

const MiB = stdx.MiB;

const multiversion_binary_size_max = multiversion.multiversion_binary_size_max;

// cp-discipline: dropped { dotnet, java, python } (Principled — no adapter
// package on multi-language-adapters.md roadmap). Ruby/PHP added later when
// implemented (Phase 6 of multi-language-adapters.md). go/rust kept with
// disabled-noop bodies matching TB's pattern for unactivated languages.
const Language = enum { go, node, rust, zig, docker };
const LanguageSet = std.enums.EnumSet(Language);
pub const CLIArgs = struct {
    sha: []const u8,
    language: ?Language = null,
    build: bool = false,
    publish: bool = false,
    // Set if there's no changelog entry for the current code. That is, if the top changelog
    // entry describes a past release, and not the release we are creating here.
    //
    // This flag is used to test the release process on the main branch.
    no_changelog: bool = false,
    // Allow targeting only production x86_64 Linux, to speed up when invoked via devhub.
    devhub: bool = false,
};

const VersionInfo = struct {
    // release_triple is a comptime parameter of the VSR used for the upgrade protocol.
    release_triple: []const u8,
    release_triple_client_min: []const u8,
    // tag is the symbolic name of the release used as a git tag and a version for client libraries.
    // Normally, the tag and the release_triple match, but it is possible to have different tags
    // with matching release_triples, for hot-fixes.
    tag: []const u8,
    // The git tag/GitHub release to download to include in a multiversion binary.
    tag_multiversion: []const u8,
    commit_sha: []const u8,
    commit_timestamp: stdx.InstantUnix,
};

pub fn main(shell: *Shell, gpa: std.mem.Allocator, cli_args: CLIArgs) !void {
    _ = gpa;

    const languages = if (cli_args.language) |language|
        LanguageSet.initOne(language)
    else
        LanguageSet.initFull();

    if (cli_args.devhub) {
        if (cli_args.language == null or cli_args.language.? != .zig) {
            @panic("--devhub is only supported with --languages=zig.");
        }
    }

    const changelog_text = try shell.project_root.readFileAlloc(
        shell.arena.allocator(),
        "CHANGELOG.md",
        1 * MiB,
    );
    var changelog_iteratator = changelog.ChangelogIterator.init(changelog_text);
    const release, const release_multiversion, const changelog_body = blk: {
        if (cli_args.no_changelog) {
            var last_release = changelog_iteratator.next_changelog().?;
            while (last_release.release == null) {
                last_release = changelog_iteratator.next_changelog().?;
            }

            break :blk .{
                multiversion.Release.from(.{
                    .major = last_release.release.?.triple().major,
                    .minor = last_release.release.?.triple().minor,
                    .patch = last_release.release.?.triple().patch + 1,
                }),
                last_release.release.?,
                "",
            };
        } else {
            const changelog_current = changelog_iteratator.next_changelog().?;
            if (changelog_current.release == null) {
                @panic("The last changelog entry must have a release version.");
            }
            const changelog_previous = while (changelog_iteratator.next_changelog()) |entry| {
                // The release number can be null if it was tagged as "unreleased".
                if (entry.release == null) continue;
                break entry;
            } else unreachable;
            break :blk .{
                changelog_current.release.?,
                changelog_previous.release.?,
                changelog_current.text_body,
            };
        }
    };
    assert(multiversion.Release.less_than({}, release_multiversion, release));

    // Ensure we're building a version newer than the first multiversion release. That was
    // bootstrapped with code to do a custom build of the release before that (see git history)
    // whereas now past binaries are downloaded and the multiversion parts extracted.
    const first_multiversion_release = "0.15.4";
    assert(release.value >
        (try multiversion.Release.parse(first_multiversion_release)).value);

    // The minimum client version allowed to connect. This has implications for backwards
    // compatibility and the upgrade path for replicas and clients. If there's no overlap
    // between a replica version and minimum client version - eg, replica 0.15.4 requires
    // client 0.15.4 - it means that upgrading requires coordination with clients, which
    // will be very inconvenient for operators.
    const release_triple_client_min = .{
        .major = 0,
        .minor = 16,
        .patch = 4,
    }; // NB: grep for 'TODO(client_release)' after changing!

    const version_info = VersionInfo{
        .release_triple = try shell.fmt(
            "{[major]}.{[minor]}.{[patch]}",
            release.triple(),
        ),
        .release_triple_client_min = try shell.fmt(
            "{[major]}.{[minor]}.{[patch]}",
            release_triple_client_min,
        ),
        .tag = try shell.fmt(
            "{[major]}.{[minor]}.{[patch]}",
            release.triple(),
        ),
        .tag_multiversion = try shell.fmt(
            "{[major]}.{[minor]}.{[patch]}",
            release_multiversion.triple(),
        ),
        .commit_sha = cli_args.sha,
        .commit_timestamp = try shell.git_commit_timestamp(cli_args.sha),
    };

    // Typically GitHub tag matches the release triple in the binary exactly. For exceptional
    // hot-fix releases, the tag can be different. To make a hot-fix release, set the tag manually
    // here and remove the assert.
    assert(std.mem.eql(u8, version_info.release_triple, version_info.tag));

    log.info("release={s} sha={s}", .{ version_info.release_triple, version_info.commit_sha });
    if (!std.mem.eql(u8, version_info.release_triple, version_info.tag)) {
        log.warn("tag != release, tag={s}", .{version_info.tag});
    }

    if (cli_args.build) {
        try build(shell, languages, version_info, cli_args.devhub);
    }

    if (cli_args.publish) {
        assert(!cli_args.no_changelog);
        assert(!cli_args.devhub);
        try publish(shell, languages, changelog_body, version_info);
    }
}

fn build(shell: *Shell, languages: LanguageSet, info: VersionInfo, devhub: bool) !void {
    var section = try shell.open_section("build all");
    defer section.close();

    try shell.project_root.deleteTree("zig-out/dist");
    var dist_dir = try shell.project_root.makeOpenPath("zig-out/dist", .{});
    defer dist_dir.close();

    log.info("building TigerWeb distribution into {s}", .{
        try dist_dir.realpathAlloc(shell.arena.allocator(), "."),
    });

    if (languages.contains(.zig)) {
        var dist_dir_tigerweb = try dist_dir.makeOpenPath("tigerweb", .{});
        defer dist_dir_tigerweb.close();

        if (devhub) {
            try build_tigerweb_target(shell, info, dist_dir_tigerweb, false, "x86_64-linux");
        } else {
            try build_tigerweb(shell, info, dist_dir_tigerweb);
        }
    }

    if (languages.contains(.go)) {
        // Currently disabled — adapter lands in Phase 6 of multi-language-adapters.md.
    }

    if (languages.contains(.node)) {
        var dist_dir_node = try dist_dir.makeOpenPath("node", .{});
        defer dist_dir_node.close();

        try build_node(shell, info, dist_dir_node);
    }

    if (languages.contains(.rust)) {
        // Currently disabled — adapter lands in Phase 5 of multi-language-adapters.md.
    }
}

fn build_tigerweb(shell: *Shell, info: VersionInfo, dist_dir: std.fs.Dir) !void {
    const targets = .{
        "x86_64-linux",
        "x86_64-windows",
        "aarch64-linux",
        "aarch64-macos", // Will build a universal binary.
    };

    inline for (.{ true, false }) |debug| {
        inline for (targets) |target| {
            try build_tigerweb_target(shell, info, dist_dir, debug, target);
        }
    }
}

fn build_tigerweb_target(
    shell: *Shell,
    info: VersionInfo,
    dist_dir: std.fs.Dir,
    comptime debug: bool,
    comptime target: []const u8,
) !void {
    var section = try shell.open_section(
        "build tigerweb - " ++ target ++ " debug=" ++ if (debug) "true" else "false",
    );
    defer section.close();

    // Build tigerweb binary for all OS/CPU combinations we support and copy the result to
    // `dist`.
    try shell.exec_zig(
        \\build
        \\    -Dtarget={target}
        \\    -Drelease={release}
        \\    -Dgit-commit={commit}
        \\    -Dconfig-release={release_triple}
        \\    -Dconfig-release-client-min={release_triple_client_min}
        \\    -Dmultiversion={tag_multiversion}
    , .{
        .target = target,
        .release = if (debug) "false" else "true",
        .commit = info.commit_sha,
        .release_triple = info.release_triple,
        .release_triple_client_min = info.release_triple_client_min,
        .tag_multiversion = info.tag_multiversion,
    });

    const windows = comptime std.mem.eql(u8, target, "x86_64-windows");
    const macos = comptime std.mem.eql(u8, target, "aarch64-macos");

    const exe_name = "tigerweb" ++ if (windows) ".exe" else "";
    const zip_name = "tigerweb-" ++
        (if (macos) "universal-macos" else target) ++
        (if (debug) "-debug" else "") ++
        ".zip";

    if ((std.mem.eql(u8, target, "x86_64-linux") and builtin.target.os.tag == .linux) or
        (macos and builtin.target.os.tag == .macos) or
        (windows and builtin.target.os.tag == .windows))
    {
        const output = try shell.exec_stdout("./{exe_name} version --verbose", .{
            .exe_name = exe_name,
        });
        assert(debug == (std.mem.indexOf(u8, output, "process.verify=true") != null));
        const build_mode = if (debug)
            "build.mode=builtin.OptimizeMode.Debug"
        else
            "build.mode=builtin.OptimizeMode.ReleaseSafe";
        assert(std.mem.indexOf(u8, output, build_mode) != null);
    }

    const zip_file = try dist_dir.createFile(zip_name, .{ .truncate = false, .exclusive = true });
    defer zip_file.close();

    try shell.zip_executable(
        zip_file,
        .{
            .executable_name = exe_name,
            .executable_mtime = info.commit_timestamp,
            .max_size = multiversion.multiversion_binary_size_max,
        },
    );
}

fn build_node(shell: *Shell, info: VersionInfo, dist_dir: std.fs.Dir) !void {
    var section = try shell.open_section("build node");
    defer section.close();

    try shell.pushd("./src/clients/node");
    defer shell.popd();

    const node_version = shell.exec_stdout("node --version", .{}) catch {
        return error.NoNode;
    };
    log.info("node version {s}", .{node_version});

    try shell.exec_zig(
        \\build clients:node -Drelease -Dconfig-release={release_triple}
        \\ -Dconfig-release-client-min={release_triple_client_min}
    , .{
        .release_triple = info.release_triple,
        .release_triple_client_min = info.release_triple_client_min,
    });

    try backup_create(shell.cwd, "package.json");
    defer backup_restore(shell.cwd, "package.json");

    try backup_create(shell.cwd, "package-lock.json");
    defer backup_restore(shell.cwd, "package-lock.json");

    try shell.exec(
        "npm version --no-git-tag-version {tag}",
        .{ .tag = info.tag },
    );
    try shell.exec("npm ci", .{});
    try shell.exec("npm pack --quiet", .{});

    try Shell.copy_path(
        shell.cwd,
        try shell.fmt("tigerweb-node-{s}.tgz", .{info.tag}),
        dist_dir,
        try shell.fmt("tigerweb-node-{s}.tgz", .{info.tag}),
    );
}

fn publish(
    shell: *Shell,
    languages: LanguageSet,
    changelog_body: []const u8,
    info: VersionInfo,
) !void {
    var section = try shell.open_section("publish all");
    defer section.close();

    { // Sanity check that the new release doesn't exist but the multiversion does.
        var tag_multiversion_exists = false;
        var tag_exists = false;
        const tags_exiting = try shell.exec_stdout(
            "gh release list --json tagName --jq {query}",
            .{ .query = ".[].tagName" },
        );
        var it = std.mem.splitScalar(u8, tags_exiting, '\n');
        while (it.next()) |tag_existing| {
            assert(std.mem.trim(u8, tag_existing, " \t\n\r").len == tag_existing.len);
            if (std.mem.eql(u8, tag_existing, info.release_triple)) {
                tag_exists = true;
            }
            if (std.mem.eql(u8, tag_existing, info.tag_multiversion)) {
                tag_multiversion_exists = true;
            }
        }
        assert(!tag_exists);
        assert(tag_multiversion_exists);
    }

    assert(try shell.dir_exists("zig-out/dist"));

    if (languages.contains(.zig)) {
        _ = try shell.env_get("GITHUB_TOKEN");
        const gh_version = shell.exec_stdout("gh --version", .{}) catch {
            return error.NoGh;
        };
        log.info("gh version {s}", .{gh_version});

        const release_included_min = blk: {
            shell.project_root.deleteFile("tigerweb") catch {};
            defer shell.project_root.deleteFile("tigerweb") catch {};

            try shell.unzip_executable(
                "zig-out/dist/tigerweb/tigerweb-x86_64-linux.zip",
                "tigerweb",
            );

            const past_binary_contents = try shell.cwd.readFileAllocOptions(
                shell.arena.allocator(),
                "tigerweb",
                multiversion_binary_size_max,
                null,
                8,
                null,
            );

            const parsed_offsets = try multiversion.parse_elf(past_binary_contents);
            const header_bytes =
                past_binary_contents[parsed_offsets.x86_64.?.header_offset..][0..@sizeOf(
                    multiversion.MultiversionHeader,
                )];

            const header = try multiversion.MultiversionHeader.init_from_bytes(header_bytes);
            const release_min = header.past.releases[0];
            const release_max = header.past.releases[header.past.count - 1];
            assert(release_min < release_max);

            break :blk multiversion.Release{ .value = release_min };
        };

        const notes = try shell.fmt(
            \\# {[tag]s}
            \\
            \\### Supported upgrade versions
            \\
            \\Oldest supported client version: {[release_triple_client_min]s}
            \\Oldest upgradable replica version: {[release_included_min]s}
            \\
            \\## Server
            \\
            \\* Binary: Download the zip for your OS and architecture from this page and unzip.
            \\* Docker: `docker pull ghcr.io/hireAlanAyala/tiger_web:{[tag]s}`
            \\* Docker (debug image): `docker pull ghcr.io/hireAlanAyala/tiger_web:{[tag]s}-debug`
            \\
            \\## Clients
            \\
            \\**NOTE**: Because of package manager caching, it may take a few
            \\minutes after the release for this version to appear in the package
            \\manager.
            \\
            \\You cannot run a newer client against an older cluster: clients are only compatible
            \\with replicas from their own release *or newer*, subject to the newer release's
            \\`Oldest supported client version`.
            \\
            \\* Node.js: `npm install --save-exact tigerweb-node@{[tag]s}`
            \\
            \\## Changelog
            \\
            \\{[changelog]s}
        , .{
            .tag = info.tag,
            .release_triple_client_min = info.release_triple_client_min,
            .release_included_min = release_included_min,
            .changelog = changelog_body,
        });

        try shell.exec(
            \\gh release create --draft
            \\  --target {sha}
            \\  --notes {notes}
            \\  {tag}
        , .{
            .sha = info.commit_sha,
            .notes = notes,
            .tag = info.tag,
        });

        // Here and elsewhere for publishing we explicitly spell out the files we are uploading
        // instead of using a for loop to double-check the logic in `build`.
        const artifacts: []const []const u8 = &.{
            "zig-out/dist/tigerweb/tigerweb-aarch64-linux-debug.zip",
            "zig-out/dist/tigerweb/tigerweb-aarch64-linux.zip",
            "zig-out/dist/tigerweb/tigerweb-universal-macos-debug.zip",
            "zig-out/dist/tigerweb/tigerweb-universal-macos.zip",
            "zig-out/dist/tigerweb/tigerweb-x86_64-linux-debug.zip",
            "zig-out/dist/tigerweb/tigerweb-x86_64-linux.zip",
            "zig-out/dist/tigerweb/tigerweb-x86_64-windows-debug.zip",
            "zig-out/dist/tigerweb/tigerweb-x86_64-windows.zip",
        };
        try shell.exec("gh release upload {tag} {artifacts}", .{
            .tag = info.tag,
            .artifacts = artifacts,
        });
    }

    if (languages.contains(.docker)) try publish_docker(shell, info);
    if (languages.contains(.node)) try publish_node(shell, info);

    if (languages.contains(.zig)) {
        try shell.exec(
            \\gh release edit --draft=false --latest=true
            \\  {tag}
        , .{ .tag = info.tag });

        // cp-discipline: dropped publish_docs call (Principled — TigerWeb has
        // no separate docs repo; docs live in docs/ of the main repo).
    }
}

fn publish_node(shell: *Shell, info: VersionInfo) !void {
    var section = try shell.open_section("publish node");
    defer section.close();

    assert(try shell.dir_exists("zig-out/dist/node"));

    try shell.exec("npm publish {package}", .{
        .package = try shell.fmt("zig-out/dist/node/tigerweb-node-{s}.tgz", .{
            info.tag,
        }),
    });
}

// Docker is not required and not recommended for running TigerWeb. A container is published
// just for convenience of consumers expecting one!
fn publish_docker(shell: *Shell, info: VersionInfo) !void {
    var section = try shell.open_section("publish docker");
    defer section.close();

    assert(try shell.dir_exists("zig-out/dist/tigerweb"));

    try shell.exec(
        \\docker login --username tigerweb --password {password} ghcr.io
    , .{
        .password = try shell.env_get("GITHUB_TOKEN"),
    });

    try shell.exec(
        \\docker buildx create --use
    , .{});

    for ([_]bool{ true, false }) |debug| {
        const triples = [_][]const u8{ "aarch64-linux", "x86_64-linux" };
        const docker_arches = [_][]const u8{ "arm64", "amd64" };
        for (triples, docker_arches) |triple, docker_arch| {
            // We need to unzip binaries from dist. For simplicity, don't bother with a temporary
            // directory.
            shell.project_root.deleteFile("tigerweb") catch {};

            const zip_path = try shell.fmt(
                "./zig-out/dist/tigerweb/tigerweb-{s}{s}.zip",
                .{ triple, if (debug) "-debug" else "" },
            );
            try shell.unzip_executable(zip_path, "tigerweb");

            try shell.project_root.rename(
                "tigerweb",
                try shell.fmt("tigerweb-{s}", .{docker_arch}),
            );
        }
        // Build docker container by copying pre-build executable inside.
        //
        // TigerWeb doesn't install its own signal handlers, and PID 1 doesn't have a default
        // SIGTERM signal handler. (See https://github.com/krallin/tini#why-tini). Using "tini" as
        // PID 1 ensures that signals work as expected, so e.g. "docker stop" will not hang.
        try shell.exec_options(
            .{
                .stdin_slice =
                \\FROM alpine:latest
                \\RUN apk add --no-cache tini
                \\ARG TARGETARCH
                \\COPY tigerweb-${TARGETARCH} /tigerweb
                \\ENTRYPOINT ["tini", "--", "/tigerweb"]
                ,
            },
            \\docker buildx build
            \\   --file - .
            \\   --platform linux/amd64,linux/arm64
            \\   --tag ghcr.io/hireAlanAyala/tiger_web:{tag}{debug}
            \\   {tag_latest}
            \\   --push
        ,
            .{
                .tag = info.tag,
                .debug = if (debug) "-debug" else "",
                .tag_latest = @as(
                    []const []const u8,
                    if (debug) &.{} else &.{ "--tag", "ghcr.io/hireAlanAyala/tiger_web:latest" },
                ),
            },
        );

        // Sadly, there isn't an easy way to locally build & test a multiplatform image without
        // pushing it out to the registry first. As docker testing isn't covered under not rocket
        // science rule, let's do a best effort after-the-fact testing here.
        const version_verbose = try shell.exec_stdout(
            \\docker run ghcr.io/hireAlanAyala/tiger_web:{tag}{debug} version --verbose
        , .{
            .tag = info.tag,
            .debug = if (debug) "-debug" else "",
        });
        const mode = if (debug) "Debug" else "ReleaseSafe";
        assert(std.mem.indexOf(u8, version_verbose, mode) != null);
        assert(std.mem.indexOf(u8, version_verbose, info.release_triple) != null);
    }
}

fn backup_create(dir: std.fs.Dir, comptime file: []const u8) !void {
    try Shell.copy_path(dir, file, dir, file ++ ".backup");
}

fn backup_restore(dir: std.fs.Dir, comptime file: []const u8) void {
    dir.deleteFile(file) catch {};
    Shell.copy_path(dir, file ++ ".backup", dir, file) catch {};
    dir.deleteFile(file ++ ".backup") catch {};
}

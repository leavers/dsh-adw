const std = @import("std");
const names = @import("src/shared/names.zig");

/// Reads the package version from the manifest for the About dialog.
fn manifestVersion(b: *std.Build) [:0]const u8 {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const manifest = std.zon.parse.fromSlice(struct {
        /// Package version reported by the About dialog.
        version: [:0]const u8,
    }, .{
        .gpa = b.allocator,
        .arena = b.allocator,
        .source = @embedFile("build.zig.zon"),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch {
        diagnostics.log("build.zig.zon");
        @panic("Cannot read build.zig.zon");
    };
    return manifest.version;
}

/// Adds the GObject binding modules used by the application.
fn addGObjectImports(module: *std.Build.Module, dependency: *std.Build.Dependency) void {
    inline for (.{ .{ "glib", "glib2" }, .{ "gobject", "gobject2" }, .{ "gio", "gio2" } }) |binding| {
        module.addImport(binding[0], dependency.module(binding[1]));
    }
    inline for (.{ .{ "gtk", "gtk4" }, .{ "adw", "adw1" }, .{ "gdk", "gdk4" }, .{ "pango", "pango1" }, .{ "cairo1", "cairo1" } }) |binding| {
        module.addImport(binding[0], dependency.module(binding[1]));
    }
}

/// Orders compiler inputs independently of filesystem enumeration order.
fn pathLessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

/// Collects relative paths, tracking additions and removals in each directory.
fn nativeSources(b: *std.Build) ![]const []const u8 {
    const io = b.graph.io;
    const ui = b.path("src/ui");
    b.dependOnDirectoryContents(ui);
    const dir = try b.root.openDir(io, "src/ui", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(b.allocator);
    defer walker.deinit();

    var paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            b.dependOnDirectoryContents(ui.path(b, entry.path));
        } else if (entry.kind == .file and
            (std.mem.endsWith(u8, entry.path, ".blp") or std.mem.endsWith(u8, entry.path, ".css")))
        {
            try paths.append(b.allocator, b.dupe(entry.path));
        }
    }
    std.mem.sort([]const u8, paths.items, {}, pathLessThan);
    return paths.items;
}

/// Compiles Blueprint sources and embeds the GResource tree as a module.
fn addNativeResources(b: *std.Build) std.Build.LazyPath {
    const ui = b.path("src/ui");
    const compile = b.addSystemCommand(&.{ "blueprint-compiler", "batch-compile" });
    const compiled = compile.addOutputDirectoryArg2("ui", .{});
    compile.addDirectoryArg2(ui, .{});

    const pack = b.addSystemCommand(&.{ "glib-compile-resources", "--target" });
    const resource = pack.addOutputFileArg2("dsh-adw.gresource", .{});
    for ([_]std.Build.LazyPath{ compiled, ui, b.path("data") }) |dir| {
        pack.addDirectoryArg2(dir, .{ .prefix = "--sourcedir=" });
    }
    pack.addFileArg2(ui.path(b, "dsh-adw.gresource.xml"), .{});
    const sources = nativeSources(b) catch |err| std.debug.panic("Cannot scan src/ui: {t}", .{err});
    for (sources) |path| {
        if (std.mem.endsWith(u8, path, ".blp")) {
            compile.addFileArg2(ui.path(b, path), .{});
            const output = b.fmt("{s}.ui", .{path[0 .. path.len - ".blp".len]});
            pack.addFileInput(compiled.path(b, output));
        } else {
            pack.addFileInput(ui.path(b, path));
        }
    }
    inline for (.{ names.app_id, names.tray_icon }) |icon_name| {
        pack.addFileInput(b.path(b.fmt("data/icons/hicolor/scalable/apps/{s}.svg", .{icon_name})));
    }

    const embedded = b.addWriteFiles();
    _ = embedded.addCopyFile(resource, "dsh-adw.gresource");
    return embedded.add("root.zig", "pub const data = @embedFile(\"dsh-adw.gresource\");");
}

/// Compiles the GSettings schema into the install prefix so `zig-out` runs
/// resolve it without a system-wide install, and returns its directory.
fn addSchema(b: *std.Build) std.Build.LazyPath {
    const files = b.addWriteFiles();
    const source = files.addCopyFile(b.path(b.fmt("data/{s}.gschema.xml", .{names.app_id})), b.fmt("{s}.gschema.xml", .{names.app_id}));
    const directory = source.dirname();
    const compile = b.addSystemCommand(&.{ "glib-compile-schemas", "--strict", "--targetdir" });
    const compiled = compile.addOutputDirectoryArg("schemas");
    compile.addDirectoryArg(directory);
    b.getInstallStep().dependOn(&b.addInstallDirectory(.{
        .source_dir = compiled,
        .install_dir = .{ .custom = "share/glib-2.0/schemas" },
        .install_subdir = "",
    }).step);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(
        source,
        .{ .custom = "share/glib-2.0/schemas" },
        b.fmt("{s}.gschema.xml", .{names.app_id}),
    ).step);
    return compiled;
}

/// Installs the native catalogs. Both are explicit: LANGUAGE=en:zh_CN otherwise
/// skips English and falls through to Chinese in gettext.
fn addTranslations(b: *std.Build) void {
    const update = b.addSystemCommand(&.{ "sh", "scripts/i18n.sh", "update" });
    b.step("update-translations", "Update native gettext catalogs").dependOn(&update.step);

    const catalogs = .{
        .{ "zh_CN", "po/native/zh_CN.po" },
        .{ "en", "po/native/en.po" },
    };
    inline for (catalogs) |catalog| {
        const msgfmt = b.addSystemCommand(&.{ "msgfmt", "--check", "-o" });
        const compiled = msgfmt.addOutputFileArg("dsh-adw.mo");
        msgfmt.addFileArg(b.path(catalog[1]));
        b.getInstallStep().dependOn(&b.addInstallFile(
            compiled,
            b.fmt("share/locale/{s}/LC_MESSAGES/{s}.mo", .{ catalog[0], names.gettext_domain }),
        ).step);
    }
}

/// Installs the icons, the desktop entry, and the metainfo file.
fn addDesktopFiles(b: *std.Build) void {
    inline for (.{ names.app_id, names.tray_icon }) |icon_name| {
        b.getInstallStep().dependOn(&b.addInstallFile(
            b.path(b.fmt("data/icons/hicolor/scalable/apps/{s}.svg", .{icon_name})),
            b.fmt("share/icons/hicolor/scalable/apps/{s}.svg", .{icon_name}),
        ).step);
    }
    b.getInstallStep().dependOn(&b.addInstallFile(
        b.path(b.fmt("data/{s}.desktop", .{names.app_id})),
        b.fmt("share/applications/{s}.desktop", .{names.app_id}),
    ).step);
    b.getInstallStep().dependOn(&b.addInstallFile(
        b.path(b.fmt("data/{s}.metainfo.xml", .{names.app_id})),
        b.fmt("share/metainfo/{s}.metainfo.xml", .{names.app_id}),
    ).step);
}

/// Builds the executable, resources, translations, and tests.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Set by the Flatpak manifest: the image ships the runtime and hides the host dsh.
    const flatpak = b.option(bool, "flatpak", "Build for the Flatpak image") orelse false;
    const build_options = b.addOptions();
    build_options.addOption([:0]const u8, "version", manifestVersion(b));
    build_options.addOption([:0]const u8, "dsh_baseline", dshBaseline(b));
    build_options.addOption([:0]const u8, "app_id", names.app_id);
    build_options.addOption(bool, "flatpak", flatpak);
    build_options.addOption(bool, "e2e", b.option(bool, "e2e", "Use only the local update registry fixture") orelse false);
    const resources_root = addNativeResources(b);
    const compiled_schemas = addSchema(b);
    const gobject = b.dependency("gobject", .{ .target = target, .optimize = optimize });
    const zio = b.dependency("zio", .{ .target = target, .optimize = optimize });

    const webkit = b.createModule(.{
        .root_source_file = b.path("src/host/webkit.zig"),
        .target = target,
        .optimize = optimize,
    });
    webkit.addImport("gdk", gobject.module("gdk4"));
    webkit.addImport("glib", gobject.module("glib2"));
    const soup = b.createModule(.{
        .root_source_file = b.path("src/host/soup.zig"),
        .target = target,
        .optimize = optimize,
    });
    soup.linkSystemLibrary("libsoup-3.0", .{});

    const app_deps = AppTestDeps{
        .target = target,
        .optimize = optimize,
        .gobject = gobject,
        .zio = zio,
        .webkit = webkit,
        .soup = soup,
        .resources_root = resources_root,
        .build_options = build_options,
        .compiled_schemas = compiled_schemas,
    };
    const module = createAppModule(b, app_deps, false);

    const exe = b.addExecutable(.{
        .name = "dsh-adw",
        .root_module = module,
        .use_llvm = true,
    });
    const install_exe = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_exe.step);

    addDesktopFiles(b);
    addTranslations(b);

    const run = b.addRunFile(.{ .relative = .{ .base = .install_bin, .sub_path = "dsh-adw" } });
    run.step.dependOn(b.getInstallStep());
    b.step("run", "Run dsh-adw").dependOn(&run.step);

    const test_step = b.step("test", "Run unit tests");
    const app_test_module = createAppModule(b, app_deps, true);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = app_test_module })).step);
    // Inherit XDG_DATA_HOME at execution time, even when Zig reuses a configured build graph.
    const install = b.addSystemCommand(&.{ "env", "DSH_TEST_INSTALL=1" });
    install.addArtifactArg(b.addTest(.{ .root_module = app_test_module, .filters = &.{"live install"} }));
    // This writes into the caller's XDG_DATA_HOME, outside the build cache.
    install.has_side_effects = true;
    install.stdio = .inherit;
    b.step("e2e-runtime", "Prepare the built-in runtime in XDG_DATA_HOME").dependOn(&install.step);
    const test_roots = [_][]const u8{ "src/connect/url.zig", "src/connect/cookie.zig", "src/connect/dsh_path.zig", "src/connect/user_dsh.zig", "src/connect/probe.zig", "src/shared/settings.zig", "src/web/menu.zig", "src/web/permission_store.zig", "src/web/zoom.zig", "src/share/qr.zig", "src/share/qrcode.zig", "src/share/token.zig", "src/share/http.zig", "src/share/framing.zig", "src/share/session.zig", "src/share/address.zig", "src/update/matrix.zig", "src/update/matrix_verify.zig" };
    for (test_roots) |root| {
        addUnitTest(b, test_step, root, .{
            .target = target,
            .optimize = optimize,
            .gobject = gobject,
            .zio = zio,
            .soup = soup,
            .build_options = build_options,
            .compiled_schemas = compiled_schemas,
        });
    }
}

/// Dependencies shared by the application executable and full-app unit test module.
const AppTestDeps = struct {
    /// Cross/native compilation target.
    target: std.Build.ResolvedTarget,
    /// Build optimization mode.
    optimize: std.builtin.OptimizeMode,
    /// Zig-GObject bindings dependency.
    gobject: *std.Build.Dependency,
    /// Async runtime module dependency.
    zio: *std.Build.Dependency,
    /// WebKitGTK ABI bridge module.
    webkit: *std.Build.Module,
    /// libsoup ABI bridge module.
    soup: *std.Build.Module,
    /// Embedded GResource Zig root.
    resources_root: std.Build.LazyPath,
    /// Shared compile-time build options.
    build_options: *std.Build.Step.Options,
    /// Directory containing compiled GSettings schemas.
    compiled_schemas: std.Build.LazyPath,
};

/// Creates the root application Zig module, optionally attaching `test_schemas`.
fn createAppModule(b: *std.Build, deps: AppTestDeps, with_test_schemas: bool) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    addGObjectImports(mod, deps.gobject);
    mod.addImport("zio", deps.zio.module("zio"));
    mod.addImport("webkit_abi", deps.webkit);
    mod.addImport("soup_abi", deps.soup);
    mod.addAnonymousImport("native_resources", .{ .root_source_file = deps.resources_root });
    mod.addOptions("build_options", deps.build_options);
    mod.linkSystemLibrary("webkitgtk-6.0", .{});
    mod.linkSystemLibrary("libsoup-3.0", .{});
    if (with_test_schemas) {
        const files = b.addWriteFiles();
        _ = files.addCopyFile(deps.compiled_schemas.path(b, "gschemas.compiled"), "gschemas.compiled");
        mod.addAnonymousImport("test_schemas", .{
            .root_source_file = files.add("root.zig", "pub const compiled = @embedFile(\"gschemas.compiled\");\n"),
        });
    }
    addMatrixSnapshot(b, mod);
    return mod;
}

/// Reads the built-in dsh version pinned in `src/connect/builtin_dsh.zig`.
fn dshBaseline(b: *std.Build) [:0]const u8 {
    const source = @embedFile("src/connect/builtin_dsh.zig");
    const needle = "const dsh_version = \"";
    const start = std.mem.indexOf(u8, source, needle) orelse @panic("missing dsh_version");
    const rest = source[start + needle.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse @panic("unterminated dsh_version");
    return b.graph.arena.dupeSentinel(u8, rest[0..end], 0) catch unreachable;
}

/// Attaches the signed compatibility matrix snapshot bundled at build time.
fn addMatrixSnapshot(b: *std.Build, mod: *std.Build.Module) void {
    const files = b.addWriteFiles();
    _ = files.addCopyFile(b.path("data/compact/matrix.json"), "matrix.json");
    mod.addAnonymousImport("matrix_snapshot", .{
        .root_source_file = files.add("matrix_snapshot.zig", "pub const json: []const u8 = @embedFile(\"matrix.json\");\n"),
    });
}

/// Dependencies shared across standalone Zig unit test binaries.
const TestDeps = struct {
    /// Cross/native compilation target.
    target: std.Build.ResolvedTarget,
    /// Build optimization mode.
    optimize: std.builtin.OptimizeMode,
    /// Zig-GObject bindings dependency.
    gobject: *std.Build.Dependency,
    /// Async runtime module dependency.
    zio: *std.Build.Dependency,
    /// libsoup ABI bridge module.
    soup: *std.Build.Module,
    /// Shared compile-time build options.
    build_options: *std.Build.Step.Options,
    /// Directory containing compiled GSettings schemas for tests.
    compiled_schemas: std.Build.LazyPath,
};

/// Registers one unit test binary and optional schema fixtures.
fn addUnitTest(b: *std.Build, test_step: *std.Build.Step, root: []const u8, deps: TestDeps) void {
    const test_module = b.createModule(.{
        .root_source_file = b.path(root),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    addGObjectImports(test_module, deps.gobject);
    test_module.addImport("zio", deps.zio.module("zio"));
    test_module.addImport("soup_abi", deps.soup);
    test_module.addOptions("build_options", deps.build_options);
    if (std.mem.endsWith(u8, root, "matrix.zig") or std.mem.endsWith(u8, root, "matrix_verify.zig")) {
        test_module.linkSystemLibrary("c", .{});
        addMatrixSnapshot(b, test_module);
    }
    const tests = b.addTest(.{ .root_module = test_module });
    if (std.mem.eql(u8, root, "src/web/permission_store.zig") or std.mem.eql(u8, root, "src/shared/settings.zig")) {
        const schema_files = b.addWriteFiles();
        _ = schema_files.addCopyFile(deps.compiled_schemas.path(b, "gschemas.compiled"), "gschemas.compiled");
        const schema_root = schema_files.add("root.zig", "pub const compiled = @embedFile(\"gschemas.compiled\");\n");
        test_module.addAnonymousImport("test_schemas", .{ .root_source_file = schema_root });
    }
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

const std = @import("std");
const names = @import("src/names.zig");

const blueprint_names = [_][]const u8{
    "window",
    "web-view",
    "theme-selector",
};

fn addGObjectImports(module: *std.Build.Module, dependency: *std.Build.Dependency) void {
    inline for (.{ .{ "glib", "glib2" }, .{ "gobject", "gobject2" }, .{ "gio", "gio2" } }) |binding| {
        module.addImport(binding[0], dependency.module(binding[1]));
    }
    inline for (.{ .{ "gtk", "gtk4" }, .{ "adw", "adw1" }, .{ "gdk", "gdk4" }, .{ "pango", "pango1" }, .{ "cairo1", "cairo1" } }) |binding| {
        module.addImport(binding[0], dependency.module(binding[1]));
    }
}

/// Compiles Blueprint sources and embeds the GResource tree as a module.
fn addNativeResources(b: *std.Build) std.Build.LazyPath {
    var compiled: [blueprint_names.len]std.Build.LazyPath = undefined;
    for (blueprint_names, 0..) |name, index| {
        const compile = b.addSystemCommand(&.{ "blueprint-compiler", "compile", "--output" });
        compiled[index] = compile.addOutputFileArg(b.fmt("{s}.ui", .{name}));
        compile.addFileArg(b.path(b.fmt("src/ui/{s}.blp", .{name})));
    }

    const manifest_header = std.fmt.comptimePrint(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<gresources>
        \\  <gresource prefix="{s}">
        \\
    , .{names.resource_base_path});
    const manifest_footer = std.fmt.comptimePrint(
        \\    <file>style.css</file>
        \\    <file>icons/hicolor/scalable/apps/{s}.svg</file>
        \\  </gresource>
        \\</gresources>
        \\
    , .{names.app_id});
    const manifest_text = comptime blk: {
        var text: []const u8 = manifest_header;
        for (blueprint_names) |name| text = text ++ "    <file>ui/" ++ name ++ ".ui</file>\n";
        break :blk text ++ manifest_footer;
    };

    const files = b.addWriteFiles();
    const manifest = files.add("dsh-adw.gresource.xml", manifest_text);
    for (blueprint_names, 0..) |name, index| {
        _ = files.addCopyFile(compiled[index], b.fmt("ui/{s}.ui", .{name}));
    }
    _ = files.addCopyFile(b.path("src/ui/style.css"), "style.css");
    _ = files.addCopyFile(
        b.path(b.fmt("data/icons/hicolor/scalable/apps/{s}.svg", .{names.app_id})),
        b.fmt("icons/hicolor/scalable/apps/{s}.svg", .{names.app_id}),
    );

    const compile = b.addSystemCommand(&.{ "glib-compile-resources", "--target" });
    const resource = compile.addOutputFileArg("dsh-adw.gresource");
    compile.addFileArg(manifest);
    compile.setCwd(files.getDirectory());

    const embedded = b.addWriteFiles();
    _ = embedded.addCopyFile(resource, "dsh-adw.gresource");
    return embedded.add("root.zig", "pub const data = @embedFile(\"dsh-adw.gresource\");");
}

/// Installs the Chinese catalog and a generated English catalog. The English
/// catalog is explicit: LANGUAGE=en:zh_CN otherwise skips English and falls
/// through to Chinese in gettext.
fn addTranslations(b: *std.Build) void {
    const update = b.addSystemCommand(&.{ "sh", "scripts/i18n.sh", "update" });
    b.step("update-translations", "Update native gettext catalogs").dependOn(&update.step);

    const msgfmt = b.addSystemCommand(&.{ "msgfmt", "--check", "-o" });
    const chinese = msgfmt.addOutputFileArg("dsh-adw.mo");
    msgfmt.addFileArg(b.path("po/native/zh_CN.po"));
    b.getInstallStep().dependOn(&b.addInstallFile(
        chinese,
        b.fmt("share/locale/zh_CN/LC_MESSAGES/{s}.mo", .{names.gettext_domain}),
    ).step);

    const msgen = b.addSystemCommand(&.{ "msgen", "-o" });
    const english_po = msgen.addOutputFileArg("en.po");
    msgen.addFileArg(b.path("po/native/dsh-adw.pot"));
    const english_msgfmt = b.addSystemCommand(&.{ "msgfmt", "-o" });
    const english = english_msgfmt.addOutputFileArg("dsh-adw.mo");
    english_msgfmt.addFileArg(english_po);
    b.getInstallStep().dependOn(&b.addInstallFile(
        english,
        b.fmt("share/locale/en/LC_MESSAGES/{s}.mo", .{names.gettext_domain}),
    ).step);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gobject = b.dependency("gobject", .{ .target = target, .optimize = optimize });

    const webkit = b.createModule(.{
        .root_source_file = b.path("src/host/webkit.zig"),
        .target = target,
        .optimize = optimize,
    });

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    addGObjectImports(module, gobject);
    module.addImport("webkit_abi", webkit);
    module.addAnonymousImport("native_resources", .{ .root_source_file = addNativeResources(b) });
    module.linkSystemLibrary("webkitgtk-6.0", .{});

    const exe = b.addExecutable(.{
        .name = "dsh-adw",
        .root_module = module,
        .use_llvm = true,
    });
    const install_exe = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_exe.step);

    const icon_path = b.fmt("share/icons/hicolor/scalable/apps/{s}.svg", .{names.app_id});
    b.getInstallStep().dependOn(&b.addInstallFile(
        b.path(b.fmt("data/icons/hicolor/scalable/apps/{s}.svg", .{names.app_id})),
        icon_path,
    ).step);
    b.getInstallStep().dependOn(&b.addInstallFile(
        b.path(b.fmt("data/{s}.desktop", .{names.app_id})),
        b.fmt("share/applications/{s}.desktop", .{names.app_id}),
    ).step);
    addTranslations(b);

    const run = b.addRunFile(.{ .relative = .{ .base = .install_bin, .sub_path = "dsh-adw" } });
    run.step.dependOn(b.getInstallStep());
    b.step("run", "Run dsh-adw").dependOn(&run.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/url.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run unit tests").dependOn(&run_tests.step);
}

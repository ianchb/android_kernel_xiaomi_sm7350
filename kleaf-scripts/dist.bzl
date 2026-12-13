# SPDX-License-Identifier: GPL-2.0-only

load("@rules_pkg//pkg:install.bzl", "pkg_install")
load("@rules_pkg//pkg:mappings.bzl", "pkg_attributes", "pkg_files", "strip_prefix")

def _select_output_impl(ctx):
    matches = [f for f in ctx.files.srcs if f.basename == ctx.attr.basename]
    if len(matches) != 1:
        fail("Expected one %s, found %d" % (ctx.attr.basename, len(matches)))
    return [DefaultInfo(files = depset(matches))]

select_output = rule(
    implementation = _select_output_impl,
    attrs = {
        "srcs": attr.label_list(allow_files = True),
        "basename": attr.string(mandatory = True),
    },
)

def _dist_files_impl(ctx):
    # Preserve the existing ordered override of duplicate dist basenames.
    files = {}
    for target in ctx.attr.srcs:
        for f in target.files.to_list():
            files[f.basename] = f
    return [DefaultInfo(files = depset(files.values()))]

_dist_files = rule(
    implementation = _dist_files_impl,
    attrs = {"srcs": attr.label_list(allow_files = True)},
)

def define_dist(name, data, destdir):
    _dist_files(name = name + "_selected", srcs = data)
    pkg_files(
        name = name + "_files",
        srcs = [":" + name + "_selected"],
        strip_prefix = strip_prefix.files_only(),
        attributes = pkg_attributes(mode = "0644"),
    )
    pkg_install(
        name = name,
        srcs = [":" + name + "_files"],
        destdir = destdir,
        visibility = ["//visibility:public"],
    )

# Keep unused platform targets compatible with the common pkg_install backend.
def copy_to_dist_dir(name, data, dist_dir, flat = True, log = None,
                     allow_duplicate_filenames = False, mode_overrides = None,
                     wipe_dist_dir = False, visibility = None):
    define_dist(name = name, data = data, destdir = dist_dir)

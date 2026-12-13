# SPDX-License-Identifier: GPL-2.0-only

load("//build/kernel/kleaf:kernel.bzl", "ddk_uapi_headers")

_TECHPACKS = {
    "audio": "audio-kernel/legacy",
    "camera": "camera-kernel",
    "display": "display-drivers",
    "ipa": "dataipa",
    "securemsm": "securemsm-kernel",
}

def define_techpack_uapi_headers(stem, kernel_build):
    """Export sanitized UAPI headers from the device driver repositories."""
    archives = []
    for name, path in _TECHPACKS.items():
        target = "{}_{}_uapi_headers".format(stem, name)
        ddk_uapi_headers(
            name = target,
            srcs = ["//vendor/xiaomi/sm7350-modules/qcom/opensource/{}:userspace_uapi_headers".format(path)],
            out = "{}-uapi-headers.tar.gz".format(name),
            kernel_build = kernel_build,
        )
        archives.append(":" + target)
    return archives

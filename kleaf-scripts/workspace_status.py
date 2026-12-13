# SPDX-License-Identifier: GPL-2.0-only
"""Expose the owning Git project's stamp at each linked DDK package path."""

import json
import os
from pathlib import Path
import subprocess


def expand_package_paths(values, packages):
    owners = sorted(
        ((Path(path).resolve(), value) for path, value in values.items()),
        key=lambda item: len(item[0].parts), reverse=True,
    )
    result = dict(values)
    for package in packages:
        resolved = package.resolve()
        for root, value in owners:
            if resolved.is_relative_to(root):
                result[package.as_posix()] = value
                break
    return result


def main():
    packages = {Path("soc-repo")}
    for parent in ("vendor/qcom/opensource", "vendor/nxp"):
        for directory, _, files in os.walk(parent):
            if "BUILD.bazel" in files or "BUILD" in files:
                packages.add(Path(directory))
    output = subprocess.check_output(
        ["build/kernel/kleaf/workspace_status.sh"], text=True,
    )
    for line in output.splitlines():
        key, separator, value = line.partition(" ")
        if key in ("STABLE_SCMVERSIONS", "STABLE_SOURCE_DATE_EPOCHS"):
            value = json.dumps(expand_package_paths(json.loads(value), packages))
        print(key + separator + value)


if __name__ == "__main__":
    main()

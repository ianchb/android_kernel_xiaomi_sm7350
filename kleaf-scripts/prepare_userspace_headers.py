#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Make exported driver headers usable by both Android userspace ABIs."""

import sys
from pathlib import Path


def main():
    include = Path(sys.argv[1]) / "usr/include"
    # The kernel is arm64, while Android also builds 32-bit ARM consumers.
    # Keep its arch headers for arm64 and use Bionic's target-specific headers
    # when this shared include directory is searched by the ARM compiler.
    for header in sorted((include / "asm").rglob("*.h")):
        relative = header.relative_to(include).as_posix()
        content = header.read_text()
        header.write_text(
            "#if defined(__aarch64__)\n"
            + content
            + "\n#else\n#include_next <"
            + relative
            + ">\n#endif\n"
        )

    # Bionic removes arch-specific byte-swap implementations and supplies
    # compiler builtins in its generic header. Keep that header pair together.
    (include / "linux/swab.h").write_text("#include_next <linux/swab.h>\n")

    # Older display clients include drm_fourcc.h for these definitions. Reuse
    # the driver's UAPI definitions instead of duplicating modifier values.
    fourcc = include / "drm/drm_fourcc.h"
    content = fourcc.read_text()
    marker = "#endif /* DRM_FOURCC_H */"
    if content.count(marker) != 1:
        raise ValueError("Unexpected drm_fourcc.h include guard")
    fourcc.write_text(content.replace(
        marker,
        "#include <display/drm/sde_drm.h>\n\n" + marker,
    ))


if __name__ == "__main__":
    main()

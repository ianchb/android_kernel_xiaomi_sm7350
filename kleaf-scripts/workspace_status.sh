#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -e
exec prebuilts/build-tools/path/linux-x86/python3 \
    soc-repo/kleaf-scripts/workspace_status.py

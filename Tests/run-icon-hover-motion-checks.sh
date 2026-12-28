#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
check_dir="$(mktemp -d)"
trap 'rm -rf "$check_dir"' EXIT
xcrun swiftc Sources/Agent/IconHoverMotion.swift Tests/IconHoverMotionSelfCheck.swift -o "$check_dir/hover"
"$check_dir/hover"

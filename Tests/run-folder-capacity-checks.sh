#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
CHECK_DIR="$(mktemp -d)"
trap 'rm -rf "$CHECK_DIR"' EXIT
xcrun swiftc Sources/Agent/FolderStore.swift Tests/FolderCapacitySelfCheck.swift \
    -o "$CHECK_DIR/FolderCapacitySelfCheck"
"$CHECK_DIR/FolderCapacitySelfCheck"

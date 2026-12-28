#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc Sources/Shared/Shared.swift Sources/Agent/{Dock,FolderStore,FolderDragRoute}.swift Tests/FolderDragRouteSelfCheck.swift -o "$test_dir/test"
"$test_dir/test"

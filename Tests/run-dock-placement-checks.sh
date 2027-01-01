#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
xcrun swiftc Sources/Shared/Shared.swift Sources/Agent/{Dock,FolderStore}.swift Tests/DockPlacementSelfCheck.swift -o "$dir/test"
"$dir/test"

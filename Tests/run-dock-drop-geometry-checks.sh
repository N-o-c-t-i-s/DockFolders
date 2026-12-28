#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
CHECK_DIR="$(mktemp -d)"
trap 'rm -rf "$CHECK_DIR"' EXIT
xcrun swiftc Sources/Agent/DockDropGeometry.swift Tests/DockDropGeometrySelfCheck.swift -o "$CHECK_DIR/drop"
"$CHECK_DIR/drop"

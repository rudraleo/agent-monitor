#!/bin/bash
# Puts all Swift code in the project's style, set in .swift-format. With --check, only says what differs.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
[ "${1:-}" = "--check" ] || xcrun swift-format format --in-place --parallel --recursive Sources Tests Package.swift
xcrun swift-format lint --strict --parallel --recursive Sources Tests Package.swift
echo "The code follows the project's style."

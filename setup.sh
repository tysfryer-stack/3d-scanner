#!/bin/sh
# Generates ProScan.xcodeproj and opens it in Xcode.
set -e
cd "$(dirname "$0")"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "Installing XcodeGen (one-time)…"
  if ! command -v brew >/dev/null 2>&1; then
    echo "Homebrew is needed: https://brew.sh" >&2
    exit 1
  fi
  brew install xcodegen
fi

xcodegen generate
open ProScan.xcodeproj

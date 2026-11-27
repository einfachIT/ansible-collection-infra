#!/bin/bash
set -euo pipefail

# ============================================================
# Build PIASA API static binary for Raspberry Pi 4 (ARM64)
# Host: x86_64  →  Target: aarch64 (Pi 4, 64-bit)
# Uses rustup + pre-downloaded musl cross-compiler
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DIST_DIR="$SCRIPT_DIR/dist"

# ---- Step 1: Ensure musl target is installed ----
if ! rustup target list | grep -q "aarch64-unknown-linux-musl (installed)"; then
    echo "Installing aarch64-unknown-linux-musl target..."
    rustup target add aarch64-unknown-linux-musl
fi

# ---- Step 2: Create dist directory ----
mkdir -p "$DIST_DIR"

# ---- Step 3: Build with cargo ----
echo "Building PIASA API (static ARM64 binary)..."
cd "$SCRIPT_DIR"

RUSTFLAGS="-C target-feature=+crt-static" \
    cargo build --release --target aarch64-unknown-linux-musl

# ---- Step 4: Copy binary to dist/ ----
cp target/aarch64-unknown-linux-musl/release/piasa-api "$DIST_DIR/piasa-api"

echo "✅ Binary built successfully: $DIST_DIR/piasa-api"
ls -lh "$DIST_DIR/piasa-api"

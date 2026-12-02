#!/bin/bash
# ============================================================================
# build_piasa_api.sh — Build PIASA API static binary for Raspberry Pi 4 (ARM64)
#
# Usage:
#   ./build_piasa_api.sh
#
# Ziel:
#   Erzeugt ein statisch gelinktes ARM64-Binary auf einem x86_64-NOTEBOOK.
#   Das Binary läuft auf einem Raspberry Pi 4 mit 64-bit ARM (aarch64).
#
# Was das Script automatisch macht:
#   ├─ 0. System-Abhängigkeiten prüfen (curl, file, sed)
#   ├─ 1. rustup prüfen / installieren (inkl. rustc & cargo)
#   ├─ 2. aarch64-unknown-linux-musl Target hinzufügen
#   ├─ 3. Bootlin musl-Cross-Compiler downloaden & entpacken
#   ├─ 4. .cargo/config.toml mit korrektem Linker pflegen/erstellen
#   └─ 5. Cargo-Build starten → Binary nach dist/piasa-api
#
# Ausgabe:
#   dist/piasa-api  ← ELF 64-bit ARM, statisch gelinkt
#
# Keine manuellen Schritte nötig — alles automatisch.
# ============================================================================
set -euo pipefail

# ---------------------------------------------------------------------------
# Konfiguration
# ---------------------------------------------------------------------------
BOOTLIN_BASE="https://toolchains.bootlin.com/downloads/releases/toolchains/aarch64/tarballs"
TOOLCHAIN_DIR="${TOOLCHAIN_DIR:-$HOME/.toolchains/aarch64--musl--stable}"
LINKER="${TOOLCHAIN_DIR}/bin/aarch64-buildroot-linux-musl-gcc"
TARGET="aarch64-unknown-linux-musl"

# ---------------------------------------------------------------------------
# Hilfsfunktionen
# ---------------------------------------------------------------------------
ok()    { echo -e "\e[32m✓ $*\e[0m"; }
info()  { echo -e "\e[34m→ $*\e[0m"; }
warn()  { echo -e "\e[33m⚠ $*\e[0m"; }
fail()  { echo -e "\e[31m✗ $*\e[0m"; exit 1; }

# ---------------------------------------------------------------------------
# Schritt 0/5 — System-Abhängigkeiten (inkl. gcc für Linker)
# ---------------------------------------------------------------------------
info "Schritt 0/5 — System-Abhängigkeiten prüfen ..."

for cmd in curl file sed; do
    if command -v "$cmd" &>/dev/null; then
        ok "$cmd gefunden"
    else
        fail "$cmd nicht gefunden — installiere es:"
        echo "    sudo apt update && sudo apt install -y $cmd"
        exit 1
    fi
done

# gcc/cc muss vorhanden sein — Bootlin-GCC braucht den Host-Linker
# pkg-config wird von Rust-Crates (openssl, ring, …) zur Build-Zeit benötigt
# build-essential bringt gcc, g++, make, pkg-config, libc-dev …
info "Build-Environment (gcc, make, pkg-config) prüfen …"

if command -v gcc &>/dev/null && command -v pkg-config &>/dev/null; then
    ok "gcc: $(gcc --version 2>&1 | head -1)"
    ok "pkg-config: $(pkg-config --version 2>&1 | head -1)"
else
    warn "gcc oder pkg-config fehlt — installiere build-essential …"

    if command -v apt-get &>/dev/null; then
        info "apt-get: build-essential pkg-config installiere …"
        sudo apt-get update -qq
        sudo apt-get install -y -qq build-essential pkg-config >/dev/null 2>&1
    elif command -v dnf &>/dev/null; then
        info "dnf: Development Tools + pkgconfig installiere …"
        sudo dnf groupinstall -y -q "Development Tools" >/dev/null 2>&1
        sudo dnf install -y -q pkgconfig >/dev/null 2>&1
    elif command -v zypper &>/dev/null; then
        info "zypper: gcc + make + pkg-config installiere …"
        sudo zypper install -y -n gcc make automake pkg-config >/dev/null 2>&1
    elif command -v yum &>/dev/null; then
        info "yum: gcc + make + pkgconfig installiere …"
        sudo yum groupinstall -y -q "Development Tools" >/dev/null 2>&1
        sudo yum install -y -q pkgconfig >/dev/null 2>&1
    else
        fail "Paketmanager nicht erkannt — manuell installieren."
    fi

    if command -v gcc &>/dev/null && command -v pkg-config &>/dev/null; then
        ok "gcc: $(gcc --version 2>&1 | head -1)"
        ok "pkg-config: $(pkg-config --version 2>&1 | head -1)"
    else
        fail "Build-Environment konnte nicht installiert werden."
    fi
fi

# ---------------------------------------------------------------------------
# Schritt 1/5 — rustup (Rust-Installer + rustc + cargo)
# ---------------------------------------------------------------------------
info "Schritt 1/5 — Rust-Toolchain prüfen / installieren ..."

if command -v rustup &>/dev/null; then
    ok "rustup vorhanden: $(rustup --version 2>&1 | head -1)"
else
    warn "rustup nicht gefunden — installiere ..."

    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs -o /tmp/rustup-init.sh
    sh /tmp/rustup-init.sh -y --no-modify-path 2>&1 | tail -3
    rm -f /tmp/rustup-init.sh

    if [ -f "$HOME/.cargo/env" ]; then
        source "$HOME/.cargo/env"
    fi

    if command -v rustup &>/dev/null; then
        ok "rustup installiert: $(rustup --version 2>&1 | head -1)"
    else
        fail "rustup nicht im PATH. source \$HOME/.cargo/env ausführen."
    fi
fi

# rustc & cargo sicherstellen
if [ -f "$HOME/.cargo/env" ]; then
    source "$HOME/.cargo/env"
fi

for cmd in rustc cargo; do
    if ! command -v "$cmd" &>/dev/null; then
        fail "$cmd nicht gefunden. source \$HOME/.cargo/env ausführen."
    fi
    ok "$cmd: $($cmd --version 2>&1 | head -1)"
done

# ---------------------------------------------------------------------------
# Schritt 2/5 — Rust Target
# ---------------------------------------------------------------------------
info "Schritt 2/5 — Rust Target ($TARGET) prüfen ..."

if rustup target list 2>/dev/null | grep -q "$TARGET (installed)"; then
    ok "Target bereits installiert"
else
    info "Installiere Target $TARGET ..."
    rustup target add "$TARGET" 2>&1 | tail -2
    ok "Target $TARGET installiert"
fi

# ---------------------------------------------------------------------------
# Schritt 3/5 — Bootlin Cross-Compiler herunterladen & entpacken
# ---------------------------------------------------------------------------
info "Schritt 3/5 — Bootlin Cross-Compiler prüfen ..."

if [ -x "$LINKER" ]; then
    ok "Compiler gefunden: $LINKER"
else
    info "Compiler nicht gefunden — lade aktuellen Stable herunter ..."

    # Bootlin-Compiler automatisch downloaden (neueste stable Version)
    BOOTLIN_FILE="aarch64--musl--stable-2026.08-1.tar.xz"
    BOOTLIN_URL_FULL="$BOOTLIN_BASE/$BOOTLIN_FILE"

    TOOLCHAIN_NAME=$(echo "$BOOTLIN_FILE" | sed 's/\.tar\.xz$//')
    TOOLCHAIN_DIR="$HOME/.toolchains/$TOOLCHAIN_NAME"
    LINKER="$TOOLCHAIN_DIR/bin/aarch64-buildroot-linux-musl-gcc"

    info "Downloade $BOOTLIN_FILE ..."
    mkdir -p "$HOME/.toolchains"
    curl -L -o "/tmp/$BOOTLIN_FILE" "$BOOTLIN_URL_FULL"

    info "Entpacke ..."
    tar -xf "/tmp/$BOOTLIN_FILE" -C "$HOME/.toolchains"
    rm -f "/tmp/$BOOTLIN_FILE"

    ok "Compiler installiert: $TOOLCHAIN_DIR"
fi

# ---------------------------------------------------------------------------
# Schritt 4/5 — .cargo/config.toml
# ---------------------------------------------------------------------------
info "Schritt 4/5 — .cargo/config.toml ..."

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/.cargo/config.toml"

if [ -f "$CONFIG_FILE" ]; then
    if grep -q "$LINKER" "$CONFIG_FILE"; then
        ok "config.toml korrekt"
    else
        info "Linker-Pfad aktualisiere ..."
        sed -i "s|linker = \".*\"|linker = \"$LINKER\"|" "$CONFIG_FILE"
        ok "config.toml aktualisiert"
    fi
else
    info "Erstelle .cargo/config.toml ..."
    mkdir -p "$SCRIPT_DIR/.cargo"
    cat > "$CONFIG_FILE" <<EOF
[target.$TARGET]
rustflags = ["-C", "target-feature=+crt-static"]
linker = "$LINKER"
EOF
    ok "config.toml erstellt"
fi

# ---------------------------------------------------------------------------
# Schritt 5/5 — Build
# ---------------------------------------------------------------------------
info "Schritt 5/5 — Binary bauen ..."
echo ""

DIST_DIR="$SCRIPT_DIR/../dist"
mkdir -p "$DIST_DIR"

cd "$SCRIPT_DIR"
cargo build --release --target "$TARGET" --locked

cp "target/$TARGET/release/piasa-api" "$DIST_DIR/piasa-api"

# ---------------------------------------------------------------------------
# Ergebnis
# ---------------------------------------------------------------------------
echo ""
echo "═══════════════════════════════════════════════════════"
echo " BUILD ERFOLGREICH ✓"
echo "═══════════════════════════════════════════════════════"
echo ""
echo "  Datei:  $DIST_DIR/piasa-api"
file "$DIST_DIR/piasa-api"
echo "  Größe:  $(du -h "$DIST_DIR/piasa-api" | cut -f1)"
echo ""

if file "$DIST_DIR/piasa-api" | grep -q "ARM" && file "$DIST_DIR/piasa-api" | grep -q "statically linked"; then
    ok "ARM + statisch ✓"
fi

echo ""
echo " Deploy:"
echo "   cd $SCRIPT_DIR/../.."
echo "   ansible-playbook playbooks/configure_server.yml -i <inventory> --ask-become-pass"
echo ""

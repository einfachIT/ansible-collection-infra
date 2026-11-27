#!/bin/bash
# ============================================================================
# build_piasa_api.sh — Build PIASA API static binary for Raspberry Pi 4 (ARM64)
#
# Usage:
#   ./build_piasa_api.sh                      # Uses default bootlin toolchain path
#   TOOLCHAIN_DIR=/opt/toolchains ./build_piasa_api.sh
#
# Ziel:
#   Erzeugt ein statisch gelinktes ARM64-Binary auf einem x86_64-NOTEBOOK
#   (Ubuntu, Debian, Fedora, openSUSE …). Das Binary läuft auf einem
#   Raspberry Pi 4 mit 64-bit ARM (aarch64).
#
# Was das Script automatisch macht:
#   ├─ 0. System-Abhängigkeiten prüfen (curl, file, sed)
#   ├─ 1. rustup prüfen / installieren (inkl. rustc & cargo)
#   ├─ 2. aarch64-unknown-linux-musl Target hinzufügen
#   ├─ 3. Bootlin musl-Cross-Compiler finden (auto-search in /tmp, /opt, …)
#   ├─ 4. .cargo/config.toml mit korrektem Linker pflegen/erstellen
#   └─ 5. Cargo-Build starten → Binary nach dist/piasa-api
#
# Ausgabe:
#   dist/piasa-api  ← ELF 64-bit ARM, statisch gelinkt
#
# Verwendung im Deploy:
#   Das Binary wird vom Ansible-Playbook
#   playbooks/configure_server.yml gelesen und nach /usr/local/bin/ auf den
#   Pi kopiert. dist/ liegt RELATIV zum Playbook-Root, also:
#     ansible-collection-infra/dist/piasa-api
#
# Abhängigkeiten (müssen NICHT vorher installiert werden — Script macht es):
#   - curl          (für rustup-Download)
#   - rustup / rustc / cargo   (Rust-Toolchain)
#
# Abhängigkeiten (MÜISSEN vorher vorhanden sein):
#   - Bootlin Cross-Compiler (aarch64--musl--stable-2024.02-1)
#     → https://toolchains.bootlin.com/downloads/releases/toolchains/aarch64/arm64/
#     → tar.xz-Datei entpacken, z. B. nach /tmp/ oder /opt/toolchains/
# ============================================================================
set -euo pipefail

# ---------------------------------------------------------------------------
# Konfiguration — override via Umgebungsvariablen
# ---------------------------------------------------------------------------
TOOLCHAIN_DIR="${TOOLCHAIN_DIR:-/tmp/aarch64--musl--stable-2024.02-1/bin}"
LINKER="${TOOLCHAIN_DIR}/aarch64-buildroot-linux-musl-gcc"
TARGET="aarch64-unknown-linux-musl"

# ---------------------------------------------------------------------------
# Hilfsfunktionen (bunte Konsole-Ausgabe)
# ---------------------------------------------------------------------------
ok()    { echo -e "\e[32m✓ $*\e[0m"; }
info()  { echo -e "\e[34m→ $*\e[0m"; }
warn()  { echo -e "\e[33m⚠ $*\e[0m"; }
fail()  { echo -e "\e[31m✗ $*\e[0m"; exit 1; }

# ---------------------------------------------------------------------------
# Schritt 0/5 — System-Abhängigkeiten (curl, file, sed)
# ---------------------------------------------------------------------------
info "Schritt 0/5 — System-Abhängigkeiten prüfen ..."

for cmd in curl file sed; do
    if command -v "$cmd" &>/dev/null; then
        ok "$cmd gefunden"
    else
        fail "$cmd nicht gefunden — installiere es:"
        echo ""
        echo "  Ubuntu / Debian:"
        echo "    sudo apt update && sudo apt install -y $cmd"
        echo ""
        echo "  Fedora:"
        echo "    sudo dnf install -y $cmd"
        echo ""
        echo "  openSUSE:"
        echo "    sudo zypper install -y $cmd"
        exit 1
    fi
done

# ---------------------------------------------------------------------------
# Schritt 1/5 — rustup (Rust-Installer + rustc + cargo)
# ---------------------------------------------------------------------------
info "Schritt 1/5 — Rust-Toolchain prüfen / installieren ..."

if command -v rustup &>/dev/null; then
    ok "rustup vorhanden: $(rustup --version 2>&1 | head -1)"
else
    warn "rustup nicht gefunden — installiere ..."

    info "Lade rustup-init herunter ..."
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs -o /tmp/rustup-init.sh

    info "Starte rustup-Installer (non-interactive) ..."
    sh /tmp/rustup-init.sh -y --no-modify-path 2>&1 | tail -3
    rm -f /tmp/rustup-init.sh

    # Umgebungsvariable für diese Shell laden
    if [ -f "$HOME/.cargo/env" ]; then
        source "$HOME/.cargo/env"
    fi

    if command -v rustup &>/dev/null; then
        ok "rustup installiert: $(rustup --version 2>&1 | head -1)"
    else
        fail "rustup wurde installiert, ist aber nicht im PATH."
        echo "    Manuelld: source \$HOME/.cargo/env"
    fi
fi

# rustc & cargo sicherstellen
if [ -f "$HOME/.cargo/env" ]; then
    source "$HOME/.cargo/env"
fi

for cmd in rustc cargo; do
    if ! command -v "$cmd" &>/dev/null; then
        fail "$cmd nicht gefunden."
        echo "    Prüfe: echo \$PATH | tr ':' '\\n' | grep cargo"
    fi
    ok "$cmd: $($cmd --version 2>&1 | head -1)"
done

# ---------------------------------------------------------------------------
# Schritt 2/5 — Rust Target (aarch64-unknown-linux-musl)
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
# Schritt 3/5 — Bootlin musl Cross-Compiler
# ---------------------------------------------------------------------------
info "Schritt 3/5 — Bootlin Cross-Compiler (musl) prüfen ..."

if [ -x "$LINKER" ]; then
    ok "Linker gefunden: $LINKER"
else
    # Auto-Suche in häufigen Verzeichnissen
    info "Standard-Pfad nicht gefunden — suche in üblichen Verzeichnissen ..."
    for search_dir in /tmp /opt /usr/local/toolchains "$HOME/toolchains"; do
        if [ -d "$search_dir" ]; then
            for dir in "$search_dir"/aarch64*-musl*/bin; do
                if [ -f "$dir/aarch64-buildroot-linux-musl-gcc" ]; then
                    LINKER="$dir/aarch64-buildroot-linux-musl-gcc"
                    TOOLCHAIN_DIR="$(dirname "$dir")"
                    warn "Linker gefunden in: $LINKER"
                    warn "Setze TOOLCHAIN_DIR=$TOOLCHAIN_DIR"
                    break 2
                fi
            done
        fi
    done

    if [ -x "$LINKER" ]; then
        ok "Linker gefunden: $LINKER"
    else
        warn "Linker nicht gefunden unter: $LINKER"
        echo ""
        echo "────────────────────────────────────────────────────"
        echo " Der Build braucht den Bootlin musl Cross-Compiler."
        echo "────────────────────────────────────────────────────"
        echo ""
        echo " Download:"
        echo "   https://toolchains.bootlin.com/downloads/releases/toolchains/aarch64/arm64/"
        echo ""
        echo " Nächste verfügbare Version:"
        echo "   aarch64--musl--stable-2024.02-1.tar.xz"
        echo ""
        echo " Entpacken:"
        echo "   mkdir -p /tmp/aarch64--musl--stable-2024.02-1/bin"
        echo "   tar -xf aarch64--musl--stable-2024.02-1.tar.xz -C /tmp/"
        echo ""
        echo " Oder alternativer Pfad via Umgebungsvariable:"
        echo "   TOOLCHAIN_DIR=/pfad/zu/bin ./build_piasa_api.sh"
        echo ""
        echo "────────────────────────────────────────────────────"
        exit 1
    fi
fi

# ---------------------------------------------------------------------------
# Schritt 4/5 — .cargo/config.toml
# ---------------------------------------------------------------------------
info "Schritt 4/5 — .cargo/config.toml prüfen / erstellen ..."

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/.cargo/config.toml"

if [ -f "$CONFIG_FILE" ]; then
    if grep -q "$LINKER" "$CONFIG_FILE"; then
        ok "Linker-Pfad in config.toml korrekt"
    else
        warn "Linker-Pfad in config.toml veraltet — aktualisiere ..."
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
# Schritt 5/5 — Cargo Build
# ---------------------------------------------------------------------------
info "Schritt 5/5 — Binary bauen (release, ARM64, statisch) ..."
echo ""

DIST_DIR="$SCRIPT_DIR/../dist"
mkdir -p "$DIST_DIR"

cd "$SCRIPT_DIR"
cargo build --release --target "$TARGET" --locked

# ---------------------------------------------------------------------------
# Binary kopieren & verifizieren
# ---------------------------------------------------------------------------
info "Binary nach dist/piasa-api kopiert ..."
cp "target/$TARGET/release/piasa-api" "$DIST_DIR/piasa-api"

echo ""
echo "═══════════════════════════════════════════════════════"
echo " BUILD ERFOLGREICH ✓"
echo "═══════════════════════════════════════════════════════"
echo ""
echo "  Datei:     $DIST_DIR/piasa-api"
file "$DIST_DIR/piasa-api"
echo "  Größe:     $(du -h "$DIST_DIR/piasa-api" | cut -f1)"
echo ""

# Sanity-Checks
if ! file "$DIST_DIR/piasa-api" | grep -q "ARM"; then
    warn "⚠ ACHTUNG: Binary ist NICHT ARM — Linker falsch?"
fi
if ! file "$DIST_DIR/piasa-api" | grep -q "statically linked"; then
    warn "⚠ ACHTUNG: Binary ist NICHT statisch gelinkt — RUSTFLAGS prüfen?"
fi
if file "$DIST_DIR/piasa-api" | grep -q "ARM" && file "$DIST_DIR/piasa-api" | grep -q "statically linked"; then
    ok "Alle Checks bestanden: ARM + statisch ✓"
fi

echo ""
echo "─────────────────────────────────────────────────────"
echo " NÄCHSTER SCHRITT: Deploy mit Ansible"
echo "─────────────────────────────────────────────────────"
echo ""
echo " Das Playbook erwartet das Binary unter:"
echo "   dist/piasa-api  (relativ zum Playbook-Root)"
echo ""
echo "   cd $SCRIPT_DIR/../.."
echo "   ansible-playbook playbooks/configure_server.yml \\"
echo "       -i <inventory> --ask-become-pass"
echo ""
echo " Das Role kopiert dist/piasa-api → /usr/local/bin/piasa-api"
echo " und installiert den systemd-Service."
echo ""

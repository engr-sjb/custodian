#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
ODIN_CORE="$ROOT/odin_core"
DAEMON_DIR="$ROOT/macos_daemon"
LIB_OUT="$ODIN_CORE/odin_core.a"

echo "==> Building Odin core static library..."
odin build "$ODIN_CORE" \
    -build-mode:static \
    -out:"$LIB_OUT" \
    -target:darwin_arm64 \
    -o:speed \
    -define:ODIN_OS=Darwin

echo "==> Building macOS daemon..."
odin build "$DAEMON_DIR" \
    -out:"$ROOT/obsidian_vault_daemon" \
    -target:darwin_arm64 \
    -o:speed \
    -extra-linker-flags:"-framework CoreServices -framework CoreFoundation"

echo "==> Odin artifacts ready."
echo "    Static lib : $LIB_OUT"
echo "    Daemon     : $ROOT/obsidian_vault_daemon"
echo ""
echo "==> Next: open ios_macos_app in Xcode, add odin_core.a to 'Link Binary With Libraries',"
echo "    set VaultBridge.h as the Objective-C bridging header, and build."
echo ""
echo "==> To install daemon:"
echo "    sudo cp obsidian_vault_daemon /usr/local/bin/"
echo "    cp macos_daemon/com.obsidianvault.daemon.plist ~/Library/LaunchAgents/"
echo "    launchctl load ~/Library/LaunchAgents/com.obsidianvault.daemon.plist"

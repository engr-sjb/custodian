# Obsidian Vault Encryptor

Automatically encrypts Obsidian notes locally, stores keys locally (password-locked),
and syncs encrypted files to iCloud Drive, Google Drive, and Dropbox simultaneously.

## Architecture

```
odin_core/          — Odin static library (.a)
  crypto.odin       — AES-256-GCM per-file encrypt/decrypt
  keys.odin         — Per-file keys, PBKDF2 password lock, export/import
  vault.odin        — Vault scanning, conflict resolution
  sync.odin         — Encrypt→upload / download→decrypt orchestration
  ffi.odin          — C-compatible exports for Swift

ios_macos_app/      — SwiftUI app (iOS + macOS)
  VaultBridge.h     — Bridging header for Odin FFI
  KeychainStore/    — VaultStore.swift: wraps Odin handle + Keychain
  CloudProviders/   — iCloud, Google Drive, Dropbox (OAuth scaffolded)
  Background/       — BGAppRefreshTask + NSFilePresenter (iOS)
                      SyncEngine.swift: orchestrates all sync
  Views/            — Unlock, note list, note viewer, key export, settings

macos_daemon/       — Standalone macOS daemon
  daemon.odin       — FSEvents watcher → encrypt → stage for upload
  com.obsidianvault.daemon.plist — launchd agent plist
```

## Build

```bash
# 1. Build Odin static lib + macOS daemon
./build.sh

# 2. Open ios_macos_app/ in Xcode
#    - Add odin_core/odin_core.a to "Link Binary With Libraries"
#    - Set VaultBridge.h as Objective-C Bridging Header
#    - Add BGAppRefreshTask identifiers to Info.plist:
#        com.obsidianvault.sync
#        com.obsidianvault.processing
#    - Add iCloud entitlement + iCloud container: iCloud.com.obsidianvault
#    - Build & run

# 3. Install macOS daemon
sudo cp obsidian_vault_daemon /usr/local/bin/
cp macos_daemon/com.obsidianvault.daemon.plist ~/Library/LaunchAgents/
# Edit plist: replace <USERNAME> with your username
launchctl load ~/Library/LaunchAgents/com.obsidianvault.daemon.plist
```

## OAuth Credentials

Replace placeholders in `CloudProviders/CloudProviders.swift` before shipping:

| Provider     | File constant       | Where to get it                                      |
|--------------|---------------------|------------------------------------------------------|
| Google Drive | `<GOOGLE_CLIENT_ID>` / `<GOOGLE_CLIENT_SECRET>` | console.cloud.google.com → OAuth 2.0 Client IDs |
| Dropbox      | `<DROPBOX_APP_KEY>` / `<DROPBOX_APP_SECRET>`    | dropbox.com/developers/apps                      |

iCloud requires no OAuth — just the iCloud entitlement in Xcode.

## Key Management

- One AES-256-GCM key per file, generated on first encrypt
- All keys encrypted at rest with PBKDF2(password, salt, 600k iterations) → AES-256-GCM
- Keys stored in `~/.obsidian_vault/keystore.json` (macOS) / app support dir (iOS)
- Password stored in Keychain after first unlock
- Export: Settings → Export Keys → produces `vault_keys_export.json` (still encrypted)
- Import: any app that understands the JSON schema + knows the password can decrypt files

## Conflict Resolution

Latest `mtime` wins. The Odin `vault_resolve_conflict` function compares local vs remote
nanosecond timestamps and returns: `1` = upload local, `-1` = download remote, `0` = skip.

## Background Sync

- iOS: `BGAppRefreshTask` (primary, ~15 min) + `BGProcessingTask` (supporting) +
       `NSFilePresenter` for foreground real-time detection
- macOS: FSEvents daemon via launchd (sub-second latency, always-on)

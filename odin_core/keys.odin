package odin_core

import "core:crypto/aes"
import "core:crypto/pbkdf2"
import "core:crypto/sha2"
import "core:crypto/rand"
import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strings"

PBKDF2_ITERATIONS :: 600_000
SALT_SIZE         :: 16
MASTER_KEY_SIZE   :: KEY_SIZE // 32

// On-disk representation of a single locked file key
LockedFileKey :: struct {
    file_id:        string,     // relative path hash or UUID
    encrypted_key:  []byte,     // AES-256-GCM(master_key, file_key || nonce)
    key_nonce:      [NONCE_SIZE]byte,
    key_tag:        [TAG_SIZE]byte,
    file_mtime:     i64,
}

KeyStore :: struct {
    salt:       [SALT_SIZE]byte,
    entries:    [dynamic]LockedFileKey,
    unlocked:   bool,
    master_key: [MASTER_KEY_SIZE]byte, // zeroed when locked
}

// Derive master key from password + stored salt
derive_master_key :: proc(password: string, salt: [SALT_SIZE]byte) -> (mk: [MASTER_KEY_SIZE]byte) {
    pbkdf2.derive(
        mk[:],
        transmute([]byte)password,
        salt[:],
        PBKDF2_ITERATIONS,
        sha2.HASH_256,
    )
    return
}

unlock_store :: proc(ks: ^KeyStore, password: string) -> bool {
    ks.master_key = derive_master_key(password, ks.salt)
    ks.unlocked   = true
    return true
}

lock_store :: proc(ks: ^KeyStore) {
    mem.zero_explicit(&ks.master_key, MASTER_KEY_SIZE)
    ks.unlocked = false
}

// Encrypt a FileKey under the master key and store it
add_file_key :: proc(ks: ^KeyStore, file_id: string, fk: FileKey, mtime: i64) -> bool {
    if !ks.unlocked do return false

    raw := make([]byte, KEY_SIZE + NONCE_SIZE)
    defer delete(raw)
    copy(raw[:KEY_SIZE],  fk.key[:])
    copy(raw[KEY_SIZE:],  fk.nonce[:])

    enc_nonce: [NONCE_SIZE]byte
    rand.read(enc_nonce[:]) or_return

    ctx: aes.Context_GCM
    aes.init_gcm(&ctx, ks.master_key[:])

    ct  := make([]byte, len(raw))
    tag: [TAG_SIZE]byte
    aes.seal_gcm(&ctx, ct, &tag, enc_nonce[:], nil, raw)

    append(&ks.entries, LockedFileKey{
        file_id       = strings.clone(file_id),
        encrypted_key = ct,
        key_nonce     = enc_nonce,
        key_tag       = tag,
        file_mtime    = mtime,
    })
    return true
}

// Retrieve and decrypt a FileKey by file_id
get_file_key :: proc(ks: ^KeyStore, file_id: string) -> (fk: FileKey, ok: bool) {
    if !ks.unlocked do return

    for &entry in ks.entries {
        if entry.file_id != file_id do continue

        ctx: aes.Context_GCM
        aes.init_gcm(&ctx, ks.master_key[:])

        raw := make([]byte, KEY_SIZE + NONCE_SIZE)
        defer delete(raw)

        tag_copy := entry.key_tag
        if !aes.open_gcm(&ctx, raw, &tag_copy, entry.key_nonce[:], nil, entry.encrypted_key) do return

        copy(fk.key[:],   raw[:KEY_SIZE])
        copy(fk.nonce[:], raw[KEY_SIZE:])
        ok = true
        return
    }
    return
}

// Export all keys as JSON (still encrypted under master key — portable)
export_keys :: proc(ks: ^KeyStore, path: string) -> bool {
    if !ks.unlocked do return false
    data, err := json.marshal(ks.entries[:])
    if err != nil do return false
    defer delete(data)
    return os.write_entire_file(path, data)
}

// Import keys from a JSON export; merges by file_id (latest mtime wins)
import_keys :: proc(ks: ^KeyStore, path: string) -> bool {
    data, ok := os.read_entire_file(path)
    if !ok do return false
    defer delete(data)

    imported: [dynamic]LockedFileKey
    if json.unmarshal(data, &imported) != nil do return false

    outer: for &imp in imported {
        for &existing in ks.entries {
            if existing.file_id == imp.file_id {
                if imp.file_mtime > existing.file_mtime {
                    existing = imp
                }
                continue outer
            }
        }
        append(&ks.entries, imp)
    }
    return true
}

save_store :: proc(ks: ^KeyStore, path: string) -> bool {
    data, err := json.marshal(ks^)
    if err != nil do return false
    defer delete(data)
    return os.write_entire_file(path, data)
}

load_store :: proc(path: string) -> (ks: KeyStore, ok: bool) {
    data := os.read_entire_file(path) or_return
    defer delete(data)
    ok = json.unmarshal(data, &ks) == nil
    return
}

package odin_core

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:fmt"
import "core:crypto/sha2"
import "core:encoding/hex"

VaultFile :: struct {
    rel_path: string,
    abs_path: string,
    mtime:    i64,
    file_id:  string, // sha256 of rel_path
}

SyncAction :: enum { Encrypt_Upload, Download_Decrypt, Skip }

// Walk vault dir, return all .md files
scan_vault :: proc(vault_root: string) -> (files: [dynamic]VaultFile, ok: bool) {
    walk_err := filepath.walk(vault_root, proc(info: os.File_Info, err: os.Error, user: rawptr) -> (bool, os.Error) {
        files := cast(^[dynamic]VaultFile)user
        if err != nil || info.is_dir do return true, nil
        if !strings.has_suffix(info.name, ".md") do return true, nil

        rel, _ := filepath.rel(info.fullpath, info.fullpath) // placeholder; see abs below
        vf := VaultFile{
            rel_path = strings.clone(info.fullpath),
            abs_path = strings.clone(info.fullpath),
            mtime    = info.modification_time._nsec,
            file_id  = path_to_id(info.fullpath),
        }
        append(files, vf)
        return true, nil
    }, &files)

    ok = walk_err == nil
    return
}

// Deterministic file ID from path
path_to_id :: proc(path: string) -> string {
    h: sha2.Context_256
    sha2.init_256(&h)
    sha2.update(&h, transmute([]byte)path)
    digest: [32]byte
    sha2.final(&h, digest[:])
    return hex.encode(digest[:])
}

// Decide what to do based on local mtime vs remote mtime
resolve_conflict :: proc(local_mtime, remote_mtime: i64) -> SyncAction {
    switch {
    case local_mtime > remote_mtime: return .Encrypt_Upload
    case remote_mtime > local_mtime: return .Download_Decrypt
    case:                            return .Skip
    }
}

// Encrypt a vault file and write .enc alongside it (or to out_dir)
encrypt_vault_file :: proc(ks: ^KeyStore, vf: VaultFile, out_dir: string) -> bool {
    plaintext, ok := os.read_entire_file(vf.abs_path)
    if !ok do return false
    defer delete(plaintext)

    fk, key_ok := get_file_key(ks, vf.file_id)
    if !key_ok {
        // First time: generate a new key
        fk, key_ok = generate_file_key()
        if !key_ok do return false
        if !add_file_key(ks, vf.file_id, fk, vf.mtime) do return false
    }
    defer zero_key(&fk)

    blob, enc_ok := encrypt_note(plaintext, fk)
    if !enc_ok do return false
    defer delete(blob.data)

    out_path := fmt.tprintf("%s/%s.enc", out_dir, vf.file_id)
    return os.write_entire_file(out_path, blob.data)
}

// Decrypt an .enc file back to the vault
decrypt_vault_file :: proc(ks: ^KeyStore, file_id: string, enc_path: string, out_path: string) -> bool {
    blob, ok := os.read_entire_file(enc_path)
    if !ok do return false
    defer delete(blob)

    fk, key_ok := get_file_key(ks, file_id)
    if !key_ok do return false
    defer zero_key(&fk)

    plaintext, dec_ok := decrypt_note(blob, fk)
    if !dec_ok do return false
    defer delete(plaintext)

    return os.write_entire_file(out_path, plaintext)
}

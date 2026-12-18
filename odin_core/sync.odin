package odin_core

import "core:fmt"
import "core:os"

// Provider IDs — matched by Swift layer
Provider :: enum u8 {
    ICloud   = 0,
    Google   = 1,
    Dropbox  = 2,
}

// Metadata passed back to Swift for each file needing upload
UploadTask :: struct {
    file_id:   string,
    enc_path:  string,
    provider:  Provider,
    mtime:     i64,
}

// Metadata passed in from Swift after a remote file is downloaded
DownloadedFile :: struct {
    file_id:      string,
    enc_path:     string,
    remote_mtime: i64,
    provider:     Provider,
}

SyncResult :: struct {
    uploads:   [dynamic]UploadTask,
    decrypted: int,
    errors:    int,
}

// Called by Swift after BGAppRefreshTask fires or FSEvents triggers
// vault_root: path to Obsidian vault
// enc_staging: temp dir for .enc files before upload
// active_providers: bitmask of Provider values
run_sync_upload :: proc(
    ks:               ^KeyStore,
    vault_root:       string,
    enc_staging:      string,
    active_providers: bit_set[Provider],
) -> (result: SyncResult) {
    files, ok := scan_vault(vault_root)
    if !ok do return

    for vf in files {
        if !encrypt_vault_file(ks, vf, enc_staging) {
            result.errors += 1
            continue
        }
        enc_path := fmt.tprintf("%s/%s.enc", enc_staging, vf.file_id)
        for p in active_providers {
            append(&result.uploads, UploadTask{
                file_id  = vf.file_id,
                enc_path = enc_path,
                provider = p,
                mtime    = vf.mtime,
            })
        }
    }
    return
}

// Called by Swift after it downloads remote .enc files
// Swift resolves conflict (mtime comparison) before calling this
run_sync_download :: proc(
    ks:          ^KeyStore,
    downloads:   []DownloadedFile,
    vault_root:  string,
) -> (result: SyncResult) {
    for dl in downloads {
        // Find original path from key store entry (Swift passes rel_path via file_id lookup)
        out_path := fmt.tprintf("%s/%s.md", vault_root, dl.file_id)
        if decrypt_vault_file(ks, dl.file_id, dl.enc_path, out_path) {
            result.decrypted += 1
            // Clean up staging enc file
            os.remove(dl.enc_path)
        } else {
            result.errors += 1
        }
    }
    return
}

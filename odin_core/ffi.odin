package odin_core

// All exported symbols use C calling convention so Swift can call them
// via a bridging header. Compile with: odin build odin_core -build-mode:static

import "core:c"
import "core:mem"

// ── Key store lifecycle ──────────────────────────────────────────────────────

@(export, link_name="vault_load_store")
ffi_load_store :: proc "c" (path: cstring) -> rawptr {
    context = default_context()
    ks_path := string(path)
    ks, ok := load_store(ks_path)
    if !ok {
        // New store: generate fresh salt
        ks = KeyStore{}
        rand.read(ks.salt[:])
    }
    ptr := new(KeyStore)
    ptr^ = ks
    return ptr
}

@(export, link_name="vault_free_store")
ffi_free_store :: proc "c" (handle: rawptr) {
    context = default_context()
    ks := cast(^KeyStore)handle
    lock_store(ks)
    free(ks)
}

@(export, link_name="vault_unlock")
ffi_unlock :: proc "c" (handle: rawptr, password: cstring) -> c.bool {
    context = default_context()
    ks := cast(^KeyStore)handle
    return unlock_store(ks, string(password))
}

@(export, link_name="vault_lock")
ffi_lock :: proc "c" (handle: rawptr) {
    context = default_context()
    lock_store(cast(^KeyStore)handle)
}

@(export, link_name="vault_save_store")
ffi_save_store :: proc "c" (handle: rawptr, path: cstring) -> c.bool {
    context = default_context()
    return save_store(cast(^KeyStore)handle, string(path))
}

@(export, link_name="vault_export_keys")
ffi_export_keys :: proc "c" (handle: rawptr, path: cstring) -> c.bool {
    context = default_context()
    return export_keys(cast(^KeyStore)handle, string(path))
}

@(export, link_name="vault_import_keys")
ffi_import_keys :: proc "c" (handle: rawptr, path: cstring) -> c.bool {
    context = default_context()
    return import_keys(cast(^KeyStore)handle, string(path))
}

// ── Encrypt a single vault file ──────────────────────────────────────────────

@(export, link_name="vault_encrypt_file")
ffi_encrypt_file :: proc "c" (handle: rawptr, abs_path: cstring, out_dir: cstring) -> c.bool {
    context = default_context()
    ks := cast(^KeyStore)handle
    vf := VaultFile{
        abs_path = string(abs_path),
        file_id  = path_to_id(string(abs_path)),
    }
    // mtime from OS
    info, err := os.stat(vf.abs_path)
    if err != nil do return false
    vf.mtime = info.modification_time._nsec
    return encrypt_vault_file(ks, vf, string(out_dir))
}

// ── Decrypt a single .enc file ───────────────────────────────────────────────

@(export, link_name="vault_decrypt_file")
ffi_decrypt_file :: proc "c" (handle: rawptr, file_id: cstring, enc_path: cstring, out_path: cstring) -> c.bool {
    context = default_context()
    return decrypt_vault_file(cast(^KeyStore)handle, string(file_id), string(enc_path), string(out_path))
}

// ── Conflict resolution helper ───────────────────────────────────────────────

// Returns: 1 = upload local, -1 = download remote, 0 = skip
@(export, link_name="vault_resolve_conflict")
ffi_resolve_conflict :: proc "c" (local_mtime: c.int64_t, remote_mtime: c.int64_t) -> c.int {
    switch resolve_conflict(i64(local_mtime), i64(remote_mtime)) {
    case .Encrypt_Upload:   return  1
    case .Download_Decrypt: return -1
    case .Skip:             return  0
    }
    return 0
}

// ── Helpers ──────────────────────────────────────────────────────────────────

@(export, link_name="vault_path_to_id")
ffi_path_to_id :: proc "c" (path: cstring) -> cstring {
    context = default_context()
    id := path_to_id(string(path))
    // Caller must not free — valid for lifetime of process (static string pool not used here;
    // Swift should copy immediately)
    return cstring(raw_data(id))
}

when ODIN_OS == .Darwin {
    // macOS/iOS only: default allocator backed by malloc for C interop
    default_context :: proc() -> runtime.Context {
        ctx := context
        ctx.allocator = mem.heap_allocator()
        return ctx
    }
} else {
    default_context :: proc() -> runtime.Context {
        return context
    }
}

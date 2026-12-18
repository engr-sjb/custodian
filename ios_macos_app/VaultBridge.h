#ifndef VaultBridge_h
#define VaultBridge_h

#include <stdint.h>
#include <stdbool.h>

// ── Key store lifecycle ──────────────────────────────────────────────────────
void*   vault_load_store(const char* path);
void    vault_free_store(void* handle);
bool    vault_unlock(void* handle, const char* password);
void    vault_lock(void* handle);
bool    vault_save_store(void* handle, const char* path);
bool    vault_export_keys(void* handle, const char* path);
bool    vault_import_keys(void* handle, const char* path);

// ── File operations ──────────────────────────────────────────────────────────
bool    vault_encrypt_file(void* handle, const char* abs_path, const char* out_dir);
bool    vault_decrypt_file(void* handle, const char* file_id, const char* enc_path, const char* out_path);

// ── Utilities ────────────────────────────────────────────────────────────────
// Returns: 1 = upload local, -1 = download remote, 0 = skip
int     vault_resolve_conflict(int64_t local_mtime, int64_t remote_mtime);
// Caller must copy result immediately; do not free
const char* vault_path_to_id(const char* path);

#endif /* VaultBridge_h */

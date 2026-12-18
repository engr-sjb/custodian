package odin_core

import "core:crypto/aes"
import "core:crypto/rand"
import "core:mem"

// AES-256-GCM constants
KEY_SIZE   :: 32
NONCE_SIZE :: 12
TAG_SIZE   :: 16

FileKey :: struct {
    key:   [KEY_SIZE]byte,
    nonce: [NONCE_SIZE]byte,
}

EncryptedBlob :: struct {
    data: []byte, // nonce(12) + ciphertext + tag(16)
}

generate_file_key :: proc() -> (fk: FileKey, ok: bool) {
    rand.read(fk.key[:])  or_return
    rand.read(fk.nonce[:]) or_return
    ok = true
    return
}

// Returns heap-allocated blob: nonce || ciphertext || tag
// Caller must free blob.data
encrypt_note :: proc(plaintext: []byte, fk: FileKey) -> (blob: EncryptedBlob, ok: bool) {
    ctx: aes.Context_GCM
    aes.init_gcm(&ctx, fk.key[:])

    ct_len  := len(plaintext)
    buf     := make([]byte, NONCE_SIZE + ct_len + TAG_SIZE)
    copy(buf[:NONCE_SIZE], fk.nonce[:])

    tag: [TAG_SIZE]byte
    aes.seal_gcm(&ctx, buf[NONCE_SIZE:NONCE_SIZE+ct_len], &tag, fk.nonce[:], nil, plaintext)
    copy(buf[NONCE_SIZE+ct_len:], tag[:])

    blob = EncryptedBlob{data = buf}
    ok   = true
    return
}

// Decrypts blob produced by encrypt_note; returns heap-allocated plaintext
// Caller must free returned slice
decrypt_note :: proc(blob: []byte, fk: FileKey) -> (plaintext: []byte, ok: bool) {
    if len(blob) < NONCE_SIZE + TAG_SIZE do return

    ct_len := len(blob) - NONCE_SIZE - TAG_SIZE
    nonce  := blob[:NONCE_SIZE]
    ct     := blob[NONCE_SIZE : NONCE_SIZE+ct_len]
    tag    := blob[NONCE_SIZE+ct_len:]

    ctx: aes.Context_GCM
    aes.init_gcm(&ctx, fk.key[:])

    pt := make([]byte, ct_len)
    tag_arr: [TAG_SIZE]byte
    copy(tag_arr[:], tag)

    if !aes.open_gcm(&ctx, pt, &tag_arr, nonce, nil, ct) {
        delete(pt)
        return
    }

    plaintext = pt
    ok        = true
    return
}

zero_key :: proc(fk: ^FileKey) {
    mem.zero_explicit(&fk.key,   KEY_SIZE)
    mem.zero_explicit(&fk.nonce, NONCE_SIZE)
}

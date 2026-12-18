package macos_daemon

import "core:fmt"
import "core:os"
import "core:c"
import "core:sys/darwin"

when ODIN_OS != .Darwin {
    #panic("macos_daemon only builds on Darwin")
}

// ── FSEvents C bindings ──────────────────────────────────────────────────────

FSEventStreamRef        :: distinct rawptr
FSEventStreamCallback   :: #type proc "c" (
    stream:     FSEventStreamRef,
    client_ctx: rawptr,
    num_events: c.size_t,
    event_paths: rawptr,
    event_flags: [^]u32,
    event_ids:   [^]u64,
)

FSEventStreamContext :: struct {
    version:         c.int,
    info:            rawptr,
    retain:          rawptr,
    release:         rawptr,
    copy_description: rawptr,
}

CREATE_FLAGS : u32 : 0x00000010 // kFSEventStreamCreateFlagFileEvents
ITEM_MODIFIED: u32 : 0x00001000 // kFSEventStreamEventFlagItemModified
ITEM_CREATED : u32 : 0x00000100 // kFSEventStreamEventFlagItemCreated

foreign import CoreServices "system:CoreServices.framework"
foreign import CoreFoundation "system:CoreFoundation.framework"

foreign CoreFoundation {
    CFStringCreateWithCString :: proc "c" (alloc: rawptr, cstr: cstring, encoding: u32) -> rawptr ---
    CFArrayCreate             :: proc "c" (alloc: rawptr, values: ^rawptr, count: c.int, callbacks: rawptr) -> rawptr ---
    CFRunLoopGetCurrent       :: proc "c" () -> rawptr ---
    CFRunLoopRun              :: proc "c" () ---
    CFRelease                 :: proc "c" (obj: rawptr) ---
}

foreign CoreServices {
    FSEventStreamCreate       :: proc "c" (alloc: rawptr, cb: FSEventStreamCallback, ctx: ^FSEventStreamContext, paths: rawptr, since_when: u64, latency: f64, flags: u32) -> FSEventStreamRef ---
    FSEventStreamScheduleWithRunLoop :: proc "c" (stream: FSEventStreamRef, run_loop: rawptr, mode: rawptr) -> rawptr ---
    FSEventStreamStart        :: proc "c" (stream: FSEventStreamRef) -> c.bool ---
    FSEventStreamStop         :: proc "c" (stream: FSEventStreamRef) ---
    FSEventStreamInvalidate   :: proc "c" (stream: FSEventStreamRef) ---
    FSEventStreamRelease      :: proc "c" (stream: FSEventStreamRef) ---
    kFSEventStreamEventIdSinceNow :: u64 ---
    kCFRunLoopDefaultMode     :: rawptr ---
}

// ── Odin core FFI imports ────────────────────────────────────────────────────

foreign import vault_lib "../odin_core/odin_core.a"

foreign vault_lib {
    vault_load_store      :: proc "c" (path: cstring) -> rawptr ---
    vault_unlock          :: proc "c" (handle: rawptr, password: cstring) -> c.bool ---
    vault_encrypt_file    :: proc "c" (handle: rawptr, abs_path: cstring, out_dir: cstring) -> c.bool ---
    vault_save_store      :: proc "c" (handle: rawptr, path: cstring) -> c.bool ---
    vault_free_store      :: proc "c" (handle: rawptr) ---
}

// ── Daemon state ─────────────────────────────────────────────────────────────

DaemonConfig :: struct {
    vault_root:   string,
    enc_staging:  string,
    store_path:   string,
    password:     string, // loaded from Keychain at startup; not stored in config file
}

DaemonState :: struct {
    config: DaemonConfig,
    store:  rawptr,
}

g_state: DaemonState

// ── FSEvents callback ────────────────────────────────────────────────────────

fs_callback :: proc "c" (
    stream:      FSEventStreamRef,
    client_ctx:  rawptr,
    num_events:  c.size_t,
    event_paths: rawptr,
    event_flags: [^]u32,
    event_ids:   [^]u64,
) {
    context = runtime.default_context()
    paths := cast([^]cstring)event_paths

    for i in 0..<int(num_events) {
        flags := event_flags[i]
        if flags & (ITEM_MODIFIED | ITEM_CREATED) == 0 do continue

        path := string(paths[i])
        if !strings.has_suffix(path, ".md") do continue

        fmt.printfln("[daemon] change detected: %s", path)

        ok := vault_encrypt_file(g_state.store, paths[i], cstring(raw_data(g_state.config.enc_staging)))
        if ok {
            vault_save_store(g_state.store, cstring(raw_data(g_state.config.store_path)))
            fmt.printfln("[daemon] encrypted and staged: %s", path)
            // Swift app / upload agent picks up from enc_staging via its own watcher
        } else {
            fmt.eprintfln("[daemon] encrypt failed: %s", path)
        }
    }
}

// ── Entry point ──────────────────────────────────────────────────────────────

main :: proc() {
    // Config from env (set by launchd plist)
    vault_root  := os.get_env("VAULT_ROOT")
    enc_staging := os.get_env("ENC_STAGING")
    store_path  := os.get_env("STORE_PATH")
    password    := os.get_env("VAULT_PASSWORD") // In production: read from Keychain via helper

    if vault_root == "" || enc_staging == "" || store_path == "" || password == "" {
        fmt.eprintln("[daemon] missing required env vars: VAULT_ROOT, ENC_STAGING, STORE_PATH, VAULT_PASSWORD")
        os.exit(1)
    }

    g_state.config = DaemonConfig{vault_root, enc_staging, store_path, password}

    g_state.store = vault_load_store(cstring(raw_data(store_path)))
    if !vault_unlock(g_state.store, cstring(raw_data(password))) {
        fmt.eprintln("[daemon] failed to unlock key store")
        os.exit(1)
    }

    // Build CFArray of watched paths
    cf_path := CFStringCreateWithCString(nil, cstring(raw_data(vault_root)), 0x08000100 /*kCFStringEncodingUTF8*/)
    defer CFRelease(cf_path)
    paths_arr := CFArrayCreate(nil, &cf_path, 1, nil)
    defer CFRelease(paths_arr)

    ctx := FSEventStreamContext{version = 0, info = nil}
    stream := FSEventStreamCreate(
        nil,
        fs_callback,
        &ctx,
        paths_arr,
        kFSEventStreamEventIdSinceNow,
        0.5, // 500ms latency
        CREATE_FLAGS,
    )

    FSEventStreamScheduleWithRunLoop(stream, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode)
    FSEventStreamStart(stream)

    fmt.printfln("[daemon] watching vault: %s", vault_root)
    CFRunLoopRun() // blocks forever; launchd restarts on crash

    FSEventStreamStop(stream)
    FSEventStreamInvalidate(stream)
    FSEventStreamRelease(stream)
    vault_free_store(g_state.store)
}

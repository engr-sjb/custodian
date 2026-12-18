import Foundation

// ── Provider protocol ────────────────────────────────────────────────────────

protocol CloudProvider: AnyObject {
    var id: ProviderID { get }
    var isAuthenticated: Bool { get }

    func authenticate() async throws
    func upload(localURL: URL, remoteId: String, mtime: Int64) async throws
    func download(remoteId: String, to localURL: URL) async throws -> Int64  // returns remote mtime
    func listFiles() async throws -> [RemoteFileMeta]
    func deleteFile(remoteId: String) async throws
}

enum ProviderID: String, CaseIterable, Codable {
    case icloud, googleDrive, dropbox
}

struct RemoteFileMeta {
    let remoteId: String
    let mtime: Int64
}

// ── iCloud Drive ─────────────────────────────────────────────────────────────

final class ICloudProvider: CloudProvider {
    let id: ProviderID = .icloud
    var isAuthenticated: Bool { FileManager.default.ubiquityIdentityToken != nil }

    private let containerURL: URL = {
        FileManager.default.url(forUbiquityContainerIdentifier: nil)!
            .appendingPathComponent("Documents/ObsidianVaultEnc", isDirectory: true)
    }()

    func authenticate() async throws {
        // iCloud auth is handled by the OS; no OAuth needed
        guard isAuthenticated else { throw ProviderError.notAuthenticated }
        try FileManager.default.createDirectory(at: containerURL, withIntermediateDirectories: true)
    }

    func upload(localURL: URL, remoteId: String, mtime: Int64) async throws {
        let dest = containerURL.appendingPathComponent("\(remoteId).enc")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.copyItem(at: localURL, to: dest)
        // Set mtime as extended attribute so conflict resolution works cross-device
        try setMtimeXattr(url: dest, mtime: mtime)
    }

    func download(remoteId: String, to localURL: URL) async throws -> Int64 {
        let src = containerURL.appendingPathComponent("\(remoteId).enc")
        try FileManager.default.startDownloadingUbiquitousItem(at: src)
        // Wait for download (simple poll; production: use NSMetadataQuery)
        for _ in 0..<30 {
            if FileManager.default.fileExists(atPath: src.path) { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        try? FileManager.default.removeItem(at: localURL)
        try FileManager.default.copyItem(at: src, to: localURL)
        return getMtimeXattr(url: src)
    }

    func listFiles() async throws -> [RemoteFileMeta] {
        let contents = try FileManager.default.contentsOfDirectory(at: containerURL, includingPropertiesForKeys: nil)
        return contents.compactMap { url -> RemoteFileMeta? in
            guard url.pathExtension == "enc" else { return nil }
            let remoteId = url.deletingPathExtension().lastPathComponent
            return RemoteFileMeta(remoteId: remoteId, mtime: getMtimeXattr(url: url))
        }
    }

    func deleteFile(remoteId: String) async throws {
        try FileManager.default.removeItem(at: containerURL.appendingPathComponent("\(remoteId).enc"))
    }
}

// ── Google Drive ─────────────────────────────────────────────────────────────

final class GoogleDriveProvider: CloudProvider {
    let id: ProviderID = .googleDrive
    private(set) var isAuthenticated = false
    private var accessToken: String?

    // MARK: OAuth config — replace placeholders before shipping
    private let clientId     = "<GOOGLE_CLIENT_ID>"
    private let clientSecret = "<GOOGLE_CLIENT_SECRET>"
    private let redirectURI  = "com.obsidianvault:/oauth2/google"
    private let scope        = "https://www.googleapis.com/auth/drive.appdata"
    private let tokenURL     = URL(string: "https://oauth2.googleapis.com/token")!
    private let authURL      = "https://accounts.google.com/o/oauth2/v2/auth"

    func authenticate() async throws {
        // 1. Open Safari/ASWebAuthenticationSession with authURL + params
        // 2. Receive redirect with code
        // 3. Exchange code for token at tokenURL
        // Scaffold: token exchange stub
        let code = try await presentOAuthWebFlow(
            authURL: "\(authURL)?client_id=\(clientId)&redirect_uri=\(redirectURI)&response_type=code&scope=\(scope)",
            redirectScheme: "com.obsidianvault"
        )
        let token = try await exchangeCodeForToken(code: code)
        accessToken = token
        isAuthenticated = true
        saveTokenToKeychain(token, service: "google_drive_token")
    }

    func upload(localURL: URL, remoteId: String, mtime: Int64) async throws {
        guard let token = accessToken else { throw ProviderError.notAuthenticated }
        let data = try Data(contentsOf: localURL)
        var req = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=media")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("\(mtime)", forHTTPHeaderField: "X-Vault-Mtime")
        req.httpBody = data
        let (_, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ProviderError.uploadFailed }
    }

    func download(remoteId: String, to localURL: URL) async throws -> Int64 {
        guard let token = accessToken else { throw ProviderError.notAuthenticated }
        var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(remoteId)?alt=media")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ProviderError.downloadFailed }
        try data.write(to: localURL)
        let mtime = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Vault-Mtime").flatMap(Int64.init) ?? 0
        return mtime
    }

    func listFiles() async throws -> [RemoteFileMeta] {
        guard let token = accessToken else { throw ProviderError.notAuthenticated }
        var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files?spaces=appDataFolder&fields=files(id,name,modifiedTime)")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await URLSession.shared.data(for: req)
        let json = try JSONDecoder().decode(GDriveFileList.self, from: data)
        return json.files.map { RemoteFileMeta(remoteId: $0.id, mtime: $0.modifiedTimeMs) }
    }

    func deleteFile(remoteId: String) async throws {
        guard let token = accessToken else { throw ProviderError.notAuthenticated }
        var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(remoteId)")!)
        req.httpMethod = "DELETE"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        _ = try await URLSession.shared.data(for: req)
    }

    private struct GDriveFileList: Decodable {
        struct File: Decodable {
            let id: String
            let name: String
            let modifiedTime: String
            var modifiedTimeMs: Int64 {
                let fmt = ISO8601DateFormatter()
                return Int64((fmt.date(from: modifiedTime)?.timeIntervalSince1970 ?? 0) * 1_000_000_000)
            }
        }
        let files: [File]
    }
}

// ── Dropbox ──────────────────────────────────────────────────────────────────

final class DropboxProvider: CloudProvider {
    let id: ProviderID = .dropbox
    private(set) var isAuthenticated = false
    private var accessToken: String?

    private let clientId     = "<DROPBOX_APP_KEY>"
    private let clientSecret = "<DROPBOX_APP_SECRET>"
    private let redirectURI  = "com.obsidianvault:/oauth2/dropbox"
    private let tokenURL     = URL(string: "https://api.dropboxapi.com/oauth2/token")!
    private let authURL      = "https://www.dropbox.com/oauth2/authorize"
    private let uploadURL    = URL(string: "https://content.dropboxapi.com/2/files/upload")!
    private let downloadURL  = URL(string: "https://content.dropboxapi.com/2/files/download")!
    private let listURL      = URL(string: "https://api.dropboxapi.com/2/files/list_folder")!
    private let remotePath   = "/ObsidianVaultEnc"

    func authenticate() async throws {
        let code = try await presentOAuthWebFlow(
            authURL: "\(authURL)?client_id=\(clientId)&redirect_uri=\(redirectURI)&response_type=code&token_access_type=offline",
            redirectScheme: "com.obsidianvault"
        )
        let token = try await exchangeCodeForToken(code: code)
        accessToken = token
        isAuthenticated = true
        saveTokenToKeychain(token, service: "dropbox_token")
    }

    func upload(localURL: URL, remoteId: String, mtime: Int64) async throws {
        guard let token = accessToken else { throw ProviderError.notAuthenticated }
        let data = try Data(contentsOf: localURL)
        let args: [String: Any] = [
            "path": "\(remotePath)/\(remoteId).enc",
            "mode": "overwrite",
            "client_modified": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(mtime) / 1e9))
        ]
        let argsJSON = String(data: try JSONSerialization.data(withJSONObject: args), encoding: .utf8)!
        var req = URLRequest(url: uploadURL)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(argsJSON, forHTTPHeaderField: "Dropbox-API-Arg")
        req.httpBody = data
        let (_, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ProviderError.uploadFailed }
    }

    func download(remoteId: String, to localURL: URL) async throws -> Int64 {
        guard let token = accessToken else { throw ProviderError.notAuthenticated }
        let args = ["path": "\(remotePath)/\(remoteId).enc"]
        let argsJSON = String(data: try JSONSerialization.data(withJSONObject: args), encoding: .utf8)!
        var req = URLRequest(url: downloadURL)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(argsJSON, forHTTPHeaderField: "Dropbox-API-Arg")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ProviderError.downloadFailed }
        try data.write(to: localURL)
        // Parse mtime from Dropbox-API-Result header
        if let resultHeader = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Dropbox-API-Result"),
           let resultData = resultHeader.data(using: .utf8),
           let json = try? JSONDecoder().decode(DropboxFileMeta.self, from: resultData) {
            return json.mtimeNs
        }
        return 0
    }

    func listFiles() async throws -> [RemoteFileMeta] {
        guard let token = accessToken else { throw ProviderError.notAuthenticated }
        var req = URLRequest(url: listURL)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["path": remotePath])
        let (data, _) = try await URLSession.shared.data(for: req)
        let result = try JSONDecoder().decode(DropboxListResult.self, from: data)
        return result.entries.map { RemoteFileMeta(remoteId: $0.id, mtime: $0.mtimeNs) }
    }

    func deleteFile(remoteId: String) async throws {
        guard let token = accessToken else { throw ProviderError.notAuthenticated }
        var req = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/delete_v2")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["path": "\(remotePath)/\(remoteId).enc"])
        _ = try await URLSession.shared.data(for: req)
    }

    private struct DropboxFileMeta: Decodable {
        let client_modified: String
        var mtimeNs: Int64 {
            Int64((ISO8601DateFormatter().date(from: client_modified)?.timeIntervalSince1970 ?? 0) * 1e9)
        }
    }
    private struct DropboxListResult: Decodable {
        struct Entry: Decodable {
            let id: String
            let client_modified: String
            var mtimeNs: Int64 {
                Int64((ISO8601DateFormatter().date(from: client_modified)?.timeIntervalSince1970 ?? 0) * 1e9)
            }
        }
        let entries: [Entry]
    }
}

// ── Shared OAuth helpers ─────────────────────────────────────────────────────

enum ProviderError: Error {
    case notAuthenticated, uploadFailed, downloadFailed, oauthFailed
}

// Presents ASWebAuthenticationSession; returns auth code
func presentOAuthWebFlow(authURL: String, redirectScheme: String) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
        guard let url = URL(string: authURL) else {
            continuation.resume(throwing: ProviderError.oauthFailed)
            return
        }
        #if canImport(AuthenticationServices)
        import AuthenticationServices
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: redirectScheme) { callbackURL, error in
            if let error { continuation.resume(throwing: error); return }
            guard let code = URLComponents(url: callbackURL!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "code" })?.value else {
                continuation.resume(throwing: ProviderError.oauthFailed)
                return
            }
            continuation.resume(returning: code)
        }
        session.presentationContextProvider = OAuthPresentationContext.shared
        session.prefersEphemeralWebBrowserSession = false
        session.start()
        #else
        continuation.resume(throwing: ProviderError.oauthFailed)
        #endif
    }
}

func exchangeCodeForToken(code: String) async throws -> String {
    // Generic stub — each provider overrides with its own tokenURL + credentials
    throw ProviderError.oauthFailed
}

func saveTokenToKeychain(_ token: String, service: String) {
    let data = Data(token.utf8)
    let query: [String: Any] = [
        kSecClass as String:        kSecClassGenericPassword,
        kSecAttrService as String:  service,
        kSecAttrAccount as String:  "access_token",
        kSecValueData as String:    data,
    ]
    SecItemDelete(query as CFDictionary)
    SecItemAdd(query as CFDictionary, nil)
}

// Extended attribute helpers for iCloud mtime tagging
private let XATTR_MTIME_KEY = "com.obsidianvault.mtime"

func setMtimeXattr(url: URL, mtime: Int64) throws {
    var m = mtime
    let data = Data(bytes: &m, count: MemoryLayout<Int64>.size)
    try data.withUnsafeBytes { ptr in
        let rc = setxattr(url.path, XATTR_MTIME_KEY, ptr.baseAddress!, data.count, 0, 0)
        if rc != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
    }
}

func getMtimeXattr(url: URL) -> Int64 {
    var mtime: Int64 = 0
    withUnsafeMutableBytes(of: &mtime) { ptr in
        getxattr(url.path, XATTR_MTIME_KEY, ptr.baseAddress!, MemoryLayout<Int64>.size, 0, 0)
    }
    return mtime
}

#if canImport(AuthenticationServices)
import AuthenticationServices

final class OAuthPresentationContext: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = OAuthPresentationContext()
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        ASPresentationAnchor()
    }
}
#endif

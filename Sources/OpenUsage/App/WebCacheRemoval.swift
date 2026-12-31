import Foundation

/// Turns macOS's web cache off for the app and deletes what it saved for earlier versions.
///
/// Versions up to 0.10.2 sent provider requests through that cache, which keeps them on disk as they were
/// sent, sign-in tokens included. Nothing used the copies: OpenUsage saves its own snapshots and price
/// lists. Runs on every launch; once the files are gone, that is a few file-existence checks.
enum WebCacheRemoval {
    static func run() {
        // `URLSessionHTTPClient` turns the cache off for provider requests itself, which also covers the
        // terminal helper. This is for Sparkle: its update checks would bring the files back.
        URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0)
        for folder in folders {
            removeSavedRequests(in: folder)
        }
    }

    /// macOS names a program's folder after its bundle ID or, without one, after the program itself. The
    /// terminal helper, `openusage`, has none.
    private static var folders: [URL] {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return [Bundle.main.bundleIdentifier, "openusage"].compactMap { $0 }.map { caches.appendingPathComponent($0) }
    }

    /// Removes the cache's own files only: Sparkle keeps its downloads in the same folder.
    static func removeSavedRequests(in folder: URL) {
        for name in ["Cache.db", "Cache.db-wal", "Cache.db-shm", "fsCachedData"] {
            let url = folder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                try FileManager.default.removeItem(at: url)
                AppLog.info(.lifecycle, "removed the web cache file \(url.path)")
            } catch {
                AppLog.error(.lifecycle, "couldn't delete \(url.path), which can hold sign-in tokens: \(error.localizedDescription) — will retry next launch")
            }
        }
    }
}

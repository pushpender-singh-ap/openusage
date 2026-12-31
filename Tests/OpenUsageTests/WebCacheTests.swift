import XCTest
@testable import OpenUsage

/// Regression: macOS saved provider requests in the app's web cache, with the sign-in tokens in them.
final class WebCacheTests: XCTestCase {
    func testProviderRequestsUseNoWebCache() {
        for proxy in [nil, ProxyConfig(scheme: .http, host: "proxy.example.com", port: 8080)] {
            let configuration = URLSessionHTTPClient.configuration(proxy: proxy)
            XCTAssertNil(configuration.urlCache)
            XCTAssertEqual(configuration.proxyConfigurations.count, proxy == nil ? 0 : 1)
        }
    }

    func testRemovesWhatTheCacheSavedAndNothingElse() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        for path in ["Cache.db", "Cache.db-wal", "Cache.db-shm", "fsCachedData/1", "org.sparkle-project.Sparkle/update"] {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("Bearer token".utf8).write(to: file)
        }

        WebCacheRemoval.removeSavedRequests(in: folder)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted(), [
            "org.sparkle-project.Sparkle", "org.sparkle-project.Sparkle/update",
        ])
    }
}

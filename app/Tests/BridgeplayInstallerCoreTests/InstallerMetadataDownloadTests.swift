import Foundation
import Testing
@testable import BridgeplayInstallerCore

@Suite("Installer metadata download")
struct InstallerMetadataDownloadTests {
    private final class MetadataProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if request.value(forHTTPHeaderField: "X-Test-Cancel") != nil {
                client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
                return
            }
            let headers = ["Content-Length": "100000", "Content-Type": "application/xml"]
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(repeating: 60, count: 32_000))
            // Let URLSession hand back the response and begin streaming before the disconnect.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { [self] in
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            }
        }

        override func stopLoading() {}
    }

    private func session(cancel: Bool = false) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MetadataProtocol.self]
        if cancel { configuration.httpAdditionalHeaders = ["X-Test-Cancel": "1"] }
        return URLSession(configuration: configuration)
    }

    @Test func preservesMetadataCancellation() async throws {
        let session = session(cancel: true)
        defer { session.invalidateAndCancel() }
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        await #expect(throws: CancellationError.self) {
            _ = try await InstallerRelease.latest(session: session)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await InstallerComponents.latest(session: session, defaults: defaults)
        }
    }

    @Test func preservesSwiftTaskCancellation() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await #expect(throws: CancellationError.self) {
                _ = try await InstallerRelease.latest(session: session)
            }
            await #expect(throws: CancellationError.self) {
                _ = try await InstallerComponents.latest(session: session, defaults: defaults)
            }
        }.value
    }

    @Test func reportsAppcastStreamFailureAsNetworkFailure() async {
        let session = session()
        defer { session.invalidateAndCancel() }
        do {
            _ = try await InstallerRelease.latest(session: session)
            Issue.record("Expected the truncated appcast stream to fail")
        } catch InstallerError.networkFailure {
        } catch {
            Issue.record("Expected networkFailure, got \(error)")
        }
    }
}

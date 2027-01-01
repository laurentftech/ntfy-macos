// SPDX-FileCopyrightText: 2026 The ntfy-macos contributors
// SPDX-License-Identifier: MIT

import XCTest

@testable import ntfy_macos

final class AttachmentPreviewTests: XCTestCase {
    private func preview(
        url: String = "https://ntfy.example.com/file/abc.jpg", type: String? = "image/jpeg", size: Int? = 100, expires: Int? = nil,
        server: String? = "https://ntfy.example.com"
    ) -> AttachmentPreview? {
        let message = NtfyMessage(
            id: "m1", time: 1, event: "message", topic: "cam", message: "", title: nil, priority: nil, tags: nil, click: nil,
            actions: nil, attachment: .init(name: "a", url: url, type: type, size: size, expires: expires), contentType: nil)
        return AttachmentPreview(message: message, serverURL: server, now: Date(timeIntervalSince1970: 1000))
    }

    func testImagesOnTheServerArePreviewed() {
        XCTAssertEqual(preview()?.fileExtension, "jpg")
        XCTAssertEqual(preview(type: "IMAGE/PNG")?.fileExtension, "png")
        XCTAssertEqual(preview(type: "image/gif", size: nil, expires: 1001)?.fileExtension, "gif")
    }

    func testOtherFilesAreNotPreviewed() {
        XCTAssertNil(preview(type: "application/pdf"))
        XCTAssertNil(preview(type: "image/svg+xml"))
        XCTAssertNil(preview(type: nil))
        XCTAssertNil(preview(size: AttachmentPreview.maxSize + 1))
        XCTAssertNil(preview(expires: 1000), "expired")
        XCTAssertNil(preview(server: nil))
    }

    func testOnlyUploadedFilesOfTheSameServerAreDownloaded() {
        let cases: [(file: String, server: String, expected: Bool)] = [
            ("https://ntfy.sh/file/a_B-1.jpg", "https://ntfy.sh", true),
            ("https://NTFY.sh:443/file/a", "https://ntfy.sh/", true),
            ("http://nas.lan:8080/ntfy/file/a.png", "http://nas.lan:8080/ntfy", true),
            ("https://evil.com/file/a.jpg", "https://ntfy.sh", false),
            ("https://ntfy.sh.evil.com/file/a.jpg", "https://ntfy.sh", false),
            ("https://ntfy.sh@evil.com/file/a.jpg", "https://ntfy.sh", false),
            ("https://user:pw@ntfy.sh/file/a.jpg", "https://ntfy.sh", false),
            ("http://ntfy.sh/file/a.jpg", "https://ntfy.sh", false),
            ("https://ntfy.sh:8443/file/a.jpg", "https://ntfy.sh", false),
            ("https://ntfy.sh/topic/publish", "https://ntfy.sh", false),
            ("https://ntfy.sh/file/../topic", "https://ntfy.sh", false),
            ("https://ntfy.sh/file/%2e%2e%2ftopic", "https://ntfy.sh", false),
            ("https://ntfy.sh/file/a.jpg?x=1", "https://ntfy.sh", false),
            ("https://host/file/a.jpg", "https://host/ntfy", false),
            ("file:///file/a.jpg", "file:///", false),
            ("/file/a.jpg", "https://ntfy.sh", false),
        ]
        for (file, server, expected) in cases {
            XCTAssertEqual(AttachmentPreview.isFile(file, onServer: server), expected, "\(file) on \(server)")
        }
    }
}

/// Answers by path, and records the requests.
final class FileStubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _requests: [URLRequest] = []

    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }
    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        _requests = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self._requests.append(request)
        Self.lock.unlock()

        let url = request.url!
        func respond(_ status: Int, headers: [String: String] = [:], body: [String] = []) {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for part in body { client?.urlProtocol(self, didLoad: Data(part.utf8)) }
            client?.urlProtocolDidFinishLoading(self)
        }
        switch url.lastPathComponent {
        case "ok": respond(200, body: ["ima", "ge"])
        case "empty": respond(200)
        case "declared-large": respond(200, headers: ["Content-Length": "1000"], body: ["x"])
        case "large": respond(200, body: ["123456", "789012"])
        case "redirect":
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": "https://evil.com/ok"])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: "https://evil.com/ok")!), redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case "hang": break
        default: respond(404, body: ["not found"])
        }
    }

    override func stopLoading() {}
}

final class AttachmentDownloadTests: XCTestCase {
    private final class Result: @unchecked Sendable {
        var file: URL?
    }

    override func setUp() {
        FileStubURLProtocol.reset()
    }

    /// Downloads `https://ntfy.sh/file/<name>` with a 10-byte limit.
    private func download(_ name: String, timeout: TimeInterval = 5) throws -> URL? {
        let message = NtfyMessage(
            id: "m1", time: 1, event: "message", topic: "cam", message: "", title: nil, priority: nil, tags: nil, click: nil,
            actions: nil, attachment: .init(name: "a", url: "https://ntfy.sh/file/\(name)", type: "image/png", size: nil, expires: nil),
            contentType: nil)
        let preview = try XCTUnwrap(AttachmentPreview(message: message, serverURL: "https://ntfy.sh"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FileStubURLProtocol.self]
        let result = Result()
        let done = expectation(description: name)
        AttachmentDownload.start(preview, configuration: configuration, maxSize: 10, timeout: timeout) {
            result.file = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        return result.file
    }

    func testImageIsSavedWithItsExtensionAndNoTokenIsSent() throws {
        let file = try XCTUnwrap(download("ok"))
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(try Data(contentsOf: file), Data("image".utf8))
        XCTAssertEqual(file.pathExtension, "png")
        XCTAssertNil(FileStubURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"))
    }

    func testBadResponsesGiveNoFile() throws {
        for name in ["missing", "empty", "declared-large", "large"] {
            XCTAssertNil(try download(name), name)
        }
    }

    func testRedirectsAreNotFollowed() throws {
        XCTAssertNil(try download("redirect"))
        XCTAssertEqual(FileStubURLProtocol.requests.compactMap(\.url?.host), ["ntfy.sh"])
    }

    func testSlowDownloadIsGivenUp() throws {
        XCTAssertNil(try download("hang", timeout: 0.3))
    }
}

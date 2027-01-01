// SPDX-FileCopyrightText: 2026 The ntfy-macos contributors
// SPDX-License-Identifier: MIT

import Foundation

/// An image attached to a message that can be shown in its notification.
///
/// Only files stored on the ntfy server the message came from are downloaded without a click.
/// Any other URL is chosen by the sender, who would learn this Mac's IP address from the request.
struct AttachmentPreview: Equatable {
    /// Largest image macOS shows in a notification.
    static let maxSize = 10 * 1024 * 1024

    /// Image types macOS shows in a notification, with their file extensions.
    private static let fileExtensions = ["image/jpeg": "jpg", "image/png": "png", "image/gif": "gif"]

    let url: URL
    let fileExtension: String

    /// Returns nil if the message has no image that may be downloaded.
    /// - Parameter serverURL: the server the message came from
    init?(message: NtfyMessage, serverURL: String?, now: Date = Date()) {
        guard let attachment = message.attachment, !attachment.isExpired(at: now),
            let fileExtension = attachment.type.flatMap({ Self.fileExtensions[$0.lowercased()] }),
            attachment.size ?? 0 <= Self.maxSize,
            let serverURL, Self.isFile(attachment.url, onServer: serverURL),
            let url = URL(string: attachment.url)
        else {
            return nil
        }
        self.url = url
        self.fileExtension = fileExtension
    }

    /// Whether `fileURL` is an uploaded file (`/file/<id>.<ext>`) of the ntfy server.
    static func isFile(_ fileURL: String, onServer serverURL: String) -> Bool {
        guard let file = URLComponents(string: fileURL), let server = URLComponents(string: serverURL),
            let scheme = file.scheme?.lowercased(), ["http", "https"].contains(scheme),
            scheme == server.scheme?.lowercased(),
            let host = file.host?.lowercased(), !host.isEmpty, host == server.host?.lowercased(),
            file.port ?? defaultPort(scheme) == server.port ?? defaultPort(scheme),
            file.user == nil, file.password == nil, file.query == nil
        else {
            return false
        }
        let basePath = server.path.hasSuffix("/") ? String(server.path.dropLast()) : server.path
        guard file.percentEncodedPath.hasPrefix(basePath) else { return false }
        return file.percentEncodedPath.dropFirst(basePath.count)
            .range(of: #"^/file/[-_A-Za-z0-9]{1,64}(\.[A-Za-z0-9]{1,16})?$"#, options: .regularExpression) != nil
    }

    private static func defaultPort(_ scheme: String) -> Int {
        scheme == "https" ? 443 : 80
    }
}

/// Downloads one preview image into a temporary file. It sends no token, as ntfy serves uploaded
/// files without one, refuses redirects, and stops at the size limit.
///
/// `@unchecked Sendable` is safe because the state is only used on the session's serial delegate queue.
final class AttachmentDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// The notification waits for the image, so a slow download is given up.
    static let timeout: TimeInterval = 5

    private let preview: AttachmentPreview
    private let maxSize: Int
    private let completion: @Sendable (URL?) -> Void
    private var data = Data()

    private init(preview: AttachmentPreview, maxSize: Int, completion: @escaping @Sendable (URL?) -> Void) {
        self.preview = preview
        self.maxSize = maxSize
        self.completion = completion
    }

    /// Calls `completion` once, with the downloaded file or nil. The caller owns the file.
    static func start(
        _ preview: AttachmentPreview, configuration: URLSessionConfiguration = .ephemeral,
        maxSize: Int = AttachmentPreview.maxSize, timeout: TimeInterval = AttachmentDownload.timeout,
        completion: @escaping @Sendable (URL?) -> Void
    ) {
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        let download = AttachmentDownload(preview: preview, maxSize: maxSize, completion: completion)
        let session = URLSession(configuration: configuration, delegate: download, delegateQueue: nil)
        session.dataTask(with: preview.url).resume()
        session.finishTasksAndInvalidate()
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let isOK = (response as? HTTPURLResponse)?.statusCode == 200
        completionHandler(isOK && response.expectedContentLength <= Int64(maxSize) ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        self.data.append(data)
        if self.data.count > maxSize {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            Log.error("Failed to download attachment preview: \(error.localizedDescription)")
            completion(nil)
            return
        }
        guard (task.response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty, data.count <= maxSize else {
            Log.error("No attachment preview: unexpected response from the server")
            completion(nil)
            return
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(preview.fileExtension)")
        do {
            try data.write(to: file)
            completion(file)
        } catch {
            Log.error("Failed to save attachment preview: \(error)")
            completion(nil)
        }
    }
}

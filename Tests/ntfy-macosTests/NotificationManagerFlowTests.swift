// SPDX-FileCopyrightText: 2026 The ntfy-macos contributors
// SPDX-License-Identifier: MIT

import AppKit
@preconcurrency import UserNotifications
import XCTest

@testable import ntfy_macos

/// Records what NotificationManager asks of the notification center.
final class FakeNotificationCenter: NotificationCenterClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [UNNotificationRequest] = []
    private var _categories: Set<UNNotificationCategory> = []
    private(set) var badgeClears = 0
    var status: UNAuthorizationStatus = .authorized
    var grant = true
    var addError: Error?
    /// Refuses notifications with a preview, as the system does when it can't read the image.
    var refusesPreviews = false
    private var _delivered: [String: UNNotificationContent] = [:]
    private var heldQueries: [@Sendable () -> Void]?

    /// Notifications on screen, by identifier.
    var delivered: [String: UNNotificationContent] {
        lock.lock()
        defer { lock.unlock() }
        return _delivered
    }

    /// Leaves `deliveredContent` queries unanswered until `answerQueries()`.
    func holdQueries() {
        lock.lock()
        heldQueries = []
        lock.unlock()
    }

    func answerQueries() {
        lock.lock()
        let held = heldQueries ?? []
        heldQueries = nil
        lock.unlock()
        for answer in held { answer() }
    }

    func deliveredContent(identifier: String, completion: @escaping @Sendable (UNNotificationContent?) -> Void) {
        let answer: @Sendable () -> Void = { completion(self.delivered[identifier]) }
        lock.lock()
        let isHeld = heldQueries != nil
        if isHeld { heldQueries?.append(answer) }
        lock.unlock()
        if !isHeld { answer() }
    }

    func removeDelivered(identifier: String) {
        lock.lock()
        _delivered[identifier] = nil
        lock.unlock()
    }

    var requests: [UNNotificationRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }
    var categories: Set<UNNotificationCategory> {
        lock.lock()
        defer { lock.unlock() }
        return _categories
    }

    func add(_ request: UNNotificationRequest, completion: @escaping @Sendable (Error?) -> Void) {
        if refusesPreviews, request.content.attachments.contains(where: { $0.identifier == "preview" }) {
            completion(NSError(domain: "test", code: 2))
            return
        }
        lock.lock()
        _requests.append(request)
        if addError == nil { _delivered[request.identifier] = request.content }
        lock.unlock()
        completion(addError)
    }

    func notificationCategories(completion: @escaping @Sendable (Set<UNNotificationCategory>) -> Void) {
        completion(categories)
    }

    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        lock.lock()
        _categories = categories
        lock.unlock()
    }

    func authorizationStatus(completion: @escaping @Sendable (UNAuthorizationStatus) -> Void) {
        completion(status)
    }

    func requestAuthorization(completion: @escaping @Sendable (Bool, Error?) -> Void) {
        completion(grant, nil)
    }

    func clearBadge() {
        lock.lock()
        badgeClears += 1
        lock.unlock()
    }
}

/// Records script runner calls instead of running anything.
final class RecordingScriptRunner: ScriptRunnerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }
    private func record(_ call: String) {
        lock.lock()
        _calls.append(call)
        lock.unlock()
    }

    func runScript(at path: String, withArgument argument: String?, extraEnv: [String: String]?) {
        record("script \(path) \(argument ?? "")")
    }
    func validateScript(at path: String) -> Bool { true }
    func runShortcut(named shortcutName: String, withInput input: String?) { record("shortcut \(shortcutName) \(input ?? "")") }
    func runAppleScript(source: String) { record("applescript \(source)") }
    func runAppleScriptFile(at path: String) { record("applescript-file \(path)") }
}

/// Collects opened URLs.
final class OpenedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var _urls: [URL] = []
    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return _urls
    }
    func append(_ url: URL) {
        lock.lock()
        _urls.append(url)
        lock.unlock()
    }
}

final class NotificationManagerFlowTests: XCTestCase {
    private var center: FakeNotificationCenter!
    private var opened: OpenedURLs!
    private var runner: RecordingScriptRunner!
    private var manager: NotificationManager!
    private var configPath: String!

    override func setUpWithError() throws {
        center = FakeNotificationCenter()
        opened = OpenedURLs()
        runner = RecordingScriptRunner()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReleaseStubURLProtocol.self]
        let opened = opened!
        manager = NotificationManager(center: center, openURL: { opened.append($0) }, urlSession: URLSession(configuration: configuration))
        manager.setScriptRunner(runner)
        configPath = FileManager.default.temporaryDirectory.appendingPathComponent("notif-flow-\(UUID().uuidString).yml").path
        try loadConfig()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: configPath)
    }

    private func loadConfig(sound: String = "glass", highSound: String = "critical") throws {
        try """
        notification_sound: \(sound)
        notification_sound_high: \(highSound)
        servers:
          - url: https://notif-flow.invalid
            allowed_domains: [example.com]
            topics:
              - name: alerts
                actions:
                  - title: Run Script
                    type: script
                    path: /tmp/run.sh
                  - title: Open Site
                    type: view
                    url: https://example.com/page
          - url: https://open.invalid
            topics:
              - name: news
        """.write(toFile: configPath, atomically: true, encoding: .utf8)
        try ConfigManager.shared.loadConfig(from: configPath)
    }

    private func message(
        id: String = "m1", topic: String = "alerts", priority: Int? = nil, click: String? = nil, actions: [NtfyMessage.NtfyAction]? = nil
    ) -> NtfyMessage {
        NtfyMessage(
            id: id, time: 1, event: "message", topic: topic, message: "body", title: "Title",
            priority: priority, tags: nil, click: click, actions: actions, attachment: nil, contentType: nil)
    }

    // MARK: - Showing notifications

    func testConfiguredTopicPostsNotificationWithCategory() throws {
        manager.showNotification(for: message(priority: 5), topicConfig: ConfigManager.shared.topicConfig(for: "alerts"))

        let request = try XCTUnwrap(center.requests.first)
        XCTAssertEqual(request.content.title, "Title")
        XCTAssertEqual(request.content.body, "body")
        XCTAssertEqual(request.content.interruptionLevel, .critical)
        XCTAssertEqual(request.content.categoryIdentifier, "topic-alerts-actions")
        XCTAssertEqual(request.content.userInfo["serverUrl"] as? String, "https://notif-flow.invalid")

        let category = try XCTUnwrap(center.categories.first { $0.identifier == "topic-alerts-actions" })
        XCTAssertEqual(category.actions.map(\.identifier), ["action-run-script", "action-open-site"])
    }

    func testMessageActionsRegisterCategoryAndKeepOtherCategories() throws {
        center.setNotificationCategories([UNNotificationCategory(identifier: "existing", actions: [], intentIdentifiers: [])])
        let actions = (0..<6).map {
            NtfyMessage.NtfyAction(
                action: "view", label: "A\($0)", url: "https://example.com/\($0)", method: nil, headers: nil, body: nil, clear: nil)
        }
        manager.showNotification(for: message(topic: "news", actions: actions), topicConfig: ConfigManager.shared.topicConfig(for: "news"))

        let category = try XCTUnwrap(center.categories.first { $0.identifier == "msg-m1-actions" })
        XCTAssertEqual(category.actions.count, NotificationPayload.maxActions)
        XCTAssertTrue(center.categories.contains { $0.identifier == "existing" })
    }

    func testIconSymbolAndFileBecomeAttachments() throws {
        manager.showNotification(for: message(), topicConfig: TopicConfig(name: "alerts", iconSymbol: "bell.fill"))

        let iconFile = FileManager.default.temporaryDirectory.appendingPathComponent("icon-\(UUID().uuidString).png")
        let image = NSImage(size: NSSize(width: 4, height: 4))
        image.lockFocus()
        NSColor.blue.setFill()
        NSRect(x: 0, y: 0, width: 4, height: 4).fill()
        image.unlockFocus()
        let png = NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        try png.write(to: iconFile)
        defer { try? FileManager.default.removeItem(at: iconFile) }
        manager.showNotification(for: message(), topicConfig: TopicConfig(name: "alerts", iconPath: iconFile.path))

        // Unknown symbol and missing file: no attachment, notification still posted
        manager.showNotification(
            for: message(), topicConfig: TopicConfig(name: "alerts", iconPath: "/nonexistent.png", iconSymbol: "not.a.symbol"))

        XCTAssertEqual(center.requests.map(\.content.attachments.count), [1, 1, 0])
    }

    func testNotificationsAreGroupedByServerAndTopic() {
        for topic in ["alerts", "news", "news"] {
            manager.showNotification(for: message(topic: topic), topicConfig: ConfigManager.shared.topicConfig(for: topic))
        }
        manager.showNotification(for: message(topic: "local"), topicConfig: nil)
        XCTAssertEqual(
            center.requests.map(\.content.threadIdentifier),
            ["https://notif-flow.invalid/alerts", "https://open.invalid/news", "https://open.invalid/news", "local/local"])
    }

    func testSameTopicOnTwoServersIsGroupedSeparately() {
        for server in ["https://open.invalid", "https://other.invalid"] {
            manager.showNotification(
                for: message(topic: "news"), topicConfig: ConfigManager.shared.topicConfig(for: "news"), serverURL: server)
            manager.showNotification(for: message(topic: "unknown"), topicConfig: nil, serverURL: server)
        }
        XCTAssertEqual(
            center.requests.map(\.content.threadIdentifier),
            [
                "https://open.invalid/news", "https://open.invalid/unknown",
                "https://other.invalid/news", "https://other.invalid/unknown",
            ])
    }

    func testCopyActionPutsItsTextOnTheClipboard() throws {
        let copied = CallLog()
        let manager = NotificationManager(center: center, copyText: { copied.append($0) })
        let json = #"{"action":"copy","label":"Copy code","value":"123456","clear":false}"#
        let action = try JSONDecoder().decode(NtfyMessage.NtfyAction.self, from: Data(json.utf8))
        manager.showNotification(
            for: message(topic: "news", actions: [action]), topicConfig: ConfigManager.shared.topicConfig(for: "news"))

        let content = try XCTUnwrap(center.requests.first?.content)
        manager.handleResponse(actionIdentifier: "ntfy-action-0", userInfo: content.userInfo)
        XCTAssertEqual(copied.entries, ["123456"])
    }

    // MARK: - Attachment previews

    /// Keeps the previews asked for, until the test answers them.
    private final class PendingPreviews: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [(AttachmentPreview, @Sendable (URL?) -> Void)] = []
        var urls: [String] {
            lock.lock()
            defer { lock.unlock() }
            return pending.map(\.0.url.absoluteString)
        }
        func add(_ preview: AttachmentPreview, _ completion: @escaping @Sendable (URL?) -> Void) {
            lock.lock()
            pending.append((preview, completion))
            lock.unlock()
        }
        func answerNext(_ file: URL?) {
            lock.lock()
            let next = pending.removeFirst()
            lock.unlock()
            next.1(file)
        }
    }

    private func imageMessage(_ id: String, url: String? = nil) -> NtfyMessage {
        NtfyMessage(
            id: id, time: 1, event: "message", topic: "news", message: "body \(id)", title: "Title", priority: nil, tags: nil,
            click: nil, actions: nil,
            attachment: .init(
                name: "a.png", url: url ?? "https://open.invalid/file/\(id).png", type: "image/png", size: 10, expires: nil),
            contentType: nil)
    }

    private func makeImageFile() throws -> URL {
        let image = NSImage(size: NSSize(width: 4, height: 4))
        image.lockFocus()
        NSColor.red.setFill()
        NSRect(x: 0, y: 0, width: 4, height: 4).fill()
        image.unlockFocus()
        let png = try XCTUnwrap(NSBitmapImageRep(data: image.tiffRepresentation!)?.representation(using: .png, properties: [:]))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("preview-\(UUID().uuidString).png")
        try png.write(to: file)
        return file
    }

    func testNotificationWaitsForItsPreviewButOthersDoNot() throws {
        let previews = PendingPreviews()
        manager = NotificationManager(center: center, downloadPreview: { previews.add($0, $1) })
        show(imageMessage("m1"))
        show(sequenceMessage("m2"))
        XCTAssertEqual(previews.urls, ["https://open.invalid/file/m1.png"])
        XCTAssertEqual(center.requests.map(\.content.body), ["body m2"])

        let file = try makeImageFile()
        previews.answerNext(file)
        XCTAssertEqual(center.requests.map(\.content.body), ["body m2", "body m1"])
        XCTAssertEqual(center.requests.last?.content.attachments.map(\.identifier), ["preview"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testNotificationKeepsTheTopicIconWithoutAPreview() throws {
        let previews = PendingPreviews()
        manager = NotificationManager(center: center, downloadPreview: { previews.add($0, $1) })
        center.refusesPreviews = true
        // No download, a file with no image type, and an image macOS refuses
        let notAnImage = FileManager.default.temporaryDirectory.appendingPathComponent("preview-\(UUID().uuidString).nope")
        try Data("text".utf8).write(to: notAnImage)
        let files = [nil, notAnImage, try makeImageFile()]
        for file in files {
            manager.showNotification(
                for: imageMessage("m1"), topicConfig: TopicConfig(name: "news", iconSymbol: "bell.fill"),
                serverURL: "https://open.invalid")
            previews.answerNext(file)
        }
        XCTAssertEqual(center.requests.count, files.count, "no notification is lost")
        for request in center.requests {
            XCTAssertEqual(request.content.attachments.count, 1)
            XCTAssertNotEqual(request.content.attachments.first?.identifier, "preview")
        }
        for file in files.compactMap({ $0 }) {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "\(file.lastPathComponent) is cleaned up")
        }
    }

    func testIconReplacedByAPreviewIsCleanedUpUnlessItIsTheUsersFile() throws {
        func temporaryImages() throws -> Set<String> {
            Set(
                try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter {
                    $0.hasSuffix(".png")
                })
        }
        let previews = PendingPreviews()
        manager = NotificationManager(center: center, downloadPreview: { previews.add($0, $1) })
        let userIcon = try makeImageFile()
        defer { try? FileManager.default.removeItem(at: userIcon) }
        let before = try temporaryImages()

        for topic in [TopicConfig(name: "news", iconSymbol: "bell.fill"), TopicConfig(name: "news", iconPath: userIcon.path)] {
            manager.showNotification(for: imageMessage("m1"), topicConfig: topic, serverURL: "https://open.invalid")
            previews.answerNext(try makeImageFile())
            XCTAssertEqual(center.requests.last?.content.attachments.map(\.identifier), ["preview"])
        }
        XCTAssertEqual(try temporaryImages(), before)
    }

    func testDeleteWaitsForThePreviewOfItsMessage() {
        let previews = PendingPreviews()
        manager = NotificationManager(center: center, downloadPreview: { previews.add($0, $1) })
        show(imageMessage("m1"))
        manager.removeNotification(
            for: sequenceMessage("m2", sequence: "m1", event: "message_delete"), serverURL: "https://open.invalid")
        previews.answerNext(nil)
        XCTAssertEqual(center.requests.count, 1)
        XCTAssertTrue(center.delivered.isEmpty)
    }

    func testImageOnAnotherHostIsNotDownloadedButCanBeOpened() {
        let previews = PendingPreviews()
        manager = NotificationManager(center: center, downloadPreview: { previews.add($0, $1) })
        show(imageMessage("m1", url: "https://elsewhere.invalid/file/m1.png"))
        XCTAssertTrue(previews.urls.isEmpty)
        XCTAssertEqual(center.requests.first?.content.categoryIdentifier, "no-actions-attachment")
        XCTAssertEqual(
            center.categories.first { $0.identifier == "no-actions-attachment" }?.actions.map(\.title), ["Open Attachment"])
    }

    func testSilentTopicPostsNothing() {
        manager.showNotification(for: message(), topicConfig: TopicConfig(name: "alerts", silent: true))
        XCTAssertTrue(center.requests.isEmpty)
    }

    func testUnconfiguredTopicPostsBasicNotification() throws {
        center.addError = NSError(domain: "test", code: 1)  // failures are logged, not thrown
        manager.showNotification(for: message(priority: 1), topicConfig: nil)
        let request = try XCTUnwrap(center.requests.first)
        XCTAssertEqual(request.content.title, "Title")
        XCTAssertEqual(request.content.interruptionLevel, .passive)
        XCTAssertNil(request.content.sound)
    }

    func testConfiguredSoundsAreApplied() throws {
        for (sound, high) in [("none", "default"), ("default", "none"), ("hero", "sosumi")] {
            try loadConfig(sound: sound, highSound: high)
            manager.showNotification(for: message(id: "\(sound)-routine", topic: "news"), topicConfig: nil)
            manager.showNotification(for: message(id: "\(sound)-high", topic: "news", priority: 4), topicConfig: nil)
        }
        let sounds = center.requests.map { $0.content.sound }
        XCTAssertNil(sounds[0], "notification_sound: none")
        XCTAssertNotNil(sounds[1])
        XCTAssertNotNil(sounds[2])
        XCTAssertNil(sounds[3], "notification_sound_high: none")
        XCTAssertNotNil(sounds[4])
        XCTAssertNotNil(sounds[5])
    }

    // MARK: - Sequences

    private func sequenceMessage(
        _ id: String, sequence: String? = nil, event: String = "message", topic: String = "news", priority: Int? = nil
    ) -> NtfyMessage {
        NtfyMessage(
            id: id, time: 1, event: event, topic: topic, message: "body \(id)", title: "Title",
            priority: priority, tags: nil, click: nil, actions: nil, attachment: nil, contentType: nil, sequenceId: sequence)
    }

    private func show(_ message: NtfyMessage, server: String = "https://open.invalid") {
        manager.showNotification(
            for: message, topicConfig: ConfigManager.shared.topicConfig(for: message.topic), serverURL: server)
    }

    func testUpdateSilentlyReplacesTheNotificationOfItsSequence() {
        show(sequenceMessage("m1", sequence: "job"))
        show(sequenceMessage("m2", sequence: "job"))

        XCTAssertEqual(center.delivered.values.map(\.body), ["body m2"])
        XCTAssertNotNil(center.requests[0].content.sound)
        XCTAssertNil(center.requests[1].content.sound)
    }

    func testFirstMessageIdCanBeUsedAsSequenceId() {
        show(sequenceMessage("m1"))
        show(sequenceMessage("m2", sequence: "m1"))
        XCTAssertEqual(center.delivered.values.map(\.body), ["body m2"])
    }

    func testUpdateOfUnconfiguredTopicReplacesItsNotification() {
        show(sequenceMessage("m1", sequence: "job", topic: "unknown"))
        show(sequenceMessage("m2", sequence: "job", topic: "unknown"))
        XCTAssertEqual(center.delivered.values.map(\.body), ["body m2"])
    }

    func testSequencesOfOtherServersAndTopicsAreKeptApart() {
        show(sequenceMessage("m1", sequence: "job"))
        show(sequenceMessage("m2", sequence: "job"), server: "https://other.invalid")
        show(sequenceMessage("m3", sequence: "job", topic: "alerts"))
        XCTAssertEqual(center.delivered.count, 3)
    }

    func testUpdateIsAudibleWhenItsPriorityIsHigher() {
        show(sequenceMessage("m1", sequence: "job"))
        show(sequenceMessage("m2", sequence: "job", priority: 5))
        show(sequenceMessage("m3", sequence: "job", priority: 5))
        XCTAssertEqual(center.requests.map { $0.content.sound != nil }, [true, true, false])
    }

    func testUpdateIsAudibleOnceThePreviousNotificationIsGone() {
        show(sequenceMessage("m1", sequence: "job"))
        center.removeDelivered(identifier: center.requests[0].identifier)
        show(sequenceMessage("m2", sequence: "job"))
        XCTAssertNotNil(center.requests[1].content.sound)
    }

    func testClearAndDeleteRemoveOnlyTheirSequence() {
        for event in ["message_clear", "message_delete"] {
            show(sequenceMessage("m1", sequence: "job"))
            show(sequenceMessage("m2"))
            manager.removeNotification(
                for: sequenceMessage("m3", sequence: "job", event: event), serverURL: "https://open.invalid")
            XCTAssertEqual(center.delivered.values.map(\.body), ["body m2"], event)
        }
    }

    func testRemovalWaitsForThePostInProgress() {
        for first in [sequenceMessage("m1"), sequenceMessage("m2", sequence: "m1")] {
            let posted = center.requests.count
            center.holdQueries()
            show(first)
            manager.removeNotification(
                for: sequenceMessage("m3", sequence: "m1", event: "message_delete"), serverURL: "https://open.invalid")
            center.answerQueries()
            XCTAssertEqual(center.requests.count, posted + 1)
            XCTAssertTrue(center.delivered.isEmpty)
        }
    }

    func testFailedUpdateDoesNotBlockTheNextOne() {
        center.addError = NSError(domain: "test", code: 1)
        show(sequenceMessage("m1", sequence: "job"))
        center.addError = nil
        show(sequenceMessage("m2", sequence: "job"))
        XCTAssertEqual(center.delivered.values.map(\.body), ["body m2"])
    }

    func testUpdateAndTestNotifications() throws {
        manager.showUpdateNotification(version: "v9.0.0")
        manager.showTestNotification(topic: "alerts")
        XCTAssertEqual(center.requests.first?.identifier, "update-v9.0.0")
        XCTAssertEqual(center.requests.first?.content.userInfo["updateAvailable"] as? Bool, true)
        XCTAssertEqual(center.requests.last?.content.title, "Test Notification")
    }

    func testClearCategories() {
        center.setNotificationCategories([UNNotificationCategory(identifier: "x", actions: [], intentIdentifiers: [])])
        manager.clearCategories()
        XCTAssertTrue(center.categories.isEmpty)
    }

    // MARK: - Authorization

    func testAuthorization() {
        for (status, grant, expected) in [
            (UNAuthorizationStatus.authorized, false, true), (.denied, true, false), (.notDetermined, true, true),
            (.notDetermined, false, false),
        ] {
            center.status = status
            center.grant = grant
            let done = expectation(description: "\(status.rawValue)")
            manager.requestAuthorization { granted, _ in
                XCTAssertEqual(granted, expected, "status \(status.rawValue), grant \(grant)")
                done.fulfill()
            }
            wait(for: [done], timeout: 2)
        }

        center.status = .provisional
        let status = expectation(description: "status")
        manager.getAuthorizationStatus {
            XCTAssertEqual($0, .provisional)
            status.fulfill()
        }
        wait(for: [status], timeout: 2)
    }

    // MARK: - Responses

    private func waitForMainQueue() {
        let drained = expectation(description: "main queue")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
    }

    func testClickOpensServerTopicPageAndClearsBadge() {
        manager.handleResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: [
                "topic": "news", "serverUrl": "https://open.invalid", "isCustomClickUrl": false,
            ])
        XCTAssertEqual(opened.urls, [URL(string: "https://open.invalid/news")!])
        XCTAssertEqual(center.badgeClears, 1)
    }

    func testURLsRefusedByServerPolicyAreNotOpened() {
        // "alerts" only allows example.com
        manager.handleResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: [
                "topic": "alerts", "serverUrl": "https://evil.com", "isCustomClickUrl": true,
            ])
        manager.handleResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: [
                "topic": "alerts", "serverUrl": "file:///etc/passwd", "isCustomClickUrl": true,
            ])
        XCTAssertTrue(opened.urls.isEmpty)
    }

    func testDismissDoesNothingButClearsBadge() {
        manager.handleResponse(
            actionIdentifier: UNNotificationDismissActionIdentifier, userInfo: ["topic": "alerts", "serverUrl": "https://example.com"])
        XCTAssertTrue(opened.urls.isEmpty)
        XCTAssertEqual(center.badgeClears, 1)
    }

    func testClickOnUpdateNotificationShowsInstructionsOnMainActor() {
        // StatusBarController.shared has no update in tests, so showing the
        // instructions returns before opening an alert.
        manager.handleResponse(actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: ["updateAvailable": true])
        manager.handleResponse(actionIdentifier: UNNotificationDismissActionIdentifier, userInfo: ["updateAvailable": true])

        let ran = expectation(description: "Main actor work done")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { ran.fulfill() }
        wait(for: [ran], timeout: 2.0)

        XCTAssertTrue(opened.urls.isEmpty)
        XCTAssertTrue(runner.calls.isEmpty)
        XCTAssertEqual(center.badgeClears, 2)
    }

    func testURLsWithoutSchemeOrHostAreRefused() {
        // "news" allows http(s) on any domain; "alerts" only example.com
        manager.perform(.openURL(URL(string: "relative/page")!), topic: "news")
        manager.perform(.openURL(URL(string: "https:no-host")!), topic: "alerts")
        XCTAssertTrue(opened.urls.isEmpty)
    }

    func testResponseWithoutTopicStillClearsBadge() {
        manager.handleResponse(actionIdentifier: UNNotificationDismissActionIdentifier, userInfo: [:])
        XCTAssertTrue(opened.urls.isEmpty)
        XCTAssertEqual(center.badgeClears, 1)
    }

    func testConfigActionsRunThroughScriptRunnerOrOpenURL() {
        manager.handleResponse(actionIdentifier: "action-run-script", userInfo: ["topic": "alerts", "messageBody": "hello"])
        manager.handleResponse(actionIdentifier: "action-open-site", userInfo: ["topic": "alerts"])
        XCTAssertEqual(runner.calls, ["script /tmp/run.sh hello"])
        XCTAssertEqual(opened.urls, [URL(string: "https://example.com/page")!])
    }

    func testRunnerActionsAreDispatched() {
        let manager = self.manager!
        let topic = TopicConfig(
            name: "t",
            actions: [
                NotificationAction(title: "S", type: "shortcut", name: "Lights"),
                NotificationAction(title: "I", type: "applescript", script: "beep"),
                NotificationAction(title: "F", type: "applescript", path: "/tmp/a.scpt"),
            ])
        for title in ["S", "I", "F"] {
            let action = NotificationResponseAction.forAction(
                identifier: NotificationPayload.configActionIdentifier(forTitle: title),
                userInfo: ["messageBody": "in"],
                topicConfig: topic
            )
            manager.perform(action, topic: "t")
        }
        manager.perform(.none, topic: "t")
        XCTAssertEqual(runner.calls, ["shortcut Lights in", "applescript beep", "applescript-file /tmp/a.scpt"])
    }

    func testHttpMessageActionSendsRequest() {
        ReleaseStubURLProtocol.stub(status: 204, body: "")
        let details = #"{"method": "PUT", "url": "https://example.com/ack", "body": "ok"}"#
        manager.handleResponse(
            actionIdentifier: "ntfy-action-0",
            userInfo: [
                "topic": "alerts",
                "actionTypes": ["ntfy-action-0": "http"],
                "actionDetailsJson": ["ntfy-action-0": details],
            ])

        let deadline = Date().addingTimeInterval(5)
        while ReleaseStubURLProtocol.lastRequest == nil, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(ReleaseStubURLProtocol.lastRequest?.httpMethod, "PUT")
        XCTAssertEqual(ReleaseStubURLProtocol.lastRequest?.url?.absoluteString, "https://example.com/ack")
        waitForMainQueue()
    }
}

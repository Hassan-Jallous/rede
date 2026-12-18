// CorrectionField.swift
// Accessibility events only for the recipient of the most recent dictation.
// No keyboard hook, clipboard monitoring, or access to background editors.
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine

enum CorrectionSample: Sendable {
    case value(String, caret: Int?)
    case unavailable
    case left
}

@MainActor
protocol CorrectionFieldReading: AnyObject {
    var signal: ((Bool) -> Void)? { get set }
    func sample() async -> CorrectionSample
    func stop()
}

@MainActor
final class CorrectionField: CorrectionFieldReading {
    private let pid: pid_t
    private let reader: Reader
    private var subscriptions = Set<AnyCancellable>()
    private var listener: Listener?
    private var stopped = false
    private static var recipients: [ObjectIdentifier: @MainActor (String) -> Void] = [:]
    var signal: ((Bool) -> Void)?

    init(pid: pid_t) {
        self.pid = pid
        let electron = NSRunningApplication(processIdentifier: pid).map {
            AccessibilityTextReader.shouldRequestManualAccessibility(for: $0)
        } ?? false
        reader = Reader(pid: pid, electron: electron)
        let center = NSWorkspace.shared.notificationCenter
        center.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.processIdentifier != pid { self?.signal?(true) }
            }
            .store(in: &subscriptions)
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            center.publisher(for: name).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.signal?(true) }.store(in: &subscriptions)
        }
    }

    func sample() async -> CorrectionSample {
        guard !stopped, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return .left }
        let reading = await reader.next()
        guard !stopped, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return .left }
        if let listener = reading.1 {
            self.listener = listener
            Self.recipients[ObjectIdentifier(listener.observer)] = { [weak self] notification in
                let end = [
                    kAXUIElementDestroyedNotification, kAXFocusedWindowChangedNotification,
                    kAXSelectedRowsChangedNotification, kAXFocusedUIElementChangedNotification,
                ].contains(notification)
                self?.signal?(end)
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(listener.observer), .commonModes)
        }
        return reading.0
    }

    func stop() {
        stopped = true
        signal = nil
        subscriptions.removeAll()
        if let listener {
            Self.recipients.removeValue(forKey: ObjectIdentifier(listener.observer))
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(listener.observer), .commonModes)
            self.listener = nil
        }
    }

    /// Immutable Core Foundation reference, registered on the reader's queue
    /// before being installed exclusively on the main run loop.
    private struct Listener: @unchecked Sendable {
        let observer: AXObserver

        static func make(pid: pid_t, field: AXUIElement, window: AXUIElement?) -> Listener? {
            var ref: AXObserver?
            let status = AXObserverCreate(pid, { observer, _, notification, _ in
                let key = ObjectIdentifier(observer)
                let name = notification as String
                MainActor.assumeIsolated { CorrectionField.recipients[key]?(name) }
            }, &ref)
            guard status == .success, let ref else { return nil }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.1)
            for name in [kAXValueChangedNotification, kAXSelectedTextChangedNotification, kAXUIElementDestroyedNotification] {
                AXObserverAddNotification(ref, field, name as CFString, nil)
            }
            for name in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification] {
                AXObserverAddNotification(ref, app, name as CFString, nil)
            }
            if let window {
                AXObserverAddNotification(ref, window, kAXTitleChangedNotification as CFString, nil)
            }
            // Notes can reuse its editor and its window across sidebar selections.
            if NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.Notes" {
                AXObserverAddNotification(ref, app, kAXSelectedRowsChangedNotification as CFString, nil)
            }
            return Listener(observer: ref)
        }
    }

    /// All mutable state and all AX reads are confined to this serial queue.
    /// The identity checks run before fetching a field value again.
    private final class Reader: @unchecked Sendable {
        private let queue = DispatchQueue(label: "local.vocamac.live.corrections", qos: .userInitiated)
        private let pid: pid_t
        private var field: AXUIElement?
        private var window: AXUIElement?
        private var document: Int?

        private var mayRequestTree: Bool

        init(pid: pid_t, electron: Bool) {
            self.pid = pid
            mayRequestTree = electron
        }

        func next() async -> (CorrectionSample, Listener?) {
            await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: self.read()) }
            }
        }

        private func read() -> (CorrectionSample, Listener?) {
            guard !IsSecureEventInputEnabled() else { return (.left, nil) }
            if mayRequestTree {
                mayRequestTree = false
                _ = AccessibilityTextReader.requestManualAccessibility(processID: pid)
            }
            guard let current = AccessibilityTextReader.focusedTextElement(processID: pid) else {
                return (field == nil ? .unavailable : .left, nil)
            }
            if let field, !CFEqual(field, current) { return (.left, nil) }
            guard let role = attribute(current, kAXRoleAttribute) as? String,
                  ["AXTextField", "AXTextArea", "AXComboBox", "AXTextView"].contains(role),
                  attribute(current, kAXSubroleAttribute) as? String != "AXSecureTextField" else { return (.left, nil) }
            let owner = AXCast.element(attribute(current, kAXWindowAttribute))
            if let window, owner.map({ CFEqual($0, window) }) != true { return (.left, nil) }
            // Read promptly on value change, before checking slower document metadata.
            let contents = AccessibilityTextReader.value(of: current)
            let page = documentKey(current, window: owner)
            if field != nil && page != document { return (.left, nil) }
            var listener: Listener?
            if field == nil {
                field = current
                window = owner
                document = page
                listener = Listener.make(pid: pid, field: current, window: owner)
            }
            guard let value = contents else { return (.unavailable, listener) }
            let caret = AccessibilityTextReader.caretLocation(of: current).flatMap { offset -> Int? in
                guard offset >= 0 && offset <= value.utf16.count else { return nil }
                return value.distance(from: value.startIndex, to: String.Index(utf16Offset: offset, in: value))
            }
            return (.value(value, caret: caret), listener)
        }

        private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &ref) == .success else { return nil }
            return ref
        }

        /// Never keep URLs. A window title is not a reliable identity because
        /// editing the first line of a note can change it.
        private func documentKey(_ current: AXUIElement, window: AXUIElement?) -> Int? {
            for element in [current, window].compactMap({ $0 }) {
                if let doc = attribute(element, kAXDocumentAttribute) { return Int(bitPattern: CFHash(doc)) }
            }
            return AccessibilityTextReader.documentURL(processID: pid)?.hashValue
        }
    }
}

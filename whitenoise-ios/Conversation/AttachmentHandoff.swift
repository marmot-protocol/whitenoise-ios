import Foundation
import MarmotKit
import os
import Synchronization
import UniformTypeIdentifiers

/// MDK's handoff release, narrowed so release retries can be tested without a runtime.
nonisolated protocol AttachmentHandoffReleasing: Sendable {
    func releaseAttachmentHandoff(lease: String) async throws
}

extension Marmot: AttachmentHandoffReleasing {}

/// Releases through whichever runtime is open when the release runs. Leases are
/// process-wide, but a background suspend closes the runtime that opened one.
nonisolated struct LiveRuntimeHandoffReleaser: AttachmentHandoffReleasing {
    /// No open runtime yet, as while the app is suspended; a later attempt finds one.
    struct Unavailable: Error {}

    let live: @Sendable () async -> (any AttachmentHandoffReleasing)?

    func releaseAttachmentHandoff(lease: String) async throws {
        guard let runtime = await live() else { throw Unavailable() }
        try await runtime.releaseAttachmentHandoff(lease: lease)
    }
}

/// A private plaintext copy MDK lent for an OS surface such as the share sheet.
/// Release it when the surface completes or dismisses. Release is idempotent, and
/// dropping the last reference releases as a backstop.
nonisolated final class AttachmentHandoffLease: Sendable {
    let url: URL
    let target: AttachmentLocalTargetFfi?
    /// The type the sender declared, which nothing checks against the bytes or `url`'s extension.
    let declaredMediaType: String?
    /// MDK's byte-verified attachment classification, when available.
    let verification: AttachmentVerificationFfi?
    private let lease: String
    private let releaser: any AttachmentHandoffReleasing
    private let isReleased = Mutex(false)

    init(lease: String, path: String, target: AttachmentLocalTargetFfi? = nil, declaredMediaType: String? = nil,
         verification: AttachmentVerificationFfi? = nil,
         releaser: any AttachmentHandoffReleasing) {
        self.target = target
        self.declaredMediaType = declaredMediaType
        self.verification = verification
        url = URL(fileURLWithPath: path, isDirectory: false)
        self.lease = lease
        self.releaser = releaser
    }

    convenience init(_ handoff: AttachmentHandoffFfi, target: AttachmentLocalTargetFfi? = nil, releaser: any AttachmentHandoffReleasing) {
        self.init(lease: handoff.lease, path: handoff.path, target: target, declaredMediaType: handoff.mediaType,
                  verification: handoff.verification, releaser: releaser)
    }

    /// MDK writes the copy owner-only under the default Data Protection class, which
    /// stays readable once the device locks. Raise it to complete before an OS surface
    /// sees `url`; a copy that cannot be protected is released instead of shared.
    func protect() throws {
        do {
            let files = FileManager.default
            try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            let applied = try files.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType
            guard Self.isComplete(applied) else { throw AttachmentHandoffFailure.unprotected }
        } catch {
            release()
            throw AttachmentHandoffFailure.unprotected
        }
    }

    /// The simulator ignores Data Protection: setting a class is a no-op and none is reported.
    static let dataProtectionEnforced: Bool = {
        #if targetEnvironment(simulator)
        return false
        #else
        return true
        #endif
    }()

    static func isComplete(_ applied: FileProtectionType?, enforced: Bool = dataProtectionEnforced) -> Bool {
        applied == .complete || (!enforced && applied == nil)
    }

    /// Deletes the copy; never use `url` afterwards. Returns nil when already released.
    @discardableResult
    func release() -> Task<AttachmentHandoffRelease.Outcome, Never>? {
        let isFirst = isReleased.withLock { released in
            defer { released = true }
            return !released
        }
        guard isFirst else { return nil }
        let lease = lease, releaser = releaser
        // Nobody cancels this task: the copy holds plaintext until MDK deletes it.
        return Task.detached(priority: .utility) {
            await AttachmentHandoffRelease.run(lease: lease, using: releaser)
        }
    }

    deinit { release() }
}

nonisolated enum AttachmentHandoffRelease {
    enum Outcome: Equatable, Sendable {
        case released
        /// A malformed lease, which no retry fixes.
        case rejected
        /// Still not released after every attempt; MDK wipes it on the next process start.
        case abandoned
    }

    static let maxAttempts = 10

    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.ipf.whitenoise",
        category: "attachment-handoff"
    )

    /// MDK keeps a copy it could not delete leased (`Io`). A runtime that closed under
    /// the call, or none open yet, is retried against the next open runtime.
    static func isRetryable(_ error: Error) -> Bool {
        if case MarmotKitError.Io = error { return true }
        if case MarmotKitError.StorageClosed = error { return true }
        return error is LiveRuntimeHandoffReleaser.Unavailable
    }

    /// Doubles from 250 ms up to 30 s, about 90 s of foreground time in all, long
    /// enough for a resumed app to reopen its runtime.
    static func retryDelay(afterAttempt attempt: Int) -> Duration {
        min(.milliseconds(250 * (1 << min(max(attempt - 1, 0), 7))), .seconds(30))
    }

    static func run(
        lease: String,
        using releaser: some AttachmentHandoffReleasing,
        sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) async -> Outcome {
        for attempt in 1...maxAttempts {
            do {
                try await releaser.releaseAttachmentHandoff(lease: lease)
                return .released
            } catch {
                guard isRetryable(error) else {
                    log.error("Attachment handoff release rejected: \(String(describing: type(of: error)), privacy: .public)")
                    return .rejected
                }
                if attempt < maxAttempts { await sleep(retryDelay(afterAttempt: attempt)) }
            }
        }
        log.error("Attachment handoff copy still not released after \(maxAttempts, privacy: .public) attempts")
        return .abandoned
    }
}

/// Why a document could not be handed to the share sheet.
nonisolated enum AttachmentHandoffFailure: LocalizedError, Equatable {
    /// MDK holds no local copy, even after the tap's download settled.
    case notHeldLocally
    /// No room for the plaintext copy beyond MDK's disk reserve.
    case storageFull
    /// The copy could not be given complete file protection, so it was released.
    case unprotected

    var errorDescription: String? {
        switch self {
        case .notHeldLocally: L10n.string("This attachment is not ready yet.")
        case .storageFull: L10n.string("This device is out of storage. Free up some space and try again.")
        case .unprotected: L10n.string("Please try again.")
        }
    }
}

/// Where a shared document's file comes from. The original slot wins whenever the row
/// has one, even while the host still holds this device's own send in memory.
nonisolated enum AttachmentHandoffSource: Equatable {
    case target(AttachmentLocalTargetFfi)
    case hint(AttachmentSourceHint)
    /// No slot: an unsent draft, whose bytes only the host has.
    case none

    init(_ media: MessageMediaAttachment) {
        if let target = media.localTarget {
            self = .target(target)
        } else if let hint = media.sourceHint {
            self = .hint(hint)
        } else {
            self = .none
        }
    }

    func matches(_ opened: AttachmentLocalTargetFfi) -> Bool {
        switch self {
        case .target(let target): target == opened
        case .hint(let hint): hint.messageID == opened.messageIdHex && hint.slot == opened.attachmentIndex
        case .none: false
        }
    }
}

nonisolated enum AttachmentHandoffOpening {
    /// Opens from retained bytes first so a held document never passes through app
    /// memory. A miss returns nil when the host still has the bytes (this device's
    /// own send), and otherwise waits for the tap's download before one more attempt.
    static func open<Handoff>(
        handoff: () async throws -> Handoff?,
        hostHasBytes: Bool,
        acquire: () async throws -> Void
    ) async throws -> Handoff? {
        if let opened = try await handoff() { return opened }
        if hostHasBytes { return nil }
        try await acquire()
        guard let opened = try await handoff() else { throw AttachmentHandoffFailure.notHeldLocally }
        return opened
    }

    /// A copy cancelled through its control surfaces as an invalid-media error.
    static func failure(for error: Error, controlCancelled: Bool) -> Error {
        if controlCancelled { return CancellationError() }
        if case MarmotKitError.StorageFull = error { return AttachmentHandoffFailure.storageFull }
        return error
    }

    /// Awaits `call` in a task nobody cancels: cancelling a task awaiting
    /// `openAttachmentHandoff` can drop a finished lease, so a cancelled caller
    /// cancels through `control` instead.
    static func shielded<T: Sendable>(
        cancel: @escaping @Sendable () -> Void,
        _ call: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let task = Task.detached(priority: .userInitiated) { try await call() }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            cancel()
        }
    }
}

/// A file for the share sheet: MDK's leased copy, or the host's own export of bytes
/// MDK has no slot for or does not hold (an outgoing draft or send).
struct AttachmentShareFile: Identifiable {
    let id = UUID()
    let url: URL
    let lease: AttachmentHandoffLease?
    /// Why the user should look again before other apps open a received file.
    /// The host's own exports are the user's bytes and carry none.
    let warning: AttachmentHandoffWarning?

    init(lease: AttachmentHandoffLease) {
        url = lease.url
        self.lease = lease
        warning = AttachmentHandoffWarning(
            fileURL: lease.url,
            declaredMediaType: lease.declaredMediaType,
            verification: lease.verification
        )
    }

    init(hostURL: URL) {
        url = hostURL
        lease = nil
        warning = nil
    }

    private init(url: URL, lease: AttachmentHandoffLease?, warning: AttachmentHandoffWarning?) {
        self.url = url
        self.lease = lease
        self.warning = warning
    }

    /// Attaches a fallback confirmation warning (such as Lockdown Mode PDF
    /// handoff) when no higher-severity file or mismatch warning is already present.
    func withFallbackWarning(_ fallback: AttachmentHandoffWarning) -> AttachmentShareFile {
        guard warning == nil else { return self }
        return AttachmentShareFile(url: url, lease: lease, warning: fallback)
    }

    /// Applies the Lockdown Mode PDF confirmation policy to leased received
    /// attachments without replacing any higher-severity warning. Host-only
    /// exports (unsent own drafts without a lease) carry no warning.
    func applyingLockdownModePolicy(
        isLockdownModeEnabled: Bool,
        additionalHintIsPDF: Bool = false
    ) -> AttachmentShareFile {
        guard isLockdownModeEnabled, warning == nil, let lease else { return self }
        let isPDF = additionalHintIsPDF || AttachmentHandoffWarning.isPDF(
            fileURL: url,
            declaredMediaType: lease.declaredMediaType,
            verification: lease.verification
        )
        return isPDF ? withFallbackWarning(.lockdownModePDF) : self
    }

    /// Call when the share sheet completes or dismisses.
    func finish() { lease?.release() }
}

/// Other apps choose how to open a shared file from its extension. MDK keeps the
/// sender's file name, and nothing checks it against the declared type or the bytes.
nonisolated enum AttachmentHandoffWarning: Equatable {
    /// Opening a file of this kind can install software, run code or change settings.
    case riskyType(fileExtension: String)
    /// The sender declared an image, video, audio, text or PDF, but the extension
    /// names another kind of file, which is how other apps will open it.
    case typeMismatch(fileExtension: String)
    /// MDK inspected the decrypted bytes and found a different kind than the
    /// sender declared.
    case contentMismatch(verifiedKind: AttachmentKindFfi)
    /// In-process PDFKit parsing is disabled while iOS Lockdown Mode is active;
    /// require explicit confirmation before handing the file to another app.
    case lockdownModePDF

    /// Extensions whose files install, run or configure something when opened on
    /// iOS, or on a Mac, PC or Android device the file is passed on to.
    static let riskyExtensions: Set<String> = [
        // iOS and iPadOS
        "mobileconfig", "mobileprovision", "shortcut", "ipa",
        // Web content that runs script where it's opened
        "htm", "html", "xhtml", "shtml", "mht", "mhtml", "webarchive", "svg", "svgz", "js", "hta",
        // macOS
        "app", "pkg", "mpkg", "dmg", "command", "tool", "terminal", "workflow", "action", "scpt", "scptd",
        "applescript", "prefpane", "kext", "plugin", "osax", "appex", "dylib", "webloc", "inetloc", "fileloc",
        // Scripts
        "sh", "bash", "zsh", "csh", "ksh", "fish", "py", "pl", "rb", "php", "jar",
        // Windows
        "exe", "msi", "msix", "appx", "bat", "cmd", "com", "scr", "pif", "cpl", "msc", "dll", "lnk", "url",
        "reg", "ps1", "psm1", "vbs", "vbe", "jse", "wsf", "wsh", "iso", "img", "vhd", "vhdx",
        // Android and Linux
        "apk", "apks", "aab", "xapk", "deb", "rpm", "appimage", "run", "desktop",
        // Office documents that can carry macros
        "docm", "dotm", "xlsm", "xltm", "xlam", "pptm", "potm", "ppam",
    ]

    init?(fileURL: URL, declaredMediaType: String?, verification: AttachmentVerificationFfi? = nil) {
        let fileExtension = fileURL.pathExtension.lowercased()
        if let verification {
            let label = fileExtension.isEmpty ? verification.kind.displayExtension : fileExtension
            if verification.openClass == .runsCode {
                self = .riskyType(fileExtension: label)
                return
            }
            if verification.declaredMatch == .differs {
                self = .contentMismatch(verifiedKind: verification.kind)
                return
            }
        }
        guard !fileExtension.isEmpty else { return nil }
        if Self.riskyExtensions.contains(fileExtension) {
            self = .riskyType(fileExtension: fileExtension)
            return
        }
        guard let declaredMediaType, let family = Self.family(ofDeclared: declaredMediaType),
              let opensAs = UTType(filenameExtension: fileExtension), opensAs.isDeclared,
              !opensAs.conforms(to: family)
        else { return nil }
        self = .typeMismatch(fileExtension: fileExtension)
    }

    /// True when the attachment may be opened or parsed as a PDF based on MDK's
    /// byte-verified kind, the handed-off filename extension, or declared PDF
    /// MIME types (including non-standard `application/x-pdf`).
    static func isPDF(
        fileURL: URL,
        declaredMediaType: String?,
        verification: AttachmentVerificationFfi? = nil
    ) -> Bool {
        if verification?.kind == .pdf {
            return true
        }
        if fileURL.pathExtension.lowercased() == "pdf" {
            return true
        }
        guard let declaredMediaType else { return false }
        let canonical = MediaAttachmentPolicy.canonicalMediaType(declaredMediaType)
        return canonical == "application/pdf" || canonical == "application/x-pdf"
    }

    /// The kind of file a declared type promises, for the types the app presents
    /// as something specific. Other declared types promise nothing to compare.
    private static func family(ofDeclared mediaType: String) -> UTType? {
        let canonical = MediaAttachmentPolicy.canonicalMediaType(mediaType)
        if canonical.hasPrefix("image/") { return .image }
        // An audio/mp4 voice note may carry a movie extension, so audio and video
        // are one family.
        if canonical.hasPrefix("video/") || canonical.hasPrefix("audio/") { return .audiovisualContent }
        if canonical.hasPrefix("text/") { return .text }
        if canonical == "application/pdf" { return .pdf }
        return nil
    }
}

nonisolated extension AttachmentKindFfi {
    var isImage: Bool {
        switch self {
        case .jpeg, .png, .gif, .webp, .heic, .avif: true
        default: false
        }
    }

    /// The `UTType` permitted for automatic ImageIO decoding when MDK verified
    /// this attachment's bytes, or `nil` for formats that must not decode
    /// automatically (including `.avif`, non-image formats, and `.unknown`).
    var allowedAutomaticImageType: UTType? {
        switch self {
        case .jpeg: .jpeg
        case .png: .png
        case .gif: .gif
        case .webp: .webP
        case .heic: .heic
        default: nil
        }
    }

    var isAudio: Bool {
        switch self {
        case .mp3, .m4a, .ogg, .wave: true
        default: false
        }
    }

    /// Canonical MIME type derived from MDK's byte-verified kind, or `nil` for
    /// `.unknown` so callers can fall back to generic file presentation.
    var verifiedMediaType: String? {
        switch self {
        case .jpeg: "image/jpeg"
        case .png: "image/png"
        case .gif: "image/gif"
        case .webp: "image/webp"
        case .heic: "image/heic"
        case .avif: "image/avif"
        case .mp4: "video/mp4"
        case .mp3: "audio/mpeg"
        case .m4a: "audio/mp4"
        case .ogg: "audio/ogg"
        case .wave: "audio/wav"
        case .pdf: "application/pdf"
        case .plainText: "text/plain"
        case .zip: "application/zip"
        case .apk: "application/vnd.android.package-archive"
        case .executable: "application/octet-stream"
        case .unknown: nil
        }
    }

    var displayExtension: String {
        switch self {
        case .jpeg: "jpg"
        case .png: "png"
        case .gif: "gif"
        case .webp: "webp"
        case .heic: "heic"
        case .avif: "avif"
        case .mp4: "mp4"
        case .mp3: "mp3"
        case .m4a: "m4a"
        case .ogg: "ogg"
        case .wave: "wav"
        case .pdf: "pdf"
        case .plainText: "txt"
        case .zip: "zip"
        case .apk: "apk"
        case .executable: "bin"
        case .unknown: "bin"
        }
    }
}

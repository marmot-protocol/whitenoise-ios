import Foundation
import MarmotKit
import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

extension NostrPublicEventReference {
    nonisolated static func encodeNote(eventIdHex: String) -> String? {
        guard let bytes = testDecodeHex32(eventIdHex),
              let data = NostrProfileReference.convertBits(bytes, from: 8, to: 5, pad: true)
        else { return nil }
        return NostrProfileReference.bech32Encode(hrp: "note", data: data)
    }

    nonisolated static func encodeNevent(
        eventIdHex: String,
        authorPubkeyHex: String? = nil,
        kind: UInt32? = nil,
        relays: [String] = []
    ) -> String? {
        guard let eventBytes = testDecodeHex32(eventIdHex) else { return nil }
        var tlv: [UInt8] = [0, 32] + eventBytes
        for relay in relays {
            let bytes = Array(relay.utf8)
            guard bytes.count <= Int(UInt8.max) else { continue }
            tlv.append(1)
            tlv.append(UInt8(bytes.count))
            tlv.append(contentsOf: bytes)
        }
        if let authorPubkeyHex {
            guard let authorBytes = testDecodeHex32(authorPubkeyHex) else { return nil }
            tlv.append(2)
            tlv.append(32)
            tlv.append(contentsOf: authorBytes)
        }
        if let kind {
            tlv.append(3)
            tlv.append(4)
            tlv.append(contentsOf: testBigEndianBytes(kind))
        }
        guard let data = NostrProfileReference.convertBits(tlv, from: 8, to: 5, pad: true) else { return nil }
        return NostrProfileReference.bech32Encode(hrp: "nevent", data: data)
    }

    nonisolated static func encodeNaddr(
        identifier: String,
        authorPubkeyHex: String,
        kind: UInt32,
        relays: [String] = []
    ) -> String? {
        let idBytes = Array(identifier.utf8)
        guard idBytes.count <= Int(UInt8.max),
              let authorBytes = testDecodeHex32(authorPubkeyHex)
        else { return nil }
        var tlv: [UInt8] = [0, UInt8(idBytes.count)] + idBytes
        for relay in relays {
            let bytes = Array(relay.utf8)
            guard bytes.count <= Int(UInt8.max) else { continue }
            tlv.append(1)
            tlv.append(UInt8(bytes.count))
            tlv.append(contentsOf: bytes)
        }
        tlv.append(2)
        tlv.append(32)
        tlv.append(contentsOf: authorBytes)
        tlv.append(3)
        tlv.append(4)
        tlv.append(contentsOf: testBigEndianBytes(kind))
        guard let data = NostrProfileReference.convertBits(tlv, from: 8, to: 5, pad: true) else { return nil }
        return NostrProfileReference.bech32Encode(hrp: "naddr", data: data)
    }

    nonisolated private static func testBigEndianBytes(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ]
    }

    nonisolated private static func testDecodeHex32(_ hex: String) -> [UInt8]? {
        guard hex.utf8.count == 64 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(32)
        var iterator = hex.utf8.makeIterator()
        while let hi = iterator.next(), let lo = iterator.next() {
            guard let hiVal = testHexNibble(hi), let loVal = testHexNibble(lo) else { return nil }
            bytes.append((hiVal << 4) | loVal)
        }
        return bytes.count == 32 ? bytes : nil
    }

    nonisolated private static func testHexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x61...0x66: byte - 0x61 + 10
        case 0x41...0x46: byte - 0x41 + 10
        default: nil
        }
    }
}

@MainActor
enum NostrPublicEventTestFixtures {
    nonisolated static let sampleEventIDHex = "f05b643c25d66e3b079d20538bb980aa0cc222f03f829552dc4eb3c1d8efefd1"
    nonisolated static let sampleAuthorHex = "1111111111111111111111111111111111111111111111111111111111111111"
    nonisolated static let sampleSlug = "white-noise-in-2026-in-your-words"

    static let validPNGData: Data = {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        return renderer.pngData { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }()

    static func makeEventJSON(
        id: String = sampleEventIDHex,
        pubkey: String = sampleAuthorHex,
        createdAt: Int64 = 1_767_225_600,
        kind: Int = 30_023,
        tags: [[String]],
        content: String
    ) throws -> String {
        let object: [String: Any] = [
            "id": id,
            "pubkey": pubkey,
            "created_at": createdAt,
            "kind": kind,
            "tags": tags,
            "content": content,
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return try #require(String(data: data, encoding: .utf8))
    }

    static func makeSampleNaddr() throws -> String {
        let bech32 = try #require(
            NostrPublicEventReference.encodeNaddr(
                identifier: sampleSlug,
                authorPubkeyHex: sampleAuthorHex,
                kind: 30_023,
                relays: ["wss://relay.example.com"]
            )
        )
        return "nostr:\(bech32)"
    }

    static func makeArticleDocumentWithEightInlineImages(
        coverURL: String,
        bodyImageURLs: [String]
    ) -> MarkdownDocumentFfi {
        var blocks: [MarkdownBlockFfi] = [
            .paragraph(inlines: [
                .text(content: "Opening paragraph with "),
                .link(
                    dest: "https://example.com/report",
                    title: nil,
                    children: [.text(content: "ordinary web link")],
                    classification: .web,
                    verdict: .external(
                        url: "https://example.com/report",
                        displayHost: MarkdownLinkDisplayHostFfi(ascii: "example.com", unicode: "example.com"),
                        confirmationReasons: []
                    )
                ),
                .text(content: " and unsafe image "),
                .image(
                    dest: "http://127.0.0.1/private.png",
                    title: nil,
                    alt: [.text(content: "Unsafe local")],
                    classification: .web
                ),
            ]),
        ]

        for (index, url) in bodyImageURLs.enumerated() {
            blocks.append(
                .paragraph(inlines: [
                    .text(content: "Section \(index + 1) prose."),
                ])
            )
            blocks.append(
                .paragraph(inlines: [
                    .image(
                        dest: url,
                        title: nil,
                        alt: [.text(content: "Diagram \(index + 1)")],
                        classification: .web
                    ),
                ])
            )
        }

        blocks.append(
            .paragraph(inlines: [
                .text(content: "Closing thoughts after all eight figures. Cover URL: \(coverURL)"),
            ])
        )
        return MarkdownDocumentFfi(blocks: blocks, truncated: false, blankLinesBefore: Data())
    }

    static func host(_ root: some View, state: AppState) -> UIViewController {
        UIHostingController(
            rootView: root
                .environment(state)
                .environment(state.toastState)
                .environment(state.navigation)
                .environment(AppAppearanceStore(defaults: IsolatedAccountDefaults.make(), themeApplier: { _ in }))
        )
    }

    static func drainWithTimeout(
        timeout: Duration = TestLatch.defaultTimeout,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ operation: @escaping @MainActor () async -> Void
    ) async throws {
        let done = TestLatch()
        let task = Task { @MainActor in
            await operation()
            done.signal()
        }
        defer { task.cancel() }
        try await done.wait(timeout: timeout, sourceLocation: sourceLocation)
    }
}

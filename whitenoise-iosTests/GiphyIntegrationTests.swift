import Foundation
import ImageIO
import MarmotKit
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import whitenoise_ios

struct GiphyIntegrationTests {
    @MainActor
    @Test func animatedGIFViewHasNoIntrinsicPixelSize() {
        let view = GiphyAnimatedImageUIView(frame: .zero)

        #expect(view.intrinsicContentSize.width == UIView.noIntrinsicMetric)
        #expect(view.intrinsicContentSize.height == UIView.noIntrinsicMetric)
        #expect(view.contentCompressionResistancePriority(for: .horizontal) == .defaultLow)
        #expect(view.contentCompressionResistancePriority(for: .vertical) == .defaultLow)
    }

    @Test func decodedGIFGeometrySurvivesPlaybackTeardown() {
        var geometry = StableGiphyDisplayGeometry(fallbackAspectRatio: 1)

        geometry.record(decodedAspectRatio: 16.0 / 9.0)
        let resolvedAspectRatio = geometry.aspectRatio

        // Playback teardown reports no decoded geometry, so the row keeps its
        // resolved size across visibility-driven stop/start.
        geometry.record(decodedAspectRatio: nil)
        #expect(geometry.aspectRatio == resolvedAspectRatio)
        geometry.record(decodedAspectRatio: .nan)
        #expect(geometry.aspectRatio == resolvedAspectRatio)
    }

    @Test func legacyLookupOnlyRetriesTransientResolutionFailure() {
        #expect(GiphySearchClient.shouldRetryLookup(
            error: HostResolutionGuard.GuardError.resolutionFailed,
            retryCount: 0
        ))
        #expect(!GiphySearchClient.shouldRetryLookup(
            error: HostResolutionGuard.GuardError.resolutionFailed,
            retryCount: 2
        ))
        #expect(!GiphySearchClient.shouldRetryLookup(
            error: HostResolutionGuard.GuardError.resolvesToPrivateAddress,
            retryCount: 0
        ))
        #expect(!GiphySearchClient.shouldRetryLookup(
            error: URLError(.badServerResponse),
            retryCount: 0
        ))
    }

    @Test func animatedGIFReadsDimensionsFromItsFirstFrame() throws {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(
            data,
            UTType.gif.identifier as CFString,
            2,
            nil
        ))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil,
            width: 2,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 8,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 1))
        let firstFrame = try #require(context.makeImage())
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 1))
        let secondFrame = try #require(context.makeImage())
        let frameProperties = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: 0.1,
            ],
        ] as CFDictionary
        CGImageDestinationAddImage(destination, firstFrame, frameProperties)
        CGImageDestinationAddImage(destination, secondFrame, frameProperties)
        #expect(CGImageDestinationFinalize(destination))

        let aspectRatio = try GiphyRemoteMediaLoader.animatedImageAspectRatio(from: data as Data)

        #expect(aspectRatio == 2)
    }

    @Test func buildConfigTreatsMissingAndWhitespaceKeysAsUnavailable() {
        #expect(!GiphyBuildConfig.current(infoDictionary: [:]).isAvailable)
        #expect(!GiphyBuildConfig.current(infoDictionary: [
            GiphyBuildConfig.infoDictionaryKey: "  \n",
        ]).isAvailable)
        #expect(GiphyBuildConfig.current(infoDictionary: [
            GiphyBuildConfig.infoDictionaryKey: "  test-key  ",
        ]).apiKey == "test-key")
    }

    @Test func wireTextRoundTripsTheExactGiphyURLAndCredit() throws {
        let url = try #require(URL(string: "https://media1.giphy.com/media/abc/giphy.mp4?cid=client&rid=giphy.mp4"))
        let media = RemoteGiphyMedia(url: url, width: 480, height: 270, attribution: "Creator")

        let parsed = try #require(RemoteGiphyMedia.parse(wireText: media.wireText))

        #expect(parsed.url.absoluteString == url.absoluteString)
        #expect(parsed.attribution == "Creator")
    }

    @Test(arguments: [
        "http://media.giphy.com/media/abc/giphy.mp4",
        "https://giphy.com/media/abc/giphy.mp4",
        "https://media.giphy.com.evil.example/media/abc/giphy.mp4",
        "https://user@media.giphy.com/media/abc/giphy.mp4",
        "https://media.giphy.com:443/media/abc/giphy.mp4",
        "https://media.giphy.com/media/abc/index.html",
    ])
    func rejectsUnsafeOrNonMediaURLs(_ rawURL: String) {
        #expect(RemoteGiphyMedia.validatedMediaURL(rawURL) == nil)
    }

    @Test func wireParserRejectsExtraOrMalformedMetadata() {
        let url = "https://media.giphy.com/media/abc/giphy.mp4"
        #expect(RemoteGiphyMedia.parse(wireText: url) == nil)
        #expect(RemoteGiphyMedia.parse(wireText: "\(url)\nnot GIPHY") == nil)
        #expect(RemoteGiphyMedia.parse(wireText: "\(url)\nvia GIPHY\nextra") == nil)
        #expect(RemoteGiphyMedia.parse(wireText: "\(url)\nvia GIPHY · \(String(repeating: "a", count: 81))") == nil)
    }

    @Test func searchRequestKeepsTheQueryAndUsesThePrivacyTransportPolicy() throws {
        let request = try #require(GiphySearchClient.searchRequest(
            query: "tiny cats & dogs",
            apiKey: "test-key",
            locale: Locale(identifier: "pt_PT")
        ))
        let requestURL = try #require(request.url)
        let components = try #require(URLComponents(url: requestURL, resolvingAgainstBaseURL: false))
        let values = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        })

        #expect(components.scheme == "https")
        #expect(components.host == "api.giphy.com")
        #expect(components.path == "/v1/gifs/search")
        #expect(values["q"] == "tiny cats & dogs")
        #expect(values["api_key"] == "test-key")
        #expect(values["rating"] == "pg-13")
        #expect(values["bundle"] == "messaging_non_clips")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(request.httpShouldHandleCookies == false)
    }

    @Test func decoderPreservesReturnedMediaURLAndRejectsOversizedRenditions() throws {
        let json = #"""
        {
          "data": [
            {
              "id": "accepted",
              "title": "A GIF",
              "username": "fallback",
              "user": { "username": "creator", "display_name": "Creator Name" },
              "images": {
                "fixed_width": {
                  "width": "480", "height": "270", "size": "4096",
                  "url": "https://media2.giphy.com/media/accepted/giphy.gif?cid=client&rid=giphy.gif",
                  "mp4_size": "2048",
                  "mp4": "https://media2.giphy.com/media/accepted/giphy.mp4?cid=client&rid=giphy.mp4"
                },
                "fixed_width_small_still": {
                  "url": "https://media2.giphy.com/media/accepted/100w.gif?cid=client&rid=100w.gif"
                }
              }
            },
            {
              "id": "too-large",
              "title": "Too large",
              "username": "",
              "images": {
                "fixed_width": {
                  "width": "480", "height": "270", "size": "999999999",
                  "url": "https://media.giphy.com/media/large/giphy.gif",
                  "mp4_size": "1024",
                  "mp4": "https://media.giphy.com/media/large/giphy.mp4"
                },
                "fixed_width_small_still": {
                  "url": "https://media.giphy.com/media/large/100w.gif"
                }
              }
            }
          ]
        }
        """#

        let results = try GiphySearchClient.decodeResults(from: Data(json.utf8))

        #expect(results.count == 1)
        #expect(results.first?.id == "accepted")
        #expect(results.first?.media.url.absoluteString == "https://media2.giphy.com/media/accepted/giphy.gif?cid=client&rid=giphy.gif")
        #expect(results.first?.media.attribution == "Creator Name")
        #expect(results.first?.media.width == 480)
        #expect(results.first?.media.height == 270)
    }

    @Test func decoderPrefersAnimatedImageFromCurrentMessagingBundle() throws {
        let json = #"""
        {
          "data": [{
            "id": "current-bundle",
            "title": "Current bundle",
            "username": "creator",
            "source_tld": "example.com",
            "images": {
              "original": {
                "url": "https://media3.giphy.com/media/current/giphy.gif",
                "width": "480", "height": "270", "size": "681862",
                "mp4_size": "400380",
                "mp4": "https://media3.giphy.com/media/current/giphy.mp4"
              },
              "fixed_width": {
                "url": "https://media3.giphy.com/media/current/200w.gif",
                "width": "200", "height": "113", "mp4_size": "136382",
                "mp4": "https://media3.giphy.com/media/current/200w.mp4"
              },
              "fixed_width_small": {
                "url": "https://media3.giphy.com/media/current/100w.gif",
                "width": "100", "height": "57"
              }
            }
          }]
        }
        """#

        let results = try GiphySearchClient.decodeResults(from: Data(json.utf8))

        #expect(results.count == 1)
        #expect(results.first?.media.url.absoluteString == "https://media3.giphy.com/media/current/giphy.gif")
        #expect(results.first?.media.width == 480)
        #expect(results.first?.media.height == 270)
    }

    @Test func extractsGiphyIDAndBuildsPrivacyPreservingLookupForLegacyMP4Messages() throws {
        let legacyURL = try #require(URL(
            string: "https://media2.giphy.com/media/v1.Y2lkPT/legacy-ID_1/giphy.mp4?cid=client&rid=giphy.mp4"
        ))

        let id = try #require(GiphySearchClient.giphyID(from: legacyURL))
        let request = try #require(GiphySearchClient.lookupRequest(id: id, apiKey: "test-key"))

        #expect(id == "legacy-ID_1")
        #expect(request.url?.host == "api.giphy.com")
        #expect(request.url?.path == "/v1/gifs/legacy-ID_1")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(request.url?.query?.contains("api_key=test-key") == true)
    }

    @Test func legacyLookupSelectsAnExactAnimatedURLReturnedByGiphy() throws {
        let json = #"""
        {
          "data": {
            "id": "legacy",
            "title": "Legacy",
            "images": {
              "fixed_width": {
                "url": "https://media2.giphy.com/media/legacy/200w.gif?cid=client&rid=200w.gif",
                "width": "200", "height": "113", "size": "250000",
                "mp4": "https://media2.giphy.com/media/legacy/200w.mp4",
                "mp4_size": "100000"
              }
            }
          }
        }
        """#

        let media = try GiphySearchClient.decodeLookupResult(from: Data(json.utf8))

        #expect(media.url.absoluteString == "https://media2.giphy.com/media/legacy/200w.gif?cid=client&rid=200w.gif")
    }

    @Test func decoderPrefersTheLargestAnimatedRenditionUnderTheFastLoadBudget() throws {
        let json = #"""
        {
          "data": [{
            "id": "bounded",
            "title": "Bounded",
            "images": {
              "original": {
                "width": "960", "height": "540", "size": "3145728",
                "url": "https://media.giphy.com/media/bounded/original.gif"
              },
              "downsized": {
                "width": "800", "height": "450", "size": "1800000",
                "url": "https://media.giphy.com/media/bounded/downsized.gif"
              },
              "fixed_height": {
                "width": "640", "height": "360", "size": "800000",
                "url": "https://media.giphy.com/media/bounded/640.gif"
              },
              "fixed_width": {
                "width": "480", "height": "270", "size": "400000",
                "url": "https://media.giphy.com/media/bounded/480.gif"
              }
            }
          }]
        }
        """#

        let result = try #require(GiphySearchClient.decodeResults(from: Data(json.utf8)).first)

        #expect(result.media.url.absoluteString == "https://media.giphy.com/media/bounded/downsized.gif")
        #expect(result.media.width == 800)
        #expect(result.media.height == 450)
    }

    @Test func decoderFallsBackToARenditionWithinCanvasAndFrameBudgets() throws {
        let json = #"""
        {"data":[{"id":"bounded","title":"GIF","images":{
          "original":{"width":"960","height":"540","frames":"100","size":"1000000",
            "url":"https://media.giphy.com/media/bounded/original.gif"},
          "fixed_width":{"width":"200","height":"113","size":"100000",
            "url":"https://media.giphy.com/media/bounded/200w.gif"}
        }}]}
        """#
        let result = try #require(GiphySearchClient.decodeResults(from: Data(json.utf8)).first)
        #expect(result.media.url.path == "/media/bounded/200w.gif")
    }

    @Test(arguments: ["1001", "0", "invalid"])
    func decoderRejectsUnusableFrameMetadata(frames: String) throws {
        let json = """
        {"data":[{"id":"rejected","title":"GIF","images":{
          "original":{"width":"1","height":"1","frames":"\(frames)","size":"100",
            "url":"https://media.giphy.com/media/rejected/giphy.gif"}
        }}]}
        """
        #expect(try GiphySearchClient.decodeResults(from: Data(json.utf8)).isEmpty)
    }

    @MainActor
    @Test func automaticLoadingFollowsModeDefaultPersistsExplicitChoiceAndMigratesLegacyBool() throws {
        let suiteName = "GiphyIntegrationTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let normalLockdown = LockdownModeStore(defaults: defaults, detect: { false }, onChange: {})
        let initial = RemoteGIFLoadingStore(defaults: defaults, lockdownMode: normalLockdown, onChange: {})
        #expect(initial.scope == .acceptedChats)
        #expect(initial.automaticallyLoads)

        let activeLockdown = LockdownModeStore(defaults: defaults, detect: { true }, onChange: {})
        let underLockdown = RemoteGIFLoadingStore(defaults: defaults, lockdownMode: activeLockdown, onChange: {})
        #expect(underLockdown.scope == .off)
        #expect(!underLockdown.automaticallyLoads)

        initial.setScope(.contacts)
        let restored = RemoteGIFLoadingStore(defaults: defaults, lockdownMode: activeLockdown, onChange: {})
        #expect(restored.scope == .contacts)
        #expect(restored.automaticallyLoads)

        // Legacy explicit bool key migrates to .off / .acceptedChats.
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(false, forKey: RemoteGIFLoadingStore.storageKey)
        let migratedOff = RemoteGIFLoadingStore(defaults: defaults, lockdownMode: normalLockdown, onChange: {})
        #expect(migratedOff.scope == .off)
        #expect(!migratedOff.automaticallyLoads)
    }

    @MainActor
    @Test func playbackBudgetBoundsConcurrentPlayersAndReopensAfterRelease() async throws {
        let budget = GiphyPlaybackBudget(maximumConcurrentPlaybacks: 2)
        let first = try #require(await budget.acquire())
        let second = try #require(await budget.acquire())

        #expect(budget.activePlaybackCount == 2)
        let waiting = Task { await budget.acquire() }
        await Task.yield()

        budget.release(first)
        let third = try #require(await waiting.value)
        #expect(budget.activePlaybackCount == 2)

        budget.release(first)
        #expect(budget.activePlaybackCount == 2)

        budget.release(second)
        budget.release(third)
        #expect(budget.activePlaybackCount == 0)
    }
}

private let giphyEnvelopeURL =
    "https://media3.giphy.com/media/v1.Y2lkPWFjZTYxYTllNTRoMDhkdHg1MGIy/giphy.gif?cid=abc&ct=g"

/// A GIF message must read the same in a notification as in the chat list, and
/// neither surface may render the remote CDN URL as message text — including
/// envelopes this build cannot fully parse: a newer sender's extra lines, a
/// missing or unrecognized credit line, or a preview clipped upstream.
struct GiphyEnvelopePreviewTests {
    private func notificationBody(_ previewText: String) -> String? {
        LocalNotificationProjection.makePresentation(
            for: giphyPreviewUpdate(previewText: previewText)
        )?.body
    }

    private func chatListPreview(_ plaintext: String) -> String {
        MessagePreview.body(
            ChatListMessagePreviewFfi(
                groupSystem: nil,
                messageIdHex: "01",
                sender: "11",
                senderDisplayName: nil,
                plaintext: plaintext,
                contentTokens: MarkdownDocumentFfi(blocks: [], truncated: false),
                kind: MessageSemantics.kindChat,
                timelineAt: 1,
                deleted: false
            )
        )
    }

    @Test func everyEnvelopeShapeReadsAsTheGIFLabel() throws {
        let shapes = [
            "\(giphyEnvelopeURL)\nvia GIPHY",
            "\(giphyEnvelopeURL)\nvia GIPHY · Creator",
            "\(giphyEnvelopeURL)\nvia GIPHY · Creator\nlook at this one",
            "\(giphyEnvelopeURL)\nvia GIPHY\n\nvia GIPHY",
            "\(giphyEnvelopeURL)\nvia TENOR",
            "\(giphyEnvelopeURL)\n",
            "  \(giphyEnvelopeURL)  \nvia GIPHY",
            giphyEnvelopeURL,
            String("\(giphyEnvelopeURL)\nvia GIPHY".prefix(64)),
            String(giphyEnvelopeURL.prefix(48))
        ]

        for shape in shapes {
            #expect(chatListPreview(shape) == "GIF via GIPHY")
            #expect(try #require(notificationBody(shape)) == "Alice: GIF via GIPHY")
        }
    }

    @Test func notificationsAndTheChatListAgreeOnEveryPreview() throws {
        let texts = [
            "\(giphyEnvelopeURL)\nvia GIPHY · Creator\ncaption",
            String(giphyEnvelopeURL.prefix(48)),
            "hello world",
            "look at this \(giphyEnvelopeURL) lol"
        ]

        for text in texts {
            #expect(try #require(notificationBody(text)) == "Alice: \(chatListPreview(text))")
        }
    }

    @Test func textAroundALinkStaysTheSendersOwnWords() {
        // A pasted link inside a sentence is message text, not an envelope, so
        // the preview keeps what the sender wrote.
        #expect(chatListPreview("look at this \(giphyEnvelopeURL) lol")
            == "look at this \(giphyEnvelopeURL) lol")
        #expect(chatListPreview("https://example.com/a.gif") == "https://example.com/a.gif")
        #expect(chatListPreview("https://media.giphy.example.com/a.gif")
            == "https://media.giphy.example.com/a.gif")
    }

    @Test func nonGiphyHostsAndSchemesAreNotEnvelopes() {
        #expect(RemoteGiphyMedia.isEnvelopeText("http://media.giphy.com/a.gif") == false)
        #expect(RemoteGiphyMedia.isEnvelopeText("https://media.giphy.com:8443/a.gif") == false)
        #expect(RemoteGiphyMedia.isEnvelopeText("https://user:pw@media.giphy.com/a.gif") == false)
        #expect(RemoteGiphyMedia.isEnvelopeText("https://giphy.com/gifs/abc") == false)
        #expect(RemoteGiphyMedia.isEnvelopeText("") == false)
    }

    @Test func overlongTextIsNeverClassifiedAsAnEnvelope() {
        let padded = "\(giphyEnvelopeURL)\nvia GIPHY\n"
            + String(repeating: "a", count: RemoteGiphyMedia.maximumWireTextLength)

        #expect(RemoteGiphyMedia.isEnvelopeText(padded) == false)
    }

    @Test func envelopeFastRejectPreservesMixedCaseSchemeAndWhitespaceRules() throws {
        let upperSchemeURL = "HTTPS://media.giphy.com/media/abc/giphy.gif"
        let parsed = try #require(RemoteGiphyMedia.parse(wireText: "\(upperSchemeURL)\nvia GIPHY"))
        #expect(parsed.url.absoluteString == upperSchemeURL)
        #expect(RemoteGiphyMedia.isEnvelopeText(upperSchemeURL))
        #expect(RemoteGiphyMedia.isEnvelopeText("\t\u{00A0}  \(upperSchemeURL)  \nvia GIPHY"))

        // Leading newlines break the first line before the URL.
        #expect(RemoteGiphyMedia.isEnvelopeText("\n\(giphyEnvelopeURL)") == false)
        // Leading whitespace alone beyond the wire-text cap is rejected.
        let overlongSpaces = String(repeating: " ", count: RemoteGiphyMedia.maximumWireTextLength + 1)
            + giphyEnvelopeURL
        #expect(RemoteGiphyMedia.isEnvelopeText(overlongSpaces) == false)
        // Strict parser rejects leading whitespace and CRLF-only separators.
        #expect(RemoteGiphyMedia.parse(wireText: " \(giphyEnvelopeURL)\nvia GIPHY") == nil)
        #expect(RemoteGiphyMedia.parse(wireText: "\(giphyEnvelopeURL)\r\nvia GIPHY") == nil)
    }
}

private func giphyPreviewUpdate(previewText: String) -> NotificationUpdateFfi {
    NotificationUpdateFfi(
        notificationKey: "notif-a",
        conversationKey: "conv-a",
        trigger: .newMessage,
        accountRef: "account-a",
        accountIdHex: String(repeating: "11", count: 32),
        groupIdHex: "group-a",
        groupName: nil,
        isDm: false,
        isMention: false,
        messageIdHex: "message-a",
        sender: NotificationUserFfi(
            accountIdHex: String(repeating: "22", count: 32),
            displayName: "Alice",
            pictureUrl: nil
        ),
        receiver: NotificationUserFfi(
            accountIdHex: String(repeating: "11", count: 32),
            displayName: "Me",
            pictureUrl: nil
        ),
        previewText: previewText,
        reactionEmoji: nil,
        reactedToPreview: nil,
        timestampMs: 1_700_000_000_123,
        isFromSelf: false
    )
}

import Foundation
import Synchronization
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

/// The copied member list CSV: a fixed header, then one npub,name,display_name,admin row per member.
struct GroupMemberListCSVTests {
    private func entry(
        _ npub: String,
        name: String? = nil,
        displayName: String? = nil,
        admin: Bool = false
    ) -> GroupMemberListEntry {
        GroupMemberListEntry(npub: npub, name: name, displayName: displayName, admin: admin)
    }

    @Test func headerThenOneRowPerMember() {
        let csv = GroupMemberListCSV.csv(entries: [
            entry("npub1alice", name: "alice", displayName: "Alice Liddell", admin: true),
            entry("npub1bob", name: "bob", displayName: "Bob"),
            entry("npub1carol", name: "carol", displayName: nil),
            entry("npub1dave", name: nil, displayName: " "),
        ])

        #expect(
            csv == "npub,name,display_name,admin\n"
                + "npub1alice,alice,Alice Liddell,true\n"
                + "npub1bob,bob,Bob,false\n"
                + "npub1carol,carol,,false\n"
                + "npub1dave,,,false\n"
        )
    }

    @Test func emptyGroupIsOnlyTheHeader() {
        #expect(GroupMemberListCSV.csv(entries: []) == "npub,name,display_name,admin\n")
    }

    @Test func commasAndQuotesAreQuoted() {
        let csv = GroupMemberListCSV.csv(entries: [
            entry("npub1x", name: "Smith, Jo", displayName: "Jo \"JJ\" Smith"),
        ])

        #expect(csv == "npub,name,display_name,admin\nnpub1x,\"Smith, Jo\",\"Jo \"\"JJ\"\" Smith\",false\n")
    }

    @Test func commasAndQuotesBeforeCombiningMarksAreStillQuoted() {
        let csv = GroupMemberListCSV.csv(entries: [
            entry("npub1x", name: "a,\u{301}b", displayName: "x\"\u{301},y"),
        ])
        #expect(csv == "npub,name,display_name,admin\nnpub1x,\"a,\u{301}b\",\"x\"\"\u{301},y\",false\n")
    }

    @Test func spreadsheetFormulasAreNeutralized() {
        let csv = GroupMemberListCSV.csv(entries: [
            entry("npub1a", name: "=HYPERLINK(\"x\")", displayName: "+1"),
            entry("npub1b", name: "-dash", displayName: "\u{202E}@at"),
        ])

        #expect(
            csv == "npub,name,display_name,admin\n"
                + "npub1a,\"'=HYPERLINK(\"\"x\"\")\",'+1,false\n"
                + "npub1b,'-dash,'@at,false\n"
        )
    }

    @Test func namesStayOnOneLineWithoutDirectionOverrides() {
        let csv = GroupMemberListCSV.csv(entries: [
            entry("npub1x", displayName: "two\nlines\tand  tabs"),
            entry("npub1y", displayName: "\u{202E}evil\u{202C} name"),
            entry("npub1z", displayName: "\u{061C}علي\u{2029}حسن"),
            entry("npub1w", name: "\u{061C}", displayName: "a\r\nb"),
        ])

        #expect(
            csv == "npub,name,display_name,admin\n"
                + "npub1x,,two lines and tabs,false\n"
                + "npub1y,,evil name,false\n"
                + "npub1z,,علي حسن,false\n"
                + "npub1w,,a b,false\n"
        )
    }

    @Test func unicodeSeparatorsAndC1ControlsCollapseLikeAndroid() {
        let csv = GroupMemberListCSV.csv(entries: [
            entry("npub1a", displayName: "a\u{00A0}\u{2003}b\u{0085}c\u{007F}d\u{2028}e"),
            entry("npub1b", displayName: "  \u{200E} x \u{2066}\u{2069} y  "),
        ])

        #expect(
            csv == "npub,name,display_name,admin\n"
                + "npub1a,,a b c d e,false\n"
                + "npub1b,,x y,false\n"
        )
    }

    @Test func readsKindZeroNamesOncePerDistinctMember() async throws {
        let loaded = Mutex<[String]>([])
        let profiles: [String: UserProfileMetadataFfi] = [
            "aa": profile(name: " alice ", displayName: "Alice"),
            "bb": profile(name: nil, displayName: "Bob"),
        ]
        let members = [
            GroupMemberListMember(memberIdHex: "aa", npub: "npub1aa", admin: false),
            GroupMemberListMember(memberIdHex: "bb", npub: "npub1bb", admin: true),
            GroupMemberListMember(memberIdHex: "AA", npub: "npub1AA", admin: false),
            GroupMemberListMember(memberIdHex: "cc", npub: "npub1cc", admin: false),
        ]

        let csv = try await GroupMemberListCSV.csv(
            members: members,
            loadProfile: { id in
                loaded.withLock { $0.append(id) }
                return profiles[id]
            }
        )

        #expect(
            csv == "npub,name,display_name,admin\nnpub1aa,alice,Alice,false\nnpub1bb,,Bob,true\nnpub1cc,,,false\n"
        )
        #expect(loaded.withLock { $0 } == ["aa", "bb", "cc"])
        #expect(GroupMemberListCSV.distinctCount(of: members) == 3)
    }

    @Test func failedProfileReadCopiesNothing() async {
        struct ReadFailed: Error {}
        let loaded = Mutex<[String]>([])
        let members = [
            GroupMemberListMember(memberIdHex: "aa", npub: "npub1aa", admin: false),
            GroupMemberListMember(memberIdHex: "bb", npub: "npub1bb", admin: false),
            GroupMemberListMember(memberIdHex: "cc", npub: "npub1cc", admin: false),
        ]

        await #expect(throws: ReadFailed.self) {
            _ = try await GroupMemberListCSV.csv(
                members: members,
                loadProfile: { id in
                    loaded.withLock { $0.append(id) }
                    if id == "bb" { throw ReadFailed() }
                    return nil
                }
            )
        }
        #expect(loaded.withLock { $0 } == ["aa", "bb"])
    }

    @Test func cancelledCopyStopsReadingProfiles() async {
        let loaded = Mutex<[String]>([])
        let members = [
            GroupMemberListMember(memberIdHex: "aa", npub: "npub1aa", admin: false),
            GroupMemberListMember(memberIdHex: "bb", npub: "npub1bb", admin: false),
        ]
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await GroupMemberListCSV.csv(
                members: members,
                loadProfile: { id in
                    loaded.withLock { $0.append(id) }
                    return nil
                }
            )
        }

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(loaded.withLock { $0 }.isEmpty)
    }

    private func profile(name: String?, displayName: String?) -> UserProfileMetadataFfi {
        UserProfileMetadataFfi(
            name: name,
            displayName: displayName,
            about: nil,
            picture: nil,
            nip05: nil,
            lud16: nil
        )
    }
}

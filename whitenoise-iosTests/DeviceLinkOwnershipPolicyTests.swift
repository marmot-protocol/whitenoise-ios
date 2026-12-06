import Testing
@testable import whitenoise_ios

struct DeviceLinkOwnershipPolicyTests {
    @Test func emojiStayHiddenUntilTheUserSaysTheDeviceIsWithThem() {
        #expect(!DeviceLinkOwnershipPolicy.revealsCode(answer: nil, authenticated: false))
        #expect(!DeviceLinkOwnershipPolicy.revealsCode(answer: nil, authenticated: true))
    }

    @Test func emojiStayHiddenUntilDeviceAuthenticationSucceeds() {
        #expect(!DeviceLinkOwnershipPolicy.revealsCode(answer: .newDeviceIsWithMe, authenticated: false))
    }

    @Test func refusingAnswersNeverRevealTheEmoji() {
        for answer in [DeviceLinkOwnershipAnswer.didNotStartThis, .someoneAskedMe] {
            #expect(!DeviceLinkOwnershipPolicy.revealsCode(answer: answer, authenticated: true))
        }
    }

    @Test func emojiAppearOnlyAfterTheAnswerAndAuthentication() {
        #expect(DeviceLinkOwnershipPolicy.revealsCode(answer: .newDeviceIsWithMe, authenticated: true))
    }

    @Test func theConfirmationDelayIsNotZero() {
        #expect(DeviceLinkOwnershipPolicy.confirmationDelay > .zero)
    }
}

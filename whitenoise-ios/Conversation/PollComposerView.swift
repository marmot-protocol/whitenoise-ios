import SwiftUI

enum PollActionError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        L10n.string("Polls aren’t available in this conversation.")
    }
}

/// Identifies a single poll-composer presentation bound to the account that
/// opened it so stale completions cannot send under another account or dismiss
/// a newer composer.
nonisolated struct PollComposerSession: Identifiable, Equatable, Sendable {
    let id: UUID
    let accountRef: String

    init(id: UUID = UUID(), accountRef: String) {
        self.id = id
        self.accountRef = accountRef
    }

    func isCurrent(
        activeAccountRef: String?,
        activeSessionID: UUID?
    ) -> Bool {
        activeSessionID == id
            && activeAccountRef == accountRef
    }
}

/// Owns validation and single-flight send lifecycle for `PollComposerView`.
@MainActor
@Observable
final class PollComposerController {
    var draft = PollDraft()
    var issue: PollDraft.Issue?
    var sendError: String?
    private(set) var isSending = false

    @ObservationIgnored private let now: () -> Date

    init(now: @escaping () -> Date = { .now }) {
        self.now = now
    }

    func clearFeedback() {
        issue = nil
        sendError = nil
    }

    func submit(
        using onSend: @escaping (PollDraft.Submission) async throws -> Void
    ) {
        guard !isSending else { return }
        switch draft.validated(now: now()) {
        case .failure(let failure):
            issue = failure
        case .success(let submission):
            isSending = true
            issue = nil
            sendError = nil
            Task { @MainActor [weak self] in
                do {
                    try await onSend(submission)
                    self?.isSending = false
                } catch {
                    guard let self else { return }
                    self.isSending = false
                    Haptics.error()
                    self.sendError = L10n.string("Couldn’t send the poll. Try again.")
                }
            }
        }
    }
}

/// Sheet for composing a poll. It dismisses only after MDK accepts the poll.
struct PollComposerView: View {
    let onSend: (PollDraft.Submission) async throws -> Void
    let onCancel: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var controller = PollComposerController()
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case question
        case option(Int)
        case customDuration
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(L10n.string("Ask a question"), text: $controller.draft.question, axis: .vertical)
                        .focused($focusedField, equals: .question)
                        .lineLimit(1...4)
                } header: {
                    Text("Question")
                } footer: {
                    if let message = questionIssueMessage {
                        Text(message).foregroundStyle(.red)
                    }
                }

                Section {
                    ForEach(controller.draft.options.indices, id: \.self) { index in
                        TextField(
                            L10n.formatted("Option %lld", Int64(index + 1)),
                            text: $controller.draft.options[index]
                        )
                        .focused($focusedField, equals: .option(index))
                        .submitLabel(index == controller.draft.options.count - 1 ? .done : .next)
                        .onSubmit {
                            if index + 1 < controller.draft.options.count { focusedField = .option(index + 1) }
                        }
                    }
                    .onDelete { offsets in
                        controller.draft.removeOptions(at: offsets)
                    }
                    .deleteDisabled(!controller.draft.canRemoveOption)
                    if controller.draft.canAddOption {
                        Button {
                            controller.draft.addOption()
                            focusedField = .option(controller.draft.options.count - 1)
                        } label: {
                            Label("Add Option", systemImage: "plus.circle")
                        }
                    }
                } header: {
                    Text("Options")
                } footer: {
                    if let message = optionsIssueMessage {
                        Text(message).foregroundStyle(.red)
                    }
                }

                Section {
                    WNToggle("Allow Multiple Answers", isOn: $controller.draft.allowsMultipleAnswers)
                    Picker("Ends", selection: $controller.draft.duration) {
                        ForEach(PollDraft.Duration.allCases) { duration in
                            Text(title(for: duration)).tag(duration)
                        }
                    }
                    if controller.draft.duration == .custom {
                        LabeledContent(L10n.string("Duration")) {
                            TextField(L10n.string("Duration"), text: $controller.draft.customDurationAmount)
                                .focused($focusedField, equals: .customDuration)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
                                .accessibilityLabel(L10n.string("Duration"))
                        }
                        Picker(L10n.string("Unit"), selection: $controller.draft.customDurationUnit) {
                            ForEach(PollDraft.customDurationUnits) { unit in
                                Text(unit.label).tag(unit)
                            }
                        }
                    }
                } footer: {
                    if let message = durationIssueMessage {
                        Text(message).foregroundStyle(.red)
                    } else if let sendError = controller.sendError {
                        Text(sendError).foregroundStyle(.red)
                    }
                }
            }
            .disabled(controller.isSending)
            .navigationTitle("New Poll")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                        .disabled(controller.isSending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if controller.isSending {
                        ProgressView()
                    } else {
                        Button("Send", action: send)
                    }
                }
            }
            .onChange(of: controller.draft) { controller.clearFeedback() }
            .onAppear { focusedField = .question }
        }
        .interactiveDismissDisabled(controller.isSending)
    }

    private func send() {
        controller.submit(using: onSend)
    }

    private var questionIssueMessage: String? {
        switch controller.issue {
        case .missingQuestion: L10n.string("Enter a question.")
        case .questionTooLong: L10n.string("This question is too long.")
        default: nil
        }
    }

    private var optionsIssueMessage: String? {
        switch controller.issue {
        case .tooFewOptions: L10n.string("Add at least two options.")
        case .optionTooLong: L10n.string("One of the options is too long.")
        case .duplicateOption: L10n.string("Each option must be different.")
        default: nil
        }
    }

    private var durationIssueMessage: String? {
        guard controller.issue == .invalidCustomDuration || controller.draft.hasInvalidTypedCustomDuration else {
            return nil
        }
        return L10n.formatted(
            "Enter a duration between %@ and %@.",
            GroupRetentionPresentation.label(seconds: PollDraft.minimumCustomDurationSeconds),
            GroupRetentionPresentation.label(seconds: PollDraft.maximumCustomDurationSeconds)
        )
    }

    private func title(for duration: PollDraft.Duration) -> String {
        switch duration {
        case .none: L10n.string("Never")
        case .oneHour: L10n.string("1 Hour")
        case .oneDay: L10n.string("1 Day")
        case .oneWeek: L10n.string("1 Week")
        case .custom: L10n.string("Custom Time")
        }
    }
}

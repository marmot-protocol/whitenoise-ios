import SwiftUI

enum PollActionError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        L10n.string("Polls aren’t available in this conversation.")
    }
}

/// Identifies a single poll-composer presentation bound to the account and
/// conversation that opened it so stale completions cannot send elsewhere or
/// dismiss a newer composer.
nonisolated struct PollComposerSession: Identifiable, Equatable, Sendable {
    let id: UUID
    let accountRef: String
    let groupIdHex: String

    init(id: UUID = UUID(), accountRef: String, groupIdHex: String) {
        self.id = id
        self.accountRef = accountRef
        self.groupIdHex = groupIdHex
    }

    func isCurrent(
        activeAccountRef: String?,
        groupIdHex: String?,
        activeSessionID: UUID?
    ) -> Bool {
        activeSessionID == id
            && activeAccountRef == accountRef
            && groupIdHex == self.groupIdHex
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
    @ObservationIgnored private var sendGeneration = 0
    @ObservationIgnored private var sendTask: Task<Void, Never>?

    init(now: @escaping () -> Date = { .now }) {
        self.now = now
    }

    func clearFeedback() {
        issue = nil
        sendError = nil
    }

    @discardableResult
    func submit(
        using onSend: @escaping @MainActor (PollDraft.Submission) async throws -> Void
    ) -> Task<Void, Never>? {
        guard !isSending else { return nil }
        switch draft.validated(now: now()) {
        case .failure(let failure):
            issue = failure
            return nil
        case .success(let submission):
            sendGeneration &+= 1
            let generation = sendGeneration
            isSending = true
            issue = nil
            sendError = nil
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.sendGeneration == generation {
                        self.isSending = false
                        self.sendTask = nil
                    }
                }
                do {
                    // Prevents a send cancelled before the task body starts from dispatching;
                    // once MDK accepts a poll, cancellation cannot undo it.
                    guard !Task.isCancelled, self.sendGeneration == generation else { return }
                    try await onSend(submission)
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, self.sendGeneration == generation else { return }
                    Haptics.error()
                    self.sendError = L10n.string("Couldn’t send the poll. Try again.")
                }
            }
            sendTask = task
            return task
        }
    }

    func cancel() {
        sendGeneration &+= 1
        sendTask?.cancel()
        sendTask = nil
        isSending = false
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
                    Toggle("Allow Multiple Answers", isOn: $controller.draft.allowsMultipleAnswers)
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
                            ForEach(PollDraft.CustomDurationUnit.allCases) { unit in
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
                    Button("Cancel") {
                        controller.cancel()
                        onCancel()
                    }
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
            .onDisappear { controller.cancel() }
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

// MemberTrustSection.swift
//
// Someone's status and whether they are verified, in their profile

import RelayInterface
import RelayKit
import SwiftUI

struct MemberTrustSection: View {
    let userId: String
    let name: String

    @Environment(\.matrixService) private var matrixService
    @State private var presence: Presence?
    @State private var trust: UserTrust?
    @State private var verification: Verification?
    @State private var confirmsWithdrawal = false
    @State private var isWorking = false
    @State private var failure: String?

    private struct Verification: Identifiable {
        let id = UUID()
        let viewModel: any SessionVerificationViewModelProtocol
    }

    private var service: MatrixService? { matrixService as? MatrixService }

    var body: some View {
        Section {
            if let presence {
                HStack(spacing: UIArea.info.gap(6)) {
                    Circle().fill(presence.state.color).frame(width: UIArea.info.size(8), height: UIArea.info.size(8)).accessibilityHidden(true)
                    Text(
                        presence.message.isEmpty
                            ? presence.state.label : "\(presence.state.label): \(presence.message)"
                    )
                    .lineLimit(3)
                    if presence.state != .online, let lastActive = presence.lastActive {
                        Text(lastActive, format: .relative(presentation: .named)).foregroundStyle(.secondary)
                    }
                }
            }
            switch trust {
            case .verified:
                Label("Verified", systemImage: "checkmark.shield.fill").foregroundStyle(.green)
            case .unverified:
                Button("Verify…", systemImage: "checkmark.shield", action: verify)
            case .violated:
                Label(
                    "Their identity changed since you verified them.",
                    systemImage: "exclamationmark.shield.fill"
                )
                .foregroundStyle(.red)
                Button("Verify Again…", action: verify)
                Button("Withdraw Verification…", role: .destructive) { confirmsWithdrawal = true }
            case .noIdentity:
                Text("They have not set up encryption yet, so they cannot be verified.").foregroundStyle(
                    .secondary)
            case nil:
                if failure == nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Checking verification…").foregroundStyle(.secondary)
                    }
                } else {
                    Button("Retry", systemImage: "arrow.clockwise") {
                        Task { await load() }
                    }
                }
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
        } header: {
            // Here, since a form gives what is put on a section to each of its
            // rows, and those come and go.
            Label("Trust", systemImage: "person.badge.shield.checkmark")
                .task { await load() }
                .sheet(item: $verification, onDismiss: { Task { await load() } }) {
                    UserVerificationSheet(viewModel: $0.viewModel, name: name, userId: userId)
                }
                .confirmationDialog(
                    "Withdraw verification?", isPresented: $confirmsWithdrawal, titleVisibility: .visible
                ) {
                    Button("Withdraw", role: .destructive) {
                        perform {
                            try await service?.withdrawVerification(userId: userId)
                            await load()
                        }
                    }
                } message: {
                    Text(
                        "Messages go to their new identity, which you have not checked. Do this only if you know why it changed."
                    )
                }
        }
        .disabled(isWorking)
    }

    private func load() async {
        failure = nil
        do {
            guard let service else { throw RoomToolError.unavailable }
            presence = await service.presence(userId: userId)
            trust = try await service.trust(userId: userId)
        } catch {
            failure = error.readableDescription
        }
    }

    private func verify() {
        perform {
            guard let service else { throw RoomToolError.unavailable }
            verification = Verification(viewModel: try await service.verify(userId: userId))
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        isWorking = true
        failure = nil
        Task {
            defer { isWorking = false }
            do { try await action() } catch { failure = error.readableDescription }
        }
    }
}

private struct UserVerificationSheet: View {
    let viewModel: any SessionVerificationViewModelProtocol
    let name: String
    let userId: String

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetStack(
            title: "Verify \(name)",
            action: mainAction,
            cancelTitle: cancelTitle,
            onCancel: {
                if isComparing { Task { await viewModel.declineVerification() } } else { dismiss() }
            }
        ) {
            ScrollView {
                VStack(spacing: UIArea.info.gap(20)) {
                    switch viewModel.state {
                    case .idle:
                        SheetStep(
                            symbol: "person.badge.shield.checkmark.fill",
                            title: "Compare Emoji",
                            detail: "You will both see the same emoji. Compare them in person or on a call, not in this chat."
                        )
                    case .showingEmojis:
                        Text("Does \(name) see these emoji, in this order?")
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: UIArea.info.gap(16)) {
                            ForEach(viewModel.emojis) { emoji in
                                VStack(spacing: UIArea.info.gap(4)) {
                                    Text(emoji.symbol).font(.largeTitle)
                                    Text(emoji.label).font(.caption)
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    case .verified:
                        SheetStep(symbol: "checkmark.shield.fill", tint: .green, title: "You verified \(name).")
                    case .cancelled:
                        SheetStep(
                            symbol: "xmark.circle.fill",
                            tint: .secondary,
                            title: "Cancelled",
                            detail: "If the emoji differed, someone may be reading along: talk to \(name) another way."
                        )
                    case .failed(let reason):
                        SheetStep(
                            symbol: "exclamationmark.triangle.fill",
                            tint: .red,
                            title: "Verification Failed",
                            detail: "\(reason)"
                        )
                    default:
                        SheetStep(title: "Waiting for \(name)…")
                    }
                    Text(userId).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(UIArea.info.gap(24))
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .sheetFrame(width: 420, height: 420)
        .onDisappear {
            guard !isOver, !isIdle else { return }
            Task { await viewModel.cancelVerification() }
        }
    }

    private var mainAction: SheetAction? {
        if isOver { return SheetAction(title: "Done") { dismiss() } }
        if isComparing { return SheetAction(title: "They Match") { Task { await viewModel.approveVerification() } } }
        if isIdle {
            return SheetAction(title: "Ask to Verify", role: nil) { Task { await viewModel.requestVerification() } }
        }
        return nil
    }

    private var cancelTitle: LocalizedStringKey? {
        if isOver { nil } else if isComparing { "They Differ" } else { "Cancel" }
    }

    private var isComparing: Bool { if case .showingEmojis = viewModel.state { true } else { false } }

    private var isIdle: Bool { if case .idle = viewModel.state { true } else { false } }

    private var isOver: Bool {
        switch viewModel.state {
        case .verified, .cancelled, .failed: true
        default: false
        }
    }
}

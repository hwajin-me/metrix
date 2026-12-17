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
                HStack(spacing: 6) {
                    Circle().fill(presence.state.color).frame(width: 8, height: 8).accessibilityHidden(true)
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
                ProgressView().controlSize(.small)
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
        presence = await service?.presence(userId: userId)
        do { trust = try await service?.trust(userId: userId) } catch {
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
        NavigationStack {
            VStack(spacing: 20) {
                switch viewModel.state {
                case .idle:
                    Text(
                        "You will both see the same emoji. Compare them in person or on a call, not in this chat."
                    )
                    Button("Ask \(name) to Verify") { Task { await viewModel.requestVerification() } }
                        .buttonStyle(.borderedProminent)
                case .showingEmojis:
                    Text("Does \(name) see these emoji, in this order?")
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 16) {
                        ForEach(viewModel.emojis) { emoji in
                            VStack(spacing: 4) {
                                Text(emoji.symbol).font(.largeTitle)
                                Text(emoji.label).font(.caption)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    HStack {
                        Button("They Differ", role: .destructive) {
                            Task { await viewModel.declineVerification() }
                        }
                        Button("They Match") { Task { await viewModel.approveVerification() } }
                            .buttonStyle(.borderedProminent)
                    }
                case .verified:
                    Image(systemName: "checkmark.shield.fill").font(.system(size: 64)).foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text("You verified \(name).")
                case .cancelled:
                    Text(
                        "Verification was cancelled. If the emoji differed, someone may be reading along: talk to \(name) another way."
                    )
                case .failed(let reason):
                    Text("Verification failed. \(reason)")
                default:
                    ProgressView()
                    Text("Waiting for \(name)…")
                }
                Text(userId).font(.caption).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
            .navigationTitle("Verify")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isOver ? "Done" : "Cancel") { dismiss() }
                }
            }
        }
        .sheetFrame(width: 420, height: 420)
        .onDisappear {
            guard !isOver, !isIdle else { return }
            Task { await viewModel.cancelVerification() }
        }
    }

    private var isIdle: Bool { if case .idle = viewModel.state { true } else { false } }

    private var isOver: Bool {
        switch viewModel.state {
        case .verified, .cancelled, .failed: true
        default: false
        }
    }
}

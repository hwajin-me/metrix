// UserVerification.swift
//
// Verifying another person by comparing emoji. The exchange itself is the one
// Metrix uses between one's own devices

import Foundation
import MatrixRustSDK
import RelayInterface

public enum UserTrust: Sendable {
    case verified
    case unverified
    /// Verified once, with an identity that has been replaced since.
    case violated
    /// They have no cryptographic identity, so there is nothing to verify.
    case noIdentity
}

extension MatrixService {
    public func trust(userId: String) async throws -> UserTrust {
        guard let client = currentClient else { throw RoomToolError.unavailable }
        guard let identity = try await client.encryption().userIdentity(userId: userId, fallbackToServer: true) else {
            return .noIdentity
        }
        if identity.hasVerificationViolation() { return .violated }
        return identity.isVerified() ? .verified : .unverified
    }

    /// Accepts that a verified person's identity changed, without verifying
    /// the new one.
    public func withdrawVerification(userId: String) async throws {
        guard let client = currentClient,
              let identity = try await client.encryption().userIdentity(userId: userId, fallbackToServer: false)
        else { throw RoomToolError.unavailable }
        try await identity.withdrawVerification()
        if let key = identity.masterKey() { pins(client).accept(userId, key) }
    }

    /// Asks someone to verify. The returned view model is already waiting for them.
    public func verify(userId: String) async throws -> any SessionVerificationViewModelProtocol {
        guard let viewModel = try await makeSessionVerificationViewModel() as? SessionVerificationViewModel else {
            throw RoomToolError.unavailable
        }
        viewModel.otherUserId = userId
        return viewModel
    }
}

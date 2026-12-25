// QrLogin.swift
//
// Signing in with a QR code (MSC4108), from both ends: the new device and the
// one that is signed in. The keys travel with it, so the new device is
// verified as soon as it is in. Either end may show the code; the other
// reads it.

import Foundation
import MatrixRustSDK
import RelayInterface

/// Where a QR sign-in is, for either end.
public enum QrLinkStep {
    case starting
    /// To be drawn as a QR code and read by the other device.
    case showCode(Data)
    /// The other device shows two digits, which the person types here.
    case enterDigits((UInt8) async throws -> Void)
    /// To be typed into the other device.
    case showDigits(String)
    /// The sign-in page shows this code too.
    case waitingForApproval(userCode: String)
    /// To be opened in the browser, to allow the new device.
    case openPage(URL)
    case finishing
    case done
}

public enum QrLinkError: LocalizedError {
    case notACode
    case wrongKind
    case notSupported

    public var errorDescription: String? {
        switch self {
        case .notACode: "That is not a Matrix sign-in code."
        case .wrongKind: "Both devices are on the same side of this. One has to be signed in already, and the other not."
        case .notSupported: "This server does not support signing in with a QR code."
        }
    }
}

extension MatrixService {
    // MARK: The device that signs in

    /// Signs in with a code this device shows.
    public func signInShowingQrCode(homeserver: String, onStep: @escaping @MainActor (QrLinkStep) -> Void) async throws {
        try await signInWithQr(server: homeserver) { handler in
            try await handler.generate(progressListener: QrListener<GeneratedQrLoginProgress> { progress in
                switch progress {
                case .starting: onStep(.starting)
                case .qrReady(let code): onStep(.showCode(code.toBytes()))
                case .qrScanned(let sender): onStep(.enterDigits { try await sender.send(code: $0) })
                case .waitingForToken(let userCode): onStep(.waitingForApproval(userCode: userCode))
                case .syncingSecrets: onStep(.finishing)
                case .done: break // once the session is kept, below
                }
            })
        }
        onStep(.done)
    }

    /// Signs in with a code the signed-in device shows.
    public func signInScanning(qrCode: Data, onStep: @escaping @MainActor (QrLinkStep) -> Void) async throws {
        guard let code = try? QrCodeData.fromBytes(bytes: qrCode) else { throw QrLinkError.notACode }
        guard case .reciprocate = code.intent() else { throw QrLinkError.wrongKind }
        guard let server = code.baseUrl() ?? code.serverName() else { throw QrLinkError.notACode }
        try await signInWithQr(server: server) { handler in
            try await handler.scan(qrCodeData: code, progressListener: QrListener<QrLoginProgress> { progress in
                switch progress {
                case .starting: onStep(.starting)
                case .establishingSecureChannel(_, let digits): onStep(.showDigits(digits))
                case .waitingForToken(let userCode): onStep(.waitingForApproval(userCode: userCode))
                case .syncingSecrets: onStep(.finishing)
                case .done: break
                }
            })
        }
        onStep(.done)
    }

    private func signInWithQr(
        server: String, _ run: @escaping (LoginWithQrCodeHandler) async throws -> Void
    ) async throws {
        // Starting one clears what is on disk, so only when nobody is signed in.
        func requireSignedOut() throws {
            switch authState {
            case .loggedOut, .error: return
            default: throw RoomToolError.unavailable
            }
        }
        // Before anything touches the disk, which a sign-out still clears.
        await finishSignOut()
        try requireSignedOut()
        // Again after waiting for the last sync to end: another sign-in may be
        // under way since, with stores of its own.
        let (client, userId) = try await auth.signInWithQr(server: server, check: requireSignedOut) { handler in
            try await run(handler)
            try requireSignedOut()
        }
        await adoptQrClient(client, userId: userId)
    }

    // MARK: The device that is signed in

    /// Lets a new device in with a code this device shows.
    public func linkDeviceShowingQrCode(onStep: @escaping @MainActor (QrLinkStep) -> Void) async throws {
        try await linkHandler().generate(progressListener: QrListener<GrantGeneratedQrLoginProgress> { progress in
            switch progress {
            case .starting: onStep(.starting)
            case .qrReady(let code): onStep(.showCode(code.toBytes()))
            case .qrScanned(let sender): onStep(.enterDigits { try await sender.send(code: $0) })
            case .waitingForAuth(let uri): Self.open(uri, onStep)
            case .syncingSecrets: onStep(.finishing)
            case .done: break
            }
        })
        onStep(.done)
    }

    /// Lets in the new device that shows a code.
    public func linkDevice(qrCode: Data, onStep: @escaping @MainActor (QrLinkStep) -> Void) async throws {
        guard let code = try? QrCodeData.fromBytes(bytes: qrCode) else { throw QrLinkError.notACode }
        guard case .login = code.intent() else { throw QrLinkError.wrongKind }
        try await linkHandler().scan(qrCodeData: code, progressListener: QrListener<GrantQrLoginProgress> { progress in
            switch progress {
            case .starting: onStep(.starting)
            case .establishingSecureChannel(_, let digits): onStep(.showDigits(digits))
            case .waitingForAuth(let uri): Self.open(uri, onStep)
            case .syncingSecrets: onStep(.finishing)
            case .done: break
            }
        })
        onStep(.done)
    }

    public func canLinkDevices() async -> Bool {
        guard let client = currentClient else { return false }
        return (try? await client.client.isLoginWithQrCodeSupported()) ?? false
    }

    private func linkHandler() async throws -> GrantLoginWithQrCodeHandler {
        guard let client = currentClient else { throw RoomToolError.unavailable }
        guard await canLinkDevices() else { throw QrLinkError.notSupported }
        return client.client.newGrantLoginWithQrCodeHandler()
    }

    /// The address comes from the server, and only a web page may open.
    private static func open(_ uri: String, _ onStep: @MainActor (QrLinkStep) -> Void) {
        guard let url = URL(string: uri), url.scheme == "https", url.host() != nil else { return }
        onStep(.openPage(url))
    }
}

extension AuthenticationService {
    /// - Returns: The signed-in client, its session kept.
    func signInWithQr(
        server: String, check: () throws -> Void, run: (LoginWithQrCodeHandler) async throws -> Void
    ) async throws -> (ClientProxy, String) {
        try await clearStores(check: check)
        let client = try await makeBuilder().serverNameOrHomeserverUrl(server).buildClient()
        try Self.requireSecureHomeserver(client.homeserver())
        guard try await client.isLoginWithQrCodeSupported() else { throw QrLinkError.notSupported }
        let handler = client.newLoginWithQrCodeHandler(oauthConfiguration: OAuthConfiguration(
            clientName: "Metrix",
            redirectUri: OAuthClientIdentity.redirectURI,
            clientUri: OAuthClientIdentity.clientURI,
            logoUri: OAuthClientIdentity.logoURI,
            tosUri: nil,
            policyUri: OAuthClientIdentity.policyURI,
            staticRegistrations: [:]
        ))
        do {
            try await run(handler)
            // The SDK does not stop when the sheet closes. Whoever cancelled
            // must not find themselves signed in later.
            try Task.checkCancellation()
        } catch {
            try? await client.logout()
            throw error
        }
        let session = try client.session()
        saveSession(session)
        return (try ClientProxy(client: client), session.userId)
    }
}

/// Every QR progress listener: its updates, in order, on the main actor.
nonisolated private final class QrListener<Progress: Sendable>: Sendable {
    private let continuation: AsyncStream<Progress>.Continuation

    init(_ handle: @escaping @MainActor (Progress) -> Void) {
        let (stream, continuation) = AsyncStream.makeStream(of: Progress.self)
        self.continuation = continuation
        Task { @MainActor in
            for await progress in stream { handle(progress) }
        }
    }

    deinit { continuation.finish() }

    func onUpdate(state: Progress) { continuation.yield(state) }
}

extension QrListener: GeneratedQrLoginProgressListener where Progress == GeneratedQrLoginProgress {}
extension QrListener: QrLoginProgressListener where Progress == QrLoginProgress {}
extension QrListener: GrantGeneratedQrLoginProgressListener where Progress == GrantGeneratedQrLoginProgress {}
extension QrListener: GrantQrLoginProgressListener where Progress == GrantQrLoginProgress {}

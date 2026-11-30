import LocalAuthentication

struct AuthenticationError: Error, Equatable {
    let message: String
}

protocol Authenticator {
    func authenticate(reason: String) async throws
}

/// See docs/authentication.md.
struct LocalAuthenticator: Authenticator {
    let policy: LAPolicy
    /// Shows the system dialog and returns its answer; tests stand in for it.
    var evaluate: (LAPolicy, String) async throws -> Bool = Self.askTheUser

    func authenticate(reason: String) async throws {
        let isConfirmed: Bool

        do {
            isConfirmed = try await evaluate(policy, reason)
        } catch {
            throw AuthenticationError(message: error.localizedDescription)
        }

        guard isConfirmed else {
            throw AuthenticationError(message: "not confirmed")
        }
    }

    /// A new context for every request; see docs/authentication.md.
    private static func askTheUser(policy: LAPolicy, reason: String) async throws -> Bool {
        let context = LAContext()
        // The user is refusing a request made by another program, not cancelling an action of their own.
        context.localizedCancelTitle = "Deny"

        return try await context.evaluatePolicy(policy, localizedReason: reason)
    }
}

extension AuthPolicy {
    var localAuthenticationPolicy: LAPolicy {
        switch self {
        case .any:
            .deviceOwnerAuthentication
        case .biometry:
            .deviceOwnerAuthenticationWithBiometrics
        }
    }
}

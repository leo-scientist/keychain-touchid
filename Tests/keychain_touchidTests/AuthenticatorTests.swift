import Foundation
import LocalAuthentication
import Testing
@testable import keychain_touchid

@Suite struct AuthenticatorTests {
    @Test func policySettingSelectsTheAuthenticationStrength() {
        #expect(AuthPolicy.any.localAuthenticationPolicy == .deviceOwnerAuthentication)
        #expect(AuthPolicy.biometry.localAuthenticationPolicy == .deviceOwnerAuthenticationWithBiometrics)
    }
}

/// The dialog itself cannot be automated; these stand in for its answer.
@Suite struct LocalAuthenticatorTests {
    private struct DialogError: LocalizedError {
        var errorDescription: String? { "Canceled by user." }
    }

    @Test func confirmationLetsTheRequestThrough() async throws {
        let authenticator = LocalAuthenticator(policy: .deviceOwnerAuthentication) { _, _ in true }

        try await authenticator.authenticate(reason: "give the secret")
    }

    @Test func anAnswerThatIsNotAConfirmationIsARefusal() async {
        let authenticator = LocalAuthenticator(policy: .deviceOwnerAuthentication) { _, _ in false }

        await #expect(throws: AuthenticationError(message: "not confirmed")) {
            try await authenticator.authenticate(reason: "give the secret")
        }
    }

    @Test func aDialogThatFailsIsARefusalWithItsReason() async {
        let authenticator = LocalAuthenticator(policy: .deviceOwnerAuthentication) { _, _ in throw DialogError() }

        await #expect(throws: AuthenticationError(message: "Canceled by user.")) {
            try await authenticator.authenticate(reason: "give the secret")
        }
    }

    @Test func dialogIsAskedWithThePolicyAndTheReason() async throws {
        let asked = AskedDialog()
        let authenticator = LocalAuthenticator(policy: .deviceOwnerAuthenticationWithBiometrics) { policy, reason in
            await asked.record(policy, reason)

            return true
        }

        try await authenticator.authenticate(reason: "give the secret")

        #expect(
            await asked.requests == ["\(LAPolicy.deviceOwnerAuthenticationWithBiometrics.rawValue): give the secret"])
    }
}

private actor AskedDialog {
    private(set) var requests: [String] = []

    func record(_ policy: LAPolicy, _ reason: String) {
        requests.append("\(policy.rawValue): \(reason)")
    }
}

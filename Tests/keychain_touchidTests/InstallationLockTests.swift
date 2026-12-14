import Foundation
import Testing
@testable import keychain_touchid

@Suite struct InstallationLockTests {
    private let item = ItemID(service: "test", account: "sam")
    private let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    private func installerStatus() throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        process.arguments = ["-kns", "-t", "0", directory.path, "/usr/bin/true"]
        try process.run()
        process.waitUntilExit()

        return process.terminationStatus
    }

    @Test func simultaneousWritersExcludeTheInstallerUntilBothFinish() throws {
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = try #require(try InstallationLock.acquire(for: .set(item), in: directory.path))
        let second = try #require(try InstallationLock.acquire(for: .delete(item), in: directory.path))
        #expect(try installerStatus() != 0)
        try first.close()
        #expect(try installerStatus() != 0)
        try second.close()
        #expect(try installerStatus() == 0)
    }

    @Test func installerBlocksWritersButAllowsTheSenderAndReceiver() throws {
        defer { try? FileManager.default.removeItem(at: directory) }

        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_EXLOCK | O_NONBLOCK)
        try #require(descriptor >= 0)

        defer { close(descriptor) }

        for command in [Command.set(item), .delete(item), .purge] {
            let error = try #require(throws: InstallationLock.Failure.self) {
                try InstallationLock.acquire(for: command, in: directory.path)
            }

            #expect(Failure(error).code == .failure)
            #expect(Failure(error).message.contains("in progress"))
        }

        for command in [Command.handover, .receive, .get(item, useCache: false), .list(service: nil)] {
            #expect(try InstallationLock.acquire(for: command, in: directory.path) == nil)
        }
    }
}

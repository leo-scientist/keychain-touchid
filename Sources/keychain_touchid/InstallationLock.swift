import Foundation

/// Writers share the installer's directory lock. The installer holds it exclusively across hand-over.
enum InstallationLock {
    static let directory = "/usr/local/bin"

    struct Failure: Error, Equatable {
        let message: String
    }

    static func acquire(for command: Command, in path: String = directory) throws -> FileHandle? {
        switch command {
        case .set, .delete, .purge:
            break
        case .get, .list, .handover, .receive:
            return nil
        }

        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_SHLOCK | O_NONBLOCK)

        guard descriptor >= 0 else {
            let reason = errno == EWOULDBLOCK ? "an installation is in progress" : String(cString: strerror(errno))

            throw Failure(message: "cannot lock \(path): \(reason)")
        }

        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}

import Foundation
import Security

/// Check each path component from a trusted directory down. See docs/settings.md#who-may-write-it.
struct RootOwned {
    static let system = RootOwned(root: "/", owner: 0)

    let root: String
    let owner: uid_t

    struct Failure: Error {
        let message: String
    }

    enum Problem: Equatable {
        case wrongType
        case wrongOwner
        case writableByOthers
    }

    static func problem(owner: uid_t, mode: mode_t, type: mode_t, requiredOwner: uid_t = 0) -> Problem? {
        guard mode & S_IFMT == type else {
            return .wrongType
        }

        guard owner == requiredOwner else {
            return .wrongOwner
        }

        guard mode & (S_IWGRP | S_IWOTH) == 0 else {
            return .writableByOthers
        }

        return nil
    }

    /// Missing components are allowed for optional settings. All existing parents must still be trusted.
    func openFile(at path: String) throws(Failure) -> FileHandle? {
        let prefix = root == "/" ? root : root + "/"
        let components = path.dropFirst(prefix.count).split(separator: "/")

        guard path.hasPrefix(prefix), !components.isEmpty, !components.contains("..") else {
            throw Failure(message: "invalid path under \(root)")
        }

        var current = root

        for (index, component) in components.enumerated() {
            current = (current as NSString).appendingPathComponent(String(component))
            let isFile = index == components.count - 1
            // A FIFO would block before fstat could reject it.
            let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (isFile ? 0 : O_DIRECTORY)
            let descriptor = open(current, flags)

            guard descriptor >= 0 else {
                if errno == ENOENT {
                    return nil
                }

                throw Failure(message: "cannot open \(current): \(String(cString: strerror(errno)))")
            }

            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try validate(handle, path: current, type: isFile ? S_IFREG : S_IFDIR)

            if isFile {
                return handle
            }
        }

        return nil
    }

    /// Used by the installer and by the sender, which can also be invoked on its own.
    func verifyBuild(at path: String, allowMissing: Bool = false) throws(Failure) {
        guard try openFile(at: path) != nil else {
            if allowMissing {
                return
            }

            throw Failure(message: "\(path) is missing")
        }

        guard access(path, X_OK) == 0 else {
            throw Failure(message: "\(path) is not executable")
        }

        let url = URL(fileURLWithPath: path) as CFURL
        let checks = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        var code: SecStaticCode?

        guard SecStaticCodeCreateWithPath(url, [], &code) == errSecSuccess, let code,
            SecStaticCodeCheckValidity(code, checks, nil) == errSecSuccess
        else {
            throw Failure(message: "\(path) has no valid signature")
        }

        let signing = SecCSFlags(rawValue: kSecCSSigningInformation)
        var information: CFDictionary?

        guard SecCodeCopySigningInformation(code, signing, &information) == errSecSuccess,
            let attributes = information as? [String: Any],
            let flags = attributes[kSecCodeInfoFlags as String] as? UInt32,
            SecCodeSignatureFlags(rawValue: flags).contains(.runtime)
        else {
            throw Failure(message: "\(path) lacks the hardened runtime")
        }
    }

    private func validate(_ handle: FileHandle, path: String, type: mode_t) throws(Failure) {
        var info = stat()

        guard fstat(handle.fileDescriptor, &info) == 0 else {
            throw Failure(message: "cannot inspect \(path): \(String(cString: strerror(errno)))")
        }

        let problem = Self.problem(owner: info.st_uid, mode: info.st_mode, type: type, requiredOwner: owner)

        if problem == .wrongType {
            let kind = type == S_IFDIR ? "a directory" : "a regular file"

            throw Failure(message: "\(path) is not \(kind)")
        }

        guard problem == nil else {
            throw Failure(message: "\(path) must be owned by user id \(owner) and not writable by group or others")
        }

        guard Self.hasSafeACL(handle.fileDescriptor) else {
            throw Failure(message: "\(path) has an unreadable ACL or one that allows changes")
        }
    }

    /// Even a mode of 0755 can carry additional grants. Allow read-only grants and deny entries.
    private static func hasSafeACL(_ descriptor: Int32) -> Bool {
        guard let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else {
            return errno == ENOENT
        }

        defer {
            acl_free(UnsafeMutableRawPointer(acl))
        }

        let readOnly = [
            ACL_READ_DATA, ACL_READ_ATTRIBUTES, ACL_READ_EXTATTRIBUTES, ACL_READ_SECURITY,
            ACL_EXECUTE, ACL_SYNCHRONIZE,
        ].reduce(acl_permset_mask_t(0)) { $0 | acl_permset_mask_t($1.rawValue) }
        var entry: acl_entry_t?
        var cursor = ACL_FIRST_ENTRY

        while acl_get_entry(acl, Int32(cursor.rawValue), &entry) == 0 {
            cursor = ACL_NEXT_ENTRY
            var tag = ACL_UNDEFINED_TAG
            var mask: acl_permset_mask_t = 0

            guard acl_get_tag_type(entry, &tag) == 0, acl_get_permset_mask_np(entry, &mask) == 0,
                tag == ACL_EXTENDED_DENY || (tag == ACL_EXTENDED_ALLOW && mask & ~readOnly == 0)
            else {
                return false
            }
        }

        // Darwin reports EINVAL at the end of the entry list, including an empty ACL.
        return errno == EINVAL
    }
}

import Darwin

package enum DatalessFilePolicy {
    package struct Unavailable: Error {}

    /// Keep this scope synchronous because macOS applies it to the current thread.
    package static func withoutMaterialization<T>(unavailable: @autoclosure () -> any Error = Unavailable(),
                                                   _ action: () throws -> T) throws -> T {
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(policy, scope)
        guard previous >= 0 else { throw unavailable() }
        defer { _ = setiopolicy_np(policy, scope, previous) }
        guard setiopolicy_np(policy, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0,
              getiopolicy_np(policy, scope) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF else {
            throw unavailable()
        }
        return try action()
    }
}

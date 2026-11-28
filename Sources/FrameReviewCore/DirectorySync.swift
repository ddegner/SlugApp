import Darwin

/// Returns the final errno so each caller can report the failure in its own domain.
func syncDirectoryDescriptor(_ descriptor: Int32) -> Int32? {
    while fsync(descriptor) != 0 {
        let code = errno
        if code != EINTR { return code }
    }
    return nil
}

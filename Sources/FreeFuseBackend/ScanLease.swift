import Darwin
import Foundation

/// Advisory per-connection process lock; the OS releases it on crash, so recovery does not steal live jobs.
final class ScanLease {
    private let descriptor: Int32
    init(directory: URL, connection: UUID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        descriptor = open(directory.appendingPathComponent(connection.uuidString + ".lock").path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw BackendError.invalidResource }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { close(descriptor); throw BackendError.alreadyScanning }
    }
    deinit { flock(descriptor, LOCK_UN); close(descriptor) }
}

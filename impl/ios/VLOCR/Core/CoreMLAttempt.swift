import Foundation

/// Leaves a marker across process termination, which cannot be caught by Swift or ORT.
enum CoreMLAttempt {
    private static let lock = NSLock()
    private static let marker = URL.documentsDirectory.appendingPathComponent(".coreml-in-progress")

    static func recoverInterrupted() -> String? {
        lock.withLock {
            guard let phase = try? String(contentsOf: marker, encoding: .utf8) else { return nil }
            try? FileManager.default.removeItem(at: marker)
            return phase
        }
    }

    static func run<T>(_ phase: String, _ operation: (Bool) throws -> T) rethrows -> T {
        try lock.withLock {
            do {
                try Data(phase.utf8).write(to: marker, options: .atomic)
            } catch {
                VLOCRLogging.note("Core ML：无法保存诊断记录。\(error.localizedDescription)", level: .warn)
                return try operation(false)
            }
            defer { try? FileManager.default.removeItem(at: marker) }
            VLOCRLogging.note("Core ML：开始\(phase)")
            return try operation(true)
        }
    }
}

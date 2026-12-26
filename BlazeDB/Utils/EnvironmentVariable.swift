import Foundation

/// The value of one environment variable. `ProcessInfo.environment` copies all of them on every call, which costs more
/// than the write itself when a write asks several times.
///
/// Do not change the same variable on another thread at that moment: the text can then be incomplete.
func environmentVariable(_ name: String) -> String? {
    getenv(name).map { String(cString: $0) }
}

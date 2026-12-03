import BenchCore
import Foundation

public enum Downloads {
    /// Fetches every enabled variant at its pinned revision and records where
    /// it lives. Measured loads then read from disk only (see ModelLoading).
    /// Nothing is loaded here: a variant too large for the iPhone must fail
    /// inside a measured block, where the failure is recorded as a result.
    public static func prefetch(
        config: BenchConfig, state: URL, progress: @Sendable (String) -> Void
    ) async throws {
        for model in config.enabledModels {
            for bits in [4, 8] {
                let v = model.variant(bits: bits)!
                progress("fetching \(v.id) @ \(v.revision.prefix(12))")
                let dir = try await ModelLoading.download(v, state: state)
                progress("  -> \(dir.path)")
            }
        }
        progress("all variants present")
    }
}

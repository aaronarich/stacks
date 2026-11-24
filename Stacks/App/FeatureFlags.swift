import Foundation

/// Compile-time feature flags.
///
/// Flags default to off for public builds. To turn one on locally without changing tracked
/// project settings, add its name to `SWIFT_ACTIVE_COMPILATION_CONDITIONS` (in Xcode Build
/// Settings or a local untracked `.xcconfig`).
nonisolated enum FeatureFlags {
    /// On-device iCloud Mail IMAP archive import and search (`Archive/`).
    #if ICLOUD_ARCHIVE
    static let icloudArchive = true
    #else
    static let icloudArchive = false
    #endif
}

import ActivityKit
import Foundation

/// Shared between the app and the widget extension (compiled into both).
@available(iOS 16.1, *)
struct DriveDownloadAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var fileName: String
        var downloadedBytes: Int64
        var totalBytes: Int64
        var speedBytesPerSecond: Double
        var state: String // Running / Paused / Done / Failed

        var fraction: Double {
            guard totalBytes > 0 else { return state == "Done" ? 1 : 0 }
            return min(1, max(0, Double(downloadedBytes) / Double(totalBytes)))
        }
    }

    var downloadID: String
}

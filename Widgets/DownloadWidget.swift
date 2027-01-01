import ActivityKit
import SwiftUI
import WidgetKit

@available(iOS 16.1, *)
struct DriveDownloadLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DriveDownloadAttributes.self) { context in
            // Lock Screen / banner
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: icon(context.state.state))
                        .foregroundColor(.orange)
                    Text(context.state.fileName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(percent(context.state))
                        .font(.subheadline.weight(.bold))
                        .monospacedDigit()
                }
                ProgressView(value: context.state.fraction)
                    .tint(.orange)
                Text(detail(context.state))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            .padding(14)
            .activityBackgroundTint(Color.black.opacity(0.55))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: icon(context.state.state))
                        .foregroundColor(.orange)
                        .font(.title3)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(percent(context.state))
                        .font(.headline.weight(.bold))
                        .monospacedDigit()
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.fileName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 4) {
                        ProgressView(value: context.state.fraction)
                            .tint(.orange)
                        Text(detail(context.state))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
            } compactLeading: {
                Image(systemName: icon(context.state.state))
                    .foregroundColor(.orange)
            } compactTrailing: {
                Text(percent(context.state))
                    .font(.caption.weight(.bold))
                    .monospacedDigit()
            } minimal: {
                Image(systemName: icon(context.state.state))
                    .foregroundColor(.orange)
            }
        }
    }

    private func icon(_ state: String) -> String {
        switch state {
        case "Done": return "checkmark.circle.fill"
        case "Paused": return "pause.circle.fill"
        case "Failed": return "exclamationmark.circle.fill"
        default: return "arrow.down.circle.fill"
        }
    }

    private func percent(_ state: DriveDownloadAttributes.ContentState) -> String {
        "\(Int((state.fraction * 100).rounded()))%"
    }

    private func detail(_ state: DriveDownloadAttributes.ContentState) -> String {
        let done = ByteCountFormatter.string(fromByteCount: state.downloadedBytes, countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: state.totalBytes, countStyle: .file)
        var text = state.totalBytes > 0 ? "\(done) of \(total)" : done
        if state.state == "Running", state.speedBytesPerSecond > 0 {
            let speed = ByteCountFormatter.string(
                fromByteCount: Int64(state.speedBytesPerSecond), countStyle: .file)
            text += " · \(speed)/s"
            let remaining = Double(max(0, state.totalBytes - state.downloadedBytes)) / state.speedBytesPerSecond
            if state.totalBytes > 0, remaining.isFinite {
                let minutes = Int(remaining) / 60
                text += minutes >= 60
                    ? " · \(minutes / 60)h \(minutes % 60)m left"
                    : " · \(max(1, minutes))m left"
            }
        } else if state.state != "Running" {
            text += " · \(state.state)"
        }
        return text
    }
}

@main
struct RouterFilesWidgets: WidgetBundle {
    var body: some Widget {
        if #available(iOS 16.1, *) {
            DriveDownloadLiveActivity()
        }
    }
}

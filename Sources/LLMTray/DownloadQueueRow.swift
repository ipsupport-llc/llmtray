import LLMTrayCore
import SwiftUI

/// Downloads in the popover, so they're seen with their windows closed:
/// the download queue (adr/0013), one compact row while anything waits,
/// runs or failed -- the running item with its progress and how many
/// wait, a failed one with Retry -- then a chat model downloading from the
/// model browser, and image or music models downloading from anywhere.
@MainActor
struct DownloadQueueRow: View {
    @EnvironmentObject private var queue: DownloadQueue

    var body: some View {
        let current = queue.state.current
        VStack(spacing: 0) {
            queueRows
            // The queue's own chat model is in its row already (one it
            // waits for, started in the browser, is not).
            BrowserDownloadRow(browser: queue.browser,
                               queueChatModel: queue.ownsBrowserDownload ? current.flatMap { $0.kind == .chatModel ? $0.target : nil } : nil)
            // As is an image or music model the queue downloads itself.
            MediaDownloadRows(downloads: .shared, queueItem: queue.ownsMediaDownload ? current.map(DownloadQueue.name(of:)) : nil)
        }
    }

    @ViewBuilder
    private var queueRows: some View {
        let items = queue.state.items
        let running = queue.state.current
        let waiting = items.filter { $0.status == .pending }.count
        let failed = items.first { if case .failed = $0.status { return true } else { return false } }
        if running != nil || waiting > 0 || failed != nil {
            VStack(alignment: .leading, spacing: 4) {
                if let running {
                    runningRow(running, waiting: waiting)
                } else if waiting > 0 {
                    Text(String(format: NSLocalizedString("Downloads waiting: %lld", comment: "download queue row"), waiting))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let failed, case .failed(let message) = failed.status {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(String(format: NSLocalizedString("%@ didn't download: %@", comment: "download queue row: item, reason"),
                                    DownloadQueue.name(of: failed), message))
                            .font(.caption).lineLimit(2)
                        Spacer()
                        Button("Retry") { queue.retry(failed.id) }.controlSize(.small)
                        Button { queue.dismiss(failed.id) } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless).controlSize(.small)
                            .help(Text("Dismiss"))
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color.secondary.opacity(0.08))
        }
    }

    /// "42% · 2.1 GB of 5 GB" (or just the percentage, size unknown).
    static func progressText(_ progress: Double, of total: Int64?) -> String {
        let percent = String(format: NSLocalizedString("%lld%%", comment: "download progress percentage"), Int(progress * 100))
        guard let total, total > 0 else { return percent }
        return String(format: NSLocalizedString("%@ · %@ of %@", comment: "download progress: percentage, done, total"),
                      percent, ModelCatalog.format(Int64(Double(total) * progress)), ModelCatalog.format(total))
    }

    private func runningRow(_ item: DownloadQueueState.Item, waiting: Int) -> some View {
        let progress: Double? = { if case .running(let p) = item.status { return p } else { return nil } }()
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle").foregroundStyle(.secondary)
                Text(String(format: NSLocalizedString("Downloading %@", comment: "download queue row"), DownloadQueue.name(of: item)))
                    .font(.caption).lineLimit(1).truncationMode(.middle)
                Spacer()
                if waiting > 0 {
                    Text(String(format: NSLocalizedString("%lld more", comment: "download queue row: items waiting"), waiting))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button { queue.cancel(item.id) } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.borderless).controlSize(.small)
                    .help(Text("Cancel this download"))
            }
            if let progress {
                HStack(spacing: 6) {
                    ProgressView(value: progress).controlSize(.small)
                    Text(Self.progressText(progress, of: item.approxBytes))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                }
            } else {
                ProgressView().progressViewStyle(.linear).controlSize(.small)
            }
            if !queue.detail.isEmpty {
                Text(verbatim: queue.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

/// A chat model the model browser downloads: its progress, speed and time
/// left, Pause and Cancel; the name opens the browser.
@MainActor
private struct BrowserDownloadRow: View {
    @ObservedObject var browser: HFModelBrowser
    /// The download queue's running chat model: shown by its row.
    let queueChatModel: String?

    var body: some View {
        if let repo = browser.downloadingID, repo != queueChatModel {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle").foregroundStyle(.secondary)
                    Button { NotificationCenter.default.post(name: .showHFBrowser, object: nil) } label: {
                        Text(String(format: NSLocalizedString("Downloading %@", comment: "download queue row"), repo))
                            .font(.caption).lineLimit(1).truncationMode(.middle)
                    }
                    .buttonStyle(.plain)
                    .help(Text("Show in the model browser"))
                    Spacer()
                    Button {
                        if browser.isPaused { browser.resumeDownload() } else { browser.pauseDownload() }
                    } label: {
                        Image(systemName: browser.isPaused ? "play.circle" : "pause.circle")
                    }
                    .buttonStyle(.borderless).controlSize(.small)
                    .help(Text(browser.isPaused ? "Resume download" : "Pause download"))
                    Button { browser.cancelDownload() } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.borderless).controlSize(.small)
                        .help(Text("Cancel download"))
                }
                HStack(spacing: 6) {
                    ProgressView(value: browser.downloadProgress).controlSize(.small)
                    Text(DownloadQueueRow.progressText(browser.downloadProgress, of: browser.downloadTotalBytes))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                }
                let status = browser.downloadStatusLine
                if !status.isEmpty {
                    Text(verbatim: status).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color.secondary.opacity(0.08))
        }
    }
}

/// Image and music models downloading (MediaDownloads), each with its bar.
@MainActor
private struct MediaDownloadRows: View {
    @ObservedObject var downloads: MediaDownloads
    /// The download queue's running item: shown by its row.
    let queueItem: String?

    var body: some View {
        ForEach(downloads.items.filter { $0.name != queueItem }) { item in
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "arrow.down.circle").foregroundStyle(.secondary)
                MediaDownloadProgress(status: String(format: NSLocalizedString("Downloading %@", comment: "download queue row"), item.name),
                                      entries: item.entries, total: item.total)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color.secondary.opacity(0.08))
        }
    }
}

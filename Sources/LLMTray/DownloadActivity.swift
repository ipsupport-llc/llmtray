import AppKit
import Combine
import Foundation
import LLMTrayCore
import UserNotifications

/// Image and music model downloads, wherever they were started (Settings,
/// the model browser, the download queue), so the menu bar can show them
/// once the window that started one is closed. Chat models are the
/// browser's own (HFModelBrowser.downloadingID).
@MainActor
final class MediaDownloads: ObservableObject {
    static let shared = MediaDownloads()

    struct Item: Identifiable, Equatable {
        let id = UUID()
        let name: String
        /// Its download folders, read for its progress.
        let entries: [MediaModels.Entry]
        let total: Int64
    }

    @Published private(set) var items: [Item] = []

    /// Runs `body` as the download of `name`: listed while it runs, and
    /// told to DownloadNotifier when it ends (a cancel is not).
    func track<T>(name: String, entries: [MediaModels.Entry], total: Int64,
                  _ body: () async throws -> T) async throws -> T {
        let item = Item(name: name, entries: entries, total: total)
        items.append(item)
        defer { items.removeAll { $0.id == item.id } }
        do {
            let value = try await body()
            DownloadNotifier.shared.ended(name: name, kind: .media, error: nil)
            return value
        } catch {
            if !Task.isCancelled, !(error is CancellationError) {
                DownloadNotifier.shared.ended(name: name, kind: .media, error: error.localizedDescription)
            }
            throw error
        }
    }
}

/// A system notification when a model download ends and its window isn't
/// in front: the download was otherwise visible only there.
@MainActor
final class DownloadNotifier {
    static let shared = DownloadNotifier()

    enum Kind { case chatModel, media }

    static let notificationPrefix = "download-"

    /// Where a running download shows (the popover, the model browser): a
    /// success while it's in front needs no notification; a failure is told.
    var isShownInFront: (Kind) -> Bool = { _ in false }

    private var cancellables: Set<AnyCancellable> = []

    /// The browser's chat-model downloads, through their end.
    func watch(_ browser: HFModelBrowser) {
        browser.downloadEnded
            .receive(on: DispatchQueue.main)
            .sink { [weak self] ended in self?.ended(name: ended.repo, kind: .chatModel, error: ended.error) }
            .store(in: &cancellables)
    }

    func ended(name: String, kind: Kind, error: String?) {
        // A failure always: its row goes when it ends, and the window that
        // started it may show nothing of it (a queue refusal, a closed one).
        guard ModelSwitchPrompter.canNotify, error != nil || !(NSApp.isActive && isShownInFront(kind)) else { return }
        ModelSwitchPrompter.shared.setUpNotifications()
        let content = UNMutableNotificationContent()
        if let error {
            content.title = NSLocalizedString("Download failed", comment: "download notification title")
            content.body = String(format: NSLocalizedString("%1$@: %2$@", comment: "download failed notification: model, reason"), name, error)
        } else {
            content.title = NSLocalizedString("Model downloaded", comment: "download notification title")
            content.body = String(format: NSLocalizedString("%@ is ready to use.", comment: "download notification: model"), name)
        }
        let request = UNNotificationRequest(identifier: Self.notificationPrefix + UUID().uuidString, content: content, trigger: nil)
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            try? await center.add(request)
        }
    }
}

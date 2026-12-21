import LLMTrayCore
import SwiftUI

/// A model runtime update in the popover (RuntimeManager's automatic
/// check), with what it brings: Update now, or Restart to Update with a
/// model running; Later puts this one off. While it installs, its progress;
/// then "updated" for a moment. The website build only: the App Store one
/// carries its runtime inside.
@MainActor
struct RuntimeUpdateRow: View {
    @EnvironmentObject private var runtime: RuntimeManager
    @EnvironmentObject private var server: ServerManager
    @EnvironmentObject private var benchmark: BenchmarkRunner

    var body: some View {
        #if APP_STORE
        EmptyView()
        #else
        Group {
            if let latest = runtime.offered {
                offer(latest)
            } else if case .updating = runtime.checkState {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: updatingText)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Color.secondary.opacity(0.08))
            } else if case .failed(let message) = runtime.checkState, runtime.justFailed {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(verbatim: message).font(.caption).lineLimit(2)
                    Spacer()
                    Button("Retry") { runtime.checkForUpdate() }.controlSize(.small)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Color.secondary.opacity(0.08))
            } else if runtime.justUpdated != nil {
                Label("Model runtime updated", systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Color.secondary.opacity(0.08))
            }
        }
        #endif
    }

    private var updatingText: String {
        let title = NSLocalizedString("Updating the model runtime…", comment: "server status while the mlx-lm runtime updates")
        if let detail = runtime.updateDetail { return title + " " + detail }
        return server.runtimeSetupText ?? title
    }

    /// What the button may do now, by the rule Settings > Updates follows
    /// (OperationAvailability): update with nothing running; restart an MLX
    /// model that runs, outside a benchmark; else wait.
    private enum Action { case update, restart, wait }

    private var action: Action {
        if OperationAvailability(server: server, benchmark: benchmark).canChangeRuntime { return .update }
        if case .running = server.state, !benchmark.isRunning, server.loadedModelPath != AppleSystemModel.id { return .restart }
        return .wait
    }

    private func offer(_ latest: String) -> some View {
        let shown = Array(runtime.changes.prefix(3))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "shippingbox.and.arrow.backward").foregroundStyle(.secondary)
                Text("Model runtime update").font(.caption.weight(.semibold))
                Spacer()
                Button("Later") { runtime.dismiss(latest) }
                    .buttonStyle(.borderless).controlSize(.small)
                    .help(Text("Not now: offered again with the next update. Settings › Updates has it meanwhile."))
                let action = action
                Button(action == .restart ? "Restart to Update" : "Update") {
                    switch action {
                    case .update:
                        runtime.applyUpdate(to: latest) { [server, benchmark] in
                            OperationAvailability(server: server, benchmark: benchmark).canChangeRuntime
                        }
                    case .restart: runtime.updateWithRestart(to: latest, server: server)
                    case .wait: break
                    }
                }
                .controlSize(.small)
                .disabled(action == .wait)
                .help(Text(action == .restart
                    ? "Stops the model, installs the update and starts the model again (a minute or two)."
                    : action == .update ? "Installs the update now (a minute or two); the next model start uses it."
                    : "Not now: the model is starting or unloaded for being idle, or a benchmark runs. Stop the model to update."))
            }
            if shown.isEmpty {
                Text("Fixes and model support in LLMTray's mlx-lm.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(shown, id: \.self) { title in
                    Text(verbatim: "• " + title).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                }
                if runtime.changes.count > shown.count {
                    Text(String(format: NSLocalizedString("and %lld more", comment: "runtime update: changes not listed"), runtime.changes.count - shown.count))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.secondary.opacity(0.08))
    }
}

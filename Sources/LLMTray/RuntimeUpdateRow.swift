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
                    Text(verbatim: server.runtimeSetupText ?? NSLocalizedString("Updating the model runtime…", comment: "server status while the mlx-lm runtime updates"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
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

    private var modelRunning: Bool {
        if case .running = server.state { return true }
        return false
    }

    private var serverBusy: Bool {
        if case .starting = server.state { return true }
        return false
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
                Button(modelRunning ? "Restart to Update" : "Update") {
                    if modelRunning {
                        runtime.updateWithRestart(to: latest) { try await server.restartToUpdateRuntime() }
                    } else {
                        runtime.applyUpdate(to: latest)
                    }
                }
                .controlSize(.small)
                .disabled(serverBusy)
                .help(Text(modelRunning
                    ? "Stops the model, installs the update and starts the model again (a minute or two)."
                    : "Installs the update now (a minute or two); the next model start uses it."))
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

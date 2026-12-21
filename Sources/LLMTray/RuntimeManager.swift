import Foundation
import LLMTrayCore

/// Manages the pinned commit of our own mlx-lm fork (ipsupport-llc/mlx-lm,
/// `main` branch) used by runtime/run_server.sh's venv. This app installs
/// mlx_lm exclusively from that fork -- never from PyPI -- since it carries
/// real fixes/features upstream doesn't have (NemotronH MTP self-
/// speculative decode, RotatingKVCache quantization, native
/// prism_hadamard_qwen35 support, server flags). Deliberately does NOT
/// auto-track the branch tip on every launch -- an in-progress commit on
/// `main` could be broken or mid-change; bumping the pin is a deliberate,
/// visible action instead (via Check for Updates here, which compares
/// against `main`'s current tip -- or `beta`'s, with beta updates on --
/// through the GitHub API).
@MainActor
final class RuntimeManager: ObservableObject {
    enum CheckState: Equatable {
        case idle
        case checking
        case upToDate(String)
        case updateAvailable(current: String, latest: String)
        case updating
        case failed(String)
    }

    @Published private(set) var checkState: CheckState = .idle
    /// What the offered update brings: its merged pull requests' titles,
    /// newest first.
    @Published private(set) var changes: [String] = []
    /// The commit just installed, for a moment ("Model runtime updated").
    @Published private(set) var justUpdated: String?
    /// An update started here failed: the popover says so (a plain check's
    /// failure stays in Settings).
    @Published private(set) var justFailed = false
    /// The offered update the user put off ("Later").
    @Published private(set) var dismissed = UserDefaults.standard[Pref.runtimeUpdateDismissed]

    /// The update to offer in the popover: available, not put off.
    var offered: String? {
        // None before the runtime's first setup (or after one that didn't
        // finish): that installs the pin.
        guard FileManager.default.isExecutableFile(atPath: venvPython), Self.installedVersion != nil else { return nil }
        if case .updateAvailable(_, let latest) = checkState, latest != dismissed { return latest }
        return nil
    }

    /// The update channel the last check went by: switching it (Beta off)
    /// drops what that check found.
    private var checkedBeta: Bool?
    private var channelWatch: NSObjectProtocol?

    func dismiss(_ commit: String) {
        dismissed = commit
        UserDefaults.standard[Pref.runtimeUpdateDismissed] = commit
    }

    private var automaticChecks: Timer?

    /// With automatic update checks on (Settings > Updates): a check soon
    /// after launch and once a day, so an update shows in the popover
    /// without opening Settings.
    func startAutomaticChecks() {
        guard automaticChecks == nil else { return }
        channelWatch = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let checked = self.checkedBeta, checked != UserDefaults.standard[Pref.betaUpdates] else { return }
                // A check still running sees the switch itself (it compares
                // its channel before offering).
                if case .checking = self.checkState { return }
                self.checkedBeta = nil
                if case .updateAvailable = self.checkState { self.checkState = .idle; self.changes = [] }
            }
        }
        let check = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, UserDefaults.standard[Pref.automaticUpdateChecks] else { return }
                switch self.checkState {
                case .checking, .updating: return
                default: self.checkForUpdate()
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: check)
        let timer = Timer(timeInterval: 24 * 3600, repeats: true) { _ in check() }
        RunLoop.main.add(timer, forMode: .common)
        automaticChecks = timer
    }

    private static let repo = "ipsupport-llc/mlx-lm"
    private static let stableBranch = "main"
    /// With "Receive beta updates" on, runtime updates follow the fork's
    /// `beta` branch: a runtime fix can reach beta testers without a new
    /// app build. Falls back to main if that branch doesn't exist.
    private static let betaBranch = "beta"
    private static var trackedBranch: String {
        UserDefaults.standard[Pref.betaUpdates] ? betaBranch : stableBranch
    }

    // The exact venv ServerManager runs the server from (outside the
    // bundle, so Sparkle updates don't wipe it) -- anything else and
    // "Update" here would pip-install into a venv nothing ever reads.
    private var venvPython: String { MLXRuntimeInstaller.venvPython }
    private var versionMarkerPath: String { MLXRuntimeInstaller.versionMarkerPath }

    func pinnedVersion() -> String? { RuntimePin.current?.ref }

    func checkForUpdate() {
        guard let current = pinnedVersion() else {
            checkState = .failed("could not read mlx_lm_runtime.json")
            return
        }
        checkState = .checking
        justFailed = false
        checkedBeta = UserDefaults.standard[Pref.betaUpdates]

        Task {
            do {
                // The tracked branch first, then main: a beta branch that
                // lags main must not hold a beta tester back -- nor, being
                // older, be offered as an update (GitHubCommits).
                var branches = [Self.trackedBranch]
                if Self.trackedBranch != Self.stableBranch { branches.append(Self.stableBranch) }
                var anyTip = false
                for branch in branches {
                    guard let tip = try await Self.tipCommit(of: branch) else { continue }
                    anyTip = true
                    if tip != current, try await GitHubCommits.isNewer(tip, than: current, in: Self.repo) {
                        let found = (try? await Self.mergedPullRequests(from: current, to: tip)) ?? []
                        // The channel switched while this ran: not its update.
                        guard checkedBeta == UserDefaults.standard[Pref.betaUpdates] else {
                            checkState = .idle
                            return
                        }
                        changes = found
                        checkState = .updateAvailable(current: current, latest: tip)
                        return
                    }
                }
                // The channel switched while this ran: its answer isn't this one's.
                guard checkedBeta == UserDefaults.standard[Pref.betaUpdates] else { checkState = .idle; return }
                checkState = anyTip ? .upToDate(current) : .failed("unexpected GitHub API response")
            } catch {
                checkState = .failed(error.localizedDescription)
            }
        }
    }

    /// The titles of the pull requests merged between two commits, newest
    /// first: a merge commit's message is "Merge pull request #N from …",
    /// a blank line, then the pull request's title.
    private static func mergedPullRequests(from base: String, to head: String) async throws -> [String] {
        let url = URL(string: "https://api.github.com/repos/\(repo)/compare/\(base)...\(head)")!
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let messages = (obj?["commits"] as? [[String: Any]] ?? []).compactMap { ($0["commit"] as? [String: Any])?["message"] as? String }
        return RuntimeChanges.titles(fromCommitMessages: messages)
    }

    /// The branch tip's commit SHA, nil if the branch doesn't exist (404).
    private static func tipCommit(of branch: String) async throws -> String? {
        let url = URL(string: "https://api.github.com/repos/\(repo)/commits/\(branch)")!
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if (response as? HTTPURLResponse)?.statusCode == 404 { return nil }
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return obj?["sha"] as? String
    }

    /// Bumps the pin and reinstalls the venv's mlx-lm at the new commit. If
    /// the install fails, this surfaces as a `.failed` state rather than
    /// silently leaving the venv on a half-installed commit; the venv is
    /// left on whatever the failed pip run got to either way -- rerunning
    /// this action will retry the install against the same target commit.
    /// `stillIdle`: asked once the installer's lock is held -- a model
    /// started while the update waited for it mustn't have its runtime
    /// reinstalled under it.
    func applyUpdate(to commit: String, stillIdle: @escaping @MainActor () -> Bool = { true }) {
        justFailed = false
        checkState = .updating
        Task {
            do {
                try await install(commit, stillIdle: stillIdle)
                finished(commit)
            } catch {
                checkState = .failed("update failed: \(error.localizedDescription)")
                justFailed = true
            }
        }
    }

    /// pip's step while an update installs here (the popover shows it).
    @Published private(set) var updateDetail: String?

    private func install(_ commit: String, stillIdle: @escaping @MainActor () -> Bool = { true }) async throws {
        defer { updateDetail = nil }
        // After a setup that's running (the setup wizard's), and a Start
        // meanwhile waits for this one.
        try await MLXRuntimeInstaller.exclusively { [self] in
            // A start that got here first installed it already (its model
            // may be running on it now): nothing to reinstall under it.
            if Self.installedVersion == commit { return try writePinnedVersion(commit) }
            guard stillIdle() else {
                throw NSError(domain: "RuntimeManager", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    NSLocalizedString("A model started meanwhile: update with it stopped, or with Restart to Update.", comment: "runtime update: refused")])
            }
            let archive = RuntimePin.archiveURL(RuntimePin.Pin(repo: Self.repo, ref: commit))
            try await PipProgress.install(venvPython, ["--force-reinstall", archive]) { [weak self] in self?.updateDetail = $0 }
            try writePinnedVersion(commit)
        }
    }

    /// What the runtime folder holds now (its version marker).
    static var installedVersion: String? {
        (try? String(contentsOfFile: MLXRuntimeInstaller.versionMarkerPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// With a model running: the pin moves, the model's restart installs it
    /// (ServerManager.restartToUpdateRuntime, its progress on the status
    /// line). A model that stopped meanwhile: installed here instead. Not
    /// installed after all (pip failed, Stop): the pin goes back, so a check
    /// offers the update again.
    func updateWithRestart(to commit: String, server: ServerManager) {
        justFailed = false
        checkState = .updating
        let previous = RuntimePin.current?.ref
        Task {
            do {
                try RuntimePin.setOverride(commit)
                try await server.restartToUpdateRuntime()
                if Self.installedVersion != commit { try await install(commit) }
                finished(commit)
            } catch {
                if Self.installedVersion == commit {
                    // Installed; the model's own start failed, and the
                    // status line says why, as for any start.
                    finished(commit)
                } else {
                    // Not installed (pip failed, Stop): the pin goes back,
                    // so a check offers the update again.
                    if let previous { try? RuntimePin.setOverride(previous) }
                    checkState = .failed("update failed: \(error.localizedDescription)")
                    justFailed = true
                }
            }
        }
    }

    private func finished(_ commit: String) {
        checkState = .upToDate(commit)
        changes = []
        justUpdated = commit
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            MainActor.assumeIsolated { if self?.justUpdated == commit { self?.justUpdated = nil } }
        }
    }

    /// Updates both the bundled pin (what a fresh install/first bootstrap
    /// will target) and the external venv's own version marker (what
    /// MLXRuntimeInstaller.ensureReady compares against to decide whether
    /// the venv needs touching) -- if only the bundled copy changed, the
    /// next server start would see the marker "behind" the pin and
    /// re-install right back down to the bundle's original commit,
    /// silently undoing the update this method just applied.
    private func writePinnedVersion(_ commit: String) throws {
        // In Application Support: writing into the signed bundle broke its
        // seal, failed where the app isn't writable, and an update undid it.
        try RuntimePin.setOverride(commit)
        try commit.write(toFile: versionMarkerPath, atomically: true, encoding: .utf8)
    }
}

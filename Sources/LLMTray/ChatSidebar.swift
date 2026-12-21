import LLMTrayCore
import SwiftUI
import UniformTypeIdentifiers

/// The saved chats, as in ChatGPT / Claude on the web: new chat and search
/// on top, then pinned chats, projects (folders of chats) and the recents
/// by day. Beside the chat in its window; over it in the popover.
struct ChatSidebar: View {
    @EnvironmentObject var chat: ChatClient
    @ObservedObject private var store = ChatLibraryStore.shared
    @ObservedObject private var tabs = ChatTabs.shared
    @ObservedObject private var indexer = ProjectIndexer.shared
    @ObservedObject private var memory = MemoryManager.shared
    /// Hides the sidebar (the popover's overlay closes; the window's
    /// collapses).
    let close: () -> Void
    /// The popover's overlay closes once a chat is picked.
    var closesOnOpen = false

    @State private var query = ""
    /// The search's results and the query they're for, worked out off
    /// the main thread (nil: not yet).
    @State private var found: (query: String, chats: [ChatSummary])?
    @State private var lastSearch: SearchKey?
    @State private var showsAllRecents = false
    /// The chat being renamed, and the list it's being renamed in (a
    /// pinned chat in a project shows twice).
    @State private var renaming: (chat: UUID, section: String)?
    @State private var renamingProject: UUID?
    @State private var chatDraft = ""
    @State private var projectDraft = ""
    @State private var chatToDelete: ChatSummary?
    /// "Don't Remember This Chat…" asked about.
    @State private var chatToOptOut: ChatSummary?
    /// "Remember This Chat" with what was said meanwhile put aside: read it?
    @State private var chatToResume: ChatSummary?
    @State private var projectToDelete: ChatLibrary.Project?
    /// The projects opened by hand (Pref.expandedProjects); closed by default.
    @State private var expandedProjects: Set<UUID> = Set(UserDefaults.standard[Pref.expandedProjects].compactMap(UUID.init(uuidString:)))
    /// The project of the open chat, shown open for it until another chat
    /// opens -- not remembered; closing it by hand holds until then.
    @State private var revealedProject: UUID?
    /// The chat whose project was closed by hand: for the app, not this
    /// sidebar (hidden and shown again, it's made anew).
    private static var revealDismissedFor: UUID?
    /// A chat just moved into a project: shown there, past the first five.
    @State private var movedChat: UUID?
    /// How many of an open project's chats show (five, then ten more at a
    /// time); back to five when it closes.
    @State private var projectChatsShown: [UUID: Int] = [:]
    @State private var hoveredProject: UUID?
    private static let projectChatsFirst = 5
    /// Where a dragged chat would land: a project's id, "pinned" or
    /// "recents-<age>".
    @State private var dropTarget: String?
    /// Files were dragged onto this project with Project files off: the
    /// hint to turn them on shows under it for a while.
    @State private var filesOffHint: UUID?
    @FocusState private var searchFocused: Bool
    @FocusState private var chatRenameFocused: Bool
    @FocusState private var projectRenameFocused: Bool
    /// The rename field got focus: losing it now commits (like Finder).
    /// Reset when another rename starts, whose field replacing this one
    /// drops the focus too.
    @State private var renameHadFocus = false

    private static let recentsShown = 25
    /// Re-read every few minutes: a window left open overnight regroups.
    @State private var now = Date()
    /// One for the app: a view's own would restart with every re-render.
    private static let clock = Timer.publish(every: 300, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if store.isReadOnly {
                Label("Pins and projects couldn't be loaded. Changes to them aren't saved until LLMTray restarts; a copy of the file is kept next to it.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if !query.isEmpty {
                        searchResults
                    } else {
                        pinnedSection
                        projectsSection
                        recentsSection
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
        }
        .task(id: SearchKey(query: query, revision: store.revision)) {
            let previous = lastSearch
            lastSearch = SearchKey(query: query, revision: store.revision)
            await runSearch(after: previous)
        }
        .background(.regularMaterial)
        .onReceive(Self.clock) { now = $0 }
        // The popover's overlay: typing searches, and Esc closes it.
        .onAppear { if closesOnOpen { DispatchQueue.main.async { searchFocused = true } } }
        .confirmationDialog(
            Text("Delete this chat?"), isPresented: Binding(get: { chatToDelete != nil }, set: { if !$0 { chatToDelete = nil } }),
            presenting: chatToDelete
        ) { summary in
            Button("Delete", role: .destructive) { store.delete(summary.id) }
        } message: { summary in
            Text(summary.title)
        }
        .confirmationDialog(
            Text("Don't remember this chat?"), isPresented: Binding(get: { chatToOptOut != nil }, set: { if !$0 { chatToOptOut = nil } }),
            presenting: chatToOptOut
        ) { summary in
            Button("Also Forget What It Taught", role: .destructive) {
                memory.change {
                    $0.setOptedOut(summary.id, true)
                    $0.forgetLearned(fromChat: summary.id, keepState: true)
                }
            }
            Button("Keep What It Taught") { memory.change { $0.setOptedOut(summary.id, true) } }
        } message: { _ in
            Text("Memory learns nothing more from it. Notes it already taught can go too, except ones you edited, pinned or approved.")
        }
        .confirmationDialog(
            Text("Remember this chat again?"), isPresented: Binding(get: { chatToResume != nil }, set: { if !$0 { chatToResume = nil } }),
            presenting: chatToResume
        ) { summary in
            Button("Also Read What Was Said Meanwhile") { memory.change { $0.setOptedOut(summary.id, false, readMeanwhile: true) } }
            Button("Only From Now On") { memory.change { $0.setOptedOut(summary.id, false, readMeanwhile: false) } }
        } message: { _ in
            Text("Memory can learn from what was written in it while it wasn't remembered, or only from what comes next.")
        }
        .confirmationDialog(
            Text("Delete this project?"), isPresented: Binding(get: { projectToDelete != nil }, set: { if !$0 { projectToDelete = nil } }),
            presenting: projectToDelete
        ) { project in
            Button("Delete Project", role: .destructive) { store.deleteProject(project.id) }
        } message: { _ in
            Text("Its chats stay, back among the recents; the project's instructions and files are deleted.")
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button { close() } label: { Image(systemName: "sidebar.left") }
                    .buttonStyle(.plain)
                    .help("Hide chats")
                    .accessibilityLabel("Hide chats")
                Spacer()
                Button { open { ChatTabs.shared.newTemporaryChat() } } label: { Image(systemName: "eye.slash") }
                    .buttonStyle(.plain)
                    .help("New temporary chat (⌘⇧N) -- nothing about it is ever saved")
                    .accessibilityLabel("New temporary chat")
            }
            .foregroundColor(.secondary)
            Button { open { ChatTabs.shared.newChat() } } label: {
                Label("New chat", systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(SidebarRowStyle(isSelected: false))
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                TextField("Search chats", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onExitCommand { if query.isEmpty { close() } else { query = "" } }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundColor(.secondary)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        }
        .padding(10)
    }

    // MARK: - Sections

    @ViewBuilder
    private var searchResults: some View {
        if let found {
            // Only chats still there: one deleted since the search isn't
            // offered until it's redone.
            let existing = Set(store.chats.map(\.id))
            let rows = found.chats.filter { existing.contains($0.id) }
            // Another query's results while the new one is worked out:
            // dimmed, not to be opened.
            let stale = found.query != query
            if rows.isEmpty && !stale {
                Text("No chats found").foregroundColor(.secondary).padding(8)
            }
            ForEach(rows) { row($0, in: "search") }
                .opacity(stale ? 0.4 : 1)
                .allowsHitTesting(!stale)
                // VoiceOver's own press action too.
                .accessibilityHidden(stale)
        }
    }

    /// What the search depends on: a new query or a saved chat redoes it.
    private struct SearchKey: Equatable {
        var query: String
        var revision: Int
    }

    /// Off the main thread, once typing pauses: a large library doesn't
    /// hold up the keys. A new key or a closed sidebar cancels it.
    @MainActor
    private func runSearch(after key: SearchKey?) async {
        guard !query.isEmpty else {
            found = nil
            return
        }
        // A saved chat redoes the search at once; typing waits for a pause.
        if key?.query != query {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
        }
        let chats = store.chats, query = self.query
        guard let result = await Self.search(chats, query: query), !Task.isCancelled else { return }
        found = (query, result)
    }

    /// Off the main actor (nonisolated async), and cancelled with the
    /// task that awaits it.
    nonisolated private static func search(_ chats: [ChatSummary], query: String) async -> [ChatSummary]? {
        let words = ChatSummary.searchWords(query)
        var result: [ChatSummary] = []
        for (i, chat) in chats.enumerated() {
            if i % 64 == 0, Task.isCancelled { return nil }
            if chat.matches(words: words) { result.append(chat) }
        }
        return result
    }

    @ViewBuilder
    private var pinnedSection: some View {
        let pinned = store.pinnedChats
        if !pinned.isEmpty {
            sectionTitle(Text("Pinned"))
                .dropZone("pinned", $dropTarget) { acceptChats($0) { store.setPinned($0, true) } }
            ForEach(pinned) { row($0, in: "pinned") }
        }
    }

    private var projectsSection: some View {
        Group {
            HStack {
                sectionTitle(Text("Projects"))
                Spacer()
                Button { newProject() } label: { Image(systemName: "plus") }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                    .padding(.top, 10)
                    .help("New project")
                    .accessibilityLabel("New project")
            }
            ForEach(store.library.projects) { project in
                projectRow(project)
                projectFileNotes(project.id)
                if isOpen(project.id) {
                    let chats = store.chats(inProject: project.id)
                    if chats.isEmpty {
                        (indexer.isEnabled ? Text("Drag chats or files here, or use a chat's menu") : Text("Drag chats here, or use a chat's menu"))
                            .font(.caption).foregroundColor(.secondary)
                            .padding(.leading, 34).padding(.vertical, 3)
                    }
                    let shown = shownCount(project.id, in: chats)
                    ForEach(chats.prefix(shown)) { row($0, in: "project").padding(.leading, 18) }
                    if chats.count > shown {
                        Button(String(format: NSLocalizedString("Show %lld more", comment: "sidebar: a project's chats not shown"), chats.count - shown)) {
                            projectChatsShown[project.id] = shown + 10
                        }
                        .buttonStyle(SidebarRowStyle(isSelected: false))
                        .font(.caption).foregroundColor(.secondary)
                        .padding(.leading, 18)
                    } else if (projectChatsShown[project.id] ?? 0) > Self.projectChatsFirst, chats.count > Self.projectChatsFirst {
                        Button("Show less") { projectChatsShown[project.id] = nil }
                            .buttonStyle(SidebarRowStyle(isSelected: false))
                            .font(.caption).foregroundColor(.secondary)
                            .padding(.leading, 18)
                    }
                }
            }
        }
        .onAppear { revealOpenChat() }
        .onChange(of: chat.currentSessionID) { _, _ in revealOpenChat() }
        .onChange(of: store.isLoaded) { _, _ in revealOpenChat() }
        // Pinned, unpinned or moved: where the open chat is now (the
        // publisher fires before the change lands).
        .onReceive(store.$library.dropFirst()) { _ in DispatchQueue.main.async { revealOpenChat() } }
    }

    // MARK: - Projects open and closed

    private func isOpen(_ project: UUID) -> Bool {
        expandedProjects.contains(project) || revealedProject == project
    }

    /// Five of an open project's chats, more as asked -- and always as far
    /// as the open chat, which mustn't hide in its own open project.
    private func shownCount(_ project: UUID, in chats: [ChatSummary]) -> Int {
        let asked = projectChatsShown[project] ?? Self.projectChatsFirst
        let kept = [chat.currentSessionID, movedChat].compactMap { id in id.flatMap { id in chats.firstIndex { $0.id == id } } }
        return max(asked, (kept.max() ?? -1) + 1)
    }

    private func setOpen(_ project: UUID, _ open: Bool) {
        withAnimation(.easeInOut(duration: 0.15)) {
            if open {
                expandedProjects.insert(project)
            } else {
                expandedProjects.remove(project)
                projectChatsShown[project] = nil
                if let moved = movedChat, store.library.projectOfChat[moved] == project { movedChat = nil }
                if revealedProject == project {
                    revealedProject = nil
                    Self.revealDismissedFor = chat.currentSessionID
                }
            }
        }
        // Projects deleted since are left out -- not against a library that
        // didn't load (read-only, empty): that would drop them all.
        if store.isLoaded, !store.isReadOnly {
            let known = Set(store.library.projects.map(\.id))
            expandedProjects = expandedProjects.filter(known.contains)
        }
        UserDefaults.standard[Pref.expandedProjects] = expandedProjects.map(\.uuidString).sorted()
    }

    /// The open chat's project shown open (a pinned chat shows under
    /// Pinned instead), unless it was closed by hand for this chat.
    private func revealOpenChat() {
        // Another chat opened: a project closed for the last one may open again.
        if let dismissed = Self.revealDismissedFor, dismissed != chat.currentSessionID { Self.revealDismissedFor = nil }
        var project: UUID?
        if let current = chat.currentSessionID, !store.library.isPinned(current), Self.revealDismissedFor != current {
            project = store.library.projectOfChat[current]
        }
        guard project != revealedProject else { return }
        // One shown open only for the chat closes back to five.
        if let old = revealedProject, !expandedProjects.contains(old) { projectChatsShown[old] = nil }
        revealedProject = project
    }

    /// A chat moved into `project` from the sidebar: it opens, with the chat
    /// in view.
    private func moved(_ id: UUID, into project: UUID) {
        movedChat = id
        setOpen(project, true)
    }

    @ViewBuilder
    private var recentsSection: some View {
        let recents = store.recentChats
        let shown = showsAllRecents ? recents : Array(recents.prefix(Self.recentsShown))
        if store.isLoaded && store.chats.isEmpty {
            Text("Saved chats will show up here.").foregroundColor(.secondary).font(.callout).padding(8)
        }
        ForEach(ChatAge.group(shown, now: now), id: \.0) { age, chats in
            sectionTitle(age.title)
                // Out of its project and unpinned: back among the recents.
                .dropZone("recents-\(age.rawValue)", $dropTarget) {
                    acceptChats($0) { id in
                        store.move(id, to: nil)
                        store.setPinned(id, false)
                    }
                }
            ForEach(chats) { row($0, in: "recents") }
        }
        if recents.count > shown.count {
            Button("Show more") { showsAllRecents = true }
                .buttonStyle(SidebarRowStyle(isSelected: false))
                .foregroundColor(.secondary)
        }
    }

    private func sectionTitle(_ title: Text) -> some View {
        title
            .font(.caption.weight(.semibold))
            .foregroundColor(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 10)
            .padding(.bottom, 2)
            // The whole width: a drop target, not just the word.
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    // MARK: - Rows

    @ViewBuilder
    private func row(_ summary: ChatSummary, in section: String) -> some View {
        if renaming?.chat == summary.id, renaming?.section == section {
            TextField("Chat name", text: $chatDraft)
                .textFieldStyle(.roundedBorder)
                .focused($chatRenameFocused)
                .onSubmit { commitRename(summary.id) }
                .onExitCommand { renaming = nil }
                // Clicking elsewhere commits it, like Finder.
                .onChange(of: chatRenameFocused) { _, focused in
                    if focused { renameHadFocus = true } else if renameHadFocus { commitRename(summary.id) }
                }
                .onAppear { DispatchQueue.main.async { chatRenameFocused = true } }
                .padding(.vertical, 2)
        } else {
            // Not a Button: built with the SDK CI uses, a Button keeps the
            // mouse drag to itself, so the row never started dragging (it
            // did in a local build).
            SidebarRow(isSelected: chat.currentSessionID == summary.id) {
                HStack(spacing: 6) {
                    if store.library.isPinned(summary.id) && !query.isEmpty {
                        Image(systemName: "pin.fill").font(.caption2).foregroundColor(.secondary)
                    }
                    Text(summary.title).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                    // Open in another tab.
                    if chat.currentSessionID != summary.id, tabs.index(of: summary.id) != nil {
                        Circle().fill(Color.secondary).frame(width: 5, height: 5)
                            .help("Already open in another tab")
                    }
                }
            }
            .onTapGesture {
                // ⌘-click: in a new tab, as in a browser.
                let newTab = NSEvent.modifierFlags.contains(.command)
                // From the search: at the message the words are in.
                let reveal = section == "search" ? query : nil
                open { tabs.open(summary.id, inNewTab: newTab, reveal: reveal) }
            }
            .accessibilityAddTraits(.isButton)
            // VoiceOver's "press", as the Button had.
            .accessibilityAction { open { tabs.open(summary.id, inNewTab: false, reveal: section == "search" ? query : nil) } }
            .help(summary.title)
            .contextMenu { chatMenu(summary, in: section) }
            // Onto a project, Pinned, or the recents.
            .onDrag { NSItemProvider(object: summary.id.uuidString as NSString) }
        }
    }

    @ViewBuilder
    private func chatMenu(_ summary: ChatSummary, in section: String) -> some View {
        Button("Open in New Tab") { open { tabs.open(summary.id, inNewTab: true) } }
            .disabled(tabs.index(of: summary.id) != nil)
        Divider()
        Button("Rename…") { startRename(summary, in: section) }
        if store.library.isPinned(summary.id) {
            Button("Unpin") { store.setPinned(summary.id, false) }
        } else {
            Button("Pin") { store.setPinned(summary.id, true) }
        }
        Menu("Move to Project") {
            ForEach(store.library.projects) { project in
                Button(project.name) {
                    store.move(summary.id, to: project.id)
                    // Unpinned, as a drop does: a pinned chat shows under Pinned only.
                    store.setPinned(summary.id, false)
                    moved(summary.id, into: project.id)
                }
                    .disabled(store.library.projectOfChat[summary.id] == project.id)
            }
            if !store.library.projects.isEmpty { Divider() }
            Button("New Project…") {
                if let project = newProject() {
                    store.move(summary.id, to: project.id)
                    store.setPinned(summary.id, false)
                    moved(summary.id, into: project.id)
                }
            }
            if store.library.projectOfChat[summary.id] != nil {
                Button("Remove from Project") { store.move(summary.id, to: nil) }
            }
        }
        if memory.isEnabled {
            if memory.file.optedOut.contains(summary.id) {
                Button(memory.file.isPaused(summary.id) ? "Remember This Chat…" : "Remember This Chat") {
                    if memory.file.isPaused(summary.id) {
                        chatToResume = summary
                    } else {
                        memory.change { $0.setOptedOut(summary.id, false) }
                    }
                }
            } else {
                Button("Don't Remember This Chat…") { chatToOptOut = summary }
            }
        }
        Divider()
        Button("Delete…", role: .destructive) { chatToDelete = summary }
    }

    @ViewBuilder
    private func projectRow(_ project: ChatLibrary.Project) -> some View {
        if renamingProject == project.id {
            TextField("Project name", text: $projectDraft)
                .textFieldStyle(.roundedBorder)
                .focused($projectRenameFocused)
                .onSubmit { commitProjectRename(project.id) }
                .onExitCommand { renamingProject = nil }
                .onChange(of: projectRenameFocused) { _, focused in
                    if focused { renameHadFocus = true } else if renameHadFocus { commitProjectRename(project.id) }
                }
                .onAppear { DispatchQueue.main.async { projectRenameFocused = true } }
                .padding(.vertical, 2)
        } else {
            let ring = indexer.ring(for: project.id)
            let folderOpen = isOpen(project.id)
            let hovered = hoveredProject == project.id
            Button { setOpen(project.id, !folderOpen) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(folderOpen ? 90 : 0))
                        .frame(width: 10)
                    // The ring is its own button, over this place.
                    ProjectRingIcon(ring: ring, folderOpen: folderOpen).opacity(ring.isShown ? 0 : 1)
                    Text(project.name).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                    // Its chats; on hover, New Chat and the menu take the place.
                    let count = store.chats(inProject: project.id).count
                    if hovered {
                        // The + and … go here: the name stops short of them.
                        Color.clear.frame(width: 38, height: 1)
                    } else if count > 0 {
                        Text(verbatim: "\(count)").font(.caption).monospacedDigit().foregroundColor(.secondary)
                    }
                }
            }
            .buttonStyle(SidebarRowStyle(isSelected: false))
            .onHover { inside in
                if inside { hoveredProject = project.id } else if hoveredProject == project.id { hoveredProject = nil }
            }
            .overlay(alignment: .trailing) {
                if hovered {
                    HStack(spacing: 2) {
                        Button {
                            setOpen(project.id, true)
                            open { tabs.newChat(inProject: project.id) }
                        } label: { Image(systemName: "plus").frame(width: 18, height: 18).contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .help("New chat in this project")
                            .accessibilityLabel("New chat in this project")
                        Menu { projectMenu(project, ring: ring) } label: {
                            Image(systemName: "ellipsis").frame(width: 18, height: 18).contentShape(Rectangle())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("Project actions")
                        .accessibilityLabel("Project actions")
                    }
                    .foregroundColor(.secondary)
                    .padding(.trailing, 6)
                }
            }
            .accessibilityValue(folderOpen ? Text("Open") : Text("Closed"))
            .overlay(alignment: .leading) {
                if ring.isShown {
                    Button { ProjectRingMenu.show(for: project.id) } label: {
                        ProjectRingIcon(ring: ring, folderOpen: folderOpen).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 24)
                    .help(indexer.statusText(for: project.id) ?? "")
                    .accessibilityLabel(indexer.statusText(for: project.id) ?? project.name)
                    .accessibilityHint(Text("Shows Pause, Stop and the project's files"))
                }
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(dropTarget == project.id.uuidString ? 0.22 : 0)))
            // Chats moved into the project, or files added to it.
            .onDrop(of: ProjectRowDrop.types, delegate: ProjectRowDrop(
                id: project.id.uuidString, project: project.id, filesEnabled: indexer.isEnabled,
                target: $dropTarget,
                filesOff: { showFilesOffHint(project.id) },
                chats: { providers in
                    // Unpinned too: a pinned chat shows under Pinned only, so it
                    // would seem not to have moved.
                    acceptChats(providers) { id in
                        store.move(id, to: project.id)
                        store.setPinned(id, false)
                        // Open, so the chat doesn't seem to vanish.
                        moved(id, into: project.id)
                    }
                }))
            .accessibilityHint(indexer.isEnabled ? Text("Drop chats or files here to add them to the project") : Text("Drop chats here to move them to the project"))
            .contextMenu { projectMenu(project, ring: ring) }
        }
    }

    /// A project's actions: its context menu and the row's "…".
    @ViewBuilder
    private func projectMenu(_ project: ChatLibrary.Project, ring: ProjectRing) -> some View {
        // Saved chats only: a temporary chat is never in a project.
        Button("New Chat in Project") {
            setOpen(project.id, true)
            open { tabs.newChat(inProject: project.id) }
        }
        Divider()
        if indexer.isEnabled {
            let files = ProjectFileTotals(indexer.documents[project.id] ?? []).files
            Button(files > 0 ? String(format: NSLocalizedString("Files (%lld)…", comment: "project menu: its files, how many"), files)
                             : NSLocalizedString("Files…", comment: "project menu")) { ProjectFilesWindow.show(project.id) }
            if ring.isActive {
                if indexer.isPaused(project.id) {
                    Button("Resume Indexing") { indexer.resume(project.id) }
                } else {
                    Button("Pause Indexing") { indexer.pause(project.id) }
                }
                Button("Stop Indexing") { Task { await indexer.stop(project.id) } }
            }
        } else {
            Button("Enable Project Files…") { turnOnProjectFiles() }
        }
        Button("Instructions…") { ProjectInstructionsWindow.show(project.id) }
        Button("Rename…") {
            hoveredProject = nil
            renameHadFocus = false
            renaming = nil
            projectDraft = project.name
            renamingProject = project.id
        }
        Divider()
        Button("Delete Project…", role: .destructive) { projectToDelete = project }
    }

    /// Under a project's row: the hint to turn Project files on (files
    /// dragged onto it while off), or what the last add didn't take.
    @ViewBuilder
    private func projectFileNotes(_ project: UUID) -> some View {
        if filesOffHint == project, !indexer.isEnabled {
            Button { turnOnProjectFiles() } label: {
                Label("Enable Project files to add files", systemImage: "info.circle")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
            .padding(.leading, 30).padding(.vertical, 2)
        } else if let note = indexer.addNotes[project] {
            HStack(alignment: .top, spacing: 4) {
                Button { ProjectFilesWindow.show(project) } label: {
                    Text(note).font(.caption).lineLimit(3).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.plain)
                .foregroundColor(.orange)
                .help("Show Files")
                Spacer(minLength: 0)
                Button { indexer.dismissAddNote(project) } label: { Image(systemName: "xmark").font(.caption2) }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                    .accessibilityLabel("Dismiss")
            }
            .padding(.leading, 30).padding(.trailing, 8).padding(.vertical, 2)
        }
    }

    private func showFilesOffHint(_ project: UUID) {
        filesOffHint = project
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            if filesOffHint == project { filesOffHint = nil }
        }
    }

    // MARK: - Actions

    /// The chat ids a drop carries (a chat row's drag), each handed to
    /// `perform` on the main thread.
    private func acceptChats(_ providers: [NSItemProvider], perform: @escaping (UUID) -> Void) -> Bool {
        let chats = providers.filter { $0.canLoadObject(ofClass: NSString.self) }
        guard !chats.isEmpty else { return false }
        for provider in chats {
            _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                guard let text = object as? String, let id = UUID(uuidString: text) else { return }
                DispatchQueue.main.async { perform(id) }
            }
        }
        return true
    }

    private func open(_ action: () -> Void) {
        action()
        if closesOnOpen { close() }
    }

    private func startRename(_ summary: ChatSummary, in section: String) {
        renameHadFocus = false
        renamingProject = nil
        chatDraft = summary.title
        renaming = (summary.id, section)
    }

    private func commitRename(_ id: UUID) {
        guard renaming?.chat == id else { return }
        renaming = nil
        renameHadFocus = false
        store.rename(id, to: chatDraft)
    }

    private func commitProjectRename(_ id: UUID) {
        guard renamingProject == id else { return }
        renamingProject = nil
        renameHadFocus = false
        store.renameProject(id, to: projectDraft)
    }

    /// A project named "New project" (numbered if taken), renamed in place.
    @discardableResult
    private func newProject() -> ChatLibrary.Project? {
        guard let project = store.addNewProject() else { return nil }
        setOpen(project.id, true)
        renameHadFocus = false
        renaming = nil
        projectDraft = project.name
        renamingProject = project.id
        return project
    }
}

extension ChatAge {
    var title: Text {
        switch self {
        case .today: return Text("Today")
        case .yesterday: return Text("Yesterday")
        case .previous7Days: return Text("Previous 7 Days")
        case .previous30Days: return Text("Previous 30 Days")
        case .older: return Text("Older")
        }
    }
}

/// A chat's row: looks like SidebarRowStyle's, but a plain view (tapped,
/// and draggable -- a Button would swallow the drag).
struct SidebarRow<Content: View>: View {
    let isSelected: Bool
    @ViewBuilder let content: () -> Content
    @State private var hovered = false

    var body: some View {
        content()
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6).fill(
                    isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(hovered ? 0.06 : 0)
                )
            )
            .onHover { hovered = $0 }
    }
}

/// A sidebar row: full width, highlighted when it's the open chat or hovered.
struct SidebarRowStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        Hovering { hovered in
            configuration.label
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 6).fill(
                        isSelected ? Color.accentColor.opacity(0.18)
                            : Color.primary.opacity(configuration.isPressed ? 0.12 : hovered ? 0.06 : 0)
                    )
                )
        }
    }

    private struct Hovering<Content: View>: View {
        @State private var hovered = false
        let content: (Bool) -> Content

        var body: some View {
            content(hovered).onHover { hovered = $0 }
        }
    }
}

/// A project row as a drop target: chats dragged from the sidebar move into
/// it; files dragged from Finder are added to it, the same way Add Files…
/// does -- or, with Project files off, the hint to turn them on shows.
private struct ProjectRowDrop: DropDelegate {
    static let types: [UTType] = [.fileURL, .plainText, .text]

    let id: String
    let project: UUID
    let filesEnabled: Bool
    @Binding var target: String?
    let filesOff: () -> Void
    let chats: ([NSItemProvider]) -> Bool

    private func carriesFiles(_ info: DropInfo) -> Bool { info.hasItemsConforming(to: [.fileURL]) }

    /// Files are "valid" with the feature off too: entering is what shows
    /// the hint, and the proposal below then forbids the drop.
    func validateDrop(info: DropInfo) -> Bool {
        carriesFiles(info) || info.hasItemsConforming(to: [.plainText, .text])
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard carriesFiles(info) else { return DropProposal(operation: .move) }
        return DropProposal(operation: filesEnabled ? .copy : .forbidden)
    }

    func dropEntered(info: DropInfo) {
        if carriesFiles(info), !filesEnabled {
            filesOff()
            return
        }
        target = id
    }

    func dropExited(info: DropInfo) {
        if target == id { target = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        if target == id { target = nil }
        if carriesFiles(info) {
            guard filesEnabled else {
                filesOff()
                return false
            }
            let project = project
            ProjectFileDropLoader.load(info.itemProviders(for: [.fileURL])) { urls in
                Task { await ProjectIndexer.shared.addFiles(urls, to: project) }
            }
            return true
        }
        return chats(info.itemProviders(for: [.plainText, .text]))
    }
}

/// The ring's menu (adr/0012: Pause / Resume, Stop, Show Files), an AppKit
/// menu at the pointer: a SwiftUI Menu's label can't draw the ring.
@MainActor
enum ProjectRingMenu {
    private final class Item: NSMenuItem {
        private let run: () -> Void

        init(_ title: String, _ run: @escaping () -> Void) {
            self.run = run
            super.init(title: title, action: #selector(fire), keyEquivalent: "")
            target = self
        }

        @available(*, unavailable)
        required init(coder: NSCoder) { fatalError() }

        @objc private func fire() { run() }
    }

    static func show(for project: UUID) {
        let indexer = ProjectIndexer.shared
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let text = indexer.statusText(for: project) {
            let info = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            info.isEnabled = false
            menu.addItem(info)
            menu.addItem(.separator())
        }
        if indexer.ring(for: project).isActive {
            if indexer.isPaused(project) {
                menu.addItem(Item(NSLocalizedString("Resume", comment: "project indexing")) { indexer.resume(project) })
            } else {
                menu.addItem(Item(NSLocalizedString("Pause", comment: "project indexing")) { indexer.pause(project) })
            }
            menu.addItem(Item(NSLocalizedString("Stop", comment: "project indexing")) { Task { await indexer.stop(project) } })
            menu.addItem(.separator())
        }
        menu.addItem(Item(NSLocalizedString("Show Files", comment: "project indexing")) { ProjectFilesWindow.show(project) })
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

private extension View {
    /// A drop target for dragged chats, highlighted while one is over it.
    func dropZone(_ id: String, _ target: Binding<String?>, perform: @escaping ([NSItemProvider]) -> Bool) -> some View {
        onDrop(of: [.plainText, .text], isTargeted: Binding(
            get: { target.wrappedValue == id },
            set: { over in
                if over { target.wrappedValue = id } else if target.wrappedValue == id { target.wrappedValue = nil }
            }
        )) { providers in
            target.wrappedValue = nil
            return perform(providers)
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(target.wrappedValue == id ? 0.22 : 0)))
    }
}

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// State of the search window: debounced queries, a few at a time, newest wins.
@MainActor
final class SearchModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case searching
        case done(count: Int, limited: Bool)
        /// The server didn't answer in time; the share may be gone or its search hanging.
        case timedOut
    }

    @Published var text = "" { didSet { if text != oldValue { schedule() } } }
    /// nil = all mounted shares.
    @Published var scopeID: String? { didSet { if scopeID != oldValue, !adjustingScope { scopeChanged() } } }
    @Published var includeContent = false { didSet { if includeContent != oldValue { schedule(delay: .zero) } } }
    @Published private(set) var hits: [NetworkSearch.Hit] = []
    /// Whether `hits` answer the text as it is now – not the text before the last keystroke.
    var hitsAreCurrent: Bool { hitsGeneration == generation }
    private var hitsGeneration = -1
    @Published private(set) var phase: Phase = .idle
    /// Table state of the window, kept here because plain @State needs Xcode to compile.
    @Published var selection = Set<NetworkSearch.Hit.ID>()
    @Published var sortOrder = [KeyPathComparator(\NetworkSearch.Hit.name, comparator: .localizedStandard)]
    /// Shares whose server offers no search (see NetworkSearch.ServerSearch).
    @Published private(set) var withoutServerSearch: [SearchScope] = []

    /// Snapshot of the connected shares; refreshed when a search starts, not on every render.
    @Published private(set) var scopes: [SearchScope] = []

    private struct Request {
        let generation: Int
        let text: String
        let scopes: [URL]
        let content: Bool
    }

    private let manager: ConnectionManager
    private var debounce: Task<Void, Never>?
    private var generation = 0
    /// The newest search that hasn't started yet; each newer one replaces it.
    private var queued: Request?
    /// Searches waiting for their answer. A newer one doesn't wait for an older one to finish –
    /// a broad first query ("re") can take the full timeout – but the number is limited.
    private var active = 0
    private static let maxActive = 3
    /// Queries that ran into the timeout and still block a thread: a query against a server
    /// that stopped answering can't be cancelled. No new one starts while too many are stuck.
    private let stuck = LockedValue(0)
    private static let maxStuck = 2
    /// `mdutil -s` answers per mount point; they don't change while a share stays mounted.
    private var serverSearch: [String: NetworkSearch.ServerSearch] = [:]
    private var checking: Set<String> = []
    private var adjustingScope = false

    /// Name searches answer within seconds; a content search over a large share took 30 s in
    /// tests (Windows Search, 160 000 files), so it gets more time.
    private static func timeout(content: Bool) -> Duration { content ? .seconds(90) : .seconds(30) }

    init(manager: ConnectionManager) {
        self.manager = manager
        scopes = manager.searchScopes
    }

    func refreshScopes() {
        let current = manager.searchScopes
        guard current != scopes else { return }
        scopes = current
        if let scopeID, !current.contains(where: { $0.id == scopeID }) {
            // Without the didSet's new search: the callers search or check anyway.
            adjustingScope = true
            self.scopeID = nil
            adjustingScope = false
        }
        checkServerSearch()
    }

    var activeScopes: [SearchScope] {
        let all = scopes
        guard let scopeID else { return all }
        return all.filter { $0.id == scopeID }
    }

    /// The share a hit belongs to (longest matching mount point).
    func scope(of hit: NetworkSearch.Hit) -> SearchScope? {
        scopes.filter { hit.url.path.hasPrefix($0.mountPoint.path + "/") }
            .max { $0.mountPoint.path.count < $1.mountPoint.path.count }
    }

    private func scopeChanged() {
        updateServerSearchHint()
        schedule(delay: .zero)
    }

    func schedule(delay: Duration = .milliseconds(350)) {
        debounce?.cancel()
        generation += 1
        refreshScopes()
        let text = text.trimmingCharacters(in: .whitespaces)
        // One letter matches half the server; wait for a second one.
        guard text.count >= 2 else {
            queued = nil
            hits = []
            phase = .idle
            return
        }
        let request = Request(generation: generation, text: text, scopes: activeScopes.map(\.mountPoint), content: includeContent)
        debounce = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            queued = request
            phase = .searching
            runQueued()
        }
    }

    /// Starts the newest waiting search as soon as fewer than `maxActive` are running. A query
    /// can't be cancelled, so one per pause in typing would pile up against a slow server, each
    /// blocking a thread; searches requested meanwhile are skipped except for the newest.
    private func runQueued() {
        guard active < Self.maxActive, let request = queued else { return }
        queued = nil
        guard stuck.get() < Self.maxStuck else {
            if request.generation == generation { phase = .timedOut }
            ActivityLog.write("Search: not started, \(Self.maxStuck) earlier searches still wait for their server")
            return
        }
        active += 1
        Task {
            let started = ContinuousClock.now
            let timeout = Self.timeout(content: request.content)
            let found = await Self.withTimeout(timeout, stuck: stuck) {
                NetworkSearch.search(request.text, in: request.scopes, content: request.content)
            }
            active -= 1
            if request.generation == generation {
                if let found {
                    hits = found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                    hitsGeneration = request.generation
                    phase = .done(count: found.count, limited: found.count >= NetworkSearch.maxResults)
                    let ms = Int((ContinuousClock.now - started) / .milliseconds(1))
                    ActivityLog.write("Search: \(found.count) hits for “\(request.text)” in \(request.scopes.count) share(s), \(ms) ms")
                } else {
                    phase = .timedOut
                    ActivityLog.write("Search: no answer after \(timeout) for “\(request.text)”")
                }
            }
            runQueued()
        }
    }

    /// Runs blocking work and gives up waiting after `timeout`. Work that runs into the timeout
    /// finishes in the background and is ignored; `stuck` counts it until then.
    private static func withTimeout<T: Sendable>(_ timeout: Duration, stuck: LockedValue<Int>,
                                                 _ work: @escaping @Sendable () -> T) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let state = LockedValue((resumed: false, timedOut: false))
            Task.detached {
                let value = await Blocking.run(work)
                var resume = false
                state.modify { s in
                    if !s.resumed {
                        s.resumed = true
                        resume = true
                    } else if s.timedOut {
                        stuck.modify { $0 -= 1 }
                    }
                }
                if resume { continuation.resume(returning: value) }
            }
            Task.detached {
                try? await Task.sleep(for: timeout)
                var resume = false
                state.modify { s in
                    guard !s.resumed else { return }
                    s.resumed = true
                    s.timedOut = true
                    resume = true
                    stuck.modify { $0 += 1 }
                }
                if resume { continuation.resume(returning: nil) }
            }
        }
    }

    /// Finds out which shares have no server search, to explain empty results. Each share once:
    /// the answer doesn't change while it stays mounted.
    func checkServerSearch() {
        updateServerSearchHint()
        let unknown = scopes.filter { serverSearch[$0.id] == nil && !checking.contains($0.id) }
        guard !unknown.isEmpty else { return }
        unknown.forEach { checking.insert($0.id) }
        let mounts = unknown.map(\.mountPoint)
        Task { [weak self] in
            let answers = await Self.serverSearch(at: mounts)
            guard let self else { return }
            for (mount, answer) in answers {
                serverSearch[mount.path] = answer
                checking.remove(mount.path)
            }
            updateServerSearchHint()
        }
    }

    private func updateServerSearchHint() {
        let missing = activeScopes.filter { serverSearch[$0.id] == .unavailable }
        if missing != withoutServerSearch { withoutServerSearch = missing }
    }

    /// `mdutil -s` for many shares, a few at a time: one after the other, every share whose
    /// server hangs would add its full timeout before the next one is even asked.
    nonisolated private static func serverSearch(at mounts: [URL]) async -> [(URL, NetworkSearch.ServerSearch)] {
        await withTaskGroup(of: (URL, NetworkSearch.ServerSearch).self) { group in
            var pending = mounts[...]
            var answers: [(URL, NetworkSearch.ServerSearch)] = []
            func addNext() {
                guard let mount = pending.popFirst() else { return }
                group.addTask { (mount, await Blocking.run { NetworkSearch.serverSearch(at: mount) }) }
            }
            for _ in 0..<6 { addNext() }
            while let answer = await group.next() {
                answers.append(answer)
                addNext()
            }
            return answers
        }
    }

    // MARK: - Actions

    func open(_ hit: NetworkSearch.Hit) {
        let url = hit.url
        // Off the main thread: opening touches the share, which can hang if the server is gone.
        Task { await Blocking.run { _ = NSWorkspace.shared.open(url) } }
    }

    func reveal(_ hits: [NetworkSearch.Hit]) {
        let urls = hits.map(\.url)
        Task { await Blocking.run { NSWorkspace.shared.activateFileViewerSelecting(urls) } }
    }

    /// As the user knows them (~/Netzlaufwerke/…), not the real mount folder: those are the
    /// paths that stay valid and that other documents already use.
    func copyPaths(_ hits: [NetworkSearch.Hit]) {
        copy(hits.map { manager.visiblePath($0.url) }.joined(separator: "\n"))
    }

    func copyWindowsPaths(_ hits: [NetworkSearch.Hit]) {
        copy(hits.compactMap { hit in scope(of: hit)?.windowsPath(of: hit) }.joined(separator: "\n"))
    }

    private func copy(_ text: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

struct SearchView: View {
    @StateObject private var model: SearchModel
    @FocusState private var fieldFocused: Bool

    init(manager: ConnectionManager) {
        _model = StateObject(wrappedValue: SearchModel(manager: manager))
    }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
                .padding(12)
            if !model.withoutServerSearch.isEmpty {
                serverSearchHint
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            Divider()
            // The placeholders don't fill the window by themselves: the search field would float in
            // the middle and jump to the top with the first hits.
            results
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            statusBar
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
        .frame(minWidth: 640, minHeight: 360)
        .onAppear {
            fieldFocused = true
            model.refreshScopes()
            model.checkServerSearch()
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search network drives", text: $model.text)
                    .textFieldStyle(.plain)
                    .focused($fieldFocused)
                    // Return opens the first hit – only of the current results, never one left
                    // from the query before the last keystroke.
                    .onSubmit { if model.hitsAreCurrent, let first = sortedHits.first { model.open(first) } }
                if !model.text.isEmpty {
                    Button {
                        model.text = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.fill.quaternary, in: .capsule)

            Picker("Search in", selection: $model.scopeID) {
                Text("All connected shares").tag(String?.none)
                if !model.scopes.isEmpty { Divider() }
                ForEach(model.scopes) { scope in
                    Text(verbatim: scope.title).tag(Optional(scope.id))
                }
            }
            .labelsHidden()
            .fixedSize()

            Toggle("Contents", isOn: $model.includeContent)
                .toggleStyle(.button)
                .help("Also find words inside documents, if the server indexes their content.")
        }
    }

    private var serverSearchHint: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("No search on the server for: %@", model.withoutServerSearch.map(\.title).joined(separator: ", ")))
                    .font(.callout.weight(.semibold))
                Text("macOS only searches network drives through the server. On Windows servers, install the “Windows Search Service” feature and add the shared folders to its index, then reconnect.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.1), in: .rect(cornerRadius: 10))
    }

    private var sortedHits: [NetworkSearch.Hit] {
        model.hits.sorted(using: model.sortOrder)
    }

    private func selected(_ ids: Set<NetworkSearch.Hit.ID>) -> [NetworkSearch.Hit] {
        model.hits.filter { ids.contains($0.id) }
    }

    @ViewBuilder
    private var results: some View {
        if model.scopes.isEmpty {
            ContentUnavailableView("No shares connected", systemImage: "externaldrive.badge.xmark",
                                   description: Text("Connect a server first – DriveDock searches its connected shares."))
        } else if model.hits.isEmpty {
            switch model.phase {
            case .done:
                ContentUnavailableView.search(text: model.text)
            case .timedOut:
                ContentUnavailableView("The server didn't answer", systemImage: "clock.badge.exclamationmark",
                                       description: Text("Check the connection and try again."))
            case .idle, .searching:
                ContentUnavailableView("Search network drives", systemImage: "magnifyingglass",
                                       description: Text("Type at least two letters. Several words must all appear in the name."))
            }
        } else {
            Table(sortedHits, selection: $model.selection, sortOrder: $model.sortOrder) {
                TableColumn("Name", value: \.name, comparator: .localizedStandard) { hit in
                    HStack(spacing: 6) {
                        Image(nsImage: Self.icon(for: hit))
                            .resizable()
                            .frame(width: 16, height: 16)
                        Text(verbatim: hit.name).lineLimit(1)
                    }
                    .onDrag { NSItemProvider(object: hit.url as NSURL) }
                }
                .width(min: 180, ideal: 280)
                TableColumn("Location") { hit in
                    Text(verbatim: model.scope(of: hit)?.location(of: hit) ?? hit.folder.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                        .help(hit.folder.path)
                }
                .width(min: 160, ideal: 300)
                TableColumn("Modified", value: \.sortDate) { hit in
                    Text(hit.modified.map { $0.formatted(date: .numeric, time: .shortened) } ?? "–")
                        .foregroundStyle(.secondary)
                }
                .width(min: 110, ideal: 130)
                TableColumn("Size", value: \.sortSize) { hit in
                    Text(hit.isFolder ? "–" : (hit.size.map { $0.formatted(.byteCount(style: .file)) } ?? "–"))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .width(min: 60, ideal: 80)
            }
            .contextMenu(forSelectionType: NetworkSearch.Hit.ID.self) { ids in
                let hits = selected(ids)
                if !hits.isEmpty {
                    Button("Open") { hits.forEach(model.open) }
                    Button("Show in Finder") { model.reveal(hits) }
                    Divider()
                    Button("Copy Path") { model.copyPaths(hits) }
                    Button("Copy Windows Path") { model.copyWindowsPaths(hits) }
                }
            } primaryAction: { ids in
                selected(ids).forEach(model.open)
            }
        }
    }

    private var statusBar: some View {
        HStack(spacing: 6) {
            switch model.phase {
            case .searching:
                ProgressView().controlSize(.small)
                Text("Searching …")
            case .done(let count, let limited):
                Text(count == 1 ? tr("1 hit") : tr("%lld hits", count))
                if limited {
                    Text(tr("– showing the first %lld, refine the search", NetworkSearch.maxResults))
                }
            case .timedOut:
                Text("No answer from the server")
            case .idle:
                Text(model.scopes.count == 1 ? tr("1 share connected") : tr("%lld shares connected", model.scopes.count))
            }
            Spacer()
            if !model.selection.isEmpty {
                Text("↩ Open · ⌘↩ Show in Finder")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .background {
            // ⌘↩ reveals the selection, like in Finder's search.
            Button {
                model.reveal(selected(model.selection))
            } label: {
                EmptyView()
            }
            .keyboardShortcut(.return, modifiers: .command)
            .opacity(0)
            .accessibilityHidden(true)
        }
    }

    /// File-type icon from the hit's content type: no access to the file on the server.
    private static func icon(for hit: NetworkSearch.Hit) -> NSImage {
        NSWorkspace.shared.icon(for: hit.type ?? (hit.isFolder ? .folder : .data))
    }
}

private extension NetworkSearch.Hit {
    var sortDate: Date { modified ?? .distantPast }
    var sortSize: Int { size ?? -1 }
}

/// The search window. Built on demand and released completely when closed, like the server window.
@MainActor
final class SearchWindowController: NSObject, NSWindowDelegate {
    private let manager: ConnectionManager
    private var window: NSWindow?

    init(manager: ConnectionManager) {
        self.manager = manager
    }

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let host = NSHostingController(rootView: SearchView(manager: manager).environmentObject(manager))
        host.sizingOptions = .minSize
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.contentViewController = host
        window.title = tr("Search Network Drives")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(NSSize(width: 860, height: 520))
        window.center()
        window.setFrameAutosaveName("DriveDockSearch")
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        let closing = window
        closing?.makeFirstResponder(nil)
        window = nil
        DispatchQueue.main.async {
            closing?.contentViewController = nil
            closing?.delegate = nil
        }
    }
}

import SwiftUI
import UniformTypeIdentifiers

@main
struct HQMobile: App {
    var body: some Scene { WindowGroup { ProjectsView() } }
}

private enum Destination: Hashable {
    case waiting, allProjects, todos
    case project(String)
}

private enum ConnectionNotice: String {
    case connect = "Choose HQ Live in iCloud Drive to connect this iPhone."
    case access = "Allow HQ to access HQ Live in iCloud Drive."
    case differentLibrary = "Choose the HQ Live folder paired with this iPhone."
    case waiting = "Waiting for HQ Live in iCloud Drive."
}

private struct EditTarget {
    let title, revision: String
    var routine: String?
    var project: String?
    var status: String?

    init?(_ card: Card) {
        guard let revision = card.revision else { return nil }
        self.revision = revision; title = card.title; project = card.id; status = card.status
    }
    init?(_ occurrence: LiveHQ.Library.Routine) {
        guard let revision = occurrence.revision else { return nil }
        self.revision = revision; title = occurrence.title; routine = occurrence.id
    }
    init?(_ todo: LiveHQ.Library.Todo) {
        guard let revision = todo.revision else { return nil }
        self.revision = revision; title = todo.title
    }
}

private struct ActionSheet: Identifiable {
    enum Kind { case move, later }
    let id = UUID()
    let target: EditTarget
    let kind: Kind
}

struct ProjectsView: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sampleFolder: URL?
    @State private var projects: [Card] = []
    @State private var todos: [LiveHQ.Library.Todo] = []
    @State private var routines: [LiveHQ.Library.Routine] = []
    @State private var statuses: [String] = []
    @State private var pending: [MobileEdit] = []
    @State private var pendingCaptures: [MobileCapture] = []
    @State private var lastCapture: MobileCapture?
    @State private var captureToReveal: MobileCapture?
    @State private var issues: [String] = []
    @State private var actionSheet: ActionSheet?
    @State private var showingSettings = false
    @State private var picking = false
    @AppStorage("liveHQ") private var pairedID = ""
    private var liveID: UUID? { demo ? nil : UUID(uuidString: pairedID) }
    @State private var hasLibrary = false
    @State private var connectionNotice: ConnectionNotice?
    private let demo = ProcessInfo.processInfo.arguments.contains("--sample-workspace")
    @State private var review: SavedReview?
    @State private var capturing = false
    @State private var draft = ""
    @State private var saving = false
    @State private var saved = false
    @State private var problem: String?
    @State private var navigation: [Destination] = []
    @State private var refreshID: UUID?
    @State private var showsSyncActivity = false
    @State private var plateEditMode: EditMode = .inactive
    @State private var plateOrderDrafts: [PlateGroup: [MobileEdit.OrderItem]] = [:]
    @State private var savingPlateOrder = false
    @FocusState private var editingTitle: Bool

    var body: some View {
        let dates = projects.compactMap(\.availableFrom) + todos.compactMap { Workspace.availableFrom($0.deferred_until) }
            + pending.compactMap { Workspace.availableFrom($0.until) }
        let plateDates = todos.compactMap(\.plateFrom) + routines.compactMap(\.availableFrom)
        TimelineView(.explicit([Date.distantPast] + (dates + plateDates).sorted())) { _ in
            dashboard(asOf: .now)
        }
    }

    private func dashboard(asOf now: Date) -> some View {
        let projected = projects.map { project in
            var card = project
            if let edit = pending.first(where: { $0.project == card.id && $0.revision == card.revision }) {
                if let status = edit.status { card.status = status }
                if let until = edit.until { card.availableFrom = Workspace.availableFrom(until) }
            }
            return card
        }
        let visible = projected.filter { ($0.availableFrom ?? .distantPast) <= now }
        let availableTodos = todos.compactMap { value -> LiveHQ.Library.Todo? in
            var todo = value
            if let edit = pending.first(where: { $0.project == nil && $0.routine == nil && $0.revision == todo.revision }) {
                if edit.action == "complete" { return nil }
                if let waiting = edit.waiting { todo.waiting = waiting }
                if let until = edit.until { todo.deferred_until = until }
            }
            return (Workspace.availableFrom(todo.deferred_until) ?? .distantPast) <= now ? todo : nil
        }
        return VStack(spacing: 0) {
            reviewNavigation(visible: visible, projected: projected, availableTodos: availableTodos, now: now)
            captureBar
        }
        .task {
            if let id = liveID {
                pendingCaptures = (try? LiveHQ.pendingCaptures(id)) ?? pendingCaptures
                if let cached = try? Data(contentsOf: LiveHQ.cache(id)),
                   let library = try? LiveHQ.Library.decode(cached) { display(library, id: id) }
            }
            if liveID == nil, FileManager.default.fileExists(atPath: SavedReview.location.path) {
                await loadReview(SavedReview.location)
            }
            if demo {
                do {
                    let root = URL.documentsDirectory.appendingPathComponent("Sample HQ")
                    if !FileManager.default.fileExists(atPath: root.path) {
                        guard let sample = Bundle.main.url(forResource: "SampleHQ", withExtension: nil) else { throw CocoaError(.fileNoSuchFile) }
                        try FileManager.default.copyItem(at: sample, to: root)
                    }
                    projects = try Workspace.projects(root)
                    sampleFolder = root
                } catch { problem = error.localizedDescription }
            } else { await refresh() }
            while !demo && !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                await refresh()
            }
        }.onChange(of: phase) { _, phase in if phase == .active { Task { await refresh() } } }
        .task(id: refreshID != nil) {
            guard refreshID != nil else { return }
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            showsSyncActivity = refreshID != nil
        }
    }

    private func reviewNavigation(visible: [Card], projected: [Card], availableTodos: [LiveHQ.Library.Todo], now: Date) -> some View {
        let cards = visible.filter { $0.status == "my-plate" }
        let due = availableTodos.filter { ($0.plateFrom ?? .distantFuture) <= now }
        let canReorder = canReorderPlate(.projects, cards.map(projectOrderItem)) || canReorderPlate(.todos, due.map(\.orderItem))
        return NavigationStack(path: $navigation) {
            List {
                if let connectionNotice, connectionNotice != .waiting || !hasLibrary {
                    Section {
                        Text(connectionNotice.rawValue).font(.subheadline).foregroundStyle(.secondary)
                        Button("Connect to HQ") { picking = true }
                    }
                }
                if !issues.isEmpty {
                    Section("Edits to review") {
                        ForEach(issues, id: \.self) { Text($0) }
                        Button("Dismiss") {
                            if let liveID { UserDefaults.standard.removeObject(forKey: LiveHQ.issuesKey(liveID)) }
                            issues = []
                        }
                    }
                }
                if liveID == nil, let review {
                    Section("Offline review · " + review.date.formatted(date: .abbreviated, time: .omitted)) {
                        projectRow(review.card, isReview: true)
                    }
                }
                if hasLibrary || sampleFolder != nil {
                    plateSections(projects: cards, todos: due, now: now)
                }
            }
            .listStyle(.plain)
            .environment(\.editMode, $plateEditMode)
            .navigationTitle("My Plate")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu("Lists", systemImage: "list.bullet") {
                        Button("Waiting", systemImage: "hourglass") { navigation.append(.waiting) }
                        Button("Todos", systemImage: "checklist") { navigation.append(.todos) }
                        Button("All Projects", systemImage: "folder") { navigation.append(.allProjects) }
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if showsSyncActivity {
                        Group {
                            if reduceMotion {
                                Image(systemName: "arrow.triangle.2.circlepath").font(.caption).foregroundStyle(.secondary)
                            } else {
                                ProgressView().controlSize(.small).tint(.secondary)
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Syncing")
                        .accessibilityIdentifier("sync-activity")
                        .allowsHitTesting(false)
                    }
                    if canReorder || plateEditMode.isEditing {
                        Button(plateEditMode.isEditing ? "Done" : "Reorder") {
                            if plateEditMode.isEditing { finishPlateOrder() }
                            else { withAnimation { plateEditMode = .active } }
                        }
                    }
                    Button("Settings", systemImage: "gearshape") { showingSettings = true }
                }
            }
            .sheet(isPresented: $showingSettings) {
                MobileSettingsView(pendingCount: pending.count + pendingCaptures.count, notice: connectionNotice, selectFolder: selectFolder)
            }
            .navigationDestination(for: Destination.self) { destination in
                switch destination {
                case .todos:
                    todoList(availableTodos)
                case .waiting, .allProjects:
                    let waiting = destination == .waiting
                    let cards = waiting ? visible.filter { $0.status == "waiting" || $0.status == "submitted" } : visible
                    List {
                        ForEach(cards) { card in projectRow(card) }
                    }
                    .listStyle(.plain)
                    .overlay { if cards.isEmpty { ContentUnavailableView("No projects here", systemImage: waiting ? "hourglass" : "folder") } }
                    .navigationTitle(waiting ? "Waiting" : "All Projects")
                    .refreshable { await refresh() }
                case .project(let id):
                    if let card = (review?.card.id == id ? review?.card : projected.first(where: { $0.id == id })) {
                        ProjectDetail(card: card, reviewDate: review?.card.id == id ? review?.date : nil)
                            .refreshable { await refresh() }
                            .toolbar {
                                if let target = editable(EditTarget(card)) {
                                    Menu("Project actions", systemImage: "ellipsis.circle") { deferButton(target); moveButton(target) }
                                }
                            }
                    } else { ContentUnavailableView("Project unavailable", systemImage: "doc") }
                }
            }
            .refreshable { await refresh() }
            .sheet(item: $actionSheet) { sheet in
                QuickActionSheet(sheet: sheet, statuses: statuses) { action, value, who in
                    submit(sheet.target, action, status: action == "move" ? value : nil,
                           who: who, until: action == "defer" ? value : nil)
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], onCompletion: selectFolder)
            .sheet(isPresented: $capturing) {
                NavigationStack {
                    Form {
                        Section {
                            TextField("What needs doing?", text: $draft, axis: .vertical)
                                .focused($editingTitle)
                                .accessibilityIdentifier("capture-title")
                        } footer: {
                            Text("Save to HQ Todos")
                        }
                        if let problem { Text(problem).foregroundStyle(.red) }
                    }
                    .navigationTitle("Quick capture")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { capturing = false }.disabled(saving) }
                        ToolbarItem(placement: .confirmationAction) { Button("Save") { Task { await capture() } }.disabled(saving || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
                    }
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .interactiveDismissDisabled(saving)
                .onAppear { editingTitle = true }
            }
            .alert("HQ", isPresented: Binding(get: { problem != nil && !capturing }, set: { if !$0 { problem = nil } })) {
                Button("OK") { problem = nil }
            } message: { Text(problem ?? "") }
        }
    }

    private var captureBar: some View {
        HStack {
            if saved {
                Label("Task saved to Todos", systemImage: "checkmark.circle")
                    .font(.subheadline)
                    .task {
                        do { try await Task.sleep(for: .seconds(6)) } catch { return }
                        saved = false
                    }
                if let lastCapture {
                    Button("View") {
                        captureToReveal = lastCapture
                        if navigation.last != .todos { navigation.append(.todos) }
                        saved = false
                    }
                    .accessibilityLabel("View saved todo")
                }
            }
            Spacer()
            Button {
                saved = false
                capturing = true
            } label: {
                Image(systemName: "plus").font(.title2.weight(.semibold))
                    .foregroundStyle(.white).frame(width: 46, height: 46)
                    .background(Color.blue, in: Circle())
                    .shadow(color: .blue.opacity(0.20), radius: 6, y: 3)
            }
            .accessibilityLabel("Quick capture")
            .disabled(liveID == nil && sampleFolder == nil)
        }
        .padding(.horizontal, 16).padding(.vertical, 4)
        .background(Color(uiColor: .systemBackground))
    }

    @ViewBuilder private func plateSections(projects: [Card], todos: [LiveHQ.Library.Todo], now: Date) -> some View {
        let cards = orderedPlateRows(projects, group: .projects, key: projectOrderItem)
        let due = orderedPlateRows(todos, group: .todos, key: { $0.orderItem })
        let projectKeys = cards.map(projectOrderItem)
        let todoKeys = due.map(\.orderItem)
        let available = routines.filter { routine in
            guard (routine.availableFrom ?? .distantFuture) <= now else { return false }
            guard let edit = pending.first(where: { $0.routine == routine.id && $0.revision == routine.revision }) else { return true }
            return edit.action == "defer" && (Workspace.availableFrom(edit.until) ?? .distantFuture) <= now
        }
        if !due.isEmpty {
            Section("Todos") {
                ForEach(due) { todoRow($0, onPlate: true) }
                    .onMove(perform: plateMove(.todos, todoKeys))
            }
        }
        if !cards.isEmpty {
            Section("Projects") {
                ForEach(cards) { projectRow($0) }
                    .onMove(perform: plateMove(.projects, projectKeys))
            }
        }
        if !available.isEmpty {
            Section("Routines") { ForEach(available) { routineRow($0) } }
        }
        if cards.isEmpty && due.isEmpty && available.isEmpty {
            ContentUnavailableView("Nothing on your plate", systemImage: "checkmark.circle")
        }
    }

    private enum PlateGroup: String, CaseIterable {
        case projects, todos
        var action: String { "reorder_" + rawValue }
    }

    private func projectOrderItem(_ card: Card) -> MobileEdit.OrderItem? {
        card.revision.map { .init(file: card.id, revision: $0) }
    }

    private func canReorderPlate(_ group: PlateGroup, _ keys: [MobileEdit.OrderItem?]) -> Bool {
        liveID != nil && !savingPlateOrder && keys.count > 1
            && !pending.contains { $0.action == group.action }
            && keys.allSatisfy { item in
                guard let item else { return false }
                return !pending.contains { $0.targets(project: item.file, routine: nil, revision: item.revision) }
            }
    }

    private func orderedPlateRows<Row>(_ rows: [Row], group: PlateGroup, key: (Row) -> MobileEdit.OrderItem?) -> [Row] {
        guard let order = plateOrderDrafts[group] ?? pending.first(where: { $0.action == group.action })?.order else { return rows }
        let byKey = Dictionary(uniqueKeysWithValues: rows.compactMap { row in key(row).map { ($0, row) } })
        let ordered = order.compactMap { byKey[$0] }
        guard ordered.count == order.count else { return rows }
        let keys = Set(order)
        var next = ordered.makeIterator()
        return rows.map { row in
            guard let item = key(row), keys.contains(item) else { return row }
            return next.next() ?? row
        }
    }

    private func plateMove(_ group: PlateGroup, _ keys: [MobileEdit.OrderItem?]) -> ((IndexSet, Int) -> Void)? {
        guard plateEditMode.isEditing, canReorderPlate(group, keys) else { return nil }
        return { source, destination in
            let previous = keys.compactMap { $0 }
            var order = previous
            order.move(fromOffsets: source, toOffset: destination)
            if order != previous { plateOrderDrafts[group] = order }
        }
    }

    private func finishPlateOrder() {
        withAnimation { plateEditMode = .inactive }
        guard let liveID, !plateOrderDrafts.isEmpty else { return }
        let edits = PlateGroup.allCases.compactMap { group -> MobileEdit? in
            guard let order = plateOrderDrafts[group] else { return nil }
            return MobileEdit(workspace: liveID, id: UUID(), title: "My Plate " + group.rawValue,
                              revision: group.action, action: group.action, project: nil, status: nil,
                              waiting_on: nil, until: nil, date: nil, waiting: nil, routine: nil, at: nil, order: order)
        }
        savingPlateOrder = true
        Task {
            await enqueue(edits, workspace: liveID)
            plateOrderDrafts = [:]
            savingPlateOrder = false
        }
    }

    private func display(_ library: LiveHQ.Library, id: UUID) {
        hasLibrary = true
        projects = library.cards
        todos = library.todos
        routines = library.routines ?? []
        statuses = library.statuses ?? []
        pending = (try? LiveHQ.pending(id)) ?? pending
        pendingCaptures = ((try? LiveHQ.pendingCaptures(id)) ?? pendingCaptures)
            .filter { library.received_captures?.contains($0.id) != true }
        issues = (UserDefaults.standard.dictionary(forKey: LiveHQ.issuesKey(id)) as? [String: String] ?? [:]).values.sorted()
    }

    private func editable(_ target: EditTarget?) -> EditTarget? {
        guard let target, !pending.contains(where: {
            $0.targets(project: target.project, routine: target.routine, revision: target.revision)
                || $0.order?.contains { $0.file == target.project && $0.revision == target.revision } == true
        }) else { return nil }
        return target
    }

    private func submit(_ target: EditTarget, _ action: String, status: String? = nil, who: String? = nil,
                        until: String? = nil, waiting: Bool? = nil) {
        guard let liveID else { return }
        let edit = MobileEdit(workspace: liveID, id: UUID(), title: target.title, revision: target.revision,
                              action: action, project: target.project, status: status, waiting_on: who,
                              until: until, date: action == "complete" ? QuickActionSheet.day(.now) : nil, waiting: waiting,
                              routine: target.routine, at: ["complete_routine", "skip_routine"].contains(action) ? Date.now.ISO8601Format() : nil)
        actionSheet = nil
        Task { await enqueue([edit], workspace: liveID) }
    }

    private func enqueue(_ edits: [MobileEdit], workspace: UUID) async {
        do {
            try await Task.detached { for edit in edits { try LiveHQ.save(edit) } }.value
        } catch { problem = error.localizedDescription }
        guard liveID == workspace else { return }
        pending = (try? LiveHQ.pending(workspace)) ?? pending
        saved = false
        await refresh()
    }

    private func deferButton(_ target: EditTarget) -> some View {
        Button("Defer", systemImage: "calendar") { actionSheet = ActionSheet(target: target, kind: .later) }.tint(.orange)
    }

    @ViewBuilder private func deferSwipes(_ target: EditTarget) -> some View {
        Button("Tomorrow", systemImage: "sunrise") {
            submit(target, "defer", until: QuickActionSheet.day(QuickActionSheet.tomorrow))
        }.tint(.orange)
        deferButton(target)
    }

    private func moveButton(_ target: EditTarget) -> some View {
        Button("Move", systemImage: "arrow.right") { actionSheet = ActionSheet(target: target, kind: .move) }.tint(.blue)
    }

    private func moveButton(_ target: EditTarget, waiting: Bool) -> some View {
        Button(waiting ? "Available" : "Waiting", systemImage: waiting ? "tray" : "hourglass") {
            submit(target, "set_waiting", waiting: !waiting)
        }.tint(.purple)
    }

    private func todoList(_ todos: [LiveHQ.Library.Todo]) -> some View {
        let focusedRow: String? = captureToReveal.flatMap { capture in
            if pendingCaptures.contains(where: { $0.id == capture.id }) { return capture.id.uuidString }
            let revision = capture.todoRevision
            if let row = todos.first(where: { $0.revision == revision }) { return String(row.id) }
            // Identical todo lines have no editable revision. The newly appended copy is last.
            let title = capture.text.split(separator: " ").filter { !"@&+".contains($0.first!) }.joined(separator: " ")
            return todos.filter { $0.revision == nil && $0.title == title }.max { $0.line < $1.line }.map { String($0.id) }
        }
        return ScrollViewReader { reader in
            List {
                ForEach([false, true], id: \.self) { waiting in
                    let group = todos.filter { $0.waiting == waiting }
                    if !group.isEmpty || (!waiting && !pendingCaptures.isEmpty) {
                        Section(waiting ? "Waiting" : "Available") {
                            if !waiting {
                                ForEach(pendingCaptures) { capture in
                                    HStack(spacing: 12) {
                                        Image(systemName: "circle").foregroundStyle(.secondary)
                                        Text(capture.text)
                                    }
                                    .id(capture.id.uuidString)
                                }
                            }
                            ForEach(group) { todo in todoRow(todo).id(String(todo.id)) }
                        }
                    }
                }
            }
            .overlay {
                if todos.isEmpty && pendingCaptures.isEmpty { ContentUnavailableView("No todos", systemImage: "checklist") }
            }
            .listStyle(.plain).navigationTitle("Todos").refreshable { await refresh() }
            .task(id: focusedRow) {
                if let focusedRow { reader.scrollTo(focusedRow, anchor: .center) }
            }
            .onDisappear { captureToReveal = nil }
        }
    }

    private func todoRow(_ todo: LiveHQ.Library.Todo, onPlate: Bool = false) -> some View {
        let target = editable(EditTarget(todo))
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Button { if let target { submit(target, "complete") } } label: { Image(systemName: "circle").foregroundStyle(.blue) }
                .buttonStyle(.borderless).accessibilityLabel("Complete " + todo.title).disabled(target == nil)
            VStack(alignment: .leading, spacing: 3) {
                Text(todo.title)
                if let due = todo.due {
                    Text((onPlate && todo.waiting ? "Waiting · Due " : "Due ") + due).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .swipeActions(edge: .leading) { if let target { deferSwipes(target) } }
        .swipeActions(edge: .trailing) { if let target { moveButton(target, waiting: todo.waiting) } }
        .contextMenu { if let target { deferButton(target); moveButton(target, waiting: todo.waiting) } }
    }

    private func routineRow(_ routine: LiveHQ.Library.Routine) -> some View {
        let target = editable(EditTarget(routine))
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Button { if let target { submit(target, "complete_routine") } } label: {
                Image(systemName: "circle").foregroundStyle(.blue)
            }
            .buttonStyle(.borderless).accessibilityLabel("Complete " + routine.title).disabled(target == nil)
            VStack(alignment: .leading, spacing: 3) {
                Text(routine.title)
                if let due = Workspace.availableFrom(routine.next_due) {
                    Text("Due " + due.formatted(date: .abbreviated, time: routine.next_due.count == 10 ? .omitted : .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Menu {
                if let target { deferButton(target); skipButton(target) }
            } label: { Image(systemName: "ellipsis.circle") }
            .accessibilityLabel("Actions for " + routine.title).disabled(target == nil)
        }
        .swipeActions(edge: .leading) { if let target { deferSwipes(target) } }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) { if let target { skipButton(target) } }
    }

    private func skipButton(_ target: EditTarget) -> some View {
        Button("Skip this occurrence", systemImage: "forward.end") { submit(target, "skip_routine") }
    }

    private func projectRow(_ card: Card, isReview: Bool = false) -> some View {
        let target = editable(EditTarget(card))
        return NavigationLink(value: Destination.project(card.id)) {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Image(systemName: isReview ? "bookmark.fill" : "circle.dotted")
                    .foregroundStyle(isReview ? Color.teal : .blue).frame(width: 24)
                VStack(alignment: .leading, spacing: 4) {
                    Text(card.title).font(.headline)
                    if isReview, let summary = card.summary {
                        Text(summary.overview.actionTitle).font(.caption).foregroundStyle(.secondary)
                        Text(summary.overview.needs_you.text).font(.subheadline)
                    } else {
                        Text(card.statusLabel).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }.padding(.vertical, 4)
        }
        .swipeActions(edge: .leading) { if let target { deferSwipes(target) } }
        .swipeActions(edge: .trailing) { if let target { moveButton(target) } }
        .contextMenu { if let target { deferButton(target); moveButton(target) } }
    }

    func loadReview(_ url: URL, save: Bool = false) async {
        do {
            review = try await Task.detached { try SavedReview.load(from: url, save: save) }.value
        } catch {
            problem = "Couldn’t open this project review. " + error.localizedDescription
        }
    }

    private func selectFolder(_ result: Result<URL, Error>) {
        showingSettings = false
        let expected = liveID
        Task {
            do {
                let url = try result.get()
                let bookmark = try await Task.detached {
                    try Workspace.access(url) {
                        if let expected { _ = try LiveHQ.open(url, expected: expected) }
                        return try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
                    }
                }.value
                UserDefaults.standard.set(bookmark, forKey: "workspace")
                await refresh()
            } catch LiveHQ.ConnectionError.differentLibrary { problem = ConnectionNotice.differentLibrary.rawValue }
            catch { problem = error.localizedDescription }
        }
    }

    func refresh() async {
        guard !demo else { return }
        guard let bookmark = UserDefaults.standard.data(forKey: "workspace") else {
            connectionNotice = .connect
            return
        }
        let token = UUID()
        refreshID = token
        defer {
            if refreshID == token {
                refreshID = nil
                showsSyncActivity = false
            }
        }
        do {
            let expected = liveID
            let (id, library, renewed) = try await Task.detached {
                var stale = false
                let url = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
                let (id, library) = try LiveHQ.refresh(url, expected: expected)
                let renewed = stale ? try? Workspace.access(url) {
                    try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
                } : nil
                return (id, library, renewed)
            }.value
            guard refreshID == token else { return }
            if let renewed { UserDefaults.standard.set(renewed, forKey: "workspace") }
            display(library, id: id)
            if liveID != id { pairedID = id.uuidString }
            connectionNotice = nil
        } catch {
            guard refreshID == token else { return }
            LiveHQ.logRetry(error)
            if error is LiveHQ.ConnectionError { connectionNotice = .differentLibrary }
            else if (error as? CocoaError)?.code == .fileReadNoPermission { connectionNotice = .access }
            else { connectionNotice = .waiting }
        }
    }

    func capture() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        let text = draft
        do {
            if let id = liveID {
                let item = try await Task.detached { try LiveHQ.capture(text, id: id) }.value
                pendingCaptures = (try? LiveHQ.pendingCaptures(id)) ?? (pendingCaptures + [item])
                lastCapture = item
                if navigation.last == .todos { captureToReveal = item }
            } else if let sampleFolder {
                try await Task.detached { try Workspace.capture(text, in: sampleFolder) }.value
            } else { return }
            draft = ""; problem = nil; capturing = false; saved = true
            Task { await refresh() }
        } catch { problem = error.localizedDescription }
    }
}

private struct MobileSettingsView: View {
    let pendingCount: Int
    let notice: ConnectionNotice?
    let selectFolder: (Result<URL, Error>) -> Void
    @State private var picking = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Sync") {
                    LabeledContent("Pending edits", value: String(pendingCount))
                    if let notice {
                        Text(notice.rawValue)
                        Button("Connect to HQ") { picking = true }
                    }
                }
                Section("Swipe actions") {
                    LabeledContent("Swipe right", value: "Defer until tomorrow")
                    LabeledContent("Swipe left", value: "Move a project or todo")
                    LabeledContent("Swipe left on a routine", value: "Skip this occurrence")
                }
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    LabeledContent("HQ version", value: version)
                }
            }
            .navigationTitle("Settings")
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], onCompletion: selectFolder)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct QuickActionSheet: View {
    let sheet: ActionSheet
    let statuses: [String]
    let apply: (String, String, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var waiting = false
    @State private var who = ""
    static var tomorrow: Date { Calendar.current.dateInterval(of: .day, for: .now)!.end }
    @State private var date = Self.tomorrow

    static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    var body: some View {
        NavigationStack {
            List {
                Section(sheet.target.title) {
                    if sheet.kind == .later {
                        Button("Tomorrow") { apply("defer", Self.day(Self.tomorrow), nil) }
                        Button("Next Monday") {
                            if let day = Calendar.current.nextDate(after: .now, matching: DateComponents(hour: 0, weekday: 2), matchingPolicy: .nextTime) {
                                apply("defer", Self.day(day), nil)
                            }
                        }
                        DatePicker("Choose date", selection: $date, in: Calendar.current.startOfDay(for: .now)..., displayedComponents: .date)
                        Button("Defer to " + date.formatted(date: .abbreviated, time: .omitted)) { apply("defer", Self.day(date), nil) }
                    } else if waiting {
                        TextField("Waiting on whom?", text: $who)
                        Button("Move to Waiting") { apply("move", "waiting", who) }
                            .disabled(who.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        ForEach(statuses.filter { $0 != sheet.target.status }, id: \.self) { status in
                            Button(status == "my-plate" ? "My Plate" : status.replacingOccurrences(of: "-", with: " ").capitalized) {
                                if status == "waiting" { waiting = true } else { apply("move", status, nil) }
                            }
                        }
                    }
                }
            }
            .navigationTitle(sheet.kind == .later ? "Defer" : "Move project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct ProjectDetail: View {
    let card: Card
    let reviewDate: Date?

    var body: some View {
        List {
            VStack(alignment: .leading, spacing: 6) {
                Text(card.title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                Text(card.statusLabel).font(.subheadline).foregroundStyle(.secondary)
                if let reviewDate {
                    Text("Offline review · " + reviewDate.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.listRowSeparator(.hidden)
            if let summary = card.summary {
                Section(summary.overview.actionTitle) {
                    if card.stale { Label("Overview predates the latest edit", systemImage: "clock").font(.subheadline) }
                    Text(summary.overview.needs_you.text).font(.body.weight(.medium))
                }
                Section("Overview") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(summary.overview.what_is.text)
                        Text(summary.overview.situation.text)
                    }
                }
            } else if let next = card.next {
                Section("Next action") { Text(next) }
            } else { Text("No saved overview.").foregroundStyle(.secondary) }
            DisclosureGroup("Full notes") { Text(card.notes).textSelection(.enabled) }
        }
        .listStyle(.plain)
        .navigationBarTitleDisplayMode(.inline)
    }
}

import SwiftUI

/// The Sensen window, laid out like a notebook: everything you can open on the
/// left, the open page on the right.
struct DashboardView: View {

    @ObservedObject var coordinator: AppCoordinator

    @State private var items: [MeetingPage.Item]?
    @State private var query = ""
    /// The tab to go back to from Settings.
    @State private var tab: WindowSection = .meetings

    private var find: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            if coordinator.didCompleteOnboarding {
                HStack(spacing: 0) {
                    NotebookList(coordinator: coordinator, items: items ?? [], tab: tab, query: $query)
                        .frame(width: 300)
                        .background(Look.sidebar)
                        .overlay(alignment: .trailing) { Rectangle().fill(Look.line).frame(width: 1) }
                    // The colour also holds the space while meetings load:
                    // with nothing there the window shrank to its minimum.
                    ZStack { Look.page; page }
                }
                .ignoresSafeArea(edges: .top)
            } else {
                OnboardingView(coordinator: coordinator)
            }
        }
        .frame(minWidth: 900, minHeight: 600)
        .onAppear {
            coordinator.refreshPending()
            coordinator.checkNotifications()
            coordinator.reloadPeople()
            if !coordinator.meetingsSupported, coordinator.windowSection != .settings { coordinator.windowSection = .dictation }
            if coordinator.windowSection != .settings { tab = coordinator.windowSection }
        }
        .onChange(of: coordinator.windowSection) { _, section in if section != .settings { tab = section } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            coordinator.checkNotifications()
        }
        .task(id: coordinator.meetingsVersion) { await load() }
    }

    private func load() async {
        let root = AppPaths.root
        items = await Task.detached(priority: .userInitiated) {
            // The same reader the `sensen` tool uses: the window shows exactly
            // what those tools see.
            let reader = MeetingReader(root: root)
            return reader.list().map {
                MeetingPage.Item(meeting: $0, turns: MeetingPage.turns((try? reader.segments(id: $0.id)) ?? []))
            }
        }.value
    }

    @ViewBuilder private var page: some View {
        switch coordinator.windowSection {
        case .meetings:
            if let item = coordinator.openMeeting(in: items ?? []) {
                MeetingDetailView(coordinator: coordinator, item: item, find: find).id(item.id)
            } else if items != nil {
                EmptyPage(title: "No recordings yet", detail: "Meetings you record are written down here, on this Mac only.") {}
            }
        case .dictation: DictationPage(coordinator: coordinator)
        case .people: PersonPage(coordinator: coordinator, items: items ?? [])
        case .settings: GeneralTab(coordinator: coordinator)
        }
    }
}

extension AppCoordinator {
    /// How I appear on invitations, in lower case.
    var myNames: Set<String> {
        Set((googleAccounts.map(\.email) + [NSFullUserName()]).map { $0.lowercased() }.filter { !$0.isEmpty })
    }

    // What's open on the right: the chosen one, else the newest.
    func openMeeting(in items: [MeetingPage.Item]) -> MeetingPage.Item? {
        items.first { $0.id == selectedMeetingID } ?? items.first
    }
    var openDictation: HistoryEntry? { history.first { $0.id == selectedDictationID } ?? history.first }
    var openPerson: VoicePerson? { people.first { $0.id == selectedPersonID } ?? people.first }
}

// MARK: - Shared bits

struct SectionCard<Content: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Look.sidebar))
    }
}

struct StatusDot: View {
    let ok: Bool
    var body: some View {
        Circle()
            .fill(ok ? Color.green : Color.orange)
            .frame(width: 8, height: 8)
    }
}

/// Deletable chips that wrap onto as many rows as they need.
struct FlowChips: View {
    let items: [(UUID, String)]
    let onDelete: (UUID) -> Void

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 110), alignment: .leading)],
            alignment: .leading, spacing: 6
        ) {
            ForEach(items, id: \.0) { id, label in
                HStack(spacing: 4) {
                    Text(label).font(.system(size: 11.5)).lineLimit(1)
                    Button {
                        onDelete(id)
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
        }
    }
}

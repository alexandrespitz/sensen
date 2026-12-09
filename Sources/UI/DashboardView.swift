import SwiftUI

/// The Sensen window: a sidebar with Meetings first, then Dictation (the
/// dictation history), People and Settings.
struct DashboardView: View {

    @ObservedObject var coordinator: AppCoordinator

    private var sections: [WindowSection] {
        coordinator.meetingsSupported ? WindowSection.allCases : [.dictation, .settings]
    }

    var body: some View {
        Group {
            if coordinator.didCompleteOnboarding {
                NavigationSplitView(columnVisibility: .constant(.all)) {
                    List(sections, selection: Binding(
                        get: { coordinator.windowSection },
                        set: { if let s = $0 { coordinator.windowSection = s } })
                    ) { section in
                        Label(section.rawValue, systemImage: Self.symbol(section)).tag(section)
                    }
                    .navigationSplitViewColumnWidth(min: 150, ideal: 170, max: 220)
                    // The sidebar is the only way around the window: never hide it.
                    .toolbar(removing: .sidebarToggle)
                } detail: {
                    switch coordinator.windowSection {
                    case .meetings: MeetingsView(coordinator: coordinator)
                    case .dictation: HistoryTab(coordinator: coordinator)
                    case .people: PeopleView(coordinator: coordinator)
                    case .settings: GeneralTab(coordinator: coordinator)
                    }
                }
            } else {
                OnboardingView(coordinator: coordinator)
            }
        }
        .frame(minWidth: 900, minHeight: 600)
        .onAppear {
            coordinator.refreshPending()
            if !sections.contains(coordinator.windowSection) { coordinator.windowSection = sections[0] }
        }
    }

    private static func symbol(_ section: WindowSection) -> String {
        switch section {
        case .meetings: return "person.2.wave.2"
        case .dictation: return "text.bubble"
        case .people: return "person.crop.circle"
        case .settings: return "gearshape"
        }
    }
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
                    .font(.system(size: 13, weight: .semibold))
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
                .fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.07), lineWidth: 1))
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

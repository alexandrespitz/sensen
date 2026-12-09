import SwiftUI

/// Known voices: the people Sensen recognizes in meetings.
struct PeopleView: View {
    @ObservedObject var coordinator: AppCoordinator

    var body: some View {
        Text("No voices yet.")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

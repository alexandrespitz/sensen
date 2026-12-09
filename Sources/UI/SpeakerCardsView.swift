import SwiftUI

/// "Who is this?" cards for the voices in a meeting Sensen doesn't know yet.
struct SpeakerCardsView: View {
    @ObservedObject var coordinator: AppCoordinator
    let meetingID: String
    let attendees: [MeetingReader.Event.Person]

    var body: some View {
        EmptyView()
    }
}

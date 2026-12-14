import Foundation

/// Voice memory, as the window uses it. The file work runs off the main
/// thread; the window reloads through `meetingsVersion` afterwards.
extension AppCoordinator {

    func meetingFolder(_ id: String) -> URL { AppPaths.meetings.appendingPathComponent(id, isDirectory: true) }

    func reloadPeople() {
        Task.detached(priority: .userInitiated) {
            let people = PeopleStore.load().sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            let counts = VoiceLibrary.meetingCounts()
            await MainActor.run {
                self.people = people
                self.peopleMeetingCounts = counts
            }
        }
    }

    func assignSpeaker(_ cluster: String, inMeeting id: String, to target: VoiceLibrary.Target) {
        let folder = meetingFolder(id)
        changeVoices { try VoiceLibrary.assign(cluster: cluster, in: folder, to: target) }
    }

    /// Names the "Speaker ?" lines of one stretch of a meeting.
    func nameUnsureLines(inMeeting id: String, from: Double, to: Double, as name: String) {
        let folder = meetingFolder(id)
        changeVoices { try MeetingStore.nameUnsureLines(from: from, to: to, as: name, in: folder) }
    }

    func renamePerson(_ id: UUID, to name: String) {
        changeVoices { try VoiceLibrary.rename(id, to: name) }
    }

    func mergePerson(_ source: UUID, into target: UUID) {
        changeVoices { try VoiceLibrary.merge(source, into: target) }
    }

    func forgetPerson(_ id: UUID) {
        changeVoices { try VoiceLibrary.forget(id) }
    }

    private func changeVoices(_ work: @escaping @Sendable () throws -> Void) {
        Task.detached(priority: .userInitiated) {
            let failure: String?
            do {
                try work()
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            await MainActor.run {
                if let failure { self.peopleError = failure }
                self.meetingsVersion += 1
                self.reloadPeople()
            }
        }
    }
}

import Foundation

/// "Check for Updates…": one HTTPS GET to GitHub's releases API, made only
/// when the user picks the menu item. Never automatic, never in the
/// background, and it never downloads or installs anything: at most it
/// offers to open the release page in the browser.
///
/// Besides the one-off model download, this is Sensen's only network code.
/// It sends no identifiers: an ephemeral session (no cookies, no cache) and a
/// generic "Sensen/<version>" User-Agent, which GitHub requires.
enum UpdateChecker {

    static func check(currentVersion: String) async -> UpdateCheck.Outcome {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.httpCookieStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: UpdateCheck.releasesAPI)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Sensen/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let (body, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed("No reply from GitHub.") }
            return UpdateCheck.outcome(current: currentVersion, status: http.statusCode, body: body)
        } catch {
            return .failed("Couldn't reach GitHub (\(error.localizedDescription)).")
        }
    }
}

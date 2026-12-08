import Foundation

/// The pure half of "Check for Updates…": comparing versions and picking the
/// release to offer. The network request lives in Services/UpdateChecker.swift.
enum UpdateCheck {

    /// The GitHub repository releases are published to.
    /// TODO: the GitHub repo is still alexandrespitz/blurt; its rename to
    /// alexandrespitz/sensen is pending. Until then this lookup finds no
    /// releases and says so.
    static let repositorySlug = "alexandrespitz/sensen"

    static var releasesAPI: URL {
        URL(string: "https://api.github.com/repos/\(repositorySlug)/releases?per_page=20")!
    }

    static var releasesPage: URL {
        URL(string: "https://github.com/\(repositorySlug)/releases")!
    }

    /// The fields we read from GitHub's release objects; everything else is ignored.
    struct Release: Decodable, Equatable {
        var tagName: String
        var htmlURL: URL
        var draft: Bool
        var prerelease: Bool

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name", htmlURL = "html_url", draft, prerelease
        }
    }

    enum Outcome: Equatable {
        case upToDate(current: String)
        case available(version: String, page: URL)
        case noReleases
        case failed(String)
    }

    /// Picks the newest published release and compares it with `current`.
    /// Pre-releases are offered only to someone already running one, so beta
    /// testers hear about the next beta and everyone else only about finals.
    static func outcome(current: String, releases: [Release]) -> Outcome {
        let includePrereleases = Version(current)?.isPrerelease ?? false
        let candidates = releases
            .filter { !$0.draft && (includePrereleases || !$0.prerelease) }
            .compactMap { release in Version(release.tagName).map { (release, $0) } }
        guard let newest = candidates.max(by: { $0.1 < $1.1 }) else { return .noReleases }
        guard let running = Version(current), newest.1 > running else { return .upToDate(current: current) }
        return .available(version: newest.1.description, page: newest.0.htmlURL)
    }

    /// Turns the HTTP status and body into an outcome. A 404 means the
    /// repository has no releases (or doesn't exist yet), not an error.
    static func outcome(current: String, status: Int, body: Data) -> Outcome {
        switch status {
        case 200:
            guard let releases = try? JSONDecoder().decode([Release].self, from: body) else {
                return .failed("GitHub sent a reply Sensen couldn't read.")
            }
            return outcome(current: current, releases: releases)
        case 404:
            return .noReleases
        case 403, 429:
            return .failed("GitHub is rate-limiting update checks. Try again in an hour.")
        default:
            return .failed("GitHub answered with HTTP \(status).")
        }
    }

    /// A semantic version: 1.2.3 or 2.0.0-beta.1, with an optional leading "v".
    struct Version: Comparable, CustomStringConvertible {
        var core: [Int]
        var prerelease: [String]

        var isPrerelease: Bool { !prerelease.isEmpty }

        init?(_ string: String) {
            var s = string.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
            s = String(s.split(separator: "+", maxSplits: 1).first ?? "")  // drop build metadata
            let parts = s.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard let first = parts.first else { return nil }
            let numbers = first.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            guard (1...3).contains(numbers.count), numbers.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
            core = numbers.map { $0! } + Array(repeating: 0, count: 3 - numbers.count)
            prerelease = parts.count > 1 ? parts[1].split(separator: ".").map(String.init) : []
            if parts.count > 1 && prerelease.isEmpty { return nil }
        }

        var description: String {
            core.map(String.init).joined(separator: ".") + (prerelease.isEmpty ? "" : "-" + prerelease.joined(separator: "."))
        }

        /// SemVer precedence: 2.0.0-beta.1 < 2.0.0-beta.2 < 2.0.0-rc.1 < 2.0.0.
        static func < (a: Version, b: Version) -> Bool {
            if a.core != b.core { return a.core.lexicographicallyPrecedes(b.core) }
            switch (a.prerelease.isEmpty, b.prerelease.isEmpty) {
            case (true, true), (true, false): return false
            case (false, true): return true
            case (false, false): break
            }
            for (x, y) in zip(a.prerelease, b.prerelease) where x != y {
                switch (Int(x), Int(y)) {
                case let (i?, j?): return i < j
                case (.some, nil): return true
                case (nil, .some): return false
                case (nil, nil): return x < y
                }
            }
            return a.prerelease.count < b.prerelease.count
        }

        static func == (a: Version, b: Version) -> Bool { !(a < b) && !(b < a) }
    }
}

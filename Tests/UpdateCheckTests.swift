import XCTest

final class UpdateCheckTests: XCTestCase {

    private typealias V = UpdateCheck.Version

    private func release(_ tag: String, prerelease: Bool = false, draft: Bool = false) -> UpdateCheck.Release {
        UpdateCheck.Release(tagName: tag, htmlURL: URL(string: "https://github.com/x/y/releases/tag/\(tag)")!,
                            draft: draft, prerelease: prerelease)
    }

    func testVersionParsing() {
        XCTAssertEqual(V("v2.0.0-beta.1")?.description, "2.0.0-beta.1")
        XCTAssertEqual(V("1.3")?.description, "1.3.0")
        XCTAssertEqual(V("2.0.0+build.7")?.description, "2.0.0")
        XCTAssertTrue(V("2.0.0-beta.1")!.isPrerelease)
        for bad in ["", "v", "beta", "1.2.3.4", "1..2", "1.2.x", "1.2.3-", "-1.0.0"] {
            XCTAssertNil(V(bad), bad)
        }
    }

    func testSemverPrecedence() {
        let ordered = ["1.3.2", "2.0.0-alpha", "2.0.0-beta.1", "2.0.0-beta.2", "2.0.0-beta.11",
                       "2.0.0-rc.1", "2.0.0", "2.0.1", "2.1.0", "10.0.0"]
        let versions = ordered.map { V($0)! }
        for i in 0..<versions.count - 1 {
            XCTAssertLessThan(versions[i], versions[i + 1], "\(ordered[i]) < \(ordered[i + 1])")
        }
        XCTAssertEqual(V("v2.0")!, V("2.0.0")!)
    }

    func testOffersANewerFinal() {
        let outcome = UpdateCheck.outcome(current: "1.3.2", releases: [release("v1.3.2"), release("v2.0.0"), release("v1.9.0")])
        XCTAssertEqual(outcome, .available(version: "2.0.0", page: URL(string: "https://github.com/x/y/releases/tag/v2.0.0")!))
    }

    func testPrereleasesOnlyForPrereleaseUsers() {
        let releases = [release("v1.3.2"), release("v2.0.0-beta.2", prerelease: true)]
        XCTAssertEqual(UpdateCheck.outcome(current: "1.3.2", releases: releases), .upToDate(current: "1.3.2"))
        if case .available(let version, _) = UpdateCheck.outcome(current: "2.0.0-beta.1", releases: releases) {
            XCTAssertEqual(version, "2.0.0-beta.2")
        } else { XCTFail("a beta user should hear about the next beta") }
    }

    func testBetaUserIsOfferedTheFinal() {
        let outcome = UpdateCheck.outcome(current: "2.0.0-beta.1", releases: [release("v2.0.0")])
        if case .available(let version, _) = outcome { XCTAssertEqual(version, "2.0.0") } else { XCTFail() }
    }

    func testUpToDateDraftsAndJunkTags() {
        XCTAssertEqual(UpdateCheck.outcome(current: "2.0.0-beta.1", releases: [release("v2.0.0-beta.1", prerelease: true)]),
                       .upToDate(current: "2.0.0-beta.1"))
        XCTAssertEqual(UpdateCheck.outcome(current: "1.0.0", releases: [release("v9.0.0", draft: true), release("nightly")]),
                       .noReleases)
        XCTAssertEqual(UpdateCheck.outcome(current: "1.0.0", releases: []), .noReleases)
    }

    func testHTTPStatuses() {
        XCTAssertEqual(UpdateCheck.outcome(current: "1.0.0", status: 404, body: Data(#"{"message":"Not Found"}"#.utf8)), .noReleases)
        XCTAssertEqual(UpdateCheck.outcome(current: "1.0.0", status: 200, body: Data("[]".utf8)), .noReleases)
        let body = Data(#"[{"tag_name":"v1.1.0","html_url":"https://github.com/a/b/releases/tag/v1.1.0","draft":false,"prerelease":false,"assets":[]}]"#.utf8)
        XCTAssertEqual(UpdateCheck.outcome(current: "1.0.0", status: 200, body: body),
                       .available(version: "1.1.0", page: URL(string: "https://github.com/a/b/releases/tag/v1.1.0")!))
        if case .failed = UpdateCheck.outcome(current: "1.0.0", status: 200, body: Data("<html>".utf8)) {} else { XCTFail() }
        if case .failed = UpdateCheck.outcome(current: "1.0.0", status: 403, body: Data()) {} else { XCTFail() }
        if case .failed = UpdateCheck.outcome(current: "1.0.0", status: 500, body: Data()) {} else { XCTFail() }
    }

    func testTheRequestGoesToGitHubOverHTTPS() {
        XCTAssertEqual(UpdateCheck.releasesAPI.scheme, "https")
        XCTAssertEqual(UpdateCheck.releasesAPI.host, "api.github.com")
        XCTAssertTrue(UpdateCheck.releasesAPI.path.hasSuffix("/repos/\(UpdateCheck.repositorySlug)/releases"))
    }
}

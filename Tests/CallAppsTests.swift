import XCTest

final class CallAppsTests: XCTestCase {

    func testCallAppsAlwaysOffer() {
        for id in CallApps.callApps + ["us.zoom.xos.helper", "com.microsoft.teams2.helper"] {
            XCTAssertTrue(CallApps.shouldOffer(bundleID: id, calendarEventIsOn: false), id)
        }
    }

    func testBrowsersOnlyDuringACalendarEvent() {
        for id in ["com.google.Chrome", "com.google.Chrome.helper", "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
                   "com.apple.WebKit.GPU", "company.thebrowser.Browser", "org.mozilla.firefox"] {
            XCTAssertTrue(CallApps.shouldOffer(bundleID: id, calendarEventIsOn: true), id)
            XCTAssertFalse(CallApps.shouldOffer(bundleID: id, calendarEventIsOn: false), id)
        }
    }

    func testEverythingElseNever() {
        for id in ["com.anthropic.claudefordesktop", "com.anthropic.claudefordesktop.helper", "com.openai.chat",
                   "com.apple.VoiceMemos", "com.superwhisper.macos", "com.google.ChromeLookalike", "us.zoom.xosx", ""] {
            XCTAssertFalse(CallApps.shouldOffer(bundleID: id, calendarEventIsOn: true), id)
        }
        XCTAssertFalse(CallApps.shouldOffer(bundleID: nil, calendarEventIsOn: true))
    }
}

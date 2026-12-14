import XCTest

final class CallAppsTests: XCTestCase {

    func testCallAppsAlwaysOffer() {
        for id in CallApps.callApps + ["us.zoom.xos", "us.zoom.xos.helper", "us.zoom.aomhost", "us.zoom.CptHost", "com.microsoft.teams2.helper"] {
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

    /// A note taker that grabs the mic first must not hide the call.
    func testFindsTheCallAmongSeveralAppsOnTheMic() {
        let ids: [String?] = ["com.granola.app.helper", nil, "com.google.Chrome.helper"]
        XCTAssertEqual(CallApps.appToOffer(among: ids, calendarEventIsOn: true), "com.google.Chrome.helper")
        XCTAssertNil(CallApps.appToOffer(among: ids, calendarEventIsOn: false))
        XCTAssertEqual(CallApps.appToOffer(among: ids + ["us.zoom.xos"], calendarEventIsOn: true), "us.zoom.xos")
        XCTAssertNil(CallApps.appToOffer(among: [], calendarEventIsOn: true))
    }

    func testEverythingElseNever() {
        for id in ["com.anthropic.claudefordesktop", "com.anthropic.claudefordesktop.helper", "com.openai.chat",
                   "com.apple.VoiceMemos", "com.superwhisper.macos", "com.google.ChromeLookalike", "us.zoomx", "us.zoom2.app", ""] {
            XCTAssertFalse(CallApps.shouldOffer(bundleID: id, calendarEventIsOn: true), id)
        }
        XCTAssertFalse(CallApps.shouldOffer(bundleID: nil, calendarEventIsOn: true))
    }
}

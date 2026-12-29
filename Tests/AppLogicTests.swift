import XCTest
@testable import QuillLogic

final class AppLogicTests: XCTestCase {
    private struct App {
        let id: String
        let expires: Date
    }

    func testRefreshesSoonestFirstAndQuillLast() {
        let apps = [App(id: "quill", expires: .init(timeIntervalSince1970: 1)),
                    App(id: "late", expires: .init(timeIntervalSince1970: 3)),
                    App(id: "soon", expires: .init(timeIntervalSince1970: 2))]
        let order = RefreshOrder.sorted(apps, own: "quill", bundleID: \.id, expiration: \.expires).map(\.id)
        XCTAssertEqual(order, ["soon", "late", "quill"])
    }

    func testFindsDeletedApps() {
        XCTAssertEqual(DeletedApps.find(known: ["quill", "a", "b"], onDevice: ["quill", "a", "x"], own: "quill"), ["b"])
    }

    func testIncompleteDeviceListDeletesNothing() {
        XCTAssertEqual(DeletedApps.find(known: ["quill", "a"], onDevice: [], own: "quill"), [])
        XCTAssertEqual(DeletedApps.find(known: ["quill", "a"], onDevice: ["x"], own: "quill"), [])
        XCTAssertEqual(DeletedApps.find(known: ["a"], onDevice: ["x"], own: nil), [])
    }

    func testSetupShowsOnlyTheNextStep() {
        XCTAssertEqual(SetupStep.next(canSign: false, isPaired: false, isConnected: false), .signIn)
        XCTAssertEqual(SetupStep.next(canSign: true, isPaired: false, isConnected: false), .pair)
        XCTAssertEqual(SetupStep.next(canSign: true, isPaired: true, isConnected: false), .connect)
        XCTAssertNil(SetupStep.next(canSign: true, isPaired: true, isConnected: true))
    }

    func testLiveContainerStep() {
        let sent = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(LiveContainerStep.next(sentAt: nil, filesChangedAt: sent), .install)
        XCTAssertEqual(LiveContainerStep.next(sentAt: sent, filesChangedAt: Date(timeIntervalSince1970: 50)), .open)
        XCTAssertEqual(LiveContainerStep.next(sentAt: sent, filesChangedAt: Date(timeIntervalSince1970: 150)), .update)
    }

    func testLiveContainerLinksKeepTheirValue() throws {
        func value(_ url: URL) -> String? { URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value }
        let ipa = try XCTUnwrap(URL(string: "http://127.0.0.1:8444/ABC-1/App.ipa"))
        let install = LiveContainerLink.install(from: ipa)
        XCTAssertEqual(install.host, "install")
        XCTAssertEqual(value(install), ipa.absoluteString)
        let open = LiveContainerLink.open(bundleID: "com.example.app")
        XCTAssertEqual(open.absoluteString, "livecontainer://livecontainer-launch?bundle-name=com.example.app.app")
    }

    func testSigningStateNoticesChanges() {
        let signed = Date(timeIntervalSince1970: 100), now = Date(timeIntervalSince1970: 200)
        func state(signedAt: Date? = signed, expires: Double = 300, changed: Double? = nil, same: Bool = true) -> SigningState {
            .of(signedAt: signedAt, expires: Date(timeIntervalSince1970: expires),
                filesChangedAt: changed.map(Date.init(timeIntervalSince1970:)), sameOptions: same, now: now)
        }
        XCTAssertEqual(state(signedAt: nil, same: false), .unsigned)
        XCTAssertEqual(state(), .current)
        XCTAssertEqual(state(changed: 50), .current)
        XCTAssertEqual(state(changed: 150), .changed)
        XCTAssertEqual(state(same: false), .changed)
        XCTAssertEqual(state(expires: 150), .expired)
    }

    func testErrorDetailShowsOnlyTheCause() {
        let report = """

         ● Failed to log in to Apple ID
          ├ vendor/isideload/src/auth/apple_account.rs:206
         │
         ● HTTP status server error (503 Service Temporarily Unavailable) for url (https://gsa.apple.com/x)
          ╰ vendor/isideload/src/auth/grandslam.rs:179
        """
        XCTAssertEqual(ErrorDetail.brief(report), "HTTP status server error (503 Service Temporarily Unavailable)")
        XCTAssertEqual(ErrorDetail.brief("timeout"), "timeout")
        XCTAssertEqual(ErrorDetail.brief(""), "")
    }

    func testTransferNeedsTheCode() {
        func headers(_ login: String, origin: String? = nil) -> [String: String] {
            var headers = ["host": "192.168.1.2:8080", "authorization": "Basic " + Data(login.utf8).base64EncodedString()]
            headers["origin"] = origin
            return headers
        }
        XCTAssertTrue(TransferAccess.isAllowed(headers: headers("me:secret"), code: "secret"))
        XCTAssertTrue(TransferAccess.isAllowed(headers: headers(":secret", origin: "http://192.168.1.2:8080"), code: "secret"))
        XCTAssertFalse(TransferAccess.isAllowed(headers: headers("me:wrong"), code: "secret"))
        XCTAssertFalse(TransferAccess.isAllowed(headers: headers("me:secret", origin: "https://evil.example"), code: "secret"))
        XCTAssertFalse(TransferAccess.isAllowed(headers: [:], code: "secret"))
        XCTAssertEqual(TransferAccess.newCode().count, 8)
        XCTAssertNotEqual(TransferAccess.newCode(), TransferAccess.newCode())
    }

    func testKeyIDComesFromTheFileName() {
        XCTAssertEqual(APIKeyFile.keyID(fileName: "AuthKey_ABC1234567.p8"), "ABC1234567")
        XCTAssertEqual(APIKeyFile.keyID(fileName: "AuthKey_ABC1234567 2.p8"), "ABC1234567")
        XCTAssertNil(APIKeyFile.keyID(fileName: "key.p8"))
    }
}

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

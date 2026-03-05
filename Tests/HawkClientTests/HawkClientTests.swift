import XCTest
@testable import HawkClient

final class HawkClientTests: XCTestCase {
    func testInitialization() throws {
        let token = "test-token"
        let host = "wss://test.example.com"
        
        let client = HawkClient(token: token, host: host)
        
        XCTAssertNotNil(client)
    }
}

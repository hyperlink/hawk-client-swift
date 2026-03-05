import XCTest
@testable import HawkClient

final class ErrorReportingTests: XCTestCase {
    
    func testCategorizeAuthenticationError() throws {
        let error = HawkClient.HawkError.unableToCreateChannel(message: "Unauthorized", statusCode: 401)
        
        let enriched = ErrorReportingHandler.categorize(error: error, networkStatus: .wifi)
        
        XCTAssertEqual(enriched.category, .authentication)
        XCTAssertFalse(enriched.isRetryable)
        XCTAssertEqual(enriched.recoverySuggestion, "Renew authentication token")
    }
    
    func testCategorizeServerUnavailableError() throws {
        let error = HawkClient.HawkError.unableToCreateChannel(message: "Service unavailable", statusCode: 503)
        
        let enriched = ErrorReportingHandler.categorize(error: error, networkStatus: .wifi)
        
        XCTAssertEqual(enriched.category, .server)
        XCTAssertTrue(enriched.isRetryable)
        XCTAssertEqual(enriched.recoverySuggestion, "Server temporarily unavailable, will retry with backoff")
    }
    
    func testCategorizeNetworkUnavailableError() throws {
        let error = HawkClient.HawkError.networkUnavailable
        
        let enriched = ErrorReportingHandler.categorize(error: error, networkStatus: .unavailable)
        
        XCTAssertEqual(enriched.category, .network)
        XCTAssertTrue(enriched.isRetryable)
        XCTAssertEqual(enriched.recoverySuggestion, "Waiting for network connectivity")
    }
    
    func testCategorizeInvalidTokenError() throws {
        let error = HawkClient.HawkError.invalidToken
        
        let enriched = ErrorReportingHandler.categorize(error: error, networkStatus: .wifi)
        
        XCTAssertEqual(enriched.category, .authentication)
        XCTAssertFalse(enriched.isRetryable)
        XCTAssertEqual(enriched.recoverySuggestion, "Verify authentication token is valid and not expired")
    }
    
    func testCategorizeExpiredChannelError() throws {
        let error = HawkClient.HawkError.expiredChannel
        
        let enriched = ErrorReportingHandler.categorize(error: error, networkStatus: .wifi)
        
        XCTAssertEqual(enriched.category, .client)
        XCTAssertTrue(enriched.isRetryable)
        XCTAssertEqual(enriched.recoverySuggestion, "Channel will be automatically renewed")
    }
    
    func testCategorizeInvalidConfigurationError() throws {
        let error = HawkClient.HawkError.invalidConfiguration("Invalid timeout")
        
        let enriched = ErrorReportingHandler.categorize(error: error, networkStatus: .wifi)
        
        XCTAssertEqual(enriched.category, .client)
        XCTAssertFalse(enriched.isRetryable)
        XCTAssertEqual(enriched.recoverySuggestion, "Fix configuration parameters")
    }
    
    func testCategorizeConnectionTimeoutError() throws {
        let error = HawkClient.HawkError.connectionTimeout
        
        let enriched = ErrorReportingHandler.categorize(error: error, networkStatus: .cellular)
        
        XCTAssertEqual(enriched.category, .network)
        XCTAssertTrue(enriched.isRetryable)
        XCTAssertEqual(enriched.recoverySuggestion, "Connection timed out, will retry with backoff")
    }
    
    func testCategorizeSubscriptionError401() throws {
        let error = HawkClient.HawkError.unableToSubscribeToTopics(message: "Unauthorized", statusCode: 401)
        
        let enriched = ErrorReportingHandler.categorize(error: error, networkStatus: .wifi)
        
        XCTAssertEqual(enriched.category, .authentication)
        XCTAssertFalse(enriched.isRetryable)
    }
    
    func testEnrichedErrorContainsTimestamp() throws {
        let error = HawkClient.HawkError.clientError(message: "Test error")
        
        let enriched = ErrorReportingHandler.categorize(error: error, networkStatus: .wifi)
        
        XCTAssertNotNil(enriched.timestamp)
        // Timestamp should be recent (within last second)
        XCTAssertLessThan(Date().timeIntervalSince(enriched.timestamp), 1.0)
    }
    
    func testEnrichedErrorIncludesNetworkContext() throws {
        let error = HawkClient.HawkError.clientError(message: "Test error")
        
        let enriched = ErrorReportingHandler.categorize(error: error, networkStatus: .cellular)
        
        let networkStatus = enriched.context["networkStatus"] as? String
        XCTAssertNotNil(networkStatus)
        XCTAssertTrue(networkStatus?.contains("cellular") ?? false)
    }
    
    func testEnrichedErrorIncludesStatusCode() throws {
        let error = HawkClient.HawkError.unableToCreateChannel(message: "Server error", statusCode: 500)
        
        let enriched = ErrorReportingHandler.categorize(error: error, networkStatus: .wifi)
        
        let statusCode = enriched.context["statusCode"] as? Int
        XCTAssertEqual(statusCode, 500)
    }
}

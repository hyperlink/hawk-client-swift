import Foundation

/// Handler for categorizing and enriching error information with context and recovery suggestions
struct ErrorReportingHandler {
    /// Categories of errors that can occur in HawkClient
    enum ErrorCategory: String {
        case network
        case authentication
        case server
        case client
        case unknown
    }
    
    /// Enriched error information with categorization and recovery context
    struct EnrichedError {
        let category: ErrorCategory
        let originalError: Error
        let message: String
        let timestamp: Date
        let isRetryable: Bool
        let recoverySuggestion: String
        let context: [String: Any]
    }
    
    /// Categorizes an error and enriches it with context, retry eligibility, and recovery suggestions
    /// - Parameters:
    ///   - error: The original error to categorize
    ///   - networkStatus: Current network connectivity status
    /// - Returns: An enriched error with categorization and recovery information
    static func categorize(error: Error, networkStatus: ReachabilityMonitor.NetworkStatus) -> EnrichedError {
        let category: ErrorCategory
        let isRetryable: Bool
        let recoverySuggestion: String
        var context: [String: Any] = ["networkStatus": String(describing: networkStatus)]
        
        if let hawkError = error as? HawkClient.HawkError {
            switch hawkError {
            case .invalidToken:
                category = .authentication
                isRetryable = false
                recoverySuggestion = "Verify authentication token is valid and not expired"
                
            case .unableToCreateChannel(_, let statusCode):
                context["statusCode"] = statusCode ?? "unknown"
                if statusCode == 401 {
                    category = .authentication
                    isRetryable = false
                    recoverySuggestion = "Renew authentication token"
                } else if statusCode == 503 {
                    category = .server
                    isRetryable = true
                    recoverySuggestion = "Server temporarily unavailable, will retry with backoff"
                } else {
                    category = .server
                    isRetryable = true
                    recoverySuggestion = "Check server status and retry"
                }
                
            case .expiredChannel:
                category = .client
                isRetryable = true
                recoverySuggestion = "Channel will be automatically renewed"
                
            case .unableToSubscribeToTopics(_, let statusCode):
                context["statusCode"] = statusCode ?? "unknown"
                if statusCode == 401 {
                    category = .authentication
                    isRetryable = false
                    recoverySuggestion = "Renew authentication token"
                } else {
                    category = .client
                    isRetryable = true
                    recoverySuggestion = "Retry subscription"
                }
                
            case .missingChannel:
                category = .client
                isRetryable = true
                recoverySuggestion = "Create channel before subscribing"
                
            case .invalidMessage:
                category = .client
                isRetryable = false
                recoverySuggestion = "Check message format"
                
            case .topicError:
                category = .client
                isRetryable = true
                recoverySuggestion = "Verify topic name and retry"
                
            case .clientError:
                category = .client
                isRetryable = true
                recoverySuggestion = "Retry connection"
                
            case .invalidConfiguration:
                category = .client
                isRetryable = false
                recoverySuggestion = "Fix configuration parameters"
                
            case .networkUnavailable:
                category = .network
                isRetryable = true
                recoverySuggestion = "Waiting for network connectivity"
                
            case .connectionTimeout:
                category = .network
                isRetryable = true
                recoverySuggestion = "Connection timed out, will retry with backoff"
                
            case .suspendedState:
                category = .client
                isRetryable = false
                recoverySuggestion = "Cannot connect while in suspended state"
                
            case .userDisconnected:
                category = .client
                isRetryable = false
                recoverySuggestion = "Call connect() to reconnect"
            }
        } else if networkStatus == .unavailable {
            category = .network
            isRetryable = true
            recoverySuggestion = "Waiting for network connectivity"
        } else {
            category = .unknown
            isRetryable = true
            recoverySuggestion = "Check logs for details"
        }
        
        return EnrichedError(
            category: category,
            originalError: error,
            message: error.localizedDescription,
            timestamp: Date(),
            isRetryable: isRetryable,
            recoverySuggestion: recoverySuggestion,
            context: context
        )
    }
}

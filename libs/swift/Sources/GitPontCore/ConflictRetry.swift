/// Retries a change when its branch moved after it was prepared. The operation must
/// reread/rebuild from the current head on each attempt; blind force updates are unsafe.
public enum GitConflictRetry {
    /// Run at most `maximumAttempts` times, retrying only provider conflicts.
    public static func run<Value: Sendable>(
        maximumAttempts: Int = 3,
        exhaustedMessage: String,
        operation: @Sendable (_ attempt: Int) async throws -> Value
    ) async throws -> Value {
        guard maximumAttempts > 0 else {
            throw GitPontError.providerUnavailable(exhaustedMessage)
        }

        for attempt in 0..<maximumAttempts {
            do {
                return try await operation(attempt)
            } catch let error as GitPontError {
                guard case .conflict = error else { throw error }
                if attempt == maximumAttempts - 1 {
                    throw GitPontError.providerUnavailable(exhaustedMessage)
                }
            }
        }
        throw GitPontError.providerUnavailable(exhaustedMessage)
    }
}

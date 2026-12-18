import Foundation

/// Usage reported by a single OCR, comparison, translation or repair response.
/// OCR pages are counted separately from text tokens.
public struct ReaderPDFUsage: Sendable, Equatable {
    public let service: String
    public let input, cached, output, ocrPages: Int

    init(service: String, input: Int = 0, cached: Int = 0, output: Int = 0, ocrPages: Int = 0) {
        self.service = service
        self.input = max(0, input)
        self.cached = max(0, min(cached, input))
        self.output = max(0, output)
        self.ocrPages = max(0, ocrPages)
    }

    /// A separate consumer lets the synchronous native pipeline record each
    /// completed response before the job (including a cancelled job) returns.
    static func recording<T: Sendable>(
        to sink: (@Sendable (Self) async throws -> Void)?,
        operation: (@escaping @Sendable (Self) -> Void) async throws -> T
    ) async throws -> T {
        guard let sink else { return try await operation { _ in } }
        let (events, writer) = AsyncStream.makeStream(of: Self.self)
        let billing = Task {
            var failure: Error?
            for await event in events {
                do { try await sink(event) } catch { failure = error }
            }
            if let failure { throw failure }
        }
        let value: T
        do { value = try await operation { _ = writer.yield($0) } }
        catch {
            writer.finish()
            _ = await billing.result
            throw error
        }
        writer.finish()
        try await billing.value
        return value
    }
}

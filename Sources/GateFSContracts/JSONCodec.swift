import Foundation

/// The shared JSON configuration for CLI output and persisted records.
public enum JSONCodec {
    /// ISO-8601 dates without fractional seconds (`2026-12-28T10:00:30Z`), sorted keys, no pretty printing.
    public static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    /// ISO-8601 dates, matching `encoder`.
    public static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

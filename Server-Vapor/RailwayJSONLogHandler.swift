import Foundation
import Logging

struct RailwayJSONLogHandler: LogHandler {
    private static let outputLock = NSLock()

    private let label: String
    var logLevel: Logger.Level = .info
    var metadata: Logger.Metadata = [:]

    init(label: String) {
        self.label = label
    }

    subscript(metadataKey metadataKey: String) -> Logger.Metadata.Value? {
        get { metadata[metadataKey] }
        set { metadata[metadataKey] = newValue }
    }

    func log(
        level: Logger.Level,
        message: Logger.Message,
        metadata: Logger.Metadata?,
        source: String,
        file: String,
        function: String,
        line: UInt
    ) {
        var entry: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "level": Self.railwayLevel(for: level),
            "message": message.description,
            "logger": label,
            "source": source
        ]

        var additionalMetadata: [String: Any] = [:]
        for (key, value) in self.metadata.merging(metadata ?? [:], uniquingKeysWith: { _, latest in latest }) {
            let jsonValue = Self.jsonValue(for: value)
            if entry[key] == nil {
                entry[key] = jsonValue
            } else {
                additionalMetadata[key] = jsonValue
            }
        }
        if !additionalMetadata.isEmpty {
            entry["metadata"] = additionalMetadata
        }

        guard let json = try? JSONSerialization.data(
            withJSONObject: entry,
            options: [.fragmentsAllowed, .sortedKeys]
        ) else {
            return
        }

        var lineData = json
        lineData.append(0x0A)
        Self.outputLock.lock()
        FileHandle.standardOutput.write(lineData)
        Self.outputLock.unlock()
    }

    private static func railwayLevel(for level: Logger.Level) -> String {
        switch level {
        case .trace, .debug:
            "debug"
        case .info, .notice:
            "info"
        case .warning:
            "warn"
        case .error, .critical:
            "error"
        }
    }

    private static func jsonValue(for value: Logger.Metadata.Value) -> Any {
        switch value {
        case .string(let value):
            value
        case .stringConvertible(let value):
            value.description
        case .dictionary(let values):
            values.mapValues(jsonValue(for:))
        case .array(let values):
            values.map(jsonValue(for:))
        }
    }
}

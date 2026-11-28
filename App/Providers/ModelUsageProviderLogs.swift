import Foundation

/// Streams the object elements of one JSON array without holding the document:
/// the top-level array when `key` is nil, otherwise the array stored under `key` in
/// the top-level object. Checkpoints and chat documents can exceed 100 MB, and one
/// chat message can embed a 20 MB attachment, so a string longer than
/// `maximumStringBytes` reaches the decoder empty; usage fields are never that long.
nonisolated enum JSONArrayObjectStream {
    static let maximumElementBytes = 16 * 1024 * 1024
    static let maximumStringBytes = 64 * 1024

    /// Returns the number of elements that could not be decoded or were too large.
    static func read(url: URL, key: String?, _ handleObject: ([String: Any]) throws -> Void) throws -> Int {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let wanted = key.map { Array($0.utf8) }
        var depth = 0, inString = false, escaped = false
        var elementDepth: Int?          // depth inside the target array
        var element = Data(), capturing = false, oversized = false, malformed = 0
        var stringStart = 0, eliding = false   // content offset of the element's open string
        var keyBytes: [UInt8] = [], collectingKey = false, lastString: [UInt8]?, pendingKey: [UInt8]?
        while let chunk = try ModelUsageLogParser.nextChunk(handle), !chunk.isEmpty {
            try Task.checkCancellation()
            try chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                guard let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                var runStart = capturing && !eliding ? 0 : -1
                for index in 0..<bytes.count {
                    let byte = bytes[index]
                    if inString {
                        if escaped { escaped = false }
                        else if byte == 0x5C { escaped = true }
                        else if byte == 0x22 {
                            inString = false
                            if collectingKey { lastString = keyBytes; collectingKey = false }
                            if eliding { eliding = false; runStart = index }
                            continue
                        }
                        if collectingKey { keyBytes.append(byte) }
                        if capturing, !eliding, !oversized, element.count + index - runStart - stringStart > maximumStringBytes {
                            element.append(base + runStart, count: index - runStart)
                            element.count = stringStart
                            eliding = true; runStart = -1
                        }
                        continue
                    }
                    switch byte {
                    case 0x22:
                        inString = true
                        if capturing { stringStart = element.count + index - runStart + 1 }
                        if !capturing, depth == 1, wanted != nil { collectingKey = true; keyBytes.removeAll(keepingCapacity: true) }
                    case 0x3A where depth == 1 && !capturing:
                        pendingKey = lastString
                    case 0x2C where depth == 1 && !capturing:
                        pendingKey = nil; lastString = nil
                    case 0x5B, 0x7B:
                        if byte == 0x5B, elementDepth == nil,
                           (wanted == nil && depth == 0) || (wanted != nil && depth == 1 && pendingKey == wanted) {
                            elementDepth = depth + 1
                        } else if byte == 0x7B, let target = elementDepth, depth == target, !capturing {
                            capturing = true; oversized = false; element.removeAll(keepingCapacity: true); runStart = index
                        }
                        depth += 1
                    case 0x5D, 0x7D:
                        depth -= 1
                        if capturing, let target = elementDepth, depth == target, byte == 0x7D {
                            if !oversized { element.append(base + runStart, count: index - runStart + 1) }
                            capturing = false; runStart = -1
                            if oversized { malformed += 1; continue }
                            try autoreleasepool {
                                guard let object = try? JSONSerialization.jsonObject(with: element) as? [String: Any] else { malformed += 1; return }
                                try handleObject(object)
                            }
                        } else if byte == 0x5D, let target = elementDepth, depth == target - 1 {
                            elementDepth = nil
                        }
                    default: break
                    }
                }
                if capturing, runStart >= 0, !oversized {
                    element.append(base + runStart, count: bytes.count - runStart)
                    if element.count > maximumElementBytes { oversized = true; element.removeAll(keepingCapacity: false) }
                }
            }
        }
        return malformed + (capturing ? 1 : 0)
    }
}

/// Internet timestamps with or without fractional seconds (any precision).
nonisolated struct ModelUsageTimestamps {
    private let fractional: ISO8601DateFormatter = {
        let value = ISO8601DateFormatter(); value.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return value
    }()
    private let plain = ISO8601DateFormatter()

    func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        return fractional.date(from: text) ?? plain.date(from: text)
    }
}






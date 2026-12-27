import Foundation

/// How a text file's bytes are read, the same for the editor, Find in Project and
/// replacing in files that aren't open: a match is found, and changed, in the text
/// the editor would show.
nonisolated enum TextFile {
    private static let utf8ByteOrderMark = Data([0xEF, 0xBB, 0xBF])

    static func looksBinary(_ data: Data) -> Bool {
        data.prefix(8192).contains(0)
    }

    /// Decoding leaves the mark out of the text, so it's to be put back on writing.
    static func hasByteOrderMark(_ data: Data) -> Bool {
        data.starts(with: utf8ByteOrderMark)
    }

    static func decode(_ data: Data) -> (String, String.Encoding)? {
        if let text = String(data: data, encoding: .utf8) {
            return (text, .utf8)
        }
        var converted: NSString?
        var usedLossy: ObjCBool = false
        let raw = NSString.stringEncoding(
            for: data,
            encodingOptions: [.allowLossyKey: false],
            convertedString: &converted,
            usedLossyConversion: &usedLossy
        )
        guard raw != 0, let converted else { return nil }
        return (converted as String, String.Encoding(rawValue: raw))
    }

    /// `text` as the bytes of a file that held `original`: in the same encoding, and
    /// with the byte order mark if it had one. `nil` when the encoding has no way to
    /// write the text.
    static func encode(
        _ text: String,
        as encoding: String.Encoding,
        like original: Data
    ) -> Data? {
        encode(
            text,
            as: encoding,
            withByteOrderMark: hasByteOrderMark(original)
        )
    }

    /// The mark is UTF-8's; text in another encoding goes without it.
    static func encode(
        _ text: String,
        as encoding: String.Encoding,
        withByteOrderMark hasMark: Bool
    ) -> Data? {
        guard let data = text.data(using: encoding) else { return nil }
        return encoding == .utf8 && hasMark ? utf8ByteOrderMark + data : data
    }
}

import Foundation

/// Recognizes only top-level, single-line prose scalars. Other YAML stays opaque.
/// Never evaluate tags, aliases, nested values or multiline scalar syntax.
enum MarkdownMetadata {
    static func blocks(_ text: String, range: TextRange, prefix: MarkdownInline.Prefix) -> [MarkdownPlan.Block] {
        // Accept only independently complete mapping lines. YAML collections,
        // tags and multiline values can contain apparent top-level keys.
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." || trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard trimmed.range(of: #"^[A-Za-z_][A-Za-z0-9_-]*:"#, options: .regularExpression) != nil,
                  let colon = line.firstIndex(of: ":") else {
                return [.init(kind: .literal, range: range, literal: text)]
            }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let first = value.first, "!&*|>".contains(first) {
                return [.init(kind: .literal, range: range, literal: text)]
            }
            if quote(in: value, prefix: prefix) != nil {
                if scalar(value, prefix: prefix) == nil { return [.init(kind: .literal, range: range, literal: text)] }
            } else if value.contains("{") || value.contains("[") {
                return [.init(kind: .literal, range: range, literal: text)]
            }
        }
        let ns = text as NSString
        let pattern = #"(?m)^(title|description):[ \t]*([^\r\n]+)"#
        let regex = try! NSRegularExpression(pattern: pattern)
        var blocks: [MarkdownPlan.Block] = []
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let valueRange = match.range(at: 2)
            let lineEnd = NSMaxRange(match.range)
            let tail = ns.substring(from: lineEnd)
            // An indented continuation makes this a multiline value, not a scalar we own.
            let following = tail.split(whereSeparator: \.isNewline).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
            if let following, following.first?.isWhitespace == true { continue }
            guard let (value, length) = scalar(ns.substring(with: valueRange), prefix: prefix), !value.contains(where: \.isNewline),
                  let inline = try? MarkdownInline(value, references: .empty, prefix: prefix), inline.hasProse else { continue }
            var local = TextRange(location: valueRange.location, length: length)
            var leadingSyntax = ""
            if prefix == .scalar {
                guard let expanded = text.rangeIncludingLeadingMarkdownSyntax(local) else { continue }
                local = expanded.range
                leadingSyntax = expanded.syntax
            }
            guard local.location >= cursor, let edit = local.offset(by: range.location) else { continue }
            if local.location > cursor {
                let gap = TextRange(location: range.location + cursor, length: local.location - cursor)
                blocks.append(.init(kind: .literal, range: gap, literal: ns.substring(with: NSRange(location: cursor, length: gap.length))))
            }
            blocks.append(.init(kind: .literal, range: edit, edit: edit, payload: value, leadingSyntax: leadingSyntax,
                                metadataKey: ns.substring(with: match.range(at: 1))))
            cursor = local.location + local.length
        }
        if cursor < ns.length {
            blocks.append(.init(kind: .literal, range: .init(location: range.location + cursor, length: ns.length - cursor),
                                literal: ns.substring(from: cursor)))
        }
        return blocks
    }

    private static func quote(in raw: String, prefix: MarkdownInline.Prefix) -> Character? {
        let first = prefix == .scalar ? raw.unicodeScalars.first.map(Character.init) : raw.first
        return first == "\"" || first == "'" ? first : nil
    }

    private static func scalar(_ raw: String, prefix: MarkdownInline.Prefix) -> (String, Int)? {
        if let quote = quote(in: raw, prefix: prefix) {
            func after(_ index: String.Index) -> String.Index {
                prefix == .scalar ? raw.unicodeScalars.index(after: index) : raw.index(after: index)
            }
            func token(at index: String.Index) -> Character {
                prefix == .scalar ? Character(raw.unicodeScalars[index]) : raw[index]
            }
            var cursor = after(raw.startIndex)
            while cursor < raw.endIndex {
                if quote == "\"", token(at: cursor) == "\\" {
                    cursor = after(cursor)
                    guard cursor < raw.endIndex else { return nil }
                } else if token(at: cursor) == quote {
                    let end = after(cursor)
                    if quote == "'", end < raw.endIndex, token(at: end) == "'" {
                        cursor = after(end)
                        continue
                    }
                    let suffix = raw[end...].trimmingCharacters(in: .whitespaces)
                    guard suffix.isEmpty || (raw[end...].first?.isWhitespace == true && suffix.hasPrefix("#")) else { return nil }
                    let spelling = String(raw[..<end])
                    let value: String?
                    if quote == "'" {
                        let content = prefix == .scalar ? String(spelling.unicodeScalars.dropFirst().dropLast())
                            : String(spelling.dropFirst().dropLast())
                        value = content.replacingOccurrences(of: "''", with: "'")
                    } else {
                        value = try? JSONDecoder().decode(String.self, from: Data(spelling.utf8))
                    }
                    return value.map { ($0, spelling.utf16.count) }
                }
                cursor = after(cursor)
            }
            return nil
        }
        guard let first = raw.first, !"!&*{}[]>|%@`#".contains(first) else { return nil }
        let end = raw.range(of: #"[ \t]+#"#, options: .regularExpression)?.lowerBound ?? raw.endIndex
        let value = raw[..<end].trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, Double(value) == nil,
              !["true", "false", "null", "~", "yes", "no", "on", "off"].contains(value.lowercased()),
              value.range(of: #":[ \t]"#, options: .regularExpression) == nil else { return nil }
        return (value, value.utf16.count)
    }

    static func quoted(_ value: String) -> String {
        // JSON strings are also YAML double-quoted scalars, including escaped newlines.
        String(decoding: try! JSONEncoder().encode(value), as: UTF8.self)
    }
}

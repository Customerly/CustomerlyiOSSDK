import Foundation

/// Builds the plain-text preview shown in new-message notifications.
enum MessagePreview {
    private static let maxPreviewLength = 100
    private static let maxInputLength = 1_000_000
    // Enough for the preview, so that a long message isn't read to the end.
    private static let maxTextScalars = 5_000

    private static let blockTags: Set<String> = [
        "address", "article", "aside", "blockquote", "br", "caption", "center", "dd", "div", "dl", "dt",
        "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "img",
        "li", "main", "nav", "ol", "p", "pre", "section", "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul"
    ]
    private static let hiddenTags: Set<String> = ["script", "style", "template", "title"]

    // HTML reads the numeric entities 128...159 as Windows-1252. The unassigned ones are kept as spaces.
    private static let windows1252 = Array("€ ‚ƒ„…†‡ˆ‰Š‹Œ Ž  ‘’“”•–—˜™š›œ žŸ".unicodeScalars)

    // Named entities for U+00A0...U+00FF, in code point order.
    private static let latin1Entities = """
        nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr \
        deg plusmn sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest \
        Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml \
        ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig \
        agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml \
        eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml
        """

    private static let namedEntities: [String: String] = {
        var entities = [
            "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
            "hellip": "…", "ndash": "–", "mdash": "—", "bull": "•", "euro": "€", "trade": "™",
            "lsquo": "‘", "rsquo": "’", "sbquo": "‚", "ldquo": "“", "rdquo": "”", "bdquo": "„",
            "larr": "←", "rarr": "→", "OElig": "Œ", "oelig": "œ",
            "ensp": "\u{2002}", "emsp": "\u{2003}", "thinsp": "\u{2009}", "zwnj": "\u{200C}", "zwj": "\u{200D}"
        ]
        for (offset, name) in latin1Entities.split(separator: " ").enumerated() {
            entities[String(name)] = UnicodeScalar(0xA0 + offset).map { String(Character($0)) }
        }
        return entities
    }()

    private struct Tag {
        let name: String
        let isClosing: Bool
        var isSelfClosing = false
        let end: Int
    }

    static func text(from html: String?) -> String {
        guard let html = html, !html.isEmpty else {
            return "📎 Attachment"
        }

        let text = plainText(from: html)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")

        if text.unicodeScalars.allSatisfy({ $0.properties.isWhitespace || $0.properties.isDefaultIgnorableCodePoint }) {
            return "🖼 Image"
        }

        return text.count > maxPreviewLength ? "\(text.prefix(maxPreviewLength))..." : text
    }

    private static func plainText(from html: String) -> String {
        let input = Array(html.unicodeScalars.prefix(maxInputLength))
        var output = String.UnicodeScalarView()
        var textScalars = 0
        var index = 0

        while index < input.count, textScalars < maxTextScalars {
            if input[index] == "<", let tag = readTag(in: input, at: index) {
                index = tag.end
                if hiddenTags.contains(tag.name), !tag.isClosing, !tag.isSelfClosing {
                    index = endOfHiddenContent(of: tag.name, in: input, from: index)
                } else if blockTags.contains(tag.name) {
                    output.append(" ")
                }
                continue
            }
            if !input[index].properties.isWhitespace { textScalars += 1 }
            if input[index] == "&", let entity = readEntity(in: input, at: index) {
                output.append(contentsOf: entity.text.unicodeScalars)
                index = entity.end
            } else {
                output.append(input[index])
                index += 1
            }
        }

        return String(output)
    }

    /// The content of a hidden element is not markup: only its own closing tag ends it.
    private static func endOfHiddenContent(of name: String, in input: [UnicodeScalar], from start: Int) -> Int {
        let closing = Array("</\(name)".unicodeScalars)
        var index = start
        while index < input.count {
            let nameEnd = index + closing.count
            if input[index] == "<",
               nameEnd >= input.count || endsTagName(input[nameEnd]),
               input[index...].starts(with: closing, by: { $0.properties.lowercaseMapping == String($1) }),
               let tag = readTag(in: input, at: index) {
                return tag.end
            }
            index += 1
        }
        return index
    }

    /// Reads the tag or comment starting at `start`, or returns nil when that `<` is plain text.
    /// A tag that is never closed extends to the end of the input.
    private static func readTag(in input: [UnicodeScalar], at start: Int) -> Tag? {
        var index = start + 1
        guard index < input.count else { return nil }

        if input[index] == "!" || input[index] == "?" {
            let isComment = input[index...].starts(with: "!--".unicodeScalars)
            while index < input.count {
                if input[index] == ">", !isComment || (input[index - 1] == "-" && input[index - 2] == "-") {
                    return Tag(name: "", isClosing: false, end: index + 1)
                }
                index += 1
            }
            return Tag(name: "", isClosing: false, end: index)
        }

        let isClosing = input[index] == "/"
        if isClosing { index += 1 }
        guard index < input.count, isASCIILetter(input[index]) else { return nil }

        var name = String.UnicodeScalarView()
        while index < input.count, !endsTagName(input[index]) {
            name.append(input[index])
            index += 1
        }

        // As in HTML, a quote opens a value only right after the "=".
        var quote: UnicodeScalar?
        var previous: UnicodeScalar?
        while index < input.count {
            let scalar = input[index]
            index += 1
            if let open = quote {
                if scalar == open { quote = nil }
            } else if previous == "=", scalar == "\"" || scalar == "'" {
                quote = scalar
            } else if scalar == ">" {
                break
            }
            if !scalar.properties.isWhitespace { previous = scalar }
        }
        return Tag(name: String(name).lowercased(), isClosing: isClosing, isSelfClosing: previous == "/", end: index)
    }

    private static func endsTagName(_ scalar: UnicodeScalar) -> Bool {
        scalar == "/" || scalar == ">" || scalar.properties.isWhitespace
    }

    private static func isASCIILetter(_ scalar: UnicodeScalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    private static func readEntity(in input: [UnicodeScalar], at start: Int) -> (text: String, end: Int)? {
        let maxEntityLength = 16
        let body = input[(start + 1)...].prefix(maxEntityLength)
        guard let semicolon = body.firstIndex(of: ";") else { return nil }

        var name = String.UnicodeScalarView()
        name.append(contentsOf: input[(start + 1)..<semicolon])
        let entity = String(name)

        if let text = namedEntities[entity] {
            return (text, semicolon + 1)
        }

        guard entity.hasPrefix("#") else { return nil }
        let digits = entity.dropFirst()
        let codePoint = digits.lowercased().hasPrefix("x") ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
        guard let scalar = codePoint.flatMap(character(for:)) else { return nil }
        return (String(Character(scalar)), semicolon + 1)
    }

    private static func character(for codePoint: UInt32) -> UnicodeScalar? {
        switch codePoint {
        case 0: return "\u{FFFD}"
        case 0x80...0x9F: return windows1252[Int(codePoint - 0x80)]
        default: return UnicodeScalar(codePoint)
        }
    }
}

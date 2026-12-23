import Foundation

/// Builds the plain-text preview shown in new-message notifications.
enum MessagePreview {
    private static let maxPreviewLength = 100
    private static let maxInputLength = 20_000

    private static let blockTags: Set<String> = [
        "address", "article", "blockquote", "br", "dd", "div", "dl", "dt", "figcaption", "figure", "footer",
        "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "li", "ol", "p", "pre", "section", "table",
        "td", "th", "tr", "ul"
    ]
    private static let hiddenTags: Set<String> = ["head", "script", "style", "template", "title"]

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
            "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”"
        ]
        for (offset, name) in latin1Entities.split(separator: " ").enumerated() {
            entities[String(name)] = UnicodeScalar(0xA0 + offset).map { String(Character($0)) }
        }
        return entities
    }()

    private struct Tag {
        let name: String
        let isClosing: Bool
        let end: Int
    }

    static func text(from html: String?) -> String {
        guard let html = html, !html.isEmpty else {
            return "📎 Attachment"
        }

        let text = plainText(from: html)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")

        if text.isEmpty {
            return "🖼 Image"
        }

        return text.count > maxPreviewLength ? "\(text.prefix(maxPreviewLength))..." : text
    }

    private static func plainText(from html: String) -> String {
        let input = Array(html.unicodeScalars.prefix(maxInputLength))
        var output = String.UnicodeScalarView()
        var hiddenTag: String?
        var index = 0

        while index < input.count {
            if input[index] == "<", let tag = readTag(in: input, at: index) {
                index = tag.end
                if let hidden = hiddenTag {
                    if tag.isClosing, tag.name == hidden { hiddenTag = nil }
                } else if !tag.isClosing, hiddenTags.contains(tag.name) {
                    hiddenTag = tag.name
                } else if blockTags.contains(tag.name) {
                    output.append(" ")
                }
            } else if hiddenTag != nil {
                index += 1
            } else if input[index] == "&", let entity = readEntity(in: input, at: index) {
                output.append(contentsOf: entity.text.unicodeScalars)
                index = entity.end
            } else {
                output.append(input[index])
                index += 1
            }
        }

        return String(output)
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
        guard index < input.count, input[index].properties.isAlphabetic else { return nil }

        var name = String.UnicodeScalarView()
        while index < input.count, input[index].properties.isAlphabetic || ("0"..."9").contains(input[index]) {
            name.append(input[index])
            index += 1
        }

        var quote: UnicodeScalar?
        while index < input.count {
            let scalar = input[index]
            index += 1
            if let open = quote {
                if scalar == open { quote = nil }
            } else if scalar == "\"" || scalar == "'" {
                quote = scalar
            } else if scalar == ">" {
                break
            }
        }
        return Tag(name: String(name).lowercased(), isClosing: isClosing, end: index)
    }

    private static func readEntity(in input: [UnicodeScalar], at start: Int) -> (text: String, end: Int)? {
        let maxEntityLength = 10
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
        guard let scalar = codePoint.flatMap(UnicodeScalar.init) else { return nil }
        return (String(Character(scalar)), semicolon + 1)
    }
}

import XCTest
@testable import CustomerlySDK

final class MessagePreviewTests: XCTestCase {

    func testMissingOrEmptyContentIsAnAttachment() {
        XCTAssertEqual(MessagePreview.text(from: nil), "📎 Attachment")
        XCTAssertEqual(MessagePreview.text(from: ""), "📎 Attachment")
    }

    func testContentWithoutTextIsAnImage() {
        XCTAssertEqual(MessagePreview.text(from: "<p><img src=\"https://example.com/a.png\"></p>"), "🖼 Image")
        XCTAssertEqual(MessagePreview.text(from: "<p>&nbsp;</p>"), "🖼 Image")
    }

    func testPlainTextIsKept() {
        XCTAssertEqual(MessagePreview.text(from: "Hi there 👋🏽"), "Hi there 👋🏽")
    }

    func testBlocksAreSeparatedAndInlineTagsAreNot() {
        XCTAssertEqual(MessagePreview.text(from: "<p>He<b>ll</b>o</p><p>second<br/>third</p>"), "Hello second third")
        XCTAssertEqual(MessagePreview.text(from: "<ul>\n  <li>one</li>\n  <li>two</li>\n</ul>"), "one two")
    }

    func testEntitiesAreDecoded() {
        XCTAssertEqual(MessagePreview.text(from: "R&amp;D &lt;3 &#39;ok&#x27; perch&eacute; &agrave; &hellip;"), "R&D <3 'ok' perché à …")
        XCTAssertEqual(MessagePreview.text(from: "&Agrave;&yuml;&copy;"), "Àÿ©")
    }

    func testUnknownOrBrokenEntitiesStayAsText() {
        XCTAssertEqual(MessagePreview.text(from: "a &unknown; b & c &#xD800; d&"), "a &unknown; b & c &#xD800; d&")
    }

    func testDecodedMarkupIsNotStripped() {
        XCTAssertEqual(MessagePreview.text(from: "use &lt;b&gt; here"), "use <b> here")
    }

    func testLessThanSignThatIsNotATagStaysAsText() {
        XCTAssertEqual(MessagePreview.text(from: "1 < 2 and <3"), "1 < 2 and <3")
    }

    func testAttributesCommentsAndHiddenElementsAreDropped() {
        XCTAssertEqual(MessagePreview.text(from: "<a title=\"a > b\" href='x'>link</a>"), "link")
        XCTAssertEqual(MessagePreview.text(from: "a<!-- <b>no</b> > -->b"), "ab")
        XCTAssertEqual(MessagePreview.text(from: "<style>p{color:red}</style><p>text</p><script>if (a < b) {}</script>"), "text")
    }

    func testTextAfterALargeImageOrStylesheetIsKept() {
        let filler = String(repeating: "A", count: 100_000)
        XCTAssertEqual(MessagePreview.text(from: "<p><img src=\"data:image/png;base64,\(filler)\"></p><p>Here it is</p>"), "Here it is")
        XCTAssertEqual(MessagePreview.text(from: "<head><style>\(filler)</style></head><body>Invoice</body>"), "Invoice")
    }

    func testStrayQuotesDoNotHideTheText() {
        XCTAssertEqual(MessagePreview.text(from: "<a title=it's>Hello</a> world"), "Hello world")
        XCTAssertEqual(MessagePreview.text(from: "<a href=\"https://x.invalid/\"\">Click</a> here"), "Click here")
        XCTAssertEqual(MessagePreview.text(from: "<a title = \"a > b\">link</a>"), "link")
    }

    func testHiddenContentIsNotReadAsMarkup() {
        XCTAssertEqual(MessagePreview.text(from: "<script>for(i=0;i<n;i++){}</script><p>Hello</p>"), "Hello")
        XCTAssertEqual(MessagePreview.text(from: "<STYLE>a::after{content:\"<!--\"}</Style ><p>Hello</p>"), "Hello")
        XCTAssertEqual(MessagePreview.text(from: "<svg><style/></svg><p>Hello</p>"), "Hello")
        XCTAssertEqual(MessagePreview.text(from: "<html><head><meta charset=utf-8><title>T</title><body><p>Hi</p>"), "Hi")
    }

    func testTagNames() {
        XCTAssertEqual(MessagePreview.text(from: "<title-card>Hello</title-card> world"), "Hello world")
        XCTAssertEqual(MessagePreview.text(from: "<привет> мир"), "<привет> мир")
        XCTAssertEqual(MessagePreview.text(from: "<center>a</center>b<aside>c</aside>d<img src=x>e"), "a b c d e")
    }

    func testWindows1252AndNullEntities() {
        XCTAssertEqual(MessagePreview.text(from: "&#128; it&#146;s &#x93;ok&#148; &#159;&#142;"), "€ it’s “ok” ŸŽ")
        XCTAssertEqual(MessagePreview.text(from: "a&#0;b &#x0001F600; &rarr;"), "a\u{FFFD}b 😀 →")
    }

    func testInvisibleTextIsAnImage() {
        XCTAssertEqual(MessagePreview.text(from: "<p>&#8203;&zwnj;&nbsp;</p>"), "🖼 Image")
    }

    func testLongTextIsTruncated() {
        XCTAssertEqual(MessagePreview.text(from: String(repeating: "a", count: 100)), String(repeating: "a", count: 100))
        XCTAssertEqual(MessagePreview.text(from: String(repeating: "a", count: 101)), String(repeating: "a", count: 100) + "...")
    }

    func testVeryLongInputIsHandledQuickly() {
        let start = Date()
        XCTAssertEqual(MessagePreview.text(from: "<img src=\"" + String(repeating: "A", count: 5_000_000)), "🖼 Image")
        _ = MessagePreview.text(from: String(repeating: "<", count: 5_000_000))
        _ = MessagePreview.text(from: String(repeating: "&", count: 5_000_000))
        _ = MessagePreview.text(from: "<script>" + String(repeating: "</script", count: 500_000))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }
}

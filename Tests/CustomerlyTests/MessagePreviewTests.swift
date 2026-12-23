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

    func testLongTextIsTruncated() {
        XCTAssertEqual(MessagePreview.text(from: String(repeating: "a", count: 100)), String(repeating: "a", count: 100))
        XCTAssertEqual(MessagePreview.text(from: String(repeating: "a", count: 101)), String(repeating: "a", count: 100) + "...")
    }

    func testVeryLongInputIsHandledQuickly() {
        let start = Date()
        XCTAssertEqual(MessagePreview.text(from: "<img src=\"" + String(repeating: "A", count: 5_000_000)), "🖼 Image")
        _ = MessagePreview.text(from: String(repeating: "<", count: 5_000_000))
        _ = MessagePreview.text(from: String(repeating: "&", count: 5_000_000))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }
}

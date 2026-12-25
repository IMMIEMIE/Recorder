import XCTest
@testable import Shengjian

final class DuoSentencesTests: XCTestCase {
    func testOnlyModelSentenceMarksAndFinalsClosePhrases() {
        let single = DuoSentences.segment("先去车站。", finished: false)
        XCTAssertEqual(single.readyCount, 1)
        XCTAssertEqual(single.lines, ["先去车站。"])
        let multiple = DuoSentences.segment("Hello. how are you?\nI am", finished: false)
        XCTAssertEqual(multiple.lines, ["Hello.", "how are you?", "I am"])
        XCTAssertEqual(multiple.readyCount, 2)
        let reset = DuoSentences.segment("first part\nsecond part", finished: false)
        XCTAssertEqual(reset.lines, ["first part", "second part"])
        XCTAssertEqual(reset.readyCount, 1)
    }

    func testLongPhrasesAndWeakPunctuationStayIntactUntilModelConfirms() {
        for text in [
            "we study abroad right we are now in Saint Paul in America and in Australia in Canada in Malaysia so we are obliged to travel to Taiwan",
            "At the end of the road, wait for the bus; it stops at the station: platform four",
            "如果我们今天下午有时间的话，可以一起去公园走一走，然后去附近的餐厅吃饭再坐地铁回家",
            "私は学生ですが明日から東京の中心で友達と会う予定です"
        ] {
            let draft = DuoSentences.segment(text, finished: false)
            XCTAssertEqual(draft.lines, [text])
            XCTAssertEqual(draft.readyCount, 0)
            let final = DuoSentences.segment(text, finished: true)
            XCTAssertEqual(final.lines, [text])
            XCTAssertEqual(final.readyCount, 1)
        }
    }

    func testPunctuationAndCaseEditsPreserveMeaning() {
        XCTAssertTrue(DuoSentences.sameContent("Now,  go!", "now go."))
        XCTAssertTrue(DuoSentences.sameContent("我们到了。", "我们，到 了！"))
        XCTAssertEqual(DuoSentences.join("We are", "going there"), "We are going there")
        XCTAssertEqual(DuoSentences.join("地铁", "站在哪里"), "地铁站在哪里")
    }

    func testNumbersAndWordsKeepTheirMeaning() {
        let result = DuoSentences.segment("Dr. Lee in the U.S. paid 3.50 euros. Next", finished: false)
        XCTAssertEqual(result.lines, ["Dr. Lee in the U.S. paid 3.50 euros.", "Next"])
        XCTAssertEqual(result.readyCount, 1)
        XCTAssertEqual(DuoSentences.segment("I paid 3.", finished: false).readyCount, 0)
        for (lhs, rhs) in [("1.50", "150"), (".5", "5"), ("5,000", "5000"), ("-5", "5"), ("5%", "5"), ("1 2", "12"),
                           ("5:30", "530"), ("we're", "were"), ("a part", "apart")] {
            XCTAssertFalse(DuoSentences.sameContent(lhs, rhs))
        }
    }
}

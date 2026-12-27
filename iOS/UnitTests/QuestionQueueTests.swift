import XCTest

@testable import Liny

final class QuestionQueueTests: XCTestCase {
    private let first = QuestionKey(jid: "alpha", id: "format:1")
    private let second = QuestionKey(jid: "alpha", id: "format:2")
    private let other = QuestionKey(jid: "beta", id: "format:1")
    private let next = QuestionKey(jid: "alpha-next", id: "format:1")

    func testDeepLinkAndIncomingUpdatesPreserveTheExactQuestionBeingEdited() {
        var queue = QuestionQueue()
        queue.sync([first, second, other], initial: second)
        XCTAssertEqual(queue.current, second)
        queue.sync([next, other, second, first])
        XCTAssertEqual(queue.current, second)
        XCTAssertEqual(queue.active, [first, second, other, next])
        queue.sync([next, first, other])
        XCTAssertEqual(queue.current, other, "电脑答完当前题，应前进到原队列的下一题")
        queue.sync([next, first])
        XCTAssertEqual(queue.current, next)
        queue.sync([first])
        XCTAssertEqual(queue.current, first)
        queue.sync([])
        XCTAssertNil(queue.current)
    }

    func testSkipAndBackDoNotReturnToQuestionsAlreadyHandledOnTheMac() {
        var queue = QuestionQueue()
        queue.sync([first, second, other])
        queue.skip()
        XCTAssertEqual(queue.current, second)
        XCTAssertEqual(queue.previous, first)
        queue.back()
        XCTAssertEqual(queue.current, first)
        queue.skip()
        queue.sync([second, other])
        XCTAssertEqual(queue.current, second)
        XCTAssertNotEqual(queue.previous, first)
        queue.back()
        XCTAssertEqual(queue.current, second)
        queue.select(first) // A stale menu item must not bring a handled question back.
        XCTAssertEqual(queue.current, second)
        queue.select(other)
        queue.skip()
        XCTAssertEqual(queue.current, second)
    }

    func testPostponedQuestionsStaySeparateWhenNewWorkArrives() {
        var queue = QuestionQueue()
        queue.sync([first, second])
        queue.postpone()
        XCTAssertEqual(queue.current, second)
        XCTAssertEqual(queue.later, [first])
        queue.postpone()
        XCTAssertNil(queue.current)
        XCTAssertTrue(queue.active.isEmpty)
        queue.sync([second, first])
        XCTAssertNil(queue.current)
        XCTAssertEqual(queue.later, [first, second])
        queue.sync([next, second, first])
        XCTAssertEqual(queue.current, next)
        XCTAssertEqual(queue.active, [next])
        queue.select(second)
        XCTAssertEqual(queue.current, second)
        XCTAssertEqual(queue.later, [first])
        queue.sync([next, second])
        XCTAssertTrue(queue.later.isEmpty)
        XCTAssertEqual(queue.current, second)
    }
}

extension QuestionQueueTests {
    func testNextLeavesTheQuestionActiveButMoveToLaterExcludesItUntilResume() {
        var queue = QuestionQueue()
        queue.sync([first, second, other])
        queue.skip()
        XCTAssertEqual(queue.current, second)
        XCTAssertEqual(queue.active, [first, second, other])
        XCTAssertTrue(queue.later.isEmpty)
        queue.back()
        XCTAssertEqual(queue.current, first)
        queue.postpone()
        XCTAssertEqual(queue.current, second)
        XCTAssertEqual(queue.active, [second, other])
        XCTAssertEqual(queue.later, [first])
        queue.skip()
        XCTAssertEqual(queue.current, other)
        queue.skip()
        XCTAssertEqual(queue.current, second)
        queue.sync([first, other])
        XCTAssertEqual(queue.current, other)
        queue.sync([first])
        XCTAssertNil(queue.current)
        XCTAssertEqual(queue.later, [first])
        queue.select(first)
        XCTAssertEqual(queue.current, first)
        XCTAssertEqual(queue.active, [first])
        XCTAssertTrue(queue.later.isEmpty)
    }
}

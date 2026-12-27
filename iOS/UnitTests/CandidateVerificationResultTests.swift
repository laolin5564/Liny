import XCTest

@testable import Liny

final class CandidateVerificationResultTests: XCTestCase {
    func testOnlyAConfirmedZeroExitCodeCanShowSuccess() throws {
        let cases: [(String, Int?, String)] = [
            ("passed", 0, "验收通过"),
            ("passed", 12, "退出码异常"),
            ("passed", nil, "缺少退出码"),
            ("failed", 0, "验收未通过"),
            ("error", nil, "验收出错"),
            ("running", 0, "正在验收"),
            ("cancelled", 0, "验收已取消"),
            ("interrupted", nil, "验收已中断"),
            ("future", 0, "验收状态未知"),
        ]
        for (state, code, title) in cases {
            var row: [String: Any] = [
                "id": "check", "state": state, "source": "fixture", "host": "示例机",
                "output": "模拟输出", "command": "fixture-check", "started": 1, "ended": 2,
            ]
            if let code { row["exitCode"] = code }
            let data = try JSONSerialization.data(withJSONObject: row)
            let result = try JSONDecoder().decode(CandidateVerification.self, from: data)
            XCTAssertEqual(result.title, title)
            XCTAssertEqual(result.passedCheck, title == "验收通过")
            XCTAssertEqual(result.exitCode, code)
        }
    }
}

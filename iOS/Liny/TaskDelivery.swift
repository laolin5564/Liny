import Foundation

/// A receipt identifies a particular turn, even if a second message has the same text.
/// Keep compact navigation records in the same keychain transaction that clears pending.
struct AcceptedTask: Codable, Identifiable, Equatable {
    let requestID, pid, sid, jid, preview: String
    let receivedAt: Date
    let steerTo: String?
    var id: String { requestID }

    init?(submission: Submission, receipt: Receipt, catalog: Catalog?, savedFlow: String?) {
        guard let session = receipt.initialSession(for: submission, catalog: catalog, savedFlow: savedFlow),
            let index = receipt.sids.firstIndex(of: session)
        else { return nil }
        requestID = submission.requestID
        pid = submission.pid
        sid = session
        jid = receipt.jids[index]
        steerTo = submission.steerTo
        preview = submission.deliveryPreview
        receivedAt = Date()
    }

    static func progress(for turn: Turn) -> String {
        switch turn.localOp {
        case "apply": return "正在合并"
        case "undo": return "正在撤回"
        case "cancel": return "正在停止"
        default: break
        }
        switch turn.phase {
        case "pending": return "已受理 · 正在提交"
        case "rejected": return "电脑未发出"
        case "queued": return "已排队"
        default:
            if turn.approval != nil { return "待批准" }
            if turn.running { return turn.status.isEmpty ? "执行中" : turn.status }
            return turn.status.isEmpty ? "已结束" : turn.status
        }
    }
}

struct RejectedTask: Codable, Equatable {
    let message: String
    let submission: Submission
    var prompt: String { submission.prompt }
}

extension Submission {
    var deliveryPreview: String {
        prompt.isEmpty ? "附件任务" : String(prompt.prefix(64))
    }
}

import Foundation

/// User-facing copy for relay and RPC error codes (`protocol/v2.md` §9).
/// The Mac's diagnostic `message` is appended when it is non-empty and the
/// code has no more specific copy, so an unanticipated failure still explains
/// itself without becoming a bare code.
enum RemoteErrorCopy {
    static func text(code: String, message: String?) -> String {
        let detail = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch code {
        case "INVEST_DISABLED":
            return "Mac 未开启投资研究访问：请在桌面端「设置 → 远程访问 → 投资研究」里允许"
        case "WORKDIR_BUSY":
            return "这个项目正有回合在运行，稍后再发"
        case "SESSION_BUSY":
            return "当前会话正在运行，稍后再发"
        case "SESSION_NOT_FOUND":
            return "会话已不存在，可能已在 Mac 上关闭"
        case "NO_VAULT":
            return "Mac 上没有打开的知识库"
        case "NOT_FOUND":
            return detail.isEmpty ? "没有找到对应的数据" : "没有找到：\(detail)"
        case "BAD_PARAMS":
            return detail.isEmpty ? "请求参数不合法" : "请求参数不合法：\(detail)"
        case "UNKNOWN_METHOD":
            return "Mac 版本不支持这个操作"
        case "CHECKPOINT_REQUIRED":
            return "当前没有可回滚的检查点"
        case "CHECKPOINT_STALE":
            return "检查点已过期，请刷新改动后再试"
        case "CHECKPOINT_CONFLICT":
            return "应用改动时发生冲突，请刷新后重试"
        case "INTERNAL":
            return detail.isEmpty ? "Mac 内部错误" : "Mac 内部错误：\(detail)"
        case "AUTH_FAILED":
            return "远程密钥与 Mac 不一致，请在设置里重新填写"
        case "ROOM_FULL":
            return "中继房间已满（超过 8 台设备）"
        case "RATE_LIMITED":
            return "请求过于频繁，请稍后再试"
        case "OVERSIZE":
            return "消息超过 8 MiB 上限"
        case "PEER_SLOW":
            return "对方网络过慢，连接已断开"
        case "REPLACED":
            return "Mac 已用同一密钥重新连接，中继替换了旧连接"
        default:
            return detail.isEmpty ? "操作失败：\(code)" : "操作失败：\(code)（\(detail)）"
        }
    }
}

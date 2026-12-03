import Foundation

/// 理赔通知服务（对应 C# ClaimNoticeService.cs）：
/// 1) 扫描目录时，查每个承保 REQ 在 Jira 上关联的其他 REQ，把系统名称（开发）为
///    『理赔条线 - CLM-新核心理赔系统』的挑出来回填到页面的「理赔REQ」录入框；
/// 2) 勾选「创建后通知理赔」时，批量创建 DC 成功后，把录入框里的理赔 REQ 与本次
///    创建成功的承保 REQ 拼成一条文本推送企业微信群机器人并 @李松林。
actor ClaimNoticeService {
    static let shared = ClaimNoticeService()
    private init() {}

    private let jira = JiraService.shared

    /// 企业微信群机器人地址（群更换后改这里即可）
    private let webhookUrl = "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=5f88b305-dddf-4205-968d-38b4a862ee43"

    /// 需要 @ 的人员（mentioned_list 用企业微信 userid，正文里显示姓名）
    private let mentionName = "李松林"
    private let mentionUserId = "woKFZtDgAA4ZP8dok51yQbIelMjyOkhw"

    /// 理赔系统的判定关键字：级联字段子选项文本包含它即认为是理赔 REQ
    private let claimsSystemKeyword = "CLM-新核心理赔系统"
    private let claimsSystemDisplay = "理赔条线 - CLM-新核心理赔系统"

    /// 企业微信 text 消息上限 2048 字节，留出正文余量后按行分批发送
    private let maxChunkBytes = 1600

    enum ClaimNoticeError: Error, LocalizedError {
        case invalidURL
        case httpError(String)
        case invalidResponse(String)

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "无效的企业微信 webhook 地址"
            case .httpError(let msg): return msg
            case .invalidResponse(let msg): return msg
            }
        }
    }

    /// 查询这些承保 REQ 关联的理赔 REQ（系统名称含『CLM-新核心理赔系统』），
    /// 返回去重排序后的理赔 REQ 号，供「理赔REQ」录入框回填。异常只记日志不外抛。
    func findClaimsReqKeys(underwritingReqKeys: [String],
                           logger: @escaping @Sendable (String) -> Void) async -> [String] {
        let underwriting = normalizeKeys(underwritingReqKeys)
        if underwriting.isEmpty { return [] }

        // 这台 Jira（6.2.5）的 issue 详情不返回 issuelinks 字段，关联关系只能用 JQL linkedIssues() 查
        var claims = Set<String>()
        logger("[理赔] 开始查询 \(underwriting.count) 个承保 REQ 关联的理赔 REQ...")
        for req in underwriting {
            let linked: [(key: String, system: String)]
            do {
                linked = try await searchLinkedReq(req)
            } catch {
                logger("[警告] 查询 \(req) 的关联 REQ 失败：\(error.localizedDescription)")
                continue
            }

            let hits = linked
                .filter { $0.system.range(of: claimsSystemKeyword, options: .caseInsensitive) != nil }
                .map { $0.key }
            claims.formUnion(hits)
            logger(hits.isEmpty
                ? "[理赔] \(req) 关联 \(linked.count) 个 REQ，无理赔系统"
                : "[理赔] \(req) → \(hits.joined(separator: "、"))")
        }

        let result = sortByNumber(Array(claims))
        if result.isEmpty {
            logger("[理赔] 关联的 REQ 中没有『\(claimsSystemDisplay)』")
        } else {
            logger("[理赔] 共发现 \(result.count) 个理赔 REQ：\(result.joined(separator: "、"))")
        }
        return result
    }

    /// 按「理赔REQ」录入框的内容 + 本次创建成功的承保 REQ 拼消息并推送企业微信。
    /// 返回推送的消息条数（0 表示未推送）。
    @discardableResult
    func notifyClaims(claimsText: String,
                      createdReqKeys: [String],
                      logger: @escaping @Sendable (String) -> Void) async -> Int {
        let claims = parseClaimsText(claimsText)
        if claims.isEmpty {
            logger("[通知理赔] 『理赔REQ』录入框为空，未发送通知")
            return 0
        }

        let underwriting = sortByNumber(normalizeKeys(createdReqKeys))
        if underwriting.isEmpty {
            logger("[通知理赔] 没有创建成功的 REQ，未发送通知")
            return 0
        }

        let lines = buildLines(claims: claims, underwriting: underwriting)
        logger("[通知理赔] 理赔 \(claims.joined(separator: "、"))｜承保 \(underwriting.joined(separator: "、"))")

        var sent = 0
        for chunk in splitByByteLimit(lines) {
            // 正文里不手写 @姓名：mentioned_list 会由企业微信自动在末尾追加 @，否则会重复
            do {
                try await postText(chunk.joined(separator: "\n"))
                sent += 1
            } catch {
                logger("[失败] 推送企业微信失败：\(error.localizedDescription)")
            }
        }

        if sent > 0 {
            logger("[通知理赔] 已推送 \(sent) 条企业微信消息（@\(mentionName)）")
        }
        return sent
    }

    /// 按理赔 REQ 分组拼成『理赔xxx 关联的承保yyy 已创建DC，请注意处理理赔需求。』，每组不超字节上限
    private func buildLines(claims: [String], underwriting: [String]) -> [String] {
        let tail = " 关联的承保\(underwriting.joined(separator: "、")) 已创建DC，请注意处理理赔需求。"
        var lines: [String] = []
        var batch: [String] = []
        for claim in claims {
            batch.append(claim)
            let text = "理赔\(batch.joined(separator: "、"))\(tail)"
            if text.utf8.count > maxChunkBytes && batch.count > 1 {
                batch.removeLast()
                lines.append("理赔\(batch.joined(separator: "、"))\(tail)")
                batch = [claim]
            }
        }
        if !batch.isEmpty {
            lines.append("理赔\(batch.joined(separator: "、"))\(tail)")
        }
        return lines
    }

    // MARK: - 关联 REQ 查询

    /// 查询某个承保 REQ 关联的 REQ 工单（linkedIssues 含双向关联，project = REQ 排除 REM 等），
    /// 返回 (key, 系统名称（开发）显示文本)
    private func searchLinkedReq(_ underwritingKey: String) async throws -> [(key: String, system: String)] {
        let jql = "issue in linkedIssues(\(underwritingKey)) AND project = REQ"
        let issues = try await jira.searchJQL(jql, fields: "customfield_10125")
        return issues.map { issue in
            let display = systemDisplay(of: issue.fields["customfield_10125"])
            debugLog("[ClaimNotice] \(issue.key) 系统名称 = \(display)")
            return (issue.key, display)
        }
    }

    /// 级联字段显示文本：父 - 子（如『理赔条线 - CLM-新核心理赔系统』）；
    /// 兼容部分实例把该字段返回为字符串的情况。
    private func systemDisplay(of field: Any?) -> String {
        if let dict = field as? [String: Any] {
            let parent = (dict["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let child = ((dict["child"] as? [String: Any])?["value"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if parent.isEmpty { return child }
            if child.isEmpty { return parent }
            return "\(parent) - \(child)"
        }
        if let text = field as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    // MARK: - 企业微信推送

    private func postText(_ content: String) async throws {
        guard let url = URL(string: webhookUrl) else { throw ClaimNoticeError.invalidURL }

        let textDict: [String: Any] = [
            "content": content,
            "mentioned_list": [mentionUserId]
        ]
        let body: [String: Any] = [
            "msgtype": "text",
            "text": textDict
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 20

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ClaimNoticeError.invalidResponse("无法获取响应")
        }

        let text = String(data: data, encoding: .utf8) ?? ""
        guard (200...299).contains(http.statusCode) else {
            throw ClaimNoticeError.httpError("HTTP \(http.statusCode): \(truncate(text))")
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClaimNoticeError.invalidResponse("响应不是 JSON: \(truncate(text))")
        }
        let errcode = json["errcode"] as? Int ?? -1
        if errcode != 0 {
            let errmsg = (json["errmsg"] as? String) ?? truncate(text)
            throw ClaimNoticeError.httpError("errcode=\(errcode): \(errmsg)")
        }
    }

    /// 按 UTF-8 字节数把消息行分成若干批，每批发一条企业微信消息
    private func splitByByteLimit(_ lines: [String]) -> [[String]] {
        var chunks: [[String]] = []
        var current: [String] = []
        var used = 0
        for line in lines {
            let lineBytes = line.utf8.count + 1
            if used + lineBytes > maxChunkBytes && !current.isEmpty {
                chunks.append(current)
                current = []
                used = 0
            }
            current.append(line)
            used += lineBytes
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    // MARK: - 辅助

    /// 从录入框文本里抽取 REQ 号（逗号/顿号/换行/空格分隔，也兼容“理赔REQ-21674”这种写法）
    private func parseClaimsText(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard let re = try? NSRegularExpression(pattern: "REQ[\\s\\-]*([0-9]+)", options: [.caseInsensitive]) else {
            return []
        }
        let ns = trimmed as NSString
        var seen = Set<String>()
        var keys: [String] = []
        re.enumerateMatches(in: trimmed, range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match = match, match.numberOfRanges > 1 else { return }
            let key = "REQ-\(ns.substring(with: match.range(at: 1)))"
            if !seen.contains(key) {
                seen.insert(key)
                keys.append(key)
            }
        }
        return sortByNumber(keys)
    }

    /// 按 REQ 号数字部分升序，避免 REQ-999 排在 REQ-1000 后面
    private func sortByNumber(_ keys: [String]) -> [String] {
        keys.sorted {
            let a = Int($0.dropFirst(4)) ?? Int.max
            let b = Int($1.dropFirst(4)) ?? Int.max
            return a < b
        }
    }

    private func normalizeKeys(_ keys: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in keys {
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard key.hasPrefix("REQ-"), !seen.contains(key) else { continue }
            seen.insert(key)
            result.append(key)
        }
        return result
    }

    private func truncate(_ text: String) -> String {
        text.count <= 200 ? text : String(text.prefix(200)) + "..."
    }
}

using System.Net.Http;
using System.Text;
using JiraWinTool.Utils;
using Newtonsoft.Json;

namespace JiraWinTool.Services;

/// <summary>
/// 理赔通知服务：
/// 1) 扫描目录时，查每个承保 REQ 在 Jira 上关联的其他 REQ，把系统名称（开发）为
///    『理赔条线 - CLM-新核心理赔系统』的挑出来回填到页面的「理赔REQ」录入框；
/// 2) 勾选「创建后通知理赔」时，批量创建 DC 成功后，把录入框里的理赔 REQ 与本次
///    创建成功的承保 REQ 拼成一条文本推送企业微信群机器人并 @吴润龙。
/// 与 Mac 端 ClaimNoticeService.swift 保持一致。
/// </summary>
public class ClaimNoticeService
{
    public static ClaimNoticeService Shared { get; } = new();
    private ClaimNoticeService() { }

    private readonly JiraService _jira = JiraService.Shared;

    /// <summary>企业微信群机器人地址（群更换后改这里即可）</summary>
    private const string WebhookUrl =
        "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=7c1e0c4f-3303-4e58-9e1d-b4f2f9acc092";

    /// <summary>需要 @ 的人员（mentioned_list 用企业微信 userid，正文里显示姓名）</summary>
    private const string MentionName = "吴润龙";
    private const string MentionUserId = "woKFZtDgAArmj6__if-m3GF8FVsJNINA";

    /// <summary>理赔系统的判定关键字：级联字段子选项文本包含它即认为是理赔 REQ</summary>
    private const string ClaimsSystemKeyword = "CLM-新核心理赔系统";
    private const string ClaimsSystemDisplay = "理赔条线 - CLM-新核心理赔系统";

    /// <summary>企业微信 text 消息上限 2048 字节，留出正文余量后按行分批发送</summary>
    private const int MaxChunkBytes = 1600;

    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(20) };

    /// <summary>
    /// 查询这些承保 REQ 关联的理赔 REQ（系统名称含『CLM-新核心理赔系统』），
    /// 返回去重排序后的理赔 REQ 号，供「理赔REQ」录入框回填。异常只记日志不外抛。
    /// </summary>
    public async Task<List<string>> FindClaimsReqKeysAsync(IEnumerable<string> underwritingReqKeys, Action<string> logger)
    {
        var underwriting = NormalizeKeys(underwritingReqKeys);
        if (underwriting.Count == 0) return new List<string>();

        // 这台 Jira（6.2.5）的 issue 详情不返回 issuelinks 字段，关联关系只能用 JQL linkedIssues() 查
        var claims = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        logger($"[理赔] 开始查询 {underwriting.Count} 个承保 REQ 关联的理赔 REQ...");
        foreach (var req in underwriting)
        {
            List<(string Key, string System)> linked;
            try
            {
                linked = await SearchLinkedReqAsync(req);
            }
            catch (Exception ex)
            {
                logger($"[警告] 查询 {req} 的关联 REQ 失败：{ex.Message}");
                continue;
            }

            var hits = linked
                .Where(x => x.System.Contains(ClaimsSystemKeyword, StringComparison.OrdinalIgnoreCase))
                .Select(x => x.Key)
                .ToList();
            foreach (var hit in hits) claims.Add(hit);
            logger(hits.Count > 0
                ? $"[理赔] {req} → {string.Join("、", hits)}"
                : $"[理赔] {req} 关联 {linked.Count} 个 REQ，无理赔系统");
        }

        var result = SortByNumber(claims.ToList());
        logger(result.Count > 0
            ? $"[理赔] 共发现 {result.Count} 个理赔 REQ：{string.Join("、", result)}"
            : $"[理赔] 关联的 REQ 中没有『{ClaimsSystemDisplay}』");
        return result;
    }

    /// <summary>
    /// 按「理赔REQ」录入框的内容 + 本次创建成功的承保 REQ 拼消息并推送企业微信。
    /// 返回推送的消息条数（0 表示未推送）；所有异常都通过 logger 输出，不向外抛。
    /// </summary>
    public async Task<int> NotifyClaimsAsync(string claimsText, IEnumerable<string> createdReqKeys, Action<string> logger)
    {
        var claims = ParseClaimsText(claimsText);
        if (claims.Count == 0)
        {
            logger("[通知理赔] 『理赔REQ』录入框为空，未发送通知");
            return 0;
        }

        var underwriting = SortByNumber(NormalizeKeys(createdReqKeys));
        if (underwriting.Count == 0)
        {
            logger("[通知理赔] 没有创建成功的 REQ，未发送通知");
            return 0;
        }

        var lines = BuildLines(claims, underwriting);
        logger($"[通知理赔] 理赔 {string.Join("、", claims)}｜承保 {string.Join("、", underwriting)}");

        var sent = 0;
        foreach (var chunk in SplitByByteLimit(lines))
        {
            // 正文里不手写 @姓名：mentioned_list 会由企业微信自动在末尾追加 @，否则会重复
            try
            {
                await PostTextAsync(string.Join("\n", chunk));
                sent++;
            }
            catch (Exception ex)
            {
                logger($"[失败] 推送企业微信失败：{ex.Message}");
            }
        }

        if (sent > 0)
            logger($"[通知理赔] 已推送 {sent} 条企业微信消息（@{MentionName}）");
        return sent;
    }

    /// <summary>按理赔 REQ 分组拼成『理赔xxx 关联的承保yyy 已创建DC，请注意处理理赔需求。』，每组不超字节上限</summary>
    private static List<string> BuildLines(List<string> claims, List<string> underwriting)
    {
        var tail = " 关联的承保" + string.Join("、", underwriting) + " 已创建DC，请注意处理理赔需求。";
        var lines = new List<string>();
        var batch = new List<string>();
        foreach (var claim in claims)
        {
            batch.Add(claim);
            if (Encoding.UTF8.GetByteCount("理赔" + string.Join("、", batch) + tail) > MaxChunkBytes && batch.Count > 1)
            {
                batch.RemoveAt(batch.Count - 1);
                lines.Add("理赔" + string.Join("、", batch) + tail);
                batch = new List<string> { claim };
            }
        }
        if (batch.Count > 0) lines.Add("理赔" + string.Join("、", batch) + tail);
        return lines;
    }

    // MARK: - 关联 REQ 查询

    /// <summary>
    /// 查询某个承保 REQ 关联的 REQ 工单（linkedIssues 含双向关联，project = REQ 排除 REM 等），
    /// 返回 (key, 系统名称（开发）显示文本)。
    /// </summary>
    private async Task<List<(string Key, string System)>> SearchLinkedReqAsync(string underwritingKey)
    {
        var jql = $"issue in linkedIssues({underwritingKey}) AND project = REQ";
        var issues = await _jira.SearchJQLAsync(jql, "customfield_10125");
        return issues.Select(issue =>
        {
            var display = SystemDisplayOf(issue.Fields["customfield_10125"]);
            Log.Debug($"[ClaimNotice] {issue.Key} 系统名称 = {display}");
            return (issue.Key, display);
        }).ToList();
    }

    /// <summary>
    /// 级联字段显示文本：父 - 子（如『理赔条线 - CLM-新核心理赔系统』）；
    /// 兼容部分实例把该字段返回为字符串的情况。
    /// </summary>
    private static string SystemDisplayOf(JToken? field)
    {
        if (field is JObject dict)
        {
            var parent = dict["value"]?.Value<string>()?.Trim() ?? "";
            var child = (dict["child"] as JObject)?.["value"]?.Value<string>()?.Trim() ?? "";
            if (parent.Length == 0) return child;
            if (child.Length == 0) return parent;
            return $"{parent} - {child}";
        }
        return field?.Value<string>()?.Trim() ?? "";
    }

    // MARK: - 企业微信推送

    private static async Task PostTextAsync(string content)
    {
        var body = new JObject
        {
            ["msgtype"] = "text",
            ["text"] = new JObject
            {
                ["content"] = content,
                ["mentioned_list"] = new JArray(MentionUserId)
            }
        };

        using var response = await Http.PostAsync(WebhookUrl,
            new StringContent(body.ToString(Formatting.None), Encoding.UTF8, "application/json"));
        var text = await response.Content.ReadAsStringAsync();

        if (!response.IsSuccessStatusCode)
            throw new InvalidOperationException($"HTTP {(int)response.StatusCode}: {Truncate(text)}");

        JObject json;
        try
        {
            json = JObject.Parse(text);
        }
        catch
        {
            throw new InvalidOperationException($"响应不是 JSON: {Truncate(text)}");
        }

        var errcode = json["errcode"]?.Value<int>() ?? -1;
        if (errcode != 0)
            throw new InvalidOperationException($"errcode={errcode}: {json["errmsg"]?.Value<string>() ?? Truncate(text)}");
    }

    /// <summary>按 UTF-8 字节数把消息行分成若干批，每批发一条企业微信消息</summary>
    private static List<List<string>> SplitByByteLimit(List<string> lines)
    {
        var chunks = new List<List<string>>();
        var current = new List<string>();
        var used = 0;
        foreach (var line in lines)
        {
            var lineBytes = Encoding.UTF8.GetByteCount(line) + 1;
            if (used + lineBytes > MaxChunkBytes && current.Count > 0)
            {
                chunks.Add(current);
                current = new List<string>();
                used = 0;
            }
            current.Add(line);
            used += lineBytes;
        }
        if (current.Count > 0) chunks.Add(current);
        return chunks;
    }

    // MARK: - 辅助

    /// <summary>从录入框文本里抽取 REQ 号（逗号/顿号/换行/空格分隔，也兼容“理赔REQ-21674”这种写法）</summary>
    private static List<string> ParseClaimsText(string text)
    {
        if (string.IsNullOrEmpty(text)) return new List<string>();
        var keys = new List<string>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (System.Text.RegularExpressions.Match m in
                 System.Text.RegularExpressions.Regex.Matches(text, @"REQ[\s\-]*([0-9]+)",
                     System.Text.RegularExpressions.RegexOptions.IgnoreCase))
        {
            var key = "REQ-" + m.Groups[1].Value;
            if (seen.Add(key)) keys.Add(key);
        }
        return SortByNumber(keys);
    }

    /// <summary>按 REQ 号数字部分升序，避免 REQ-999 排在 REQ-1000 后面</summary>
    private static List<string> SortByNumber(List<string> keys)
        => keys.OrderBy(k => int.TryParse(k.Substring(4), out var n) ? n : int.MaxValue).ToList();

    private static List<string> NormalizeKeys(IEnumerable<string> keys)
    {
        var result = new List<string>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var raw in keys)
        {
            var key = (raw ?? "").Trim().ToUpperInvariant();
            if (!key.StartsWith("REQ-")) continue;
            if (seen.Add(key)) result.Add(key);
        }
        return result;
    }

    private static string Truncate(string text) =>
        text.Length <= 200 ? text : text.Substring(0, 200) + "...";
}

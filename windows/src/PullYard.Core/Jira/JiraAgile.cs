using System.Text.Json;
using System.Text.Json.Nodes;
using PullYard.Core.Api;
using PullYard.Core.Util;

namespace PullYard.Core.Jira;

public sealed record JiraBoard(long Id, string Name, string Type, string? ProjectKey)
{
    public bool UsesSprints => IsTeamManaged || Type.Equals("scrum", StringComparison.OrdinalIgnoreCase);

    public bool IsTeamManaged => Type.Equals("simple", StringComparison.OrdinalIgnoreCase);

    public bool IsKanban => Type.Equals("kanban", StringComparison.OrdinalIgnoreCase);
}

public sealed record JiraColumn(string Name, IReadOnlyList<string> StatusIds)
{
    public bool Holds(JiraIssue issue) => issue.StatusId is { } id && StatusIds.Contains(id);
}

public sealed record JiraSprint(long Id, string Name, string State, DateTimeOffset? Start, DateTimeOffset? End, string? Goal)
{
    public bool IsActive => State.Equals("active", StringComparison.OrdinalIgnoreCase);
}

public sealed record JiraPerson(string? AccountId, string? Name, string DisplayName, string? Avatar, string? Email = null, string? AccountType = null)
{
    public string Id => AccountId ?? Name ?? DisplayName;

    public bool IsHuman => AccountType is null || AccountType == "atlassian";
}

public sealed record JiraPage<T>(IReadOnlyList<T> Items, bool Truncated);

public enum JiraFieldKind { Choice, Text, Number, Date, Unsupported }

public sealed record JiraFieldOption(string Id, string Name);

public sealed record JiraField(string Id, string Name, bool Required, bool HasDefault, JiraFieldKind Kind, IReadOnlyList<JiraFieldOption> Options);

public sealed class JiraUnansweredException : Exception
{
    public JiraUnansweredException(Exception inner) : base("Jira didn’t answer in time. The change may have been saved.", inner)
    {
    }
}

public sealed partial class JiraClient
{
    public const int BoardCap = 1000;
    public const int SprintCap = 500;
    public const int BoardIssueCap = 1000;
    public const int BacklogIssueCap = 2000;
    public const string BoardFields = "summary,status,issuetype,priority,assignee,updated,labels,parent,subtasks";
    public const string KanbanJql = "statusCategory != Done OR updated >= -14d";
    private const string NoBoardAccess = "This Jira account can’t open boards. Jira Software may be off, or the account has no access.";

    private async Task Write(string path, HttpMethod method, JsonObject body, bool hint = true, bool ranked = false, CancellationToken ct = default)
    {
        int status;
        byte[] reply;
        try
        {
            (status, reply) = await Send(path, method, body, hint, ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException e) when (!ct.IsCancellationRequested)
        {
            throw new JiraUnansweredException(e);
        }
        if (ranked && status == 207) CheckRanked(Parse(reply));
        else if (reply.Length > 0) throw new ApiException(WebPage);
    }

    private static void CheckRanked(JsonObject reply)
    {
        if (reply.Arr("entries") is not { } entries) throw new ApiException(WebPage);
        var refused = entries.Objects().Where(e => e.Arr("errors") is { Count: > 0 } || e.Int("status") >= 400).ToList();
        if (refused.Count == 0) return;
        var texts = string.Join(" ", refused.SelectMany(e => Texts(e.Arr("errors"))).Distinct());
        throw new ApiException(texts.Length > 0 ? texts : "Jira 207: error", 207);
    }

    private static string KeyPath(string key) =>
        JiraLinks.IsKey(key) ? Uri.EscapeDataString(key) : throw new ApiException("Invalid Jira key");

    internal static string? Id(JsonNode? node, string key)
    {
        if (node.Str(key) is { } text) return string.IsNullOrWhiteSpace(text) ? null : text.Trim();
        return Number(node, key)?.ToString(System.Globalization.CultureInfo.InvariantCulture);
    }

    internal static long? Number(JsonNode? node, string key)
    {
        if (node is not JsonObject o || o[key] is not JsonValue v) return null;
        if (v.TryGetValue<long>(out var number)) return number;
        if (v.TryGetValue<int>(out var small)) return small;
        return v.TryGetValue<string>(out var text) && long.TryParse(text, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out var parsed) ? parsed : null;
    }

    private async Task<JiraPage<T>> Paged<T>(string path, string list, Func<JsonObject, T?> parse, Func<T, object> identity, int size, int cap, CancellationToken ct) where T : class
    {
        var items = new List<T>();
        var seen = new HashSet<object>();
        var received = 0;
        while (true)
        {
            var joint = path.Contains('?') ? '&' : '?';
            var o = Parse(await Request($"{path}{joint}startAt={received}&maxResults={size}", ct).ConfigureAwait(false));
            if (o.Arr(list) is not { } values) throw ApiException.Unreadable("Jira", new JsonException($"The page has no {list}"));
            received += values.Count;
            items.AddRange(values.Objects().Select(parse).OfType<T>().Where(i => seen.Add(identity(i))));
            if (values.Count == 0 || IsLastPage(o, values.Count, received, size)) return new JiraPage<T>(items.Take(cap).ToList(), items.Count > cap);
            if (received >= cap) return new JiraPage<T>(items.Take(cap).ToList(), true);
        }
    }

    private static bool IsLastPage(JsonObject page, int count, int received, int size)
    {
        var last = page.Bool("isLast");
        if (last == true) return true;
        if (page.Int("total") is { } total) return received >= total;
        return last is null && count < (page.Int("maxResults") ?? size);
    }

    public async Task<JiraPerson?> Me(CancellationToken ct = default) =>
        ParsePerson(Parse(await Request("/rest/api/2/myself", ct).ConfigureAwait(false)));

    public async Task<JiraPage<JiraBoard>> Boards(CancellationToken ct = default)
    {
        try
        {
            var page = await Paged("/rest/agile/1.0/board", "values", ParseBoard, b => b.Id, 50, BoardCap, ct).ConfigureAwait(false);
            return page with { Items = page.Items.OrderBy(b => b.Name, StringComparer.OrdinalIgnoreCase).ToList() };
        }
        catch (ApiException e) when (e.Status is 403 or 404)
        {
            throw new ApiException(NoBoardAccess, e.Status);
        }
    }

    public async Task<IReadOnlyList<JiraColumn>> Columns(long board, CancellationToken ct = default) =>
        ParseColumns(Parse(await Request($"/rest/agile/1.0/board/{board}/configuration", ct).ConfigureAwait(false)));

    public async Task<IReadOnlyList<JiraSprint>> ActiveSprints(long board, CancellationToken ct = default)
    {
        var o = Parse(await Request($"/rest/agile/1.0/board/{board}/sprint?state=active", ct).ConfigureAwait(false));
        if (o.Arr("values") is not { } values) throw ApiException.Unreadable("Jira", new JsonException("The page has no values"));
        return values.Objects().Select(ParseSprint).OfType<JiraSprint>().DistinctBy(s => s.Id).Take(50).ToList();
    }

    public Task<JiraPage<JiraSprint>> OpenSprints(long board, CancellationToken ct = default) =>
        Paged($"/rest/agile/1.0/board/{board}/sprint?state=active,future", "values", ParseSprint, s => s.Id, 50, SprintCap, ct);

    public Task<JiraPage<JiraIssue>> SprintIssues(long board, long sprint, int cap = BoardIssueCap, CancellationToken ct = default) =>
        Issues($"/rest/agile/1.0/board/{board}/sprint/{sprint}/issue?fields={BoardFields}", cap, ct);

    public Task<JiraPage<JiraIssue>> KanbanIssues(long board, CancellationToken ct = default) =>
        Issues($"/rest/agile/1.0/board/{board}/issue?fields={BoardFields}&jql={Uri.EscapeDataString(KanbanJql)}", BoardIssueCap, ct);

    public Task<JiraPage<JiraIssue>> BacklogIssues(long board, CancellationToken ct = default) =>
        Issues($"/rest/agile/1.0/board/{board}/backlog?fields={BoardFields}", BacklogIssueCap, ct);

    private Task<JiraPage<JiraIssue>> Issues(string path, int cap, CancellationToken ct) =>
        Paged(path, "issues", o => ParseRelated(o, Base), i => i.Key, 100, cap, ct);

    public Task Rank(string key, JiraRank rank, CancellationToken ct = default)
    {
        if (!JiraLinks.IsKey(key) || !JiraLinks.IsKey(rank.Key)) throw new ApiException("Invalid Jira key");
        var body = new JsonObject { ["issues"] = new JsonArray(key), [rank.Before ? "rankBeforeIssue" : "rankAfterIssue"] = rank.Key };
        return Write("/rest/agile/1.0/issue/rank", HttpMethod.Put, body, ranked: true, ct: ct);
    }

    public Task MoveToSprint(string key, long? sprint, CancellationToken ct = default)
    {
        if (!JiraLinks.IsKey(key)) throw new ApiException("Invalid Jira key");
        var path = sprint is { } id ? $"/rest/agile/1.0/sprint/{id}/issue" : "/rest/agile/1.0/backlog/issue";
        return Write(path, HttpMethod.Post, new JsonObject { ["issues"] = new JsonArray(key) }, ct: ct);
    }

    public static JiraBoard? ParseBoard(JsonObject o) =>
        Number(o, "id") is { } id && o.Str("name") is { } name
            ? new JiraBoard(id, name, o.Str("type") ?? "", o.Obj("location").Str("projectKey"))
            : null;

    public static IReadOnlyList<JiraColumn> ParseColumns(JsonObject o)
    {
        if (o.Obj("columnConfig").Arr("columns") is not { } columns) throw ApiException.Unreadable("Jira", new JsonException("The board has no columns"));
        return columns.Objects()
            .Select(c => new JiraColumn(c.Str("name") ?? "", c.Arr("statuses").Objects().Select(s => Id(s, "id")).OfType<string>().ToList()))
            .ToList();
    }

    public static JiraSprint? ParseSprint(JsonObject o)
    {
        if (Number(o, "id") is not { } id || o.Str("name") is not { } name) return null;
        var goal = o.Str("goal")?.Trim();
        return new JiraSprint(id, name, o.Str("state") ?? "", JiraText.Date(o.Str("startDate")), JiraText.Date(o.Str("endDate")), string.IsNullOrEmpty(goal) ? null : goal);
    }

    public static JiraPerson? ParsePerson(JsonObject? o)
    {
        if (o is null) return null;
        var account = o.Str("accountId") is { Length: > 0 } a ? a : null;
        var name = o.Str("name") is { Length: > 0 } n ? n : null;
        if ((o.Str("displayName") ?? name) is not { } display) return null;
        return new JiraPerson(account, name, display, o.Obj("avatarUrls").Str("48x48"), o.Str("emailAddress"), o.Str("accountType"));
    }

    public static IReadOnlyList<JiraField> ParseFields(JsonObject? fields)
    {
        var output = new List<JiraField>();
        foreach (var (id, node) in fields ?? new JsonObject())
        {
            if (node is not JsonObject field) continue;
            var options = field.Arr("allowedValues").Objects()
                .Select(v => Id(v, "id") is { } value && (v.Str("name") ?? v.Str("value")) is { } name ? new JiraFieldOption(value, name) : null)
                .OfType<JiraFieldOption>().ToList();
            var kind = field.Obj("schema").Str("type") switch
            {
                "resolution" or "priority" or "option" when options.Count > 0 => JiraFieldKind.Choice,
                "string" => JiraFieldKind.Text,
                "number" => JiraFieldKind.Number,
                "date" => JiraFieldKind.Date,
                _ => JiraFieldKind.Unsupported
            };
            output.Add(new JiraField(id, field.Str("name") ?? id, field.Bool("required") == true, field.Bool("hasDefaultValue") == true, kind, options));
        }
        return output;
    }
}

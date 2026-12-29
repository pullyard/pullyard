using System.Globalization;
using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using PullYard.Core.Api;
using PullYard.Core.Auth;
using PullYard.Core.Util;

namespace PullYard.Core.Jira;

public sealed record JiraIssue(
    string Key,
    string Summary,
    string Status,
    string StatusCategory,
    string? Type,
    string? Priority,
    string? Assignee,
    string? AssigneeAvatar,
    string? Reporter,
    string Description,
    string Url,
    DateTimeOffset? Updated,
    string? ParentKey = null,
    string? ParentSummary = null,
    string? ConnectionId = null,
    JiraIssue? Parent = null,
    IReadOnlyList<JiraIssue>? Subtasks = null,
    IReadOnlyList<JiraIssueLink>? Links = null,
    bool IsSubtask = false,
    string? StatusId = null,
    IReadOnlyList<string>? Labels = null,
    JiraPerson? AssigneePerson = null,
    IReadOnlyList<string>? Attachments = null)
{
    public string SiteBase => Url.IndexOf("/browse/", StringComparison.Ordinal) is var i && i >= 0 ? Url[..i] : Url;

    public bool IsDone => StatusCategory == "done";

    public JiraIssue After(JiraTransition transition) => this with { Status = transition.To, StatusCategory = transition.ToCategory, StatusId = transition.ToId };

    public JiraIssue WithConnection(string? id) => this with
    {
        ConnectionId = id,
        Parent = Parent?.WithConnection(id),
        Subtasks = Subtasks?.Select(s => s.WithConnection(id)).ToList(),
        Links = Links?.Select(l => l with { Issue = l.Issue.WithConnection(id) }).ToList()
    };
}

public sealed record JiraIssueLink(string Relation, JiraIssue Issue);

public sealed record JiraChildren(IReadOnlyList<JiraIssue> Issues, bool Truncated, bool Failed);

public sealed record JiraTextPart(string Text, string? Url);

public enum JiraDetailState { Loaded, NoAccess, Failed }

public sealed record JiraDetail(JiraDetailState State, JiraIssue? Issue, string? Message, bool SiteConnected);

public sealed class JiraConnection
{
    public string Id { get; set; } = "";
    public string Name { get; set; } = "";
    public string Site { get; set; } = "";
    public string Email { get; set; } = "";
    public string? DisplayName { get; set; }
    public List<string> ProjectKeys { get; set; } = new();
    public DateTimeOffset? ProjectsUpdated { get; set; }

    [System.Text.Json.Serialization.JsonIgnore]
    public Uri? BaseUrl => JiraAuth.BaseUrl(Site);

    [System.Text.Json.Serialization.JsonIgnore]
    public string Host => BaseUrl?.Host ?? Site;

    [System.Text.Json.Serialization.JsonIgnore]
    public string ProjectSummary => ProjectKeys.Count == 0 ? Host : Host + " · " + string.Join(", ", ProjectKeys.Take(5)) + (ProjectKeys.Count > 5 ? $" +{ProjectKeys.Count - 5}" : "");

    public JiraConnection Copy() => new() { Id = Id, Name = Name, Site = Site, Email = Email, DisplayName = DisplayName, ProjectKeys = ProjectKeys.ToList(), ProjectsUpdated = ProjectsUpdated };
}

public enum JiraRouteSource { RepoOverride, OrgOverride, Project, Learned, Only }

public sealed record JiraTransition(string Id, string Name, string To, string ToCategory, string? ToId = null, IReadOnlyList<JiraField>? Fields = null)
{
    public string Title => Name == To ? Name : $"{Name} → {To}";
}

public static partial class JiraKeys
{
    private static readonly HashSet<string> Ignored = new() { "UTF", "SHA", "ISO", "RFC", "CVE", "GPT", "TLS", "SSL", "HTTP", "MD", "X", "COVID", "ES", "IPV", "AES", "RSA" };

    [GeneratedRegex(@"(?<![A-Za-z0-9])([A-Z][A-Z0-9_]{1,9})-([1-9][0-9]{0,6})(?![A-Za-z0-9])")]
    private static partial Regex Pattern();

    public static List<string> Extract(IEnumerable<string?> texts)
    {
        var seen = new List<string>();
        foreach (var text in texts)
        {
            if (string.IsNullOrEmpty(text)) continue;
            foreach (Match m in Pattern().Matches(text))
            {
                if (Ignored.Contains(m.Groups[1].Value)) continue;
                if (!seen.Contains(m.Value)) seen.Add(m.Value);
            }
        }
        return seen;
    }

    public static List<string> Extract(params string?[] texts) => Extract((IEnumerable<string?>)texts);

    public static List<string> ExtractBranch(string? branch) => Extract(branch?.ToUpperInvariant());

    public static List<string> Detected(string? title, string? branch, string? body)
    {
        var output = new List<string>();
        foreach (var k in Extract(title).Concat(ExtractBranch(branch)).Concat(Extract(body)))
            if (!output.Contains(k)) output.Add(k);
        return output;
    }

    public static List<string> ForPullRequest(IEnumerable<string> linked, string? title, string? branch, string? body, IEnumerable<string>? hidden = null)
    {
        var manual = linked.ToList();
        var skip = new HashSet<string>(hidden ?? Enumerable.Empty<string>());
        var output = new List<string>();
        foreach (var k in manual.Concat(Detected(title, branch, body)))
            if (!output.Contains(k) && (manual.Contains(k) || !skip.Contains(k))) output.Add(k);
        return output;
    }

    public static string? Normalize(string? manual) => Extract(manual?.ToUpperInvariant()).FirstOrDefault();
}

public static partial class JiraText
{
    [GeneratedRegex(@"([+-]\d\d)(\d\d)$")]
    private static partial Regex OffsetPattern();

    [GeneratedRegex(@"(?is)<pre[^>]*>.*?</pre>", RegexOptions.NonBacktracking | RegexOptions.CultureInvariant)]
    private static partial Regex PreBlock();

    [GeneratedRegex(@"\s+")]
    private static partial Regex Whitespace();

    [GeneratedRegex(@"[ \t\u00A0]+")]
    private static partial Regex Spaces();

    private static readonly (Regex Pattern, string Replacement)[] Tags =
    {
        (Tag(@"<br\s*/?>"), "\n"),
        (Tag(@"</[uo]l>(\s*(?:</li>|\n))"), "$1"),
        (Tag(@"</[uo]l>"), "\n"),
        (Tag(@"</(p|div|h[1-6]|tr|table|blockquote|pre)>"), "\n"),
        (Tag(@"<li[^>]*>"), "\n• "),
        (Tag(@"</t[dh]>"), " · "),
        (Tag(@"<[^>]+>"), "")
    };

    private static Regex Tag(string pattern) => new(pattern, RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.NonBacktracking);

    [GeneratedRegex(@"[^\u0001-\u0004]+")]
    private static partial Regex Unmarked();

    [GeneratedRegex(@"[\u0001-\u0004]")]
    private static partial Regex Reserved();

    private static string Decoded(string text) => Unmarked().Replace(text, m => Reserved().Replace(WebUtility.HtmlDecode(m.Value), ""));

    public static string PlainText(string html)
    {
        var s = CollapseWhitespace(html);
        foreach (var (pattern, replacement) in Tags) s = pattern.Replace(s, replacement);
        s = Decoded(s);
        var output = new List<string>();
        foreach (var raw in s.Split('\n'))
        {
            var line = Spaces().Replace(raw, " ").Trim();
            while (line.EndsWith('·')) line = line[..^1].Trim();
            while (line.StartsWith('·')) line = line[1..].Trim();
            if (line.Length == 0 && (output.Count == 0 || output[^1].Length == 0)) continue;
            output.Add(line);
        }
        return string.Join("\n", output).Replace('\u0001', '\n').Trim();
    }

    [GeneratedRegex(@"(?is)<a((?:\s(?:""[^""]*""|'[^']*'|[^'"">])*)?)>(.*?)</a\s*>", RegexOptions.NonBacktracking | RegexOptions.CultureInvariant)]
    private static partial Regex Anchor();

    [GeneratedRegex(@"([^\s=""'>/]+)\s*=\s*(?:""([^""]*)""|'([^']*)'|([^\s""'>]+))", RegexOptions.NonBacktracking)]
    private static partial Regex Attribute();

    [GeneratedRegex(@"<[^>]+>", RegexOptions.NonBacktracking)]
    private static partial Regex AnyTag();

    [GeneratedRegex(@"^([A-Za-z][A-Za-z0-9+.\-]*):")]
    private static partial Regex Scheme();

    [GeneratedRegex(@"[\u0002-\u0004]")]
    private static partial Regex Marks();

    [GeneratedRegex(@"\u0002([^\u0002-\u0004]*)\u0003([0-9]+)\u0004")]
    private static partial Regex MarkedLink();

    [GeneratedRegex(@"\[([^\[\]]+)\]\(((?:https?://|mailto:)[^\s()]+)\)|https?://[^\s<>""]+", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex LinkPattern();

    public static string RichText(string html, Uri baseUrl)
    {
        var links = new List<string>();
        var marked = Anchor().Replace(Marks().Replace(html, ""), m =>
        {
            var inner = m.Groups[2].Value;
            if (Address(m.Groups[1].Value, baseUrl) is not { } url) return inner;
            links.Add(url);
            var title = AnyTag().Replace(inner, "").Replace("<", "&lt;");
            var before = title.Length > 0 && char.IsWhiteSpace(title[0]) ? " " : "";
            var after = title.Length > 0 && char.IsWhiteSpace(title[^1]) ? " " : "";
            return before + "\u0002" + title.Trim() + "\u0003" + (links.Count - 1).ToString(CultureInfo.InvariantCulture) + "\u0004" + after;
        });
        var text = MarkedLink().Replace(PlainText(marked), m =>
        {
            var url = links[int.Parse(m.Groups[2].Value, CultureInfo.InvariantCulture)];
            var title = Whitespace().Replace(m.Groups[1].Value, " ").Trim();
            if (title.Length == 0) title = url;
            return $"[{title.Replace('[', '(').Replace(']', ')')}]({url})";
        });
        return Marks().Replace(text, "");
    }

    private static string? Address(string attributes, Uri baseUrl)
    {
        foreach (Match m in Attribute().Matches(attributes))
        {
            if (!m.Groups[1].Value.Equals("href", StringComparison.OrdinalIgnoreCase)) continue;
            var raw = WebUtility.HtmlDecode(m.Groups[2].Value + m.Groups[3].Value + m.Groups[4].Value).Trim();
            if (Resolved(raw, baseUrl) is not { } url) return null;
            return Regex.Replace(url, @"\s", "%20").Replace("(", "%28").Replace(")", "%29");
        }
        return null;
    }

    private static string? Resolved(string raw, Uri baseUrl)
    {
        if (raw.Length == 0) return null;
        if (Scheme().Match(raw) is { Success: true } scheme)
        {
            var allowed = scheme.Groups[1].Value.ToLowerInvariant() is "http" or "https" or "mailto";
            return allowed && Uri.TryCreate(raw, UriKind.Absolute, out _) ? raw : null;
        }
        if (!baseUrl.IsAbsoluteUri) return null;
        var full = raw.StartsWith("//", StringComparison.Ordinal)
            ? baseUrl.Scheme + ":" + raw
            : baseUrl.GetLeftPart(UriPartial.Authority) + (raw[0] == '/' ? "" : "/") + raw;
        return Uri.TryCreate(full, UriKind.Absolute, out var url) ? url.AbsoluteUri : null;
    }

    public static List<JiraTextPart> Parts(string text)
    {
        var output = new List<JiraTextPart>();
        var last = 0;
        foreach (Match m in LinkPattern().Matches(text))
        {
            var titled = m.Groups[1].Success;
            var url = titled ? m.Groups[2].Value : TrimAddress(m.Value);
            if (!Uri.TryCreate(url, UriKind.Absolute, out _)) continue;
            if (m.Index > last) output.Add(new JiraTextPart(text[last..m.Index], null));
            output.Add(new JiraTextPart(titled ? m.Groups[1].Value : url, url));
            last = m.Index + (titled ? m.Length : url.Length);
        }
        if (last < text.Length) output.Add(new JiraTextPart(text[last..], null));
        return output;
    }

    private static string TrimAddress(string raw)
    {
        var url = raw;
        while (true)
        {
            var next = url.TrimEnd('.', ',', ';', ':', '!', '?');
            if (!next.Contains('(')) next = next.TrimEnd(')');
            if (next.Length == url.Length) return url;
            url = next;
        }
    }

    private static string CollapseWhitespace(string html)
    {
        var sb = new StringBuilder();
        var last = 0;
        foreach (Match m in PreBlock().Matches(html))
        {
            sb.Append(Whitespace().Replace(html[last..m.Index], " "));
            sb.Append(m.Value.Replace('\n', '\u0001'));
            last = m.Index + m.Length;
        }
        sb.Append(Whitespace().Replace(html[last..], " "));
        return sb.ToString();
    }

    public static DateTimeOffset? Date(string? raw)
    {
        if (string.IsNullOrEmpty(raw)) return null;
        var fixedOffset = OffsetPattern().Replace(raw, "$1:$2");
        return DateTimeOffset.TryParse(fixedOffset, CultureInfo.InvariantCulture, DateTimeStyles.None, out var d) ? d : null;
    }
}

public static class JiraAuth
{
    public static string Authorization(string email, string token) =>
        string.IsNullOrEmpty(email) ? $"Bearer {token}" : "Basic " + Convert.ToBase64String(Encoding.UTF8.GetBytes($"{email}:{token}"));

    private static readonly string[] UiPaths = { "/browse/", "/secure/", "/projects/", "/issues/", "/rest/", "/plugins/", "/servicedesk/" };

    public static Uri? BaseUrl(string? site)
    {
        var s = (site ?? "").Trim();
        if (s.Length == 0) return null;
        if (!s.StartsWith("http", StringComparison.OrdinalIgnoreCase)) s = "https://" + s;
        if (!Uri.TryCreate(s, UriKind.Absolute, out var url) || url.Scheme != Uri.UriSchemeHttps || string.IsNullOrEmpty(url.Host)) return null;
        var path = url.AbsolutePath;
        if (url.Host.EndsWith(".atlassian.net", StringComparison.OrdinalIgnoreCase)) path = "";
        else
        {
            foreach (var marker in UiPaths)
            {
                var i = path.IndexOf(marker, StringComparison.Ordinal);
                if (i >= 0) path = path[..i];
            }
        }
        path = path.TrimEnd('/');
        return new Uri($"https://{url.Authority}{path}");
    }

    public static string BaseString(Uri url) => url.GetLeftPart(UriPartial.Path).TrimEnd('/');
}

public sealed partial class JiraClient
{
    private const int ChildPages = 5;
    private const int ChildPageSize = 100;
    private const string WebPage = "Jira sent a web page instead of data. Check the address: it should be just your site, like acme.atlassian.net.";
    private static readonly HttpClient SharedHttp = new() { Timeout = TimeSpan.FromSeconds(30) };

    public Uri Base { get; }
    public string Authorization { get; }
    private readonly HttpClient http;

    public JiraClient(Uri baseUrl, string authorization, HttpClient? http = null)
    {
        Base = baseUrl;
        Authorization = authorization;
        this.http = http ?? SharedHttp;
    }

    private async Task<byte[]> Request(string path, CancellationToken ct = default) =>
        (await Send(path, HttpMethod.Get, null, true, ct).ConfigureAwait(false)).Data;

    private async Task<(int Status, byte[] Data)> Send(string path, HttpMethod method, JsonObject? body, bool hint, CancellationToken ct)
    {
        if (!Uri.TryCreate(JiraAuth.BaseString(Base) + path, UriKind.Absolute, out var url) || url.Host != Base.Host || url.Scheme != Uri.UriSchemeHttps)
            throw new ApiException("Invalid Jira address");
        using var req = new HttpRequestMessage(method, url);
        req.Headers.TryAddWithoutValidation("Authorization", Authorization);
        req.Headers.Accept.ParseAdd("application/json");
        req.Headers.TryAddWithoutValidation("X-Atlassian-Token", "no-check");
        req.Headers.UserAgent.ParseAdd(AppInfo.UserAgent);
        if (body is not null) req.Content = new StringContent(LineBreaks.Payload(body), Encoding.UTF8, "application/json");
        using var response = await http.SendAsync(req, ct).ConfigureAwait(false);
        var data = await response.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
        var status = (int)response.StatusCode;
        if (status is >= 200 and < 300) return (status, data);
        throw Failure(status, data, response.ReasonPhrase, hint);
    }

    public static ApiException Failure(int status, byte[] data, string? reason = null, bool hint = true)
    {
        string? message = null;
        string? missing = null;
        try
        {
            if (data.Length > 0 && JsonNode.Parse(data) is JsonObject o)
            {
                message = Texts(o.Arr("errorMessages")).FirstOrDefault();
                var fields = string.Join(" ", Texts(o.Obj("errors")?.Select(e => e.Value)));
                if (message is null && fields.Length > 0) missing = hint ? fields + " Finish this change in Jira." : fields;
                message ??= o.Str("message");
            }
        }
        catch (JsonException)
        {
        }
        return status switch
        {
            401 => new ApiException("Jira rejected the credentials (401). Check the email and API token.", 401),
            403 => new ApiException(message ?? "No permission in Jira (403)", 403),
            404 => new ApiException(message ?? "Not found in Jira (404)", 404),
            < 500 when missing is not null => new ApiException(missing, status),
            _ => new ApiException($"Jira {status}: {message ?? reason ?? "error"}", status)
        };
    }

    private static IEnumerable<string> Texts(IEnumerable<JsonNode?>? nodes) =>
        (nodes ?? Enumerable.Empty<JsonNode?>()).Select(n => n is JsonValue v && v.TryGetValue<string>(out var s) ? s.Trim() : "").Where(s => s.Length > 0);

    private static JsonObject Parse(byte[] data)
    {
        try
        {
            if (JsonNode.Parse(data) is JsonObject o) return o;
        }
        catch (JsonException)
        {
        }
        throw new ApiException(WebPage);
    }

    public async Task<string> Myself(CancellationToken ct = default)
    {
        var o = Parse(await Request("/rest/api/2/myself", ct).ConfigureAwait(false));
        return o.Str("displayName") ?? o.Str("name") ?? "Jira";
    }

    public async Task<JiraIssue> Issue(string key, CancellationToken ct = default)
    {
        const string fields = "summary,status,issuetype,priority,assignee,reporter,description,updated,labels,parent,subtasks,issuelinks,attachment";
        var o = Parse(await Request($"/rest/api/2/issue/{Uri.EscapeDataString(key)}?fields={fields}&expand=renderedFields", ct).ConfigureAwait(false));
        if (string.IsNullOrEmpty(o.Str("key")) || o.Obj("fields") is null) throw ApiException.Unreadable("Jira", new JsonException("The work item has no key or fields"));
        return ParseIssue(o, Base);
    }

    public async Task<JiraChildren> Children(string key, CancellationToken ct = default)
    {
        if (!JiraLinks.IsKey(key)) throw new ApiException("Invalid Jira key");
        const string fields = "summary,status,issuetype,priority,assignee,updated,parent";
        var jql = Uri.EscapeDataString($"parent = \"{key}\" ORDER BY created ASC");
        var query = $"jql={jql}&fields={fields}&maxResults={ChildPageSize}";
        var issues = new List<JiraIssue>();
        string? token = null;
        for (var page = 0; page < ChildPages; page++)
        {
            JsonObject o;
            try
            {
                var next = token is null ? "" : "&nextPageToken=" + Uri.EscapeDataString(token);
                o = Parse(await Request($"/rest/api/3/search/jql?{query}{next}", ct).ConfigureAwait(false));
            }
            catch (ApiException e) when (page == 0 && e.Status is 404 or 405 or 410)
            {
                return await OlderChildren(query, ct).ConfigureAwait(false);
            }
            issues.AddRange(ParseIssues(o.Arr("issues"), Base));
            var isLast = o.Bool("isLast");
            token = o.Str("nextPageToken");
            if (isLast == true || string.IsNullOrEmpty(token)) return new JiraChildren(issues, isLast == false, false);
        }
        return new JiraChildren(issues, true, false);
    }

    private async Task<JiraChildren> OlderChildren(string query, CancellationToken ct)
    {
        var issues = new List<JiraIssue>();
        var start = 0;
        for (var page = 0; page < ChildPages; page++)
        {
            var from = start == 0 ? "" : $"&startAt={start}";
            var o = Parse(await Request($"/rest/api/2/search?{query}{from}", ct).ConfigureAwait(false));
            var values = o.Arr("issues");
            var count = values?.Count ?? 0;
            issues.AddRange(ParseIssues(values, Base));
            start += count;
            if (count == 0 || start >= (o.Int("total") ?? start)) return new JiraChildren(issues, false, false);
        }
        return new JiraChildren(issues, true, false);
    }

    public async Task<List<JiraTransition>> Transitions(string key, CancellationToken ct = default)
    {
        var o = Parse(await Request($"/rest/api/2/issue/{Uri.EscapeDataString(key)}/transitions?expand=transitions.fields", ct).ConfigureAwait(false));
        return ParseTransitions(o);
    }

    public async Task<List<string>> ProjectKeys(CancellationToken ct = default)
    {
        var keys = new List<string>();
        var start = 0;
        try
        {
            while (true)
            {
                var o = Parse(await Request($"/rest/api/3/project/search?startAt={start}&maxResults=50", ct).ConfigureAwait(false));
                var values = o.Arr("values").Objects().ToList();
                keys.AddRange(values.Select(v => v.Str("key")).OfType<string>());
                var total = o.Int("total") ?? keys.Count;
                start += values.Count;
                if (values.Count == 0 || o.Bool("isLast") == true || start >= total || start > 5000) break;
            }
            return keys;
        }
        catch (ApiException e) when (e.Status == 404)
        {
            var data = await Request("/rest/api/2/project", ct).ConfigureAwait(false);
            try
            {
                return JsonNode.Parse(data) is JsonArray list ? list.OfType<JsonObject>().Select(v => v.Str("key")).OfType<string>().ToList() : new List<string>();
            }
            catch (JsonException)
            {
                return new List<string>();
            }
        }
    }

    public Task Transition(string key, string id, JsonObject? fields = null, CancellationToken ct = default)
    {
        var body = new JsonObject { ["transition"] = new JsonObject { ["id"] = id } };
        if (fields is { Count: > 0 }) body["fields"] = fields.DeepClone();
        return Write($"/rest/api/2/issue/{Uri.EscapeDataString(key)}/transitions", HttpMethod.Post, body, hint: fields is not { Count: > 0 }, ct: ct);
    }

    public static List<JiraTransition> ParseTransitions(JsonObject o)
    {
        var output = new List<JiraTransition>();
        foreach (var t in o.Arr("transitions").Objects())
        {
            if (Id(t, "id") is not { } id || t.Str("name") is not { } name) continue;
            var to = t.Obj("to");
            output.Add(new JiraTransition(id, name, to.Str("name") ?? name, to.Obj("statusCategory").Str("key") ?? "", Id(to, "id"), ParseFields(t.Obj("fields"))));
        }
        return output;
    }

    public static JiraIssue ParseIssue(JsonObject o, Uri baseUrl)
    {
        var key = o.Str("key") ?? "";
        var f = o.Obj("fields") ?? new JsonObject();
        var status = f.Obj("status");
        var rendered = o.Obj("renderedFields").Str("description");
        var assignee = f.Obj("assignee");
        var parent = f.Obj("parent");
        var type = f.Obj("issuetype");
        return new JiraIssue(
            key,
            f.Str("summary") ?? "",
            status.Str("name") ?? "",
            status.Obj("statusCategory").Str("key") ?? "",
            type.Str("name"),
            f.Obj("priority").Str("name"),
            assignee.Str("displayName"),
            assignee.Obj("avatarUrls").Str("48x48"),
            f.Obj("reporter").Str("displayName"),
            rendered is not null ? JiraText.RichText(rendered, baseUrl) : f.Str("description") ?? "",
            JiraAuth.BaseString(baseUrl) + "/browse/" + key,
            JiraText.Date(f.Str("updated")),
            parent.Str("key"),
            parent.Obj("fields").Str("summary"),
            Parent: ParseRelated(parent, baseUrl),
            Subtasks: ParseIssues(f.Arr("subtasks"), baseUrl),
            Links: ParseLinks(f.Arr("issuelinks"), baseUrl),
            IsSubtask: type.Bool("subtask") ?? type.Str("name")?.Contains("sub", StringComparison.OrdinalIgnoreCase) == true,
            StatusId: Id(status, "id"),
            Labels: f.Arr("labels") is { } labels ? labels.Strings().ToList() : null,
            AssigneePerson: ParsePerson(assignee),
            Attachments: f.Arr("attachment").Objects().Select(a => a.Str("filename")).OfType<string>().ToList() is { Count: > 0 } files ? files : null);
    }

    private static JiraIssue? ParseRelated(JsonObject? o, Uri baseUrl) =>
        o is not null && !string.IsNullOrEmpty(o.Str("key")) ? ParseIssue(o, baseUrl) : null;

    private static List<JiraIssue> ParseIssues(JsonArray? list, Uri baseUrl) =>
        list.Objects().Select(o => ParseRelated(o, baseUrl)).OfType<JiraIssue>().ToList();

    private static List<JiraIssueLink> ParseLinks(JsonArray? list, Uri baseUrl)
    {
        var output = new List<JiraIssueLink>();
        foreach (var entry in list.Objects())
        {
            var outward = ParseRelated(entry.Obj("outwardIssue"), baseUrl);
            if ((outward ?? ParseRelated(entry.Obj("inwardIssue"), baseUrl)) is not { } issue) continue;
            var type = entry.Obj("type");
            var names = new[] { type.Str(outward is not null ? "outward" : "inward"), type.Str("name") };
            output.Add(new JiraIssueLink(names.FirstOrDefault(n => !string.IsNullOrWhiteSpace(n)) ?? "relates to", issue));
        }
        return output;
    }
}

public sealed class JiraConnections
{
    public const string LegacyTokenKey = "jira-token";
    private const string ListKey = "jira.connections";
    private const string OrgKey = "jira.overrides.org";
    private const string RepoKey = "jira.overrides.repo";
    private const string LearnedKey = "jira.learned";
    private const string LegacySiteKey = "jira.site";
    private const string LegacyEmailKey = "jira.email";
    private const string LegacyNameKey = "jira.name";
    private const string LegacyHasTokenKey = "jira.hasToken";
    private const string LinksPrefix = "jira.links.";
    private const string HiddenPrefix = "jira.hidden.";
    public static readonly TimeSpan CacheLifetime = TimeSpan.FromSeconds(60);
    public static readonly TimeSpan ProjectsMaxAge = TimeSpan.FromMinutes(10);

    private readonly Settings settings;
    private readonly ICredentialVault vault;
    private readonly HttpClient? http;
    private readonly Func<DateTimeOffset> now;
    private readonly object gate = new();
    private List<JiraConnection> connections;
    private Dictionary<string, string> orgOverrides;
    private Dictionary<string, string> repoOverrides;
    private Dictionary<string, string> learned;
    private readonly Dictionary<string, string?> tokens = new();
    private readonly Dictionary<string, Dictionary<string, (JiraIssue Issue, DateTimeOffset At)>> cache = new();

    public event Action? Changed;

    public event Action<string>? Forgotten;

    public JiraConnections(Settings settings, ICredentialVault vault, HttpClient? http = null, Func<DateTimeOffset>? now = null)
    {
        this.settings = settings;
        this.vault = vault;
        this.http = http;
        this.now = now ?? (() => DateTimeOffset.Now);
        connections = settings.GetObject<List<JiraConnection>>(ListKey) ?? new();
        orgOverrides = settings.GetObject<Dictionary<string, string>>(OrgKey) ?? new();
        repoOverrides = settings.GetObject<Dictionary<string, string>>(RepoKey) ?? new();
        learned = settings.GetObject<Dictionary<string, string>>(LearnedKey) ?? new();
        MigrateLegacy();
    }

    public static string TokenKey(string id) => $"jira-token.{id}";

    public static string NewId() => Guid.NewGuid().ToString().ToLowerInvariant();

    public static string ShortName(string host)
    {
        var first = host.Split('.').FirstOrDefault(p => p.Length > 0) ?? host;
        return first.Length == 0 ? "Jira" : char.ToUpperInvariant(first[0]) + first[1..];
    }

    public static string ProjectKey(string issueKey)
    {
        var i = issueKey.IndexOf('-');
        return (i > 0 ? issueKey[..i] : issueKey).ToUpperInvariant();
    }

    private void MigrateLegacy()
    {
        if (connections.Count > 0 || settings.Contains(ListKey)) return;
        var site = settings.GetString(LegacySiteKey);
        if (string.IsNullOrWhiteSpace(site)) return;
        var token = vault.Load(LegacyTokenKey);
        if (string.IsNullOrEmpty(token)) return;
        var id = NewId();
        try
        {
            vault.Save(TokenKey(id), token);
        }
        catch
        {
            return;
        }
        var name = JiraAuth.BaseUrl(site)?.Host is { } host ? ShortName(host) : "Jira";
        connections = new List<JiraConnection> { new() { Id = id, Name = name, Site = site.Trim(), Email = settings.GetString(LegacyEmailKey) ?? "", DisplayName = settings.GetString(LegacyNameKey) } };
        tokens[id] = token;
        Save();
        vault.Delete(LegacyTokenKey);
        settings.Remove(LegacyHasTokenKey);
        RefreshProjects(id).Forget();
    }

    public List<JiraConnection> Connections
    {
        get
        {
            lock (gate) return connections.Select(c => c.Copy()).ToList();
        }
    }

    public Dictionary<string, string> OrgOverrides
    {
        get
        {
            lock (gate) return new Dictionary<string, string>(orgOverrides);
        }
    }

    public Dictionary<string, string> RepoOverrides
    {
        get
        {
            lock (gate) return new Dictionary<string, string>(repoOverrides);
        }
    }

    public bool IsConfigured
    {
        get
        {
            lock (gate) return connections.Count > 0;
        }
    }

    public bool HasSeveral
    {
        get
        {
            lock (gate) return connections.Count > 1;
        }
    }

    public JiraConnection? Connection(string? id)
    {
        if (id is null) return null;
        lock (gate) return connections.FirstOrDefault(c => c.Id == id)?.Copy();
    }

    public string? Token(string id)
    {
        lock (gate)
        {
            if (tokens.TryGetValue(id, out var cached) && cached is not null) return cached;
        }
        var value = vault.Load(TokenKey(id));
        lock (gate) tokens[id] = value;
        return value;
    }

    public JiraClient? Client(string? id)
    {
        if (Connection(id) is not { } c || c.BaseUrl is not { } baseUrl || Token(c.Id) is not { Length: > 0 } token) return null;
        return new JiraClient(baseUrl, JiraAuth.Authorization(c.Email, token), http);
    }

    public JiraClient? ClientFor(JiraIssue issue) =>
        Client(issue.ConnectionId) is { } client && JiraAuth.BaseString(client.Base) == issue.SiteBase ? client : null;

    public async Task<JiraConnection> Add(string name, string site, string email, string token, CancellationToken ct = default)
    {
        var id = NewId();
        var connection = await Validated(id, name, site, email, token, ct).ConfigureAwait(false);
        lock (gate) connections.Add(connection);
        Save();
        await RefreshProjects(id, ct).ConfigureAwait(false);
        return Connection(id) ?? connection;
    }

    public async Task Update(string id, string name, string site, string email, string? token, CancellationToken ct = default)
    {
        if (Connection(id) is not { } existing) return;
        var t = token?.Trim();
        var secret = !string.IsNullOrEmpty(t) ? t : Token(id) ?? "";
        var updated = await Validated(id, name, site, email, secret, ct).ConfigureAwait(false);
        updated.ProjectKeys = existing.ProjectKeys;
        updated.ProjectsUpdated = existing.ProjectsUpdated;
        lock (gate)
        {
            var index = connections.FindIndex(c => c.Id == id);
            if (index < 0) return;
            connections[index] = updated;
            cache.Remove(id);
        }
        if (updated.Site != existing.Site || updated.Email != existing.Email) Forgotten?.Invoke(id);
        Save();
        await RefreshProjects(id, ct).ConfigureAwait(false);
    }

    public void Remove(string id)
    {
        vault.Delete(TokenKey(id));
        lock (gate)
        {
            tokens.Remove(id);
            cache.Remove(id);
            connections.RemoveAll(c => c.Id == id);
            orgOverrides = orgOverrides.Where(kv => kv.Value != id).ToDictionary(kv => kv.Key, kv => kv.Value);
            repoOverrides = repoOverrides.Where(kv => kv.Value != id).ToDictionary(kv => kv.Key, kv => kv.Value);
            learned = learned.Where(kv => kv.Value != id).ToDictionary(kv => kv.Key, kv => kv.Value);
        }
        Forgotten?.Invoke(id);
        Save();
    }

    private async Task<JiraConnection> Validated(string id, string name, string site, string email, string token, CancellationToken ct)
    {
        var mail = email.Trim();
        var secret = token.Trim();
        if (JiraAuth.BaseUrl(site) is not { } baseUrl) throw new ApiException("Enter your Jira address, for example acme.atlassian.net");
        if (secret.Length == 0) throw new ApiException("Enter an API token");
        var client = new JiraClient(baseUrl, JiraAuth.Authorization(mail, secret), http);
        var me = await client.Myself(ct).ConfigureAwait(false);
        vault.Save(TokenKey(id), secret);
        lock (gate) tokens[id] = secret;
        var label = name.Trim();
        return new JiraConnection { Id = id, Name = label.Length == 0 ? ShortName(baseUrl.Host) : label, Site = JiraAuth.BaseString(baseUrl), Email = mail, DisplayName = me };
    }

    public async Task RefreshProjects(string id, CancellationToken ct = default)
    {
        if (Client(id) is not { } client) return;
        List<string> keys;
        try
        {
            keys = await client.ProjectKeys(ct).ConfigureAwait(false);
        }
        catch
        {
            return;
        }
        lock (gate)
        {
            if (connections.FirstOrDefault(c => c.Id == id) is not { } c) return;
            c.ProjectKeys = keys.Distinct().OrderBy(k => k, StringComparer.Ordinal).ToList();
            c.ProjectsUpdated = now();
        }
        Save();
    }

    public async Task RefreshAllProjects(TimeSpan olderThan, CancellationToken ct = default)
    {
        var stamp = now();
        foreach (var c in Connections)
            if (stamp - (c.ProjectsUpdated ?? DateTimeOffset.MinValue) >= olderThan)
                await RefreshProjects(c.Id, ct).ConfigureAwait(false);
    }

    public static (string Id, JiraRouteSource Source)? Route(string issueKey, RepoRef? repo, IReadOnlyList<JiraConnection> connections, IReadOnlyDictionary<string, string> orgOverrides, IReadOnlyDictionary<string, string> repoOverrides, IReadOnlyDictionary<string, string> learned)
    {
        var ids = connections.Select(c => c.Id).ToHashSet();
        if (repo is not null)
        {
            if (repoOverrides.TryGetValue(repo.Full.ToLowerInvariant(), out var r) && ids.Contains(r)) return (r, JiraRouteSource.RepoOverride);
            if (orgOverrides.TryGetValue(repo.Owner.ToLowerInvariant(), out var o) && ids.Contains(o)) return (o, JiraRouteSource.OrgOverride);
        }
        var project = ProjectKey(issueKey);
        var owners = connections.Where(c => c.ProjectKeys.Contains(project)).ToList();
        if (owners.Count == 1) return (owners[0].Id, JiraRouteSource.Project);
        if (learned.TryGetValue(project, out var l) && ids.Contains(l) && (owners.Count == 0 || owners.Any(c => c.Id == l))) return (l, JiraRouteSource.Learned);
        if (connections.Count == 1) return (connections[0].Id, JiraRouteSource.Only);
        return null;
    }

    public (string Id, JiraRouteSource Source)? Route(string issueKey, RepoRef? repo)
    {
        lock (gate) return Route(issueKey, repo, connections, orgOverrides, repoOverrides, learned);
    }

    public string? Resolve(string issueKey, RepoRef? repo) => Route(issueKey, repo)?.Id;

    public (string? Repo, string? Org) Override(RepoRef repo)
    {
        lock (gate) return (repoOverrides.GetValueOrDefault(repo.Full.ToLowerInvariant()), orgOverrides.GetValueOrDefault(repo.Owner.ToLowerInvariant()));
    }

    public string Signature(IEnumerable<string> keys, RepoRef repo)
    {
        var (repoRule, orgRule) = Override(repo);
        var sites = Connections.Select(c => $"{c.Id} {c.Site} {c.Email} {Token(c.Id)?.GetHashCode()}");
        return string.Join("\n", sites.Prepend($"{string.Join(",", keys)} {repoRule} {orgRule}"));
    }

    public void SetRepoOverride(string? id, RepoRef repo) => SetRepoOverride(id, repo.Full);

    public void SetRepoOverride(string? id, string full)
    {
        lock (gate)
        {
            if (id is null) repoOverrides.Remove(full.ToLowerInvariant());
            else repoOverrides[full.ToLowerInvariant()] = id;
        }
        Save();
    }

    public void SetOrgOverride(string? id, string org)
    {
        lock (gate)
        {
            if (id is null) orgOverrides.Remove(org.ToLowerInvariant());
            else orgOverrides[org.ToLowerInvariant()] = id;
        }
        Save();
    }

    public string? ConnectionForRepo(RepoRef repo)
    {
        lock (gate)
        {
            var ids = connections.Select(c => c.Id).ToHashSet();
            if (repoOverrides.TryGetValue(repo.Full.ToLowerInvariant(), out var r) && ids.Contains(r)) return r;
            if (orgOverrides.TryGetValue(repo.Owner.ToLowerInvariant(), out var o) && ids.Contains(o)) return o;
            return connections.Count == 1 ? connections[0].Id : null;
        }
    }

    public async Task<JiraIssue> FetchIssue(string key, RepoRef? repo, bool useCache = true, CancellationToken ct = default)
    {
        if (useCache && CachedIssue(key, repo) is { } hit) return hit;
        var started = now();
        if (Resolve(key, repo) is { } routed && Client(routed) is { } client)
        {
            var issue = (await client.Issue(key, ct).ConfigureAwait(false)).WithConnection(routed);
            Remember(issue, started);
            return issue;
        }
        Exception last = new ApiException(IsConfigured ? $"No Jira connection has {key}" : "Connect Jira in Settings first");
        foreach (var c in Connections)
        {
            if (Client(c.Id) is not { } each) continue;
            try
            {
                var issue = (await each.Issue(key, ct).ConfigureAwait(false)).WithConnection(c.Id);
                lock (gate) learned[ProjectKey(key)] = c.Id;
                Save(notify: false);
                Remember(issue, started);
                return issue;
            }
            catch (Exception e) when (e is not OperationCanceledException)
            {
                last = e;
            }
        }
        throw last;
    }

    public async Task<JiraDetail> LoadDetail(JiraIssue target, string? preferred, CancellationToken ct = default)
    {
        var started = now();
        var candidates = JiraLinks.Candidates(target, preferred, Connections);
        if (candidates.Count == 0) return new JiraDetail(JiraDetailState.NoAccess, null, null, false);
        if (!JiraLinks.IsKey(target.Key)) return new JiraDetail(JiraDetailState.NoAccess, null, null, true);
        string? failure = null;
        foreach (var c in candidates)
        {
            ct.ThrowIfCancellationRequested();
            try
            {
                if (Client(c.Id) is not { } client)
                {
                    failure ??= $"{c.Name} has no token. Reconnect it in Settings → Jira.";
                    continue;
                }
                var issue = (await client.Issue(target.Key, ct).ConfigureAwait(false)).WithConnection(c.Id);
                Remember(issue, started);
                return new JiraDetail(JiraDetailState.Loaded, issue, null, true);
            }
            catch (Exception e)
            {
                ct.ThrowIfCancellationRequested();
                if (e is ApiException { Status: 403 or 404 }) continue;
                failure ??= Explain(e, c.Host);
            }
        }
        return new JiraDetail(failure is null ? JiraDetailState.NoAccess : JiraDetailState.Failed, null, failure, true);
    }

    public static string Explain(Exception error, string host) => error switch
    {
        ApiException { Status: 429 } => "Jira rate limit reached. Try again in a minute.",
        ApiException { Status: >= 500 } => "Jira isn’t responding properly right now. Try again in a minute.",
        ApiException e => e.Message,
        JiraUnansweredException => error.Message,
        HttpRequestException or OperationCanceledException or IOException => $"Couldn’t reach {host}. Check your connection and try again.",
        _ => ApiException.Unreadable("Jira", error).Message
    };

    public async Task<JiraChildren> LoadChildren(JiraIssue loaded, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        try
        {
            if (ClientFor(loaded) is { } client)
            {
                var children = await client.Children(loaded.Key, ct).ConfigureAwait(false);
                var issues = children.Issues.Select(i => i.WithConnection(loaded.ConnectionId));
                return children with { Issues = JiraFamily.Merge(issues, loaded.Subtasks) };
            }
        }
        catch (Exception)
        {
            ct.ThrowIfCancellationRequested();
        }
        return new JiraChildren(JiraFamily.Merge(Enumerable.Empty<JiraIssue>(), loaded.Subtasks), false, true);
    }

    public JiraIssue? CachedIssue(string key, RepoRef? repo)
    {
        var ids = Resolve(key, repo) is { } id ? new List<string> { id } : Connections.Select(c => c.Id).ToList();
        lock (gate)
        {
            foreach (var each in ids)
                if (cache.TryGetValue(each, out var map) && map.TryGetValue(key, out var hit) && now() - hit.At < CacheLifetime) return hit.Issue;
        }
        return null;
    }

    private void Remember(JiraIssue issue, DateTimeOffset started)
    {
        if (issue.ConnectionId is not { } id || Connection(id)?.BaseUrl is not { } site || JiraAuth.BaseString(site) != issue.SiteBase) return;
        lock (gate)
        {
            if (!cache.TryGetValue(id, out var map)) cache[id] = map = new();
            if (!map.TryGetValue(issue.Key, out var known) || known.At <= started) map[issue.Key] = (issue, started);
        }
    }

    public void Remember(JiraIssue issue)
    {
        if (issue.ConnectionId is not { } id) return;
        lock (gate)
        {
            if (!cache.TryGetValue(id, out var map)) cache[id] = map = new();
            map[issue.Key] = (issue, now());
        }
    }

    public void ClearCache()
    {
        lock (gate) cache.Clear();
    }

    public string Names(IEnumerable<JiraIssue> issues)
    {
        var list = Connections;
        if (list.Count == 1) return list[0].Host;
        var names = issues.Select(i => Connection(i.ConnectionId)?.Name).OfType<string>().Distinct().ToList();
        return string.Join(", ", names);
    }

    private void Save(bool notify = true)
    {
        lock (gate)
        {
            settings.Set(ListKey, connections);
            settings.Set(OrgKey, orgOverrides);
            settings.Set(RepoKey, repoOverrides);
            settings.Set(LearnedKey, learned);
        }
        if (notify) Changed?.Invoke();
    }

    public List<string> LinkedKeys(string prUrl) => settings.GetObject<List<string>>(LinksPrefix + prUrl) ?? new List<string>();

    public void SetLinkedKeys(string prUrl, List<string> keys)
    {
        if (keys.Count == 0) settings.Remove(LinksPrefix + prUrl);
        else settings.Set(LinksPrefix + prUrl, keys);
        Changed?.Invoke();
    }

    public List<string> HiddenKeys(string prUrl) => settings.GetObject<List<string>>(HiddenPrefix + prUrl) ?? new List<string>();

    public void SetHiddenKeys(string prUrl, List<string> keys)
    {
        if (keys.Count == 0) settings.Remove(HiddenPrefix + prUrl);
        else settings.Set(HiddenPrefix + prUrl, keys);
        Changed?.Invoke();
    }

    public void Hide(string prUrl, string key)
    {
        var hidden = HiddenKeys(prUrl);
        if (hidden.Contains(key)) return;
        hidden.Add(key);
        SetHiddenKeys(prUrl, hidden);
    }

    public void ShowHidden(string prUrl) => SetHiddenKeys(prUrl, new List<string>());

    public string? Link(string prUrl, string manual)
    {
        if (JiraKeys.Normalize(manual) is not { } key) return null;
        var hidden = HiddenKeys(prUrl);
        if (hidden.Remove(key)) SetHiddenKeys(prUrl, hidden);
        var linked = LinkedKeys(prUrl);
        if (!linked.Contains(key)) linked.Insert(0, key);
        SetLinkedKeys(prUrl, linked);
        return key;
    }

    public void Unlink(string prUrl, string key) => SetLinkedKeys(prUrl, LinkedKeys(prUrl).Where(k => k != key).ToList());

    public List<string> Keys(PullRequestDetail pr) => JiraKeys.ForPullRequest(LinkedKeys(pr.Url), pr.Title, pr.HeadRefName, pr.Body, HiddenKeys(pr.Url));

    public bool ShowsTab(PullRequestDetail pr) => IsConfigured || Keys(pr).Count > 0;
}

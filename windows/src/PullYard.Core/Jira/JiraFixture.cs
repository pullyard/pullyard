using System.Net;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using PullYard.Core.Auth;
using PullYard.Core.Util;

namespace PullYard.Core.Jira;

public sealed partial class JiraFixture : HttpMessageHandler
{
    private readonly Dictionary<string, (int Status, string Body)> replies = new();

    [GeneratedRegex(@"[?&]jql=([^&]*)")]
    private static partial Regex Jql();

    [GeneratedRegex(@"[?&]state=([^&]*)")]
    private static partial Regex State();

    [GeneratedRegex(@"^parent = ""([^""]+)""")]
    private static partial Regex ParentClause();

    public JiraFixture(string path) : this(JsonNode.Parse(File.ReadAllText(path)) as JsonObject ?? new JsonObject())
    {
    }

    internal JiraFixture(JsonObject entries)
    {
        foreach (var (key, entry) in entries)
            replies[key.Contains(' ') ? key : "GET " + key] = (entry.Int("status") ?? 200, Body(entry as JsonObject));
    }

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var reply = request.RequestUri is { } url ? Reply(request.Method.Method, url) : (Status: 404, Body: "{}");
        return Task.FromResult(new HttpResponseMessage((HttpStatusCode)reply.Status)
        {
            RequestMessage = request,
            Content = new StringContent(reply.Body, Encoding.UTF8, "application/json")
        });
    }

    private static string Body(JsonObject? entry)
    {
        if (entry is null || !entry.TryGetPropertyValue("body", out var body)) return "{}";
        return body?.ToJsonString() ?? "";
    }

    private (int Status, string Body) Reply(string method, Uri url)
    {
        var state = State().Match(Uri.UnescapeDataString(url.Query));
        if (state.Success && replies.TryGetValue($"{method} {url.AbsolutePath}?state={state.Groups[1].Value}", out var filtered)) return filtered;
        return replies.TryGetValue($"{method} {Key(url)}", out var known) ? known : (404, "{}");
    }

    private static string Key(Uri url)
    {
        if (url.AbsolutePath is not ("/rest/api/3/search/jql" or "/rest/api/2/search")) return url.AbsolutePath;
        var jql = Uri.UnescapeDataString(Jql().Match(url.Query).Groups[1].Value);
        return "children:" + ParentClause().Match(jql).Groups[1].Value;
    }
}

public sealed class JiraFixtureVault : ICredentialVault
{
    private readonly Dictionary<string, string> values = new();

    public string? Load(string key)
    {
        lock (values) return values.GetValueOrDefault(key);
    }

    public void Save(string key, string value)
    {
        lock (values) values[key] = value;
    }

    public bool Delete(string key)
    {
        lock (values) values.Remove(key);
        return true;
    }
}

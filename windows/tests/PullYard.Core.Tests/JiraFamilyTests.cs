using System.Net;
using System.Text.Json.Nodes;
using PullYard.Core.Api;
using PullYard.Core.Jira;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

internal static class JiraSamples
{
    public static readonly Uri Acme = new("https://acme.atlassian.net");

    public const string Full = """
    {"key":"WEB-42","fields":{
      "summary":"Search shows results for an older query",
      "status":{"name":"In Progress","id":"3","statusCategory":{"key":"indeterminate"}},
      "issuetype":{"name":"Story","subtask":false},
      "priority":{"name":"High"},
      "assignee":{"displayName":"Alex Rivera"},
      "reporter":{"displayName":"Sam Lee"},
      "updated":"2026-12-20T09:15:00.000+0200",
      "parent":{"key":"WEB-1","fields":{"summary":"Faster search","status":{"name":"In Progress","statusCategory":{"key":"indeterminate"}},"issuetype":{"name":"Epic","subtask":false}}},
      "subtasks":[
        {"key":"WEB-43","fields":{"summary":"Cancel stale requests","status":{"name":"Done","statusCategory":{"key":"done"}},"issuetype":{"name":"Sub-task","subtask":true}}},
        {"key":"WEB-44","fields":{"summary":"Debounce typing","status":{"name":"To Do","statusCategory":{"key":"new"}},"issuetype":{"name":"Sub-task","subtask":true}}}],
      "issuelinks":[
        {"type":{"name":"Blocks","inward":"is blocked by","outward":"blocks"},"outwardIssue":{"key":"WEB-50","fields":{"summary":"Release notes","status":{"name":"To Do","statusCategory":{"key":"new"}},"issuetype":{"name":"Task","subtask":false}}}},
        {"type":{"name":"Blocks","inward":"is blocked by","outward":"blocks"},"inwardIssue":{"key":"OPS-7","fields":{"summary":"Index rebuild","status":{"name":"Done","statusCategory":{"key":"done"}},"issuetype":{"name":"Task","subtask":false}}}}]},
     "renderedFields":{"description":"<p>Typing fast shows old results. See <a href=\"https://acme.atlassian.net/browse/WEB-60\">WEB-60</a> and <a href=\"https://other.atlassian.net/browse/X1-2\">the partner report</a>.</p>"}}
    """;

    public static JiraIssue Parse(string json) => JiraClient.ParseIssue((JsonObject)JsonNode.Parse(json)!, Acme);

    public static JiraIssue Item(string key, string category = "new", string site = "https://acme.atlassian.net") =>
        JiraLinks.Placeholder(new JiraLinkTarget(site, key)) with { Summary = "Sum " + key, StatusCategory = category };

    public static JiraConnections Store(string dir, HttpMessageHandler handler, params (string Id, string Site, string? Token)[] accounts)
    {
        var settings = new Settings(Path.Combine(dir, "settings.json"));
        var vault = new JiraFixtureVault();
        settings.Set("jira.connections", accounts.Select(a => new JiraConnection { Id = a.Id, Name = a.Id.ToUpperInvariant(), Site = a.Site }).ToList());
        foreach (var a in accounts)
            if (a.Token is { } token) vault.Save(JiraConnections.TokenKey(a.Id), token);
        return new JiraConnections(settings, vault, new HttpClient(handler));
    }
}

public class JiraFamilyTests : IDisposable
{
    private const string Search = "/rest/api/3/search/jql";
    private const string OldSearch = "/rest/api/2/search";

    private readonly string dir = Path.Combine(Path.GetTempPath(), "pullyard-jira-family-" + Guid.NewGuid().ToString("N"));

    public void Dispose()
    {
        if (Directory.Exists(dir)) Directory.Delete(dir, true);
    }

    private static JiraClient Client(ForgeStub stub) => new(JiraSamples.Acme, "Bearer t", stub.Client());

    private static IEnumerable<string> KeysOf(IEnumerable<JiraIssue> issues) => issues.Select(i => i.Key);

    [Fact]
    public void ParsesParentAndSubtasks()
    {
        var issue = JiraSamples.Parse(JiraSamples.Full);
        Assert.Equal("WEB-1", issue.Parent!.Key);
        Assert.Equal("Faster search", issue.Parent.Summary);
        Assert.Equal("Epic", issue.Parent.Type);
        Assert.Equal("In Progress", issue.Parent.Status);
        Assert.Equal("https://acme.atlassian.net/browse/WEB-1", issue.Parent.Url);
        Assert.Equal(new[] { "WEB-43", "WEB-44" }, KeysOf(issue.Subtasks!));
        Assert.True(issue.Subtasks![0].IsDone);
        Assert.False(issue.Subtasks[1].IsDone);
        Assert.True(JiraFamily.OnlySubtasks(issue.Subtasks));
        Assert.False(issue.IsSubtask);
        Assert.Equal("Typing fast shows old results. See [WEB-60](https://acme.atlassian.net/browse/WEB-60) and [the partner report](https://other.atlassian.net/browse/X1-2).", issue.Description);
    }

    [Fact]
    public void ParsesLinkedItems()
    {
        var issue = JiraSamples.Parse("""{"key":"A-100","fields":{"issuelinks":[{"type":{"inward":"is blocked by","outward":"blocks"},"outwardIssue":{"key":"A-101"}},{"type":{"inward":"is blocked by","outward":"blocks"},"inwardIssue":{"key":"A-102"}},{"type":{"outward":"blocks"}}]}}""");
        Assert.Equal(new[] { "blocks", "is blocked by" }, issue.Links!.Select(l => l.Relation));
        Assert.Equal(new[] { "A-101", "A-102" }, issue.Links!.Select(l => l.Issue.Key));
        Assert.Equal("https://acme.atlassian.net/browse/A-101", issue.Links![0].Issue.Url);
    }

    [Theory]
    [InlineData("""{"key":"A-1","fields":{"summary":"x"}}""")]
    [InlineData("""{"key":"A-1","fields":{"summary":"x","subtasks":null,"issuelinks":{},"parent":"A-1"}}""")]
    [InlineData("""{"key":"A-1","fields":{"summary":"x","subtasks":[null,"A-2",{}],"issuelinks":[null,1],"parent":{}}}""")]
    public void MissingOrBadRelationsAreAbsent(string json)
    {
        var issue = JiraSamples.Parse(json);
        Assert.Equal("x", issue.Summary);
        Assert.Null(issue.Parent);
        Assert.Null(JiraLinks.ParentOf(issue));
        Assert.Empty(issue.Subtasks!);
        Assert.Empty(issue.Links!);
    }

    [Fact]
    public void RelationFallsBackToTypeName()
    {
        var issue = JiraSamples.Parse("""{"key":"A-1","fields":{"issuelinks":[{"type":{"name":"Relates"},"outwardIssue":{"key":"A-2"}},{"inwardIssue":{"key":"A-3"}}]}}""");
        Assert.Equal(new[] { "Relates", "relates to" }, issue.Links!.Select(l => l.Relation));
    }

    [Fact]
    public void MergeKeepsChildrenFirst()
    {
        var merged = JiraFamily.Merge(new[] { JiraSamples.Item("A-2"), JiraSamples.Item("A-3", "done") }, new[] { JiraSamples.Item("A-3"), JiraSamples.Item("A-4") });
        Assert.Equal(new[] { "A-2", "A-3", "A-4" }, KeysOf(merged));
        Assert.True(merged[1].IsDone);
        Assert.Equal(new[] { "A-2" }, KeysOf(JiraFamily.Merge(new[] { JiraSamples.Item("A-2") }, null)));
    }

    [Fact]
    public void GroupsLinksByRelation()
    {
        var groups = JiraFamily.Groups(new[]
        {
            new JiraIssueLink("blocks", JiraSamples.Item("A-1")),
            new JiraIssueLink("relates to", JiraSamples.Item("A-2")),
            new JiraIssueLink("blocks", JiraSamples.Item("A-3"))
        });
        Assert.Equal(new[] { "Blocks", "Relates to" }, groups.Select(g => g.Title));
        Assert.Equal(new[] { "A-1", "A-3" }, KeysOf(groups[0].Issues));
        Assert.Equal(new[] { "A-2" }, KeysOf(groups[1].Issues));
        Assert.Empty(JiraFamily.Groups(null));
    }

    [Theory]
    [InlineData("""{"name":"Подзадача","subtask":true}""", true)]
    [InlineData("""{"name":"Sub-task"}""", true)]
    [InlineData("""{"name":"Submission","subtask":false}""", false)]
    [InlineData("{}", false)]
    public void RecognizesSubtasks(string type, bool expected)
    {
        Assert.Equal(expected, JiraSamples.Parse("{\"key\":\"A-1\",\"fields\":{\"issuetype\":" + type + "}}").IsSubtask);
    }

    [Fact]
    public void CountsDone()
    {
        Assert.Equal(2, JiraFamily.Done(new[] { JiraSamples.Item("A-1", "done"), JiraSamples.Item("A-2"), JiraSamples.Item("A-3", "done") }));
    }

    [Fact]
    public void ConnectionReachesRelatedItems()
    {
        var issue = JiraSamples.Parse(JiraSamples.Full).WithConnection("c1");
        Assert.Equal("c1", issue.ConnectionId);
        Assert.Equal("c1", issue.Parent!.ConnectionId);
        Assert.All(issue.Subtasks!, s => Assert.Equal("c1", s.ConnectionId));
        Assert.Equal(new[] { "WEB-50", "OPS-7" }, issue.Links!.Select(l => l.Issue.Key));
        Assert.All(issue.Links!, l => Assert.Equal("c1", l.Issue.ConnectionId));
    }

    [Fact]
    public async Task ReadsChildrenPageByPage()
    {
        var stub = new ForgeStub();
        stub.QueryRoutes.Add(("nextPageToken=t2", HttpStatusCode.OK, """{"issues":[{"key":"A-3"}],"isLast":true}"""));
        stub.Routes[Search] = (HttpStatusCode.OK, """{"issues":[{"key":"A-2"}],"nextPageToken":"t2","isLast":false}""");
        var children = await Client(stub).Children("WEB-42");
        Assert.Equal(new[] { "A-2", "A-3" }, KeysOf(children.Issues));
        Assert.False(children.Truncated);
        Assert.False(children.Failed);
        Assert.Equal(2, stub.Requests.Count);
        Assert.DoesNotContain("nextPageToken", stub.Requests[0].RequestUri!.Query);
        Assert.Contains("nextPageToken=t2", stub.Requests[1].RequestUri!.Query);
    }

    [Fact]
    public async Task StopsAfterFivePages()
    {
        var stub = new ForgeStub();
        stub.Routes[Search] = (HttpStatusCode.OK, """{"issues":[{"key":"A-2"}],"nextPageToken":"more","isLast":false}""");
        var children = await Client(stub).Children("WEB-42");
        Assert.True(children.Truncated);
        Assert.Equal(5, stub.Requests.Count);
    }

    [Theory]
    [InlineData(HttpStatusCode.NotFound)]
    [InlineData(HttpStatusCode.MethodNotAllowed)]
    [InlineData(HttpStatusCode.Gone)]
    public async Task OlderServersUseOldSearch(HttpStatusCode status)
    {
        var stub = new ForgeStub();
        stub.Routes[Search] = (status, "{}");
        stub.Routes[OldSearch] = (HttpStatusCode.OK, """{"issues":[{"key":"A-2"}],"total":1}""");
        var children = await Client(stub).Children("WEB-42");
        Assert.Equal(new[] { "A-2" }, KeysOf(children.Issues));
        Assert.False(children.Truncated);
        Assert.Equal(new[] { Search, OldSearch }, stub.Requests.Select(r => r.RequestUri!.AbsolutePath));
    }

    [Fact]
    public async Task OldSearchPagesByOffset()
    {
        var stub = new ForgeStub();
        stub.QueryRoutes.Add(("startAt=1", HttpStatusCode.OK, """{"issues":[{"key":"A-3"}],"total":2}"""));
        stub.Routes[OldSearch] = (HttpStatusCode.OK, """{"issues":[{"key":"A-2"}],"total":2}""");
        var children = await Client(stub).Children("WEB-42");
        Assert.Equal(new[] { "A-2", "A-3" }, KeysOf(children.Issues));
        Assert.False(children.Truncated);
        Assert.Equal(3, stub.Requests.Count);
    }

    [Fact]
    public async Task OldSearchStopsAfterFivePages()
    {
        var stub = new ForgeStub();
        stub.Routes[OldSearch] = (HttpStatusCode.OK, """{"issues":[{"key":"A-2"}],"total":9}""");
        var children = await Client(stub).Children("WEB-42");
        Assert.True(children.Truncated);
        Assert.Equal(5, stub.Requests.Count(r => r.RequestUri!.AbsolutePath == OldSearch));
    }

    [Fact]
    public void OlderReplyKeepsNewerStatus()
    {
        var owner = JiraSamples.Parse(JiraSamples.Full);
        var old = owner.Subtasks![1];
        var changes = new JiraChanges();
        var started = changes.Version;
        changes.Add(old with { Status = "Done", StatusCategory = "done" });
        Assert.True(changes.Fresh(owner, started).Subtasks![1].IsDone);
        Assert.True(changes.Fresh(old, started).IsDone);
        Assert.False(changes.Fresh(owner, changes.Version).Subtasks![1].IsDone);
        Assert.Null(changes.Since(old.Url, changes.Version));
        Assert.Same(owner, JiraFamily.Replace(owner, old with { Url = "https://beta.atlassian.net/browse/WEB-44" }));
    }

    [Fact]
    public void ClientNeedsTheSiteOfTheItem()
    {
        var store = JiraSamples.Store(dir, new ForgeStub(), ("c1", "acme.atlassian.net", "t"));
        JiraIssue Item(string site) => JiraLinks.Placeholder(new JiraLinkTarget(site, "WEB-42")).WithConnection("c1");
        Assert.NotNull(store.ClientFor(Item("https://acme.atlassian.net")));
        Assert.Null(store.ClientFor(Item("https://beta.atlassian.net")));
    }

    [Fact]
    public async Task FailedChildrenKeepSubtasks()
    {
        var stub = new ForgeStub();
        stub.Routes[Search] = (HttpStatusCode.Unauthorized, "{}");
        var store = JiraSamples.Store(dir, stub, ("c1", "acme.atlassian.net", "t"));
        var children = await store.LoadChildren(JiraSamples.Parse(JiraSamples.Full).WithConnection("c1"));
        Assert.True(children.Failed);
        Assert.Equal(new[] { "WEB-43", "WEB-44" }, KeysOf(children.Issues));
        Assert.Single(stub.Requests);
        await Assert.ThrowsAsync<ApiException>(() => Client(stub).Children("WEB-42"));
    }

    [Fact]
    public async Task ChildrenQueryQuotesTheKey()
    {
        var stub = new ForgeStub();
        stub.Routes[Search] = (HttpStatusCode.OK, """{"issues":[],"isLast":true}""");
        await Client(stub).Children("WEB-42");
        Assert.Contains("jql=parent = \"WEB-42\" ORDER BY created ASC&", stub.LastQuery);
        Assert.Contains("jql=parent%20%3D%20%22WEB-42%22%20ORDER%20BY%20created%20ASC&", stub.Requests[0].RequestUri!.AbsoluteUri);
        await Assert.ThrowsAsync<ApiException>(() => Client(stub).Children("X\" OR key = \"WEB-1"));
        Assert.Single(stub.Requests);
    }

    [Fact]
    public async Task LoadsItemThenChildren()
    {
        var stub = new ForgeStub();
        stub.Routes["/rest/api/2/issue/WEB-42"] = (HttpStatusCode.OK, JiraSamples.Full);
        stub.Routes[Search] = (HttpStatusCode.OK, """{"issues":[{"key":"WEB-43","fields":{"assignee":{"displayName":"Ann"}}},{"key":"WEB-45"}],"isLast":true}""");
        var store = JiraSamples.Store(dir, stub, ("c1", "acme.atlassian.net", "t"));
        var detail = await store.LoadDetail(JiraSamples.Item("WEB-42"), null);
        Assert.Equal(JiraDetailState.Loaded, detail.State);
        Assert.Equal("c1", detail.Issue!.Parent!.ConnectionId);
        Assert.Same(detail.Issue, store.CachedIssue("WEB-42", null));
        Assert.Contains("subtasks,issuelinks", stub.LastQuery);
        var children = await store.LoadChildren(detail.Issue);
        Assert.False(children.Failed);
        Assert.Equal(new[] { "WEB-43", "WEB-45", "WEB-44" }, KeysOf(children.Issues));
        Assert.Equal("Ann", children.Issues[0].Assignee);
        Assert.All(children.Issues, i => Assert.Equal("c1", i.ConnectionId));
    }

    [Fact]
    public void ReplaceUpdatesMatchingRow()
    {
        var owner = JiraSamples.Parse(JiraSamples.Full);
        var updated = JiraFamily.Replace(owner, owner.Subtasks![1] with { Status = "Done", StatusCategory = "done" });
        Assert.True(updated.Subtasks![1].IsDone);
        Assert.Equal("Done", updated.Subtasks[1].Status);
        Assert.Equal(owner.Subtasks[0], updated.Subtasks[0]);
        Assert.Equal(owner.Parent, updated.Parent);
        Assert.Equal(owner.Links!, updated.Links!);
        Assert.Equal("In Progress", updated.Status);
        Assert.True(JiraFamily.Replace(owner, owner.Parent! with { StatusCategory = "done" }).Parent!.IsDone);
        Assert.True(JiraFamily.Replace(owner, owner.Links![0].Issue with { StatusCategory = "done" }).Links![0].Issue.IsDone);
        var elsewhere = JiraSamples.Item("WEB-44", "done", "https://other.atlassian.net");
        Assert.False(JiraFamily.Replace(owner, elsewhere).Subtasks![1].IsDone);
    }

    [Fact]
    public async Task FixtureAnswersWithoutNetwork()
    {
        Directory.CreateDirectory(dir);
        var path = Path.Combine(dir, "jira.json");
        var entries = new JsonObject
        {
            ["/rest/api/2/myself"] = Entry(200, """{"displayName":"Alex Rivera"}"""),
            ["/rest/api/3/project/search"] = Entry(200, """{"values":[{"key":"WEB"},{"key":"OPS"}],"isLast":true,"total":2}"""),
            ["/rest/api/2/issue/WEB-42"] = Entry(200, JiraSamples.Full),
            ["children:WEB-42"] = Entry(200, """{"issues":[{"key":"WEB-43"}],"isLast":true}"""),
            ["/rest/api/2/issue/WEB-60"] = Entry(503, "{}")
        };
        File.WriteAllText(path, entries.ToJsonString());
        var store = new JiraConnections(new Settings(Path.Combine(dir, "settings.json")), new JiraFixtureVault(), new HttpClient(new JiraFixture(path)));
        var added = await store.Add("Acme", "acme.atlassian.net", "alex@example.com", "demo");
        Assert.Equal("Alex Rivera", added.DisplayName);
        Assert.Equal(new[] { "OPS", "WEB" }, added.ProjectKeys);
        var detail = await store.LoadDetail(JiraSamples.Item("WEB-42"), null);
        Assert.Equal(JiraDetailState.Loaded, detail.State);
        var children = await store.LoadChildren(detail.Issue!);
        Assert.False(children.Failed);
        Assert.Equal(new[] { "WEB-43", "WEB-44" }, KeysOf(children.Issues));
        var failed = await store.LoadDetail(JiraSamples.Item("WEB-60"), null);
        Assert.Equal("Jira isn’t responding properly right now. Try again in a minute.", failed.Message);
        Assert.Equal(JiraDetailState.NoAccess, (await store.LoadDetail(JiraSamples.Item("WEB-99"), null)).State);
        store.Remove(added.Id);
        Assert.False(store.IsConfigured);
    }

    private static JsonObject Entry(int status, string body) => new() { ["status"] = status, ["body"] = JsonNode.Parse(body) };
}

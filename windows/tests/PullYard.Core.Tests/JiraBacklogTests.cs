using PullYard.Core.Jira;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

public class JiraBacklogTests : IDisposable
{
    private readonly string dir = Path.Combine(Path.GetTempPath(), "pullyard-jira-backlog-" + Guid.NewGuid().ToString("N"));
    private readonly JiraWriteGate gate = new();
    private DateTimeOffset clock = new(2026, 12, 20, 12, 0, 0, TimeSpan.Zero);

    public void Dispose()
    {
        if (Directory.Exists(dir)) Directory.Delete(dir, true);
    }

    private static JiraSprint Sprint(long id, string state) => new(id, $"Sprint {id}", state, null, null, null);

    private static JiraPage<JiraIssue> Page(params string[] keys) => new(keys.Select(k => JiraSamples.Item(k)).ToList(), false);

    private static string Shown(IEnumerable<JiraBacklogSection> sections) =>
        string.Join(" ", sections.Select(s => $"{s.SprintId?.ToString() ?? "backlog"}:{string.Join(",", s.Issues.Select(i => i.Key))}"));

    private static string Url(string key) => "https://acme.atlassian.net/browse/" + key;

    [Fact]
    public void BuildsSectionsActiveFirstThenBacklog()
    {
        var sections = JiraBacklogs.Build(new[] { Sprint(2, "future"), Sprint(1, "active"), Sprint(3, "future") },
            new Dictionary<long, JiraPage<JiraIssue>> { [1] = Page("KK-1"), [2] = Page("KK-2", "KK-1") }, Page("KK-3", "KK-2"));
        Assert.Equal("1:KK-1 2:KK-2 3: backlog:KK-3", Shown(sections));
    }

    [Fact]
    public void MovesBetweenSprintAndBacklog()
    {
        var sections = JiraBacklogs.Build(new[] { Sprint(1, "active") }, new Dictionary<long, JiraPage<JiraIssue>> { [1] = Page("KK-1", "KK-2") }, Page("KK-3"));
        var planned = JiraBacklogs.Move(sections, Url("KK-1"), null);
        Assert.Equal("1:KK-2 backlog:KK-3,KK-1", Shown(planned));
        Assert.Equal("1:KK-2,KK-1 backlog:KK-3", Shown(JiraBacklogs.Move(planned, Url("KK-1"), 1)));
        Assert.Same(sections, JiraBacklogs.Move(sections, Url("KK-1"), 1));
        Assert.Same(sections, JiraBacklogs.Move(sections, Url("KK-9"), null));
        Assert.Same(sections, JiraBacklogs.Move(sections, Url("KK-1"), 42));
    }

    [Fact]
    public void SectionHeadersCountAndDate()
    {
        var issues = new[] { JiraSamples.Item("KK-1", "done"), JiraSamples.Item("KK-2"), JiraSamples.Item("KK-3", "indeterminate"), JiraSamples.Item("KK-4", "") };
        Assert.Equal(new JiraSectionCounts(2, 1, 1), JiraBacklogs.Counts(issues));
        var start = new DateTimeOffset(new DateTime(2026, 11, 19, 12, 0, 0, DateTimeKind.Local));
        var end = new DateTimeOffset(new DateTime(2026, 11, 30, 12, 0, 0, DateTimeKind.Local));
        var sprint = Sprint(1, "active");
        Assert.Equal("19 Nov – 30 Nov", JiraBacklogs.Dates(sprint with { Start = start, End = end }));
        Assert.Equal("from 19 Nov", JiraBacklogs.Dates(sprint with { Start = start }));
        Assert.Equal("until 30 Nov", JiraBacklogs.Dates(sprint with { End = end }));
        Assert.Null(JiraBacklogs.Dates(sprint));
    }

    private static string List(params string[] keys) =>
        """{"issues":[""" + string.Join(",", keys.Select(Raw)) + $$"""],"total":{{keys.Length}}}""";

    private static string Raw(string key) =>
        $$$"""{"key":"{{{key}}}","fields":{"summary":"s","status":{"id":"1","name":"To Do"},"issuetype":{"name":"{{{(key == "KK-9" ? "Sub-task" : "Task")}}}"},"updated":"2026-12-20T09:00:00.000+0000"}}""";

    private static JiraStub Site(string type = "scrum") => new JiraStub()
        .On("GET", "/issue/", """{"key":"KK-1","fields":{"summary":"s","status":{"id":"1","name":"To Do"},"updated":"2026-12-20T10:00:00.000+0000"}}""")
        .On("GET", "/board?", $$"""{"values":[{"id":1,"name":"Web","type":"{{type}}"}],"isLast":true}""")
        .On("GET", "/configuration", """{"columnConfig":{"columns":[{"name":"To Do","statuses":[{"id":"1"}]}]}}""")
        .On("GET", "/sprint?state=active", """{"values":[{"id":11,"name":"Now","state":"active"}]}""")
        .On("GET", "/sprint?state=active,future", """{"values":[{"id":12,"name":"Next","state":"future"},{"id":13,"name":"Later","state":"future"},{"id":11,"name":"Now","state":"active"}],"isLast":true}""")
        .On("GET", "/sprint/11/issue", List("KK-1"))
        .On("GET", "/sprint/12/issue", List("KK-2"))
        .On("GET", "/sprint/13/issue", List())
        .On("GET", "/backlog?", List("KK-3", "KK-9"))
        .On("POST", "/rest/agile/1.0/", "", 204);

    private (JiraBoardStore Boards, JiraBacklogStore Backlog, JiraConnections Connections) Stores(JiraStub stub, JiraCache? cache = null)
    {
        var connections = JiraSamples.Store(dir, stub, ("c1", "acme.atlassian.net", "t"), ("c2", "other.atlassian.net", "t"));
        var boards = new JiraBoardStore(connections, new Settings(Path.Combine(dir, "board.json")), gate, null, () => clock);
        return (boards, new JiraBacklogStore(connections, boards, gate, cache, () => clock), connections);
    }

    private const string Full = "11:KK-1 12:KK-2 13: backlog:KK-3,KK-9";

    [Fact]
    public async Task LoadsSprintsAndBacklog()
    {
        var stub = Site();
        var (_, backlog, _) = Stores(stub);
        Assert.Equal(JiraBacklogState.NotConnected, backlog.State);
        await backlog.Open();
        Assert.Equal(JiraBacklogState.Ready, backlog.State);
        Assert.Equal(Full, Shown(backlog.Page!.Sections));
        var calls = stub.Calls().Count;
        await backlog.Open();
        Assert.Equal(calls, stub.Calls().Count);
    }

    [Theory]
    [InlineData("/sprint/12/issue")]
    [InlineData("/backlog?")]
    [InlineData("/sprint?state=active,future")]
    public async Task OneFailedRequestFailsTheWholeLoad(string path)
    {
        var stub = Site();
        var (_, backlog, _) = Stores(stub);
        await backlog.Open();
        stub.On("GET", path, "{}", 500);
        await backlog.Refresh();
        Assert.Equal(Full, Shown(backlog.Page!.Sections));
        Assert.Equal("Jira isn’t responding properly right now. Try again in a minute.", backlog.Error);
        var (_, first, _) = Stores(stub);
        await first.Open();
        Assert.Equal(JiraBacklogState.Failed, first.State);
        Assert.Empty(first.Page!.Sections);
    }

    [Fact]
    public async Task KanbanMayHaveNoBacklog()
    {
        var stub = Site("kanban").On("GET", "/board/1/issue?", List("KK-1")).On("GET", "/backlog?", "{}", 404);
        var (_, backlog, _) = Stores(stub);
        await backlog.Open();
        Assert.Equal(JiraBacklogState.NoBacklog, backlog.State);
        Assert.False(backlog.Page!.CanMove);
        Assert.Empty(stub.Calls("/sprint"));
    }

    [Fact]
    public async Task MissingBacklogOnAScrumBoardIsAnError()
    {
        var (_, backlog, _) = Stores(Site().On("GET", "/backlog?", "{}", 404));
        await backlog.Open();
        Assert.Equal(JiraBacklogState.Failed, backlog.State);
    }

    [Fact]
    public async Task FailedBoardListIsLoadedAgain()
    {
        var stub = Site().On("GET", "/board?", "{}", 403);
        var (_, backlog, _) = Stores(stub);
        await backlog.Open();
        Assert.Equal(JiraBacklogState.Failed, backlog.State);
        Assert.StartsWith("This Jira account can’t open boards.", backlog.Error);
        stub.On("GET", "/board?", """{"values":[{"id":1,"name":"Web","type":"scrum"}],"isLast":true}""");
        await backlog.Refresh();
        Assert.Equal(Full, Shown(backlog.Page!.Sections));
    }

    [Fact]
    public async Task MoveIsShownConfirmedAndReloaded()
    {
        var stub = Site();
        var (boards, backlog, _) = Stores(stub);
        await backlog.Open();
        var held = stub.Hold("POST", "/sprint/12/issue");
        var moving = backlog.Move("KK-1", 12);
        await stub.Seen("POST");
        Assert.Equal("11: 12:KK-2,KK-1 13: backlog:KK-3,KK-9", Shown(backlog.Page!.Sections));
        Assert.True(gate.IsRunning(Url("KK-1")));
        Assert.Equal(JiraMoveOutcome.Busy, (await backlog.Move("KK-1", null)).Outcome);
        var loads = (stub.Calls("/backlog?").Count, stub.Calls("GET /rest/agile/1.0/board?").Count);
        stub.On("GET", "/sprint/11/issue", List()).On("GET", "/sprint/12/issue", List("KK-1", "KK-2"));
        held.SetResult();
        Assert.Equal(JiraMoveOutcome.Moved, (await moving).Outcome);
        await backlog.Page!.LoadTask;
        await boards.Page!.LoadTask;
        Assert.Equal((loads.Item1 + 1, loads.Item2 + 1), (stub.Calls("/backlog?").Count, stub.Calls("GET /rest/agile/1.0/board?").Count));
        Assert.Equal("""{"issues":["KK-1"]}""", stub.Bodies("POST").Single()!.ToJsonString());
        Assert.False(gate.IsRunning(Url("KK-1")));
    }

    [Fact]
    public async Task RefusedMoveGoesBack()
    {
        var stub = Site().On("POST", "/backlog/issue", "<html>", 200);
        var (boards, backlog, _) = Stores(stub);
        await backlog.Open();
        var result = await backlog.Move("KK-1", null);
        Assert.StartsWith("Jira sent a web page instead of data.", result.Error);
        Assert.Equal(result.Error, backlog.Page!.MoveError);
        Assert.Null(boards.Page!.MoveError);
        Assert.Equal(Full, Shown(backlog.Page.Sections));
    }

    [Fact]
    public async Task SubtasksAndSameSectionStay()
    {
        var stub = Site();
        var (_, backlog, _) = Stores(stub);
        await backlog.Open();
        Assert.Equal("Subtasks move with their parent.", (await backlog.Move("KK-9", 11)).Error);
        Assert.Equal(JiraMoveOutcome.Nothing, (await backlog.Move("KK-1", 11)).Outcome);
        Assert.Empty(stub.Calls("POST"));
    }

    [Fact]
    public async Task ChangesFromElsewhereReachTheBacklog()
    {
        var (_, backlog, _) = Stores(Site());
        await backlog.Open();
        gate.Publish(backlog.Page!.Issues[0] with { StatusCategory = "done", Summary = "New" });
        Assert.Equal("New", backlog.Page.Sections[0].Issues[0].Summary);
        Assert.Equal(1, JiraBacklogs.Counts(backlog.Page.Sections[0].Issues).Done);
    }

    [Fact]
    public async Task BacklogIsShownFromDisk()
    {
        var folder = Path.Combine(dir, "cache");
        var cache = new JiraCache(folder, () => clock);
        var stub = Site();
        var (_, backlog, connections) = Stores(stub, cache);
        await backlog.Open();
        await cache.Idle;
        Assert.Equal(new[] { "c1-1-backlog.json" }, Directory.GetFiles(folder).Select(Path.GetFileName));
        var (_, again, _) = Stores(stub.On("GET", "/backlog?", "{}", 500), cache);
        var calls = stub.Calls("/backlog?").Count;
        await again.Open();
        Assert.Equal(Full, Shown(again.Page!.Sections));
        Assert.Equal(calls, stub.Calls("/backlog?").Count);
        connections.Remove("c1");
        Assert.Empty(Directory.GetFiles(folder));
        Assert.Null(backlog.Page);
    }
}

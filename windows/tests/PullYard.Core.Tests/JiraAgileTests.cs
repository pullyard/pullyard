using System.Net;
using System.Text;
using System.Text.Json.Nodes;
using PullYard.Core.Api;
using PullYard.Core.Jira;
using Xunit;

namespace PullYard.Core.Tests;

internal sealed class JiraStub : HttpMessageHandler
{
    private readonly List<(string Method, string Contains, Func<string, (int Status, string Body)> Reply)> routes = new();
    private readonly List<(string Method, string Contains, TaskCompletionSource Release)> holds = new();
    private readonly List<(string Call, string Body)> log = new();

    public JiraStub On(string method, string contains, string body, int status = 200) => On(method, contains, _ => (status, body));

    public JiraStub On(string method, string contains, Func<string, (int Status, string Body)> reply)
    {
        lock (log) routes.Insert(0, (method, contains, reply));
        return this;
    }

    public TaskCompletionSource Hold(string method, string contains)
    {
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        lock (log) holds.Add((method, contains, release));
        return release;
    }

    public List<string> Calls(string contains = "")
    {
        lock (log) return log.Select(l => l.Call).Where(c => c.Contains(contains, StringComparison.Ordinal)).ToList();
    }

    public List<JsonNode?> Bodies(string contains)
    {
        lock (log) return log.Where(l => l.Call.Contains(contains, StringComparison.Ordinal)).Select(l => l.Body.Length == 0 ? null : JsonNode.Parse(l.Body)).ToList();
    }

    public async Task Seen(string contains, int count = 1)
    {
        for (var i = 0; i < 500 && Calls(contains).Count < count; i++) await Task.Delay(10);
        Assert.True(Calls(contains).Count >= count, $"{contains} was not requested {count} times");
    }

    public static int Start(string call) => int.Parse(call.Split("startAt=")[1].Split('&')[0]);

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
    {
        var body = request.Content is null ? "" : await request.Content.ReadAsStringAsync(ct);
        var call = request.Method.Method + " " + Uri.UnescapeDataString(request.RequestUri!.PathAndQuery);
        (int Status, string Body) reply;
        TaskCompletionSource? release;
        lock (log)
        {
            log.Add((call, body));
            bool Fits(string method, string contains) => request.Method.Method == method && call.Contains(contains, StringComparison.Ordinal);
            var route = routes.FirstOrDefault(r => Fits(r.Method, r.Contains));
            reply = route.Reply?.Invoke(call) ?? (404, "{}");
            var held = holds.FindIndex(h => Fits(h.Method, h.Contains));
            release = held < 0 ? null : holds[held].Release;
            if (held >= 0) holds.RemoveAt(held);
        }
        if (release is not null) await release.Task.WaitAsync(ct);
        if (reply.Status == 0) throw new TaskCanceledException("timeout");
        return new HttpResponseMessage((HttpStatusCode)reply.Status) { Content = new StringContent(reply.Body, Encoding.UTF8, "application/json") };
    }
}

public class JiraAgileTests
{
    private static JiraClient Client(HttpMessageHandler stub) => new(JiraSamples.Acme, "Bearer t", new HttpClient(stub));

    private static string Issues(int from, int count) => string.Join(",", Enumerable.Range(from, count).Select(i => $$$"""{"key":"KK-{{{i + 1}}}","fields":{"summary":"s"}}"""));

    private static string Boards(int from, int count) => string.Join(",", Enumerable.Range(from, count).Select(i => $$"""{"id":{{i}},"name":"B{{i:0000}}","type":"scrum"}"""));

    [Fact]
    public async Task BoardsAreReadPageByPage()
    {
        var stub = new JiraStub().On("GET", "/agile/1.0/board?", call => JiraStub.Start(call) == 0
            ? (200, $$"""{"values":[{{Boards(0, 50)}}],"isLast":false}""")
            : (200, $$"""{"values":[{{Boards(50, 10)}}],"isLast":true}"""));
        var page = await Client(stub).Boards();
        Assert.Equal(60, page.Items.Count);
        Assert.False(page.Truncated);
        Assert.Equal(2, stub.Calls().Count);
        Assert.Contains("startAt=0&maxResults=50", stub.Calls()[0]);
    }

    [Fact]
    public async Task EndlessBoardsStopAtTheCap()
    {
        var stub = new JiraStub().On("GET", "/board?", call => (200, $$"""{"values":[{{Boards(JiraStub.Start(call), 50)}}],"isLast":false}"""));
        var page = await Client(stub).Boards();
        Assert.Equal(1000, page.Items.Count);
        Assert.True(page.Truncated);
        Assert.Equal(20, stub.Calls().Count);
    }

    [Fact]
    public async Task BoardsAreSortedByNameAndIdsMayBeText()
    {
        var stub = new JiraStub().On("GET", "/board?", """{"values":[{"id":"7","name":"web","type":"simple","location":{"projectKey":"WEB"}},{"id":2,"name":"Alpha","type":"kanban"},{"name":"no id"}],"isLast":true}""");
        var boards = (await Client(stub).Boards()).Items;
        Assert.Equal(new JiraBoard[] { new(2, "Alpha", "kanban", null), new(7, "web", "simple", "WEB") }, boards);
    }

    [Theory]
    [InlineData(403)]
    [InlineData(404)]
    public async Task ClosedBoardsAreExplained(int status)
    {
        var error = await Assert.ThrowsAsync<ApiException>(() => Client(new JiraStub().On("GET", "/board?", "{}", status)).Boards());
        Assert.Equal("This Jira account can’t open boards. Jira Software may be off, or the account has no access.", error.Message);
        Assert.Equal(status, error.Status);
    }

    [Fact]
    public async Task PageWithoutTotalGoesOnUntilAShortOne()
    {
        var stub = new JiraStub().On("GET", "/issue?", call => (200, $$"""{"issues":[{{Issues(JiraStub.Start(call), JiraStub.Start(call) == 0 ? 100 : 20)}}],"maxResults":100}"""));
        Assert.Equal(120, (await Client(stub).SprintIssues(1, 11)).Items.Count);
        Assert.Equal(2, stub.Calls().Count);
    }

    [Fact]
    public async Task ServerMaySendSmallerPages()
    {
        var stub = new JiraStub().On("GET", "/issue?", call => (200, $$"""{"issues":[{{Issues(JiraStub.Start(call), Math.Min(50, 120 - JiraStub.Start(call)))}}],"maxResults":50,"total":120}"""));
        var page = await Client(stub).SprintIssues(1, 11);
        Assert.Equal(120, page.Items.Count);
        Assert.False(page.Truncated);
        Assert.Equal(new[] { 0, 50, 100 }, stub.Calls().Select(JiraStub.Start));
    }

    [Fact]
    public async Task RepeatedItemsAreDropped()
    {
        var stub = new JiraStub().On("GET", "/issue?", call => (200, $$"""{"issues":[{{Issues(JiraStub.Start(call) == 0 ? 0 : 1, 2)}}],"total":4}"""));
        Assert.Equal(new[] { "KK-1", "KK-2", "KK-3" }, (await Client(stub).SprintIssues(1, 11)).Items.Select(i => i.Key));
    }

    [Fact]
    public async Task KanbanRequestCarriesTheQueryWithoutOrder()
    {
        var stub = new ForgeStub();
        stub.Routes["/board/2/issue"] = (HttpStatusCode.OK, """{"issues":[],"total":0}""");
        await Client(stub).KanbanIssues(2);
        Assert.Equal("?fields=summary,status,issuetype,priority,assignee,updated,labels,parent,subtasks&jql=statusCategory%20%21%3D%20Done%20OR%20updated%20%3E%3D%20-14d&startAt=0&maxResults=100", stub.Requests.Single().RequestUri!.Query);
    }

    [Fact]
    public async Task PageWithoutAListIsAFailure() =>
        await Assert.ThrowsAsync<ApiException>(() => Client(new JiraStub().On("GET", "/issue?", "{}")).SprintIssues(1, 11));

    [Fact]
    public void SprintHasDatesAndGoal()
    {
        var sprint = JiraClient.ParseSprint((JsonObject)JsonNode.Parse("""{"id":24,"name":"Sprint 24","state":"active","startDate":"2026-11-19T09:00:00.000+0200","endDate":"2026-11-30T18:00:00+02:00","goal":"  "}""")!)!;
        Assert.True(sprint.IsActive);
        Assert.Equal(new DateTimeOffset(2026, 11, 19, 9, 0, 0, TimeSpan.FromHours(2)), sprint.Start);
        Assert.Equal(new DateTimeOffset(2026, 11, 30, 18, 0, 0, TimeSpan.FromHours(2)), sprint.End);
        Assert.Null(sprint.Goal);
        Assert.Null(JiraClient.ParseSprint((JsonObject)JsonNode.Parse("""{"name":"no id"}""")!));
    }

    [Fact]
    public void ItemsCarryStatusIdLabelsAndPerson()
    {
        var issue = JiraSamples.Parse("""{"key":"AA-1","fields":{"status":{"id":3,"name":"Doing"},"labels":["ios","web"],"assignee":{"accountId":"a1","displayName":"Sam","accountType":"atlassian"}}}""");
        Assert.Equal("3", issue.StatusId);
        Assert.Equal(new[] { "ios", "web" }, issue.Labels);
        Assert.Equal("a1", issue.AssigneePerson!.Id);
        Assert.Null(JiraSamples.Parse("""{"key":"AA-1","fields":{}}""").Labels);
    }

    [Fact]
    public async Task TransitionsCarryTheTargetStatus()
    {
        var stub = new JiraStub().On("GET", "/transitions", """{"transitions":[{"id":31,"name":"Finish","to":{"id":"5","name":"Done","statusCategory":{"key":"done"}}}]}""");
        var step = (await Client(stub).Transitions("WEB-42")).Single();
        Assert.Equal(("31", "5"), (step.Id, step.ToId));
        var moved = JiraSamples.Item("WEB-42").After(step);
        Assert.Equal(("Done", "done", "5"), (moved.Status, moved.StatusCategory, moved.StatusId));
    }

    [Theory]
    [InlineData(200, "<html>Sign in</html>", false)]
    [InlineData(200, "{}", false)]
    [InlineData(204, "", true)]
    [InlineData(200, "", true)]
    [InlineData(207, """{"entries":[{"issueKey":"KK-1","status":403,"errors":["No permission to rank."]}]}""", false)]
    [InlineData(207, """{"entries":[{"issueKey":"KK-1","status":200}]}""", true)]
    [InlineData(207, "<html></html>", false)]
    public async Task RankIsConfirmedOnlyByAnEmptyReply(int status, string body, bool done)
    {
        var stub = new JiraStub().On("PUT", "/issue/rank", body, status);
        var error = await Record.ExceptionAsync(() => Client(stub).Rank("KK-1", new JiraRank(true, "KK-2")));
        Assert.Equal(done, error is null);
        Assert.Equal("""{"issues":["KK-1"],"rankBeforeIssue":"KK-2"}""", stub.Bodies("rank").Single()!.ToJsonString());
    }

    [Fact]
    public async Task PartialAnswerIsAFailureForOtherWrites()
    {
        var stub = new JiraStub().On("POST", "/", "{}", 207);
        await Assert.ThrowsAsync<ApiException>(() => Client(stub).MoveToSprint("KK-1", 11));
        await Assert.ThrowsAsync<ApiException>(() => Client(stub).MoveToSprint("KK-1", null));
        Assert.Equal(new[] { "POST /rest/agile/1.0/sprint/11/issue", "POST /rest/agile/1.0/backlog/issue" }, stub.Calls());
    }

    [Fact]
    public async Task WriteWithoutAnAnswerMayHaveBeenSaved()
    {
        var stub = new JiraStub().On("PUT", "/issue/rank", "", 0);
        var error = await Assert.ThrowsAsync<JiraUnansweredException>(() => Client(stub).Rank("KK-1", new JiraRank(false, "KK-2")));
        Assert.Equal("Jira didn’t answer in time. The change may have been saved.", JiraConnections.Explain(error, "acme.atlassian.net"));
        Assert.Single(stub.Calls());
    }

    [Fact]
    public async Task ForeignKeysNeverReachAPath()
    {
        var stub = new JiraStub();
        await Assert.ThrowsAsync<ApiException>(() => Client(stub).Rank("../x", new JiraRank(true, "KK-2")));
        await Assert.ThrowsAsync<ApiException>(() => Client(stub).MoveToSprint("KK-1/..", null));
        Assert.Empty(stub.Calls());
    }

    [Fact]
    public async Task FixtureAnswersWritesAndStates()
    {
        var entries = (JsonObject)JsonNode.Parse("""
        {"/rest/agile/1.0/board/1/sprint?state=active":{"body":{"values":[{"id":11,"name":"Now","state":"active"}]}},
         "/rest/agile/1.0/board/1/sprint":{"body":{"values":[{"id":11,"name":"Now","state":"active"},{"id":12,"name":"Next","state":"future"}],"isLast":true}},
         "GET /rest/api/2/myself":{"body":{"displayName":"Alex"}},
         "POST /rest/api/2/issue/WEB-44/transitions":{"status":204,"body":null}}
        """)!;
        var client = Client(new JiraFixture(entries));
        Assert.Equal("Now", (await client.ActiveSprints(1)).Single().Name);
        Assert.Equal(2, (await client.OpenSprints(1)).Items.Count);
        Assert.Equal("Alex", (await client.Me())!.DisplayName);
        await client.Transition("WEB-44", "31");
        Assert.Equal(404, (await Assert.ThrowsAsync<ApiException>(() => client.Transition("WEB-45", "31"))).Status);
    }
}

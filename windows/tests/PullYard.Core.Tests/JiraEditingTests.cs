using System.Text.Json.Nodes;
using PullYard.Core.Api;
using PullYard.Core.Jira;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

public class JiraEditingTests : IDisposable
{
    private const string Meta = """{"fields":{"assignee":{},"reporter":{},"priority":{"allowedValues":[{"id":"1","name":"High"},{"id":2,"name":"Low"}]},"description":{}}}""";
    private const string Raw = """{"fields":{"priority":{"id":"2"},"assignee":{"accountId":"a1","displayName":"Ann"},"reporter":{"accountId":"r1","displayName":"Rob"},"description":"h3. Old\r\ntext","updated":"2026-12-20T09:00:00.000+0000"}}""";

    private readonly string dir = Path.Combine(Path.GetTempPath(), "pullyard-jira-editing-" + Guid.NewGuid().ToString("N"));
    private readonly JiraWriteGate gate = new();
    private readonly List<JiraIssue> published = new();
    private readonly JiraIssue issue = JiraSamples.Item("WEB-1") with { ConnectionId = "c1", Status = "To Do", StatusId = "1" };

    public JiraEditingTests()
    {
        gate.Published += published.Add;
    }

    public void Dispose()
    {
        if (Directory.Exists(dir)) Directory.Delete(dir, true);
    }

    private static JsonObject Json(string text) => (JsonObject)JsonNode.Parse(text)!;

    private static readonly JiraPerson Ann = new("a1", null, "Ann", null);

    private static JiraStub Site() => new JiraStub()
        .On("GET", "/rest/api/2/myself", """{"accountId":"me","displayName":"Alex"}""")
        .On("GET", "/issue/WEB-1?fields=summary", """{"key":"WEB-1","fields":{"summary":"Fresh","status":{"id":"1","name":"To Do"},"assignee":{"accountId":"b1","displayName":"Bob"}}}""")
        .On("GET", "/issue/WEB-1?fields=priority", Raw)
        .On("GET", "/editmeta", Meta)
        .On("GET", "/agile/1.0/issue/WEB-1", """{"fields":{"sprint":{"id":11,"name":"Now","state":"active","originBoardId":4}}}""")
        .On("PUT", "/issue/WEB-1", "", 204)
        .On("POST", "/", "", 204);

    private JiraEditor Editor(JiraStub stub) => new(JiraSamples.Store(dir, stub, ("c1", "acme.atlassian.net", "t")), gate);

    [Fact]
    public async Task InfoTellsWhatMayBeChanged()
    {
        var info = await Editor(Site()).Load(issue, null);
        Assert.True(info is { CanAssign: true, CanReport: true, CanPrioritize: true, CanDescribe: true, CanPlan: true });
        Assert.Equal(new[] { new JiraFieldOption("1", "High"), new JiraFieldOption("2", "Low") }, info.Priorities);
        Assert.Equal(("2", "Ann", "Rob"), (info.PriorityId, info.Assignee!.DisplayName, info.Reporter!.DisplayName));
        Assert.Equal((11L, 4L), (info.Sprint!.Id, info.SprintBoard));
        Assert.Equal("h3. Old\r\ntext", info.Description);
    }

    [Theory]
    [InlineData("{}", 500)]
    [InlineData("{}", 200)]
    [InlineData("""{"fields":{}}""", 200)]
    public async Task NothingIsEditableWithoutMetadata(string body, int status)
    {
        var info = await Editor(Site().On("GET", "/editmeta", body, status)).Load(issue, null);
        Assert.True(info is { CanAssign: false, CanReport: false, CanPrioritize: false, CanDescribe: false });
    }

    [Fact]
    public async Task PriorityNeedsValuesAndSprintNeedsAnAnswer()
    {
        var stub = Site().On("GET", "/editmeta", """{"fields":{"priority":{"allowedValues":[]}}}""").On("GET", "/agile/1.0/issue/WEB-1", "{}", 404);
        var info = await Editor(stub).Load(issue, null);
        Assert.False(info.CanPrioritize);
        Assert.False(info.SprintKnown);
        Assert.False(info.CanPlan);
        await Assert.ThrowsAsync<ApiException>(() => Editor(Site().On("GET", "/issue/WEB-1?fields=priority", "{}", 403)).Load(issue, null));
    }

    [Fact]
    public void SprintBoardIsOwnLastOrOpen()
    {
        JiraEditInfo Of(string agile, JiraBoard? open, bool subtask = false) => JiraEditRules.Parse(null, Json(Raw), Json(agile), issue with { IsSubtask = subtask }, open);
        const string none = """{"fields":{"sprint":null}}""";
        var scrum = new JiraBoard(7, "B", "scrum", "WEB");
        Assert.Equal(6, Of("""{"fields":{"closedSprints":[{"originBoardId":5},{"originBoardId":6}]}}""", scrum).SprintBoard);
        Assert.Equal(7, Of(none, scrum).SprintBoard);
        Assert.Null(Of(none, scrum with { ProjectKey = "OPS" }).SprintBoard);
        Assert.Null(Of(none, scrum with { Type = "kanban" }).SprintBoard);
        Assert.False(Of(none, null).CanPlan);
        Assert.False(Of(none, scrum, true).CanPlan);
    }

    [Fact]
    public void PeopleAreWrittenTheWayTheSiteWants()
    {
        var both = new JiraPerson("a1", "ann", "Ann", null);
        Assert.Equal("""{"accountId":"a1"}""", JiraEditRules.Reference(both, JiraSiteKind.Cloud).ToJsonString());
        Assert.Equal("""{"name":"ann"}""", JiraEditRules.Reference(both, JiraSiteKind.Server).ToJsonString());
        Assert.Equal("""{"name":"ann"}""", JiraEditRules.Reference(both with { AccountId = null }, JiraSiteKind.Cloud).ToJsonString());
        Assert.Equal("""{"accountId":null}""", JiraEditRules.Unassigned(JiraSiteKind.Cloud).ToJsonString());
        Assert.Equal("""{"name":null}""", JiraEditRules.Unassigned(JiraSiteKind.Server).ToJsonString());
        Assert.Null(JiraClient.ParsePerson(Json("""{"accountId":"x"}""")));
    }

    [Fact]
    public void SiteKindFollowsTheAccount()
    {
        var server = new Uri("https://jira.acme.com");
        var named = new JiraPerson(null, "ann", "Ann", null);
        Assert.Equal(JiraSiteKind.Cloud, JiraEditRules.Kind(Ann, null, server));
        Assert.Equal(JiraSiteKind.Server, JiraEditRules.Kind(named, Ann, JiraSamples.Acme));
        Assert.Equal(JiraSiteKind.Cloud, JiraEditRules.Kind(null, Ann, server));
        Assert.Equal(JiraSiteKind.Server, JiraEditRules.Kind(null, named, JiraSamples.Acme));
        Assert.Equal(JiraSiteKind.Cloud, JiraEditRules.Kind(null, null, JiraSamples.Acme));
        Assert.Equal(JiraSiteKind.Server, JiraEditRules.Kind(null, null, server));
    }

    [Fact]
    public async Task NobodyFoundIsOneRequest()
    {
        var stub = Site().On("GET", "/user/assignable/search", "[]");
        Assert.Empty(await Editor(stub).SearchPeople(issue, "zed", Ann, false));
        Assert.Equal("GET /rest/api/2/user/assignable/search?issueKey=WEB-1&query=zed&maxResults=40", stub.Calls("/user/").Single());
    }

    [Fact]
    public async Task ServerSearchUsesTheUserName()
    {
        var stub = Site().On("GET", "/myself", """{"name":"alex","displayName":"Alex"}""").On("GET", "/user/", """[{"name":"rob","displayName":"Rob"}]""");
        var editor = Editor(stub);
        Assert.Single(await editor.SearchPeople(issue, "r b", null, true));
        await editor.SearchPeople(issue, "", null, true);
        Assert.Equal(new[] { "GET /rest/api/2/user/search?username=r b&maxResults=40", "GET /rest/api/2/user/assignable/search?issueKey=WEB-1&username=&maxResults=40" }, stub.Calls("/user/"));
        Assert.Single(stub.Calls("/myself"));
    }

    [Fact]
    public void ListHidesAppsAndShowsMeAndTheCurrentPerson()
    {
        var me = new JiraPerson("me", null, "Alex", null, null, "atlassian");
        var found = new[] { new JiraPerson("bot", null, "Bot", null, null, "app"), new JiraPerson("b1", null, "Bob", null), me };
        Assert.Equal(new[] { "me", "a1", "b1" }, JiraEditRules.People(found, me, Ann, "").Select(p => p.Id));
        Assert.Equal(new[] { "me", "b1" }, JiraEditRules.People(found, me, Ann, "b").Select(p => p.Id));
    }

    [Fact]
    public async Task OlderSearchNeverReplacesANewerOne()
    {
        var first = new TaskCompletionSource<IReadOnlyList<JiraPerson>>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var search = new JiraPeopleSearch((q, _) => q == "a" ? first.Task : Task.FromResult<IReadOnlyList<JiraPerson>>(new[] { Ann }), TimeSpan.Zero);
        var older = search.Run("a");
        Assert.Single((await search.Run("ab"))!);
        first.SetResult(new[] { Ann, Ann });
        Assert.Null(await older);
    }

    [Fact]
    public async Task EditsSendTheirBodiesAndPublish()
    {
        var stub = Site();
        var editor = Editor(stub);
        var info = await editor.Load(issue, null);
        var saved = await editor.Assign(issue, info, new JiraPerson("b1", null, "Bob", null));
        Assert.Equal((JiraEditOutcome.Saved, "Fresh"), (saved.Outcome, saved.Issue!.Summary));
        await editor.Assign(issue, info, null);
        await editor.SetReporter(issue, info, Ann);
        await editor.SetPriority(issue, info, "1");
        Assert.Equal(new[] { """{"accountId":"b1"}""", """{"accountId":null}""", """{"fields":{"reporter":{"accountId":"a1"}}}""", """{"fields":{"priority":{"id":"1"}}}""" }, stub.Bodies("PUT").Select(b => b!.ToJsonString()));
        Assert.Equal(4, published.Count);
        Assert.False(gate.IsRunning(issue.Url));
    }

    [Fact]
    public async Task CurrentValueIsNotWritten()
    {
        var stub = Site();
        var editor = Editor(stub);
        var info = await editor.Load(issue, null);
        Assert.Equal(JiraEditOutcome.Nothing, (await editor.Assign(issue, info, Ann)).Outcome);
        Assert.Equal(JiraEditOutcome.Nothing, (await editor.SetPriority(issue, info, "2")).Outcome);
        Assert.Equal(JiraEditOutcome.Nothing, (await editor.SetSprint(issue, info, 11)).Outcome);
        Assert.Equal(JiraEditOutcome.Nothing, (await editor.SetDescription(issue, info, "h3. Old\rtext")).Outcome);
        Assert.Empty(stub.Calls("PUT"));
        using (gate.TryBegin(issue.Url)) Assert.Equal(JiraEditOutcome.Busy, (await editor.SetPriority(issue, info, "1")).Outcome);
    }

    [Fact]
    public async Task RefusedEditGivesOnlyTheFieldTexts()
    {
        var stub = Site().On("PUT", "/issue/WEB-1", """{"errorMessages":[],"errors":{"priority":"Priority is locked."}}""", 400);
        var editor = Editor(stub);
        var result = await editor.SetPriority(issue, await editor.Load(issue, null), "1");
        Assert.Equal((JiraEditOutcome.Refused, "Priority is locked."), (result.Outcome, result.Error));
        Assert.Empty(published);
    }

    [Fact]
    public async Task WebPageIsNotASavedEdit()
    {
        var editor = Editor(Site().On("PUT", "/issue/WEB-1", "<html></html>"));
        Assert.Equal(JiraEditOutcome.Refused, (await editor.SetPriority(issue, await editor.Load(issue, null), "1")).Outcome);
    }

    [Fact]
    public async Task FailedRereadStillCountsAsSaved()
    {
        var editor = Editor(Site().On("GET", "/issue/WEB-1?fields=summary", "{}", 500));
        var result = await editor.SetPriority(issue, await editor.Load(issue, null), "1");
        Assert.Equal((JiraEditOutcome.Saved, null, "High"), (result.Outcome, result.Error, result.Issue!.Priority));
    }

    [Fact]
    public async Task ForeignDescriptionIsAConflict()
    {
        var stub = Site();
        var editor = Editor(stub);
        var info = await editor.Load(issue, null);
        stub.On("GET", "/issue/WEB-1?fields=priority", """{"fields":{"description":"Theirs"}}""");
        var conflict = await editor.SetDescription(issue, info, "Mine");
        Assert.Equal((JiraEditOutcome.Conflict, "Theirs"), (conflict.Outcome, conflict.Theirs));
        Assert.Empty(stub.Calls("PUT"));
        Assert.Equal(JiraEditOutcome.Saved, (await editor.SetDescription(issue, info, "Mine\rline", true)).Outcome);
        Assert.Equal("Mine\nline", stub.Bodies("PUT").Single()!["fields"]!["description"]!.GetValue<string>());
    }

    [Fact]
    public async Task SprintChangeIsAnnounced()
    {
        var stub = Site();
        long? announced = null;
        gate.SprintMoved += (_, sprint) => announced = sprint;
        var editor = Editor(stub);
        await editor.SetSprint(issue, await editor.Load(issue, null), 12);
        Assert.Equal(12, announced);
        Assert.Equal("POST /rest/agile/1.0/sprint/12/issue", stub.Calls("POST").Single());
    }

    private static JiraTransition Step(string fields) => JiraClient.ParseTransitions(Json($$"""{"transitions":[{"id":"5","name":"Done","to":{"id":"5","name":"Done"},"fields":{{fields}}}]}""")).Single();

    private const string Resolution = """{"resolution":{"required":true,"hasDefaultValue":false,"name":"Resolution","schema":{"type":"resolution"},"allowedValues":[{"id":"10","name":"Fixed"}]},"comment":{"required":false,"schema":{"type":"string"}},"priority":{"required":true,"hasDefaultValue":true,"schema":{"type":"priority"}}}""";

    [Fact]
    public void RequiredFieldsBecomeControls()
    {
        var resolution = JiraEditRules.Required(Step(Resolution)).Single();
        Assert.Equal((JiraFieldKind.Choice, "Resolution", "Fixed"), (resolution.Kind, resolution.Name, resolution.Options.Single().Name));
        var mixed = JiraEditRules.Required(Step("""{"a":{"required":true,"name":"Size","schema":{"type":"option"},"allowedValues":[{"id":1,"value":"Big"}]},"b":{"required":true,"name":"Points","schema":{"type":"number"}},"c":{"required":true,"name":"Due","schema":{"type":"date"}},"d":{"required":true,"name":"Note","schema":{"type":"string"}}}"""));
        Assert.Equal(new[] { JiraFieldKind.Choice, JiraFieldKind.Number, JiraFieldKind.Date, JiraFieldKind.Text }, mixed.Select(f => f.Kind));
        Assert.Null(JiraEditRules.Unsupported(mixed));
        var body = JiraEditRules.Answers(mixed, new Dictionary<string, string> { ["a"] = "1", ["b"] = "2.5", ["c"] = "2026-12-24", ["d"] = " ok " });
        Assert.Equal("""{"a":{"id":"1"},"b":2.5,"c":"2026-12-24","d":"ok"}""", body!.ToJsonString());
        Assert.Null(JiraEditRules.Answers(mixed, new Dictionary<string, string> { ["a"] = "9", ["b"] = "x", ["c"] = "24.12.2026" }));
        var other = JiraEditRules.Required(Step("""{"v":{"required":true,"name":"Fix versions","schema":{"type":"array"},"allowedValues":[{"id":"1","name":"1.0"}]},"u":{"required":true,"name":"Tester","schema":{"type":"user"}}}"""));
        Assert.Equal("Jira needs Fix versions, Tester for this step.", JiraEditRules.Unsupported(other));
    }

    [Fact]
    public async Task RequiredFieldsAreAskedUntilJiraAgrees()
    {
        var answers = 0;
        var stub = Site().On("POST", "/transitions", _ => ++answers == 1 ? (400, """{"errors":{"resolution":"Not this one."}}""") : (204, ""));
        var asked = new List<string?>();
        var result = await Editor(stub).Move(issue, Step(Resolution), question =>
        {
            asked.Add(question.Error);
            return Task.FromResult<IReadOnlyDictionary<string, string>?>(new Dictionary<string, string> { ["resolution"] = "10" });
        });
        Assert.Equal(JiraEditOutcome.Saved, result.Outcome);
        Assert.Equal(new[] { null, "Not this one." }, asked);
        Assert.Equal("""{"transition":{"id":"5"},"fields":{"resolution":{"id":"10"}}}""", stub.Bodies("POST")[1]!.ToJsonString());
    }

    [Fact]
    public async Task CancelledOrUnsupportedStepIsNotSent()
    {
        var stub = Site();
        var editor = Editor(stub);
        Assert.Equal(JiraEditOutcome.Cancelled, (await editor.Move(issue, Step(Resolution), _ => Task.FromResult<IReadOnlyDictionary<string, string>?>(null))).Outcome);
        var refused = await editor.Move(issue, Step("""{"u":{"required":true,"name":"Tester","schema":{"type":"user"}}}"""), _ => throw new InvalidOperationException());
        Assert.Equal("Jira needs Tester for this step.", refused.Error);
        Assert.Empty(stub.Calls("POST"));
        Assert.Empty(published);
        Assert.False(gate.IsRunning(issue.Url));
    }

    [Fact]
    public async Task BoardMoveAsksForFieldsToo()
    {
        var stub = Site()
            .On("GET", "/board?", """{"values":[{"id":1,"name":"Web","type":"kanban"}],"isLast":true}""")
            .On("GET", "/configuration", """{"columnConfig":{"columns":[{"name":"To Do","statuses":[{"id":"1"}]},{"name":"Done","statuses":[{"id":"5"}]}]}}""")
            .On("GET", "/board/1/issue?", """{"issues":[{"key":"WEB-1","fields":{"summary":"s","status":{"id":"1","name":"To Do"}}}],"total":1}""")
            .On("GET", "/transitions", $$"""{"transitions":[{"id":"5","name":"Done","to":{"id":"5","name":"Done"},"fields":{{Resolution}}}]}""");
        using var store = new JiraBoardStore(JiraSamples.Store(dir, stub, ("c1", "acme.atlassian.net", "t")), new Settings(Path.Combine(dir, "board.json")), gate);
        await store.Open();
        var done = store.Page!.Grouping.Groups[1].Column;
        var result = await store.Move("WEB-1", done, null, _ => Task.FromResult<JiraTransition?>(null), _ => Task.FromResult<IReadOnlyDictionary<string, string>?>(null));
        Assert.Equal(JiraMoveOutcome.Cancelled, result.Outcome);
        Assert.Equal("1", store.Page.Issues.Single().StatusId);
        Assert.Equal("Jira needs Resolution for this step.", (await store.Move("WEB-1", done, null, _ => Task.FromResult<JiraTransition?>(null))).Error);
        Assert.Empty(stub.Calls("POST"));
    }
}

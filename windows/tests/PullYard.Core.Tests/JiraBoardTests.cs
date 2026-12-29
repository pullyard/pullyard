using System.Text.Json;
using PullYard.Core.Jira;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

public class JiraBoardTests : IDisposable
{
    private static readonly JiraColumn ToDo = new("To Do", new[] { "1" });
    private static readonly JiraColumn Doing = new("In Progress", new[] { "3", "4" });
    private static readonly JiraColumn Done = new("Done", new[] { "5" });
    private static readonly JiraColumn[] Columns = { ToDo, Doing, Done };

    private readonly string dir = Path.Combine(Path.GetTempPath(), "pullyard-jira-board-" + Guid.NewGuid().ToString("N"));
    private readonly JiraWriteGate gate = new();
    private DateTimeOffset clock = new(2026, 12, 20, 12, 0, 0, TimeSpan.Zero);

    public void Dispose()
    {
        if (Directory.Exists(dir)) Directory.Delete(dir, true);
    }

    private static JiraIssue Card(string key, string status, string? person = null, string summary = "Work", params string[] labels) =>
        JiraSamples.Item(key) with { Summary = summary, StatusId = status, Status = "S" + status, Labels = labels, Assignee = person, AssigneePerson = person is null ? null : new JiraPerson(null, null, person, null) };

    private static IEnumerable<string> KeysOf(IEnumerable<JiraIssue> issues) => issues.Select(i => i.Key);

    [Fact]
    public void BoardIsPickedInOrder()
    {
        var boards = new JiraBoard[] { new(1, "A", "kanban", "WEB"), new(2, "B", "scrum", "OPS"), new(3, "C", "scrum", "WEB"), new(4, "D", "simple", null) };
        Assert.Equal(4, JiraBoards.Pick(boards, 4, 1, new[] { "WEB" })!.Id);
        Assert.Equal(1, JiraBoards.Pick(boards, 9, 1, new[] { "WEB" })!.Id);
        Assert.Equal(3, JiraBoards.Pick(boards, null, 9, new[] { "WEB" })!.Id);
        Assert.Equal(2, JiraBoards.Pick(boards, null, null, new[] { "X" })!.Id);
        Assert.Equal(1, JiraBoards.Pick(new[] { boards[0], boards[3] }, null, null, new[] { "WEB" })!.Id);
        Assert.Null(JiraBoards.Pick(Array.Empty<JiraBoard>(), 1, 1, Array.Empty<string>()));
    }

    [Fact]
    public void CardsAreGroupedByStatusId()
    {
        var number = JiraSamples.Parse("""{"key":"KK-1","fields":{"status":{"id":3,"name":"Doing"}}}""");
        var grouping = JiraBoards.Group(new[] { number, Card("KK-2", "3"), Card("KK-3", "99") }, Columns.Append(new JiraColumn("Hidden", Array.Empty<string>())).ToList());
        Assert.Equal(new[] { "To Do", "In Progress", "Done" }, grouping.Groups.Select(g => g.Column.Name));
        Assert.Equal(new[] { "KK-1", "KK-2" }, KeysOf(grouping.Groups[1].Issues));
        Assert.Equal(1, grouping.Unmapped);
        Assert.True(grouping.CanMove);
    }

    [Fact]
    public void WithoutColumnsCardsAreGroupedByStatus()
    {
        var grouping = JiraBoards.Group(new[] { Card("KK-1", "3"), Card("KK-2", "1"), Card("KK-3", "3") }, null);
        Assert.Equal(new[] { "S3", "S1" }, grouping.Groups.Select(g => g.Column.Name));
        Assert.Equal(new[] { "KK-1", "KK-3" }, KeysOf(grouping.Groups[0].Issues));
        Assert.False(grouping.CanMove);
    }

    [Fact]
    public void MovePlansFollowTheWholeColumn()
    {
        var cards = new[] { Card("KK-1", "1"), Card("KK-2", "3"), Card("KK-3", "4"), Card("KK-4", "1") };
        var before = JiraBoards.PlanMove(cards, Doing, "KK-1", "KK-3");
        Assert.True(before.Transition);
        Assert.Equal(new JiraRank(true, "KK-3"), before.Rank);
        Assert.Equal(new[] { "KK-2", "KK-1", "KK-3", "KK-4" }, KeysOf(before.Order));
        var end = JiraBoards.PlanMove(cards, Doing, "KK-1", null);
        Assert.Equal(new JiraRank(false, "KK-3"), end.Rank);
        var empty = JiraBoards.PlanMove(cards, Done, "KK-1", null);
        Assert.True(empty.Transition);
        Assert.Null(empty.Rank);
    }

    [Fact]
    public void MovesWithoutEffectAreNothing()
    {
        var cards = new[] { Card("KK-1", "1"), Card("KK-2", "1"), Card("KK-3", "5") };
        Assert.True(JiraBoards.PlanMove(cards, ToDo, "KK-1", "KK-1").IsNothing);
        Assert.True(JiraBoards.PlanMove(cards, ToDo, "KK-1", "KK-2").IsNothing);
        Assert.True(JiraBoards.PlanMove(cards, ToDo, "KK-2", null).IsNothing);
        Assert.True(JiraBoards.PlanMove(cards, Done, "KK-3", null).IsNothing);
        Assert.True(JiraBoards.PlanMove(cards, Done, "KK-9", null).IsNothing);
        Assert.Equal(new JiraRank(false, "KK-2"), JiraBoards.PlanMove(cards, ToDo, "KK-1", null).Rank);
        Assert.Equal(new JiraRank(true, "KK-1"), JiraBoards.PlanMove(cards, ToDo, "KK-2", "KK-1").Rank);
    }

    [Fact]
    public void StepsJumpOverHiddenCards()
    {
        var cards = new[] { Card("KK-1", "1"), Card("KK-2", "1"), Card("KK-3", "1"), Card("KK-4", "1") };
        var visible = new[] { cards[0], cards[2] };
        Assert.Equal(new JiraRank(true, "KK-4"), JiraBoards.PlanStep(cards, ToDo, visible, "KK-1", false).Rank);
        Assert.Equal(new JiraRank(true, "KK-1"), JiraBoards.PlanStep(cards, ToDo, visible, "KK-3", true).Rank);
        Assert.True(JiraBoards.PlanStep(cards, ToDo, visible, "KK-1", true).IsNothing);
        Assert.True(JiraBoards.PlanStep(cards, ToDo, visible, "KK-3", false).IsNothing);
        Assert.Equal(new JiraRank(false, "KK-4"), JiraBoards.PlanStep(cards, ToDo, cards, "KK-3", false).Rank);
    }

    [Fact]
    public void TransitionIsRefusedPickedOrAsked()
    {
        JiraTransition Step(string id, string to) => new(id, "T" + id, "S" + to, "", to);
        Assert.True(JiraBoards.ChooseTransition(new[] { Step("1", "5"), new JiraTransition("2", "No id", "S3", "") }, Doing).IsRefused);
        Assert.Equal("1", JiraBoards.ChooseTransition(new[] { Step("1", "3"), Step("2", "3") }, Doing).Pick!.Id);
        var ask = JiraBoards.ChooseTransition(new[] { Step("1", "3"), Step("2", "4"), Step("3", "3") }, Doing);
        Assert.Null(ask.Pick);
        Assert.Equal(new[] { "S3", "S4" }, ask.Options.Select(o => o.To));
        Assert.Equal("KK-1 can’t move from To Do to Done. The Jira workflow doesn’t allow that step.", JiraBoards.RefusedMove("KK-1", "To Do", "Done"));
    }

    [Fact]
    public void TitlesAreSplitIntoTags()
    {
        static string Split(string text) => JiraBoards.SplitTitle(text) is var (tags, title) ? string.Join("|", tags) + ">" + title : "";
        Assert.Equal("Mobile|Bug>Fix x", Split("[Mobile] [Bug] - Fix x"));
        Assert.Equal(">Fix x", Split("[Fix x]"));
        Assert.Equal(">[]x", Split("[]x"));
        Assert.Equal(">[A tag that is far too long for a pill] Fix", Split("[A tag that is far too long for a pill] Fix"));
        Assert.Equal(">[A] [B]", Split("[A] [B]"));
    }

    [Fact]
    public void ChildProgressCombinesSubtasksAndCards()
    {
        var story = JiraSamples.Item("AA-1", "indeterminate") with { Subtasks = new[] { JiraSamples.Item("AA-5", "done") } };
        var cards = new[] { story, JiraSamples.Item("AA-2", "done") with { ParentKey = "AA-1" }, JiraSamples.Item("AA-3") with { ParentKey = "AA-1" }, JiraSamples.Item("AA-5", "done") with { ParentKey = "AA-1" } };
        var progress = JiraBoards.ChildProgress(cards);
        Assert.Equal(new JiraChildProgress(2, 3), progress["AA-1"]);
        Assert.False(progress.ContainsKey("AA-2"));
    }

    [Fact]
    public void ColumnTakesTheCategoryOfMostCards()
    {
        JiraIssue Of(string category) => JiraSamples.Item("KK-1", category);
        Assert.Equal("done", JiraBoards.ColumnCategory(new[] { Of("done"), Of("done"), Of("new") }, 0, 3));
        Assert.Equal("indeterminate", JiraBoards.ColumnCategory(new[] { Of("done"), Of("indeterminate"), Of("new") }, 0, 3));
        Assert.Equal("new", JiraBoards.ColumnCategory(new[] { Of("done"), Of("new") }, 2, 3));
        Assert.Equal(new[] { "new", "indeterminate", "done" }, Enumerable.Range(0, 3).Select(i => JiraBoards.ColumnCategory(Array.Empty<JiraIssue>(), i, 3)));
    }

    [Fact]
    public void FiltersByPersonAndSearch()
    {
        var a = Card("KRIS-721", "1", "Rafael", "View integration button", "Meetings");
        var b = Card("KRIS-5", "1", null, "Typography");
        var none = Array.Empty<string>();
        Assert.True(JiraPeople.Matches(a, none, ""));
        Assert.True(JiraPeople.Matches(a, new[] { "Rafael" }, "integration"));
        Assert.True(JiraPeople.Matches(a, none, "meet"));
        Assert.True(JiraPeople.Matches(a, none, "kris-72"));
        Assert.False(JiraPeople.Matches(b, new[] { "Rafael" }, ""));
        Assert.True(JiraPeople.Matches(b, new[] { JiraPeople.Unassigned }, " typo "));
        var account = a with { AssigneePerson = new JiraPerson("id-1", "raf", "Rafael", null) };
        Assert.True(JiraPeople.Matches(account, new[] { "id-1" }, ""));
        Assert.False(JiraPeople.Matches(account, new[] { "Rafael" }, ""));
        Assert.Equal(new[] { "Me", "Ann", "Rafael" }, JiraPeople.Assignees(new[] { a, b, Card("KK-1", "1", "Ann"), Card("KK-2", "1", "Me") }, new JiraPerson(null, null, "Me", null)).Select(p => p.DisplayName));
    }

    [Fact]
    public void SavedFilterDistinguishesNoChoiceFromEveryone()
    {
        var settings = new Settings(Path.Combine(dir, "settings.json"));
        var me = new JiraPerson("me", null, "Me", null);
        Assert.Equal(new[] { "me" }, JiraPeople.Selected(JiraPeople.Saved(settings, "c1"), me));
        JiraPeople.Save(settings, "c1", Array.Empty<string>());
        Assert.Empty(JiraPeople.Selected(JiraPeople.Saved(settings, "c1"), me));
        JiraPeople.Save(settings, "c1", new[] { "x", JiraPeople.Unassigned });
        Assert.Equal(new[] { "x", JiraPeople.Unassigned }, JiraPeople.Selected(JiraPeople.Saved(new Settings(Path.Combine(dir, "settings.json")), "c1"), me));
        Assert.Empty(JiraPeople.Selected(null, null));
    }

    [Fact]
    public void RefusalRemovesOnlyItself()
    {
        var operations = new JiraOperations();
        var cards = new[] { Card("AA-1", "1"), Card("BB-1", "1") };
        var a = operations.Begin(new JiraStatusChange(cards[0].Url, "Done", "done", "5"));
        operations.Begin(new JiraStatusChange(cards[1].Url, "Done", "done", "5"));
        operations.Refuse(a);
        Assert.Equal(new[] { "1", "5" }, operations.Apply(cards).Select(c => c.StatusId));
        var newer = cards.Append(Card("CC-1", "1")).ToList();
        operations.Loaded(operations.Version, newer);
        Assert.Equal(new[] { "AA-1", "BB-1", "CC-1" }, KeysOf(operations.Apply(newer)));
        Assert.Equal("5", operations.Apply(newer)[1].StatusId);
    }

    [Fact]
    public void ConfirmedChangeOutlivesOlderLoads()
    {
        var old = Card("AA-1", "1") with { Updated = clock };
        var fresh = Card("AA-1", "5") with { Updated = clock.AddMinutes(5) };
        var operations = new JiraOperations();
        var started = operations.Version;
        var change = operations.Begin(new JiraStatusChange(old.Url, "Done", "done", "5"));
        operations.Replace(change, new JiraIssueChange(fresh));
        operations.Confirm(change, fresh.Updated);
        operations.Loaded(started, new[] { old });
        Assert.Equal("5", operations.Apply(new[] { old })[0].StatusId);
        operations.Loaded(operations.Version, new[] { old });
        Assert.Equal("5", operations.Apply(new[] { old })[0].StatusId);
        var newest = Card("AA-1", "3") with { Updated = clock.AddMinutes(6) };
        operations.Loaded(operations.Version, new[] { newest });
        Assert.Equal("3", operations.Apply(new[] { newest })[0].StatusId);
        Assert.Empty(operations.Items);
    }

    [Fact]
    public void PlaceFallsBackToTheEndOfItsColumn()
    {
        var operations = new JiraOperations();
        var cards = new[] { Card("KK-1", "1"), Card("KK-2", "1"), Card("KK-3", "3"), Card("KK-4", "1") };
        operations.Begin(new JiraPlaceChange(cards[3].Url, new JiraRank(true, "KK-1"), ToDo));
        Assert.Equal(new[] { "KK-4", "KK-1", "KK-2", "KK-3" }, KeysOf(operations.Apply(cards)));
        Assert.Equal(new[] { "KK-2", "KK-4", "KK-3" }, KeysOf(operations.Apply(new[] { cards[3], cards[1], cards[2] })));
        Assert.Equal(new[] { "KK-3" }, KeysOf(operations.Apply(new[] { cards[2] })));
    }

    [Fact]
    public void PublishedItemKeepsListLabelsAndUpdatesRelatives()
    {
        var card = Card("KK-1", "1", null, "Old", "ios") with { ConnectionId = "c1" };
        var parent = Card("KK-2", "1") with { Subtasks = new[] { card } };
        var operations = new JiraOperations();
        operations.Publish(new JiraIssueChange(card with { Summary = "New", Labels = null, ConnectionId = "c2", StatusCategory = "done" }), null);
        var applied = operations.Apply(new[] { card, parent });
        Assert.Equal(("New", "c1"), (applied[0].Summary, applied[0].ConnectionId));
        Assert.Equal(new[] { "ios" }, applied[0].Labels);
        Assert.True(applied[1].Subtasks![0].IsDone);
        operations.Publish(new JiraIssueChange(card with { Labels = Array.Empty<string>() }), null);
        Assert.Empty(operations.Apply(new[] { card })[0].Labels!);
        Assert.Single(operations.Items);
    }

    private const string Config = """{"columnConfig":{"columns":[{"name":"To Do","statuses":[{"id":"1"}]},{"name":"In Progress","statuses":[{"id":3}]},{"name":"Done","statuses":[{"id":"5"}]}]}}""";

    private static string Raw(string key, string status, string updated = "2026-12-20T09:00:00.000+0000") =>
        $$$"""{"key":"{{{key}}}","fields":{"summary":"Sum {{{key}}}","status":{"id":"{{{status}}}","name":"S{{{status}}}","statusCategory":{"key":"{{{(status == "5" ? "done" : "new")}}}"}},"updated":"{{{updated}}}"}}""";

    private static string List(params string[] issues) => $$"""{"issues":[{{string.Join(",", issues)}}],"total":{{issues.Length}}}""";

    private static string Steps(params string[] to) =>
        """{"transitions":[""" + string.Join(",", to.Select((t, i) => $$$$"""{"id":"{{{{i + 1}}}}","name":"Go {{{{t}}}}","to":{"id":"{{{{t}}}}","name":"S{{{{t}}}}","statusCategory":{"key":"new"}}}""")) + "]}";

    private static JiraStub Site(string type = "scrum") => new JiraStub()
        .On("GET", "/rest/api/2/myself", """{"accountId":"me","displayName":"Alex"}""")
        .On("GET", "/rest/agile/1.0/board?", $$$"""{"values":[{"id":1,"name":"Web","type":"{{{type}}}","location":{"projectKey":"WEB"}}],"isLast":true}""")
        .On("GET", "/configuration", Config)
        .On("GET", "/sprint?state=active", """{"values":[{"id":11,"name":"Now","state":"active"}]}""")
        .On("GET", "/sprint/11/issue", List(Raw("AA-1", "1"), Raw("BB-1", "1"), Raw("DD-1", "5")))
        .On("GET", "/transitions", Steps("3", "5"))
        .On("POST", "/transitions", "", 204)
        .On("PUT", "/issue/rank", "", 204)
        .On("GET", "/issue/AA-1?", Raw("AA-1", "3", "2026-12-20T10:00:00.000+0000"))
        .On("GET", "/issue/BB-1?", Raw("BB-1", "3", "2026-12-20T10:00:00.000+0000"));

    private JiraBoardStore Store(JiraStub stub, JiraCache? cache = null) => Store(JiraSamples.Store(dir, stub, ("c1", "acme.atlassian.net", "t")), cache);

    private JiraBoardStore Store(JiraConnections connections, JiraCache? cache = null) =>
        new(connections, new Settings(Path.Combine(dir, "board.json")), gate, cache, () => clock);

    private static string Shown(JiraBoardStore store) => string.Join(" ", store.Page!.Issues.Select(i => $"{i.Key}:{i.StatusId}"));

    private static Task<JiraMoveResult> Move(JiraBoardStore store, string key, int column, string? before = null) =>
        store.Move(key, store.Page!.Grouping.Groups[column].Column, before, _ => Task.FromResult<JiraTransition?>(null));

    [Fact]
    public async Task LoadsTheActiveSprint()
    {
        var stub = Site();
        using var store = Store(stub);
        await store.Open();
        Assert.Equal(JiraBoardState.Ready, store.State);
        Assert.Equal("AA-1:1 BB-1:1 DD-1:5", Shown(store));
        Assert.Equal((1, 3), (store.Page!.Done, store.Page.Total));
        Assert.Equal(new[] { "me" }, store.People);
        Assert.Equal("https://acme.atlassian.net/secure/RapidBoard.jspa?rapidView=1", store.BoardUrl);
        var calls = stub.Calls().Count;
        await store.Open();
        Assert.Equal(calls, stub.Calls().Count);
        clock = clock.AddSeconds(61);
        await store.Open();
        Assert.True(stub.Calls().Count > calls);
    }

    [Fact]
    public async Task FailedSprintRequestKeepsTheOldBoard()
    {
        var stub = Site();
        using var store = Store(stub);
        await store.Open();
        stub.On("GET", "/sprint?state=active", "{}", 500);
        await store.Refresh();
        Assert.Equal("AA-1:1 BB-1:1 DD-1:5", Shown(store));
        Assert.Equal("Jira isn’t responding properly right now. Try again in a minute.", store.Page!.LoadError);
        Assert.Empty(stub.Calls("jql="));
    }

    [Fact]
    public async Task TeamBoardWithoutSprintsUsesTheBoardRequest()
    {
        var stub = Site("simple").On("GET", "/sprint?state=active", "{}", 400).On("GET", "/board/1/issue?", List(Raw("AA-1", "1")));
        using var store = Store(stub);
        await store.Open();
        Assert.Equal("AA-1:1", Shown(store));
        Assert.Contains("jql=" + JiraClient.KanbanJql, stub.Calls("/board/1/issue?").Single());
    }

    [Fact]
    public async Task KanbanDoesNotAskForSprints()
    {
        var stub = Site("kanban").On("GET", "/board/1/issue?", List(Raw("AA-1", "1")));
        using var store = Store(stub);
        await store.Open();
        Assert.Equal(JiraBoardState.Ready, store.State);
        Assert.Empty(stub.Calls("/sprint"));
    }

    [Fact]
    public async Task ClosedSprintLeavesNothingToAsk()
    {
        var stub = Site().On("GET", "/sprint?state=active", """{"values":[]}""");
        using var store = Store(stub);
        await store.Open();
        Assert.Equal(JiraBoardState.NoSprint, store.State);
        Assert.Empty(stub.Calls("/issue?"));
    }

    [Fact]
    public async Task ColumnsStayKnownWhenTheirRequestFails()
    {
        var stub = Site();
        using var store = Store(stub);
        await store.Open();
        stub.On("GET", "/configuration", "{}", 500);
        await store.Refresh();
        Assert.True(store.Page!.Grouping.CanMove);
        using var other = Store(JiraSamples.Store(dir, stub, ("c2", "acme.atlassian.net", "t")));
        await other.Open();
        Assert.False(other.Page!.Grouping.CanMove);
        Assert.Equal(new[] { "S1", "S5" }, other.Page.Grouping.Groups.Select(g => g.Column.Name));
    }

    [Fact]
    public async Task StatesWithoutABoard()
    {
        using var none = Store(JiraSamples.Store(dir, new JiraStub()));
        await none.Open();
        Assert.Equal(JiraBoardState.NotConnected, none.State);
        using var closed = Store(JiraSamples.Store(dir, new JiraStub(), ("c1", "acme.atlassian.net", null)));
        await closed.Open();
        Assert.Equal(JiraBoardState.NoToken, closed.State);
        Assert.Equal("C1 has no token. Reconnect it in Settings → Jira.", closed.Page!.LoadError);
        using var empty = Store(Site().On("GET", "/board?", """{"values":[],"isLast":true}"""));
        await empty.Open();
        Assert.Equal(JiraBoardState.NoBoards, empty.State);
        using var failed = Store(Site().On("GET", "/board?", "{}", 403));
        await failed.Open();
        Assert.Equal(JiraBoardState.Failed, failed.State);
        Assert.StartsWith("This Jira account can’t open boards.", failed.Page!.LoadError);
    }

    [Fact]
    public async Task MoveTransitionsRanksAndRereads()
    {
        var stub = Site().On("GET", "/sprint/11/issue", List(Raw("AA-1", "1"), Raw("BB-1", "3")));
        using var store = Store(stub);
        await store.Open();
        JiraIssue? published = null;
        gate.Published += i => published = i;
        var before = stub.Calls().Count;
        var held = stub.Hold("PUT", "/issue/rank");
        var moving = Move(store, "AA-1", 1, "BB-1");
        await stub.Seen("PUT");
        Assert.True(gate.IsRunning("https://acme.atlassian.net/browse/AA-1"));
        Assert.Equal(JiraMoveOutcome.Busy, (await Move(store, "AA-1", 2)).Outcome);
        held.SetResult();
        Assert.Equal(JiraMoveOutcome.Moved, (await moving).Outcome);
        Assert.Equal(new[] { "GET", "POST", "PUT", "GET" }, stub.Calls().Skip(before).Select(c => c.Split(' ')[0]));
        Assert.Equal("AA-1:3 BB-1:3", Shown(store));
        Assert.Equal("3", published!.StatusId);
        Assert.False(gate.IsRunning(published.Url));
    }

    [Fact]
    public async Task PendingMoveSurvivesAReload()
    {
        var stub = Site();
        using var store = Store(stub);
        await store.Open();
        var held = stub.Hold("POST", "/transitions");
        var moving = Move(store, "AA-1", 2);
        await stub.Seen("POST");
        await store.Refresh();
        Assert.Equal("5", store.Page!.Issues.Single(i => i.Key == "AA-1").StatusId);
        held.SetResult();
        await moving;
    }

    [Fact]
    public async Task RefusalKeepsOtherMovesAndNewCards()
    {
        var stub = Site().On("POST", "/issue/AA-1/transitions", """{"errorMessages":[],"errors":{"resolution":"Resolution is required."}}""", 400);
        using var store = Store(stub);
        await store.Open();
        var held = stub.Hold("POST", "/issue/AA-1/transitions");
        var refused = Move(store, "AA-1", 1);
        await stub.Seen("POST");
        Assert.Equal(JiraMoveOutcome.Moved, (await Move(store, "BB-1", 1)).Outcome);
        stub.On("GET", "/sprint/11/issue", List(Raw("AA-1", "1"), Raw("BB-1", "3"), Raw("CC-1", "1")));
        await store.Refresh();
        held.SetResult();
        var result = await refused;
        Assert.Equal("Resolution is required. Finish this change in Jira.", result.Error);
        Assert.Equal(result.Error, store.Page!.MoveError);
        Assert.Equal("AA-1:1 BB-1:3 CC-1:1", Shown(store));
        store.DismissError();
        Assert.Null(store.Page.MoveError);
    }

    [Fact]
    public async Task LoadFromBeforeTheConfirmationDoesNotUndoIt()
    {
        var stub = Site();
        using var store = Store(stub);
        await store.Open();
        var held = stub.Hold("GET", "/sprint/11/issue");
        var loading = store.Refresh();
        await stub.Seen("/sprint/11/issue", 2);
        await Move(store, "AA-1", 1);
        held.SetResult();
        await loading;
        Assert.Contains("AA-1:3", Shown(store));
        await store.Refresh();
        Assert.Contains("AA-1:3", Shown(store));
        stub.On("GET", "/sprint/11/issue", List(Raw("AA-1", "5", "2026-12-20T11:00:00.000+0000")));
        await store.Refresh();
        Assert.Equal("AA-1:5", Shown(store));
    }

    [Fact]
    public async Task OlderLoadIsIgnored()
    {
        var stub = Site();
        using var store = Store(stub);
        await store.Open();
        var held = stub.Hold("GET", "/sprint/11/issue");
        var older = store.Refresh();
        await stub.Seen("/sprint/11/issue", 2);
        stub.On("GET", "/sprint/11/issue", List(Raw("CC-1", "1")));
        await store.Refresh();
        held.TrySetResult();
        await older;
        Assert.Equal("CC-1:1", Shown(store));
        Assert.Null(store.Page!.LoadError);
        Assert.False(store.Page.IsLoading);
    }

    [Fact]
    public async Task RefusalOnAnotherConnectionStaysSilent()
    {
        var stub = Site();
        using var store = Store(JiraSamples.Store(dir, stub, ("c1", "acme.atlassian.net", "t"), ("c2", "other.atlassian.net", "t")));
        await store.Open();
        stub.On("POST", "/transitions", "{}", 403);
        var held = stub.Hold("POST", "/transitions");
        var moving = Move(store, "AA-1", 1);
        await stub.Seen("POST");
        await store.SelectConnection("c2");
        held.SetResult();
        var result = await moving;
        Assert.Equal((JiraMoveOutcome.Refused, null), (result.Outcome, result.Error));
        Assert.Equal("c2", store.Page!.ConnectionId);
        Assert.Null(store.Page.MoveError);
        Assert.Equal("AA-1:1 BB-1:1 DD-1:5", Shown(store));
        await store.SelectConnection("c1");
        Assert.Null(store.Page.MoveError);
        Assert.Equal("AA-1:1 BB-1:1 DD-1:5", Shown(store));
    }

    [Fact]
    public async Task RefusedRankAfterATransitionStillCounts()
    {
        var stub = Site().On("PUT", "/issue/rank", "{}", 403);
        using var store = Store(stub);
        await store.Open();
        var loads = stub.Calls("/sprint/11/issue").Count;
        var result = await Move(store, "AA-1", 2);
        Assert.Equal((JiraMoveOutcome.Moved, null), (result.Outcome, result.Error));
        await store.Page!.LoadTask;
        Assert.Equal(loads + 1, stub.Calls("/sprint/11/issue").Count);
        Assert.Contains("AA-1:3", Shown(store));
        Assert.Null(store.Page.LoadError);
    }

    [Fact]
    public async Task RefusedRankInTheSameColumnGoesBack()
    {
        var stub = Site().On("PUT", "/issue/rank", """{"entries":[{"status":403,"errors":["No permission to rank."]}]}""", 207);
        using var store = Store(stub);
        await store.Open();
        var result = await store.Step("AA-1", false, store.Page!.Issues);
        Assert.Equal("No permission to rank.", result.Error);
        Assert.Equal("AA-1:1 BB-1:1 DD-1:5", Shown(store));
        Assert.Empty(stub.Calls("transitions"));
    }

    [Fact]
    public async Task UnansweredMoveShowsWhatJiraHas()
    {
        var stub = Site().On("POST", "/transitions", "", 0);
        using var store = Store(stub);
        await store.Open();
        var result = await Move(store, "AA-1", 1);
        await store.Page!.LoadTask;
        Assert.Equal("Jira didn’t answer in time. The change may have been saved.", result.Error);
        Assert.Single(stub.Calls("POST"));
        Assert.Contains("AA-1:3", Shown(store));
    }

    [Fact]
    public async Task SeveralStatusesAreAskedAndMayBeCancelled()
    {
        var stub = Site().On("GET", "/configuration", """{"columnConfig":{"columns":[{"name":"To Do","statuses":[{"id":"1"}]},{"name":"Rest","statuses":[{"id":"3"},{"id":"5"}]}]}}""");
        using var store = Store(stub);
        await store.Open();
        var target = store.Page!.Grouping.Groups[1].Column;
        var cancelled = await store.Move("AA-1", target, null, _ => Task.FromResult<JiraTransition?>(null));
        Assert.Equal(JiraMoveOutcome.Cancelled, cancelled.Outcome);
        Assert.Equal("AA-1:1 BB-1:1 DD-1:5", Shown(store));
        await store.Move("AA-1", target, null, q => Task.FromResult<JiraTransition?>(q.Options[1]));
        Assert.Equal("2", stub.Bodies("POST").Single()!["transition"]!["id"]!.GetValue<string>());
    }

    [Fact]
    public async Task ChangeFromElsewhereMovesTheCard()
    {
        using var store = Store(Site());
        await store.Open();
        gate.Publish(store.Page!.Issues[0] with { StatusId = "5", Status = "S5", StatusCategory = "done" });
        Assert.Equal("AA-1:5 BB-1:1 DD-1:5", Shown(store));
        gate.Publish(JiraSamples.Item("BB-1", "done", "https://other.atlassian.net") with { StatusId = "5" });
        Assert.Contains("BB-1:1", Shown(store));
    }

    [Fact]
    public async Task BoardIsShownFromDiskAndForgotten()
    {
        var folder = Path.Combine(dir, "cache");
        var cache = new JiraCache(folder, () => clock);
        var stub = Site();
        var connections = JiraSamples.Store(dir, stub, ("c1", "acme.atlassian.net", "t"));
        using (var store = Store(connections, cache))
        {
            await store.Open();
            await Move(store, "AA-1", 1);
            await cache.Idle;
        }
        clock = clock.AddSeconds(30);
        using var again = Store(connections, cache);
        var calls = stub.Calls().Count;
        await again.Open();
        Assert.Equal(calls, stub.Calls().Count);
        Assert.Contains("AA-1:3", Shown(again));
        Assert.Equal("Alex", again.Page!.Me!.DisplayName);
        Assert.True(again.Page.Grouping.CanMove);
        connections.Remove("c1");
        Assert.Empty(Directory.GetFiles(folder));
        Assert.Null(again.Page);
    }

    [Fact]
    public async Task CacheKeepsOnlyWhatItUnderstands()
    {
        var folder = Path.Combine(dir, "cache");
        var cache = new JiraCache(folder, () => clock);
        var file = JiraCache.BoardFile("../c1");
        Assert.Equal("c1.json", file);
        var data = new JiraBoardSnapshot(new[] { new JiraBoard(1, "Web", "scrum", "WEB") }, null, Columns, Array.Empty<JiraSprint>(), null, new[] { JiraSamples.Parse(JiraSamples.Full) }, null, true, false);
        cache.Write(file, data, clock);
        await cache.Idle;
        var saved = (await cache.Read<JiraBoardSnapshot>(file))!.Value;
        Assert.Equal(JsonSerializer.Serialize(data), JsonSerializer.Serialize(saved.Data));
        Assert.Equal(clock, saved.Time);
        clock = clock.AddDays(8);
        Assert.Null(await cache.Read<JiraBoardSnapshot>(file));
        clock = clock.AddDays(-8);
        var path = Path.Combine(folder, file);
        File.WriteAllText(path, File.ReadAllText(path).Replace("\"Version\":1", "\"Version\":2"));
        Assert.Null(await cache.Read<JiraBoardSnapshot>(file));
        File.WriteAllText(path, "{");
        Assert.Null(await cache.Read<JiraBoardSnapshot>(file));
        cache.Write(JiraCache.BoardFile("c1-7"), data, clock);
        cache.Write(JiraCache.BacklogFile("c1", 7), data, clock);
        await cache.Idle;
        cache.Delete("c1");
        Assert.Equal(new[] { "c1-7.json" }, Directory.GetFiles(folder).Select(Path.GetFileName));
    }
}

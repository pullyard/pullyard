using System.Globalization;
using PullYard.Core.Api;
using PullYard.Core.Util;

namespace PullYard.Core.Jira;

public sealed record JiraBacklogSection(JiraSprint? Sprint, IReadOnlyList<JiraIssue> Issues, bool Truncated = false)
{
    public long? SprintId => Sprint?.Id;
}

public sealed record JiraSectionCounts(int ToDo, int InProgress, int Done);

public static class JiraBacklogs
{
    public const string SubtaskNote = "Subtasks move with their parent.";

    public static IReadOnlyList<JiraBacklogSection> Build(IReadOnlyList<JiraSprint> sprints, IReadOnlyDictionary<long, JiraPage<JiraIssue>> planned, JiraPage<JiraIssue> backlog)
    {
        var seen = new HashSet<string>();
        List<JiraIssue> Fresh(IReadOnlyList<JiraIssue> issues) => issues.Where(i => seen.Add(i.Key)).ToList();
        var sections = sprints.OrderBy(s => s.IsActive ? 0 : 1)
            .Select(s => (Sprint: s, Page: planned.GetValueOrDefault(s.Id) ?? new JiraPage<JiraIssue>(Array.Empty<JiraIssue>(), false)))
            .Select(s => new JiraBacklogSection(s.Sprint, Fresh(s.Page.Items), s.Page.Truncated))
            .ToList();
        sections.Add(new JiraBacklogSection(null, Fresh(backlog.Items), backlog.Truncated));
        return sections;
    }

    public static IReadOnlyList<JiraBacklogSection> Move(IReadOnlyList<JiraBacklogSection> sections, string url, long? sprint)
    {
        var target = sections.FirstOrDefault(s => s.SprintId == sprint);
        var source = sections.FirstOrDefault(s => s.Issues.Any(i => i.Url == url));
        if (target is null || source is null || target == source) return sections;
        var moved = source.Issues.First(i => i.Url == url);
        return sections.Select(s =>
            s == source ? s with { Issues = s.Issues.Where(i => i.Url != url).ToList() }
            : s == target ? s with { Issues = s.Issues.Append(moved).ToList() }
            : s).ToList();
    }

    public static IReadOnlyList<JiraBacklogSection> Apply(IReadOnlyList<JiraBacklogSection> sections, IEnumerable<JiraOperation> operations)
    {
        var list = sections;
        foreach (var operation in operations.OrderBy(o => o.Sequence))
        {
            if (operation.Change is JiraSprintChange sprint) list = Move(list, sprint.Url, sprint.Sprint);
            else if (list.SelectMany(s => s.Issues).FirstOrDefault(i => i.Url == operation.Change.Url) is { } known)
                list = list.Select(s => s with { Issues = s.Issues.Select(i => JiraOperations.Changed(i, known, operation.Change)).ToList() }).ToList();
        }
        return list;
    }

    public static JiraSectionCounts Counts(IReadOnlyList<JiraIssue> issues)
    {
        var done = issues.Count(i => i.IsDone);
        var progress = issues.Count(i => i.StatusCategory == "indeterminate");
        return new JiraSectionCounts(issues.Count - done - progress, progress, done);
    }

    public static string? Dates(JiraSprint sprint)
    {
        static string Day(DateTimeOffset date) => date.ToLocalTime().ToString("d MMM", CultureInfo.InvariantCulture);
        return (sprint.Start, sprint.End) switch
        {
            ({ } start, { } end) => $"{Day(start)} – {Day(end)}",
            ({ } start, null) => $"from {Day(start)}",
            (null, { } end) => $"until {Day(end)}",
            _ => null
        };
    }
}

public sealed record JiraBacklogSnapshot(IReadOnlyList<JiraBacklogSection> Sections, bool HasBacklog);

public enum JiraBacklogState { NotConnected, NoToken, Loading, Failed, NoBoards, NoBacklog, Ready }

public sealed class JiraBacklogPage : JiraLoadPage
{
    private IReadOnlyList<JiraBacklogSection>? view;

    internal JiraBacklogPage(string connectionId, JiraBoard board) : base(connectionId)
    {
        Board = board;
    }

    public JiraBoard Board { get; }
    public IReadOnlyList<JiraBacklogSection> Sections => view ??= JiraBacklogs.Apply(Data.Sections, Operations.Items);
    public IReadOnlyList<JiraIssue> Issues => Sections.SelectMany(s => s.Issues).ToList();
    public bool CanMove => Board.UsesSprints;

    internal JiraBacklogSnapshot Data { get; private set; } = new(Array.Empty<JiraBacklogSection>(), true);
    internal int Moving { get; set; }
    internal bool ReloadWhenIdle { get; set; }

    internal void Touch() => view = null;

    internal void Set(JiraBacklogSnapshot data, DateTimeOffset time)
    {
        Data = data;
        LoadedAt = time;
        Touch();
    }

    internal JiraBacklogSnapshot Confirmed() => Data with
    {
        Sections = JiraBacklogs.Apply(Data.Sections, Operations.ConfirmedOnly().Items)
            .Select(s => s with { Issues = s.Issues.Select(i => i with { Description = "", Links = null }).ToList() }).ToList()
    };
}

public sealed class JiraBacklogStore : IDisposable
{
    private const int ParallelSprints = 4;

    private readonly JiraConnections connections;
    private readonly JiraBoardStore boards;
    private readonly JiraWriteGate gate;
    private readonly JiraCache? cache;
    private readonly Func<DateTimeOffset> now;
    private readonly Dictionary<(string Connection, long Board), JiraBacklogPage> pages = new();

    public JiraBacklogStore(JiraConnections connections, JiraBoardStore boards, JiraWriteGate gate, JiraCache? cache = null, Func<DateTimeOffset>? now = null)
    {
        this.connections = connections;
        this.boards = boards;
        this.gate = gate;
        this.cache = cache;
        this.now = now ?? (() => DateTimeOffset.Now);
        connections.Forgotten += Forget;
        gate.Published += OnPublished;
        gate.SprintMoved += OnSprintMoved;
    }

    public event Action? Changed;

    public JiraBacklogPage? Page
    {
        get
        {
            if (boards.Page is not { Board: { } board } shown) return null;
            lock (pages) return pages.GetValueOrDefault((shown.ConnectionId, board.Id));
        }
    }

    public JiraBacklogState State
    {
        get
        {
            if (boards.Page is not { } shown) return JiraBacklogState.NotConnected;
            if (Page is { LoadedAt: not null } loaded) return loaded.Data.HasBacklog ? JiraBacklogState.Ready : JiraBacklogState.NoBacklog;
            if (!shown.HasToken) return JiraBacklogState.NoToken;
            if (shown.Board is null) return shown.LoadedAt is not null ? JiraBacklogState.NoBoards : shown.LoadError is not null ? JiraBacklogState.Failed : JiraBacklogState.Loading;
            return Page?.LoadError is not null ? JiraBacklogState.Failed : JiraBacklogState.Loading;
        }
    }

    public string? Error => Page is { } page ? page.LoadError : boards.Page?.LoadError;

    public void Dispose()
    {
        connections.Forgotten -= Forget;
        gate.Published -= OnPublished;
        gate.SprintMoved -= OnSprintMoved;
        Drop();
    }

    public async Task Open()
    {
        if (boards.Page?.Board is null) await boards.Open();
        if (Current() is not { } page)
        {
            Changed?.Invoke();
            return;
        }
        if (!page.Restored)
        {
            page.Restored = true;
            Raise(page);
            if (cache is not null && await cache.Read<JiraBacklogSnapshot>(JiraCache.BacklogFile(page.ConnectionId, page.Board.Id)) is { } saved) Restore(page, saved.Data, saved.Time);
        }
        if (Page != page) return;
        if (page.IsLoading) await page.LoadTask;
        else if (page.NeedsLoad(now())) await Load(page);
        else Raise(page);
    }

    public async Task Refresh()
    {
        if (boards.Page?.Board is null) await boards.Refresh();
        if (Current() is { } page) await Load(page);
        else Changed?.Invoke();
    }

    public void DismissError()
    {
        if (Page is not { } page) return;
        page.MoveError = null;
        Raise(page);
    }

    public void Clear()
    {
        Drop();
        Changed?.Invoke();
    }

    private JiraBacklogPage? Current()
    {
        if (boards.Page is not { Board: { } board } shown) return null;
        lock (pages)
        {
            var key = (shown.ConnectionId, board.Id);
            if (!pages.TryGetValue(key, out var page)) pages[key] = page = new JiraBacklogPage(shown.ConnectionId, board);
            return page;
        }
    }

    private void Restore(JiraBacklogPage page, JiraBacklogSnapshot saved, DateTimeOffset time)
    {
        if (page.LoadedAt is not null || !Owns(page) || saved.Sections is null || saved.Sections.Any(s => s?.Issues is null)) return;
        page.Set(saved with { Sections = saved.Sections.Select(s => Owned(s, page)).ToList() }, time);
        Raise(page);
    }

    private static JiraBacklogSection Owned(JiraBacklogSection section, JiraBacklogPage page) =>
        section with { Issues = section.Issues.Select(i => i.WithConnection(page.ConnectionId)).ToList() };

    private bool Owns(JiraBacklogPage page)
    {
        lock (pages) return pages.GetValueOrDefault((page.ConnectionId, page.Board.Id)) == page;
    }

    private void Drop()
    {
        lock (pages)
        {
            foreach (var page in pages.Values) page.Stop();
            pages.Clear();
        }
    }

    private void Forget(string id)
    {
        lock (pages)
        {
            foreach (var key in pages.Keys.Where(k => k.Connection == id).ToList())
                if (pages.Remove(key, out var page)) page.Stop();
        }
        cache?.Delete(id);
    }

    private void Raise(JiraBacklogPage page)
    {
        if (Page == page) Changed?.Invoke();
    }

    private Task Load(JiraBacklogPage page, bool quiet = false)
    {
        if (connections.Client(page.ConnectionId) is not { } client)
        {
            page.Stop();
            page.LoadError = boards.NoToken(page.ConnectionId);
            Raise(page);
            return Task.CompletedTask;
        }
        return page.Load(quiet, client.Base.Host, () => Raise(page), (_, ct) => Fetch(client, page.Board, ct), (data, started) =>
        {
            page.Operations.Loaded(started, data.Sections.SelectMany(s => s.Issues));
            page.Set(data with { Sections = data.Sections.Select(s => Owned(s, page)).ToList() }, now());
            Save(page);
        });
    }

    private static async Task<JiraBacklogSnapshot> Fetch(JiraClient client, JiraBoard board, CancellationToken ct)
    {
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(ct);
        IReadOnlyList<JiraSprint> sprints = Array.Empty<JiraSprint>();
        try
        {
            if (board.UsesSprints) sprints = (await client.OpenSprints(board.Id, ct)).Items;
        }
        catch (ApiException e) when (board.IsTeamManaged && e.Status == 400)
        {
        }
        using var slots = new SemaphoreSlim(ParallelSprints);
        async Task<(long Id, JiraPage<JiraIssue> Page)> Sprint(long id)
        {
            await slots.WaitAsync(stop.Token);
            try
            {
                return (id, await client.SprintIssues(board.Id, id, JiraClient.BacklogIssueCap, stop.Token));
            }
            finally
            {
                slots.Release();
            }
        }
        var planned = sprints.Select(s => Sprint(s.Id)).ToList();
        var backlog = client.BacklogIssues(board.Id, stop.Token);
        var waiting = planned.Cast<Task>().Append(backlog).ToList();
        Exception? failure = null;
        while (waiting.Count > 0)
        {
            var ended = await Task.WhenAny(waiting);
            waiting.Remove(ended);
            try
            {
                await ended;
            }
            catch (ApiException e) when (ended == backlog && board.IsKanban && e.Status is 400 or 404)
            {
                failure ??= new NoBacklogException();
            }
            catch (Exception e)
            {
                failure ??= e;
                stop.Cancel();
            }
        }
        if (failure is NoBacklogException) return new JiraBacklogSnapshot(Array.Empty<JiraBacklogSection>(), false);
        if (failure is not null) throw failure;
        return new JiraBacklogSnapshot(JiraBacklogs.Build(sprints, planned.ToDictionary(p => p.Result.Id, p => p.Result.Page), backlog.Result), true);
    }

    private sealed class NoBacklogException : Exception
    {
    }

    private void Save(JiraBacklogPage page)
    {
        if (cache is null || page.LoadedAt is not { } time) return;
        lock (pages)
        {
            if (Owns(page)) cache.Write(JiraCache.BacklogFile(page.ConnectionId, page.Board.Id), page.Confirmed(), time);
        }
    }

    private List<JiraBacklogPage> Known()
    {
        lock (pages) return pages.Values.ToList();
    }

    private void OnPublished(JiraIssue issue)
    {
        foreach (var page in Known())
        {
            page.Operations.Publish(new JiraIssueChange(issue), issue.Updated);
            page.Touch();
            if (page.Data.Sections.Any(s => s.Issues.Any(i => i.Url == issue.Url))) Save(page);
            Raise(page);
        }
    }

    private void OnSprintMoved(JiraIssue issue, long? sprint)
    {
        foreach (var page in Known())
        {
            page.Operations.Publish(new JiraSprintChange(issue.Url, sprint), issue.Updated);
            page.Touch();
            page.Stale = true;
            Save(page);
            Raise(page);
            if (page != Page || page.ConnectionId != issue.ConnectionId) continue;
            if (page.Moving > 0) page.ReloadWhenIdle = true;
            else
            {
                page.ReloadWhenIdle = false;
                Load(page, quiet: true).Forget();
            }
        }
    }

    public async Task<JiraMoveResult> Move(string key, long? sprint)
    {
        var nothing = new JiraMoveResult(JiraMoveOutcome.Nothing);
        if (Page is not { CanMove: true } page || page.Issues.FirstOrDefault(i => i.Key == key) is not { } issue) return nothing;
        if (JiraBacklogs.Move(page.Sections, issue.Url, sprint) == page.Sections) return nothing;
        if (issue.IsSubtask) return Refused(page, JiraBacklogs.SubtaskNote);
        if (connections.ClientFor(issue) is not { } client) return Refused(page, boards.NoToken(page.ConnectionId));
        JiraIssue? fresh = null;
        string? error = null;
        var unanswered = false;
        page.Moving++;
        try
        {
            using var hold = gate.TryBegin(issue.Url);
            if (hold is null) return new JiraMoveResult(JiraMoveOutcome.Busy);
            var change = page.Operations.Begin(new JiraSprintChange(issue.Url, sprint));
            Show(page);
            try
            {
                await client.MoveToSprint(issue.Key, sprint);
                fresh = await JiraBoardStore.Reread(client, issue);
                page.Operations.Confirm(change, fresh?.Updated);
            }
            catch (Exception e)
            {
                page.Operations.Refuse(change);
                error = JiraConnections.Explain(e, client.Base.Host);
                unanswered = e is JiraUnansweredException;
                if (unanswered) fresh = await JiraBoardStore.Reread(client, issue);
            }
            Show(page);
        }
        finally
        {
            page.Moving--;
        }
        if (fresh is not null) gate.Publish(fresh);
        if (error is null) gate.PublishSprint(fresh ?? issue, sprint);
        else if (unanswered) page.ReloadWhenIdle = true;
        if (page.Moving == 0 && page.ReloadWhenIdle)
        {
            page.ReloadWhenIdle = false;
            if (Page == page) Load(page, quiet: true).Forget();
            else page.Stale = true;
        }
        if (error is not null) return Refused(page, error);
        page.MoveError = null;
        Raise(page);
        return new JiraMoveResult(JiraMoveOutcome.Moved, null, fresh ?? issue);
    }

    private void Show(JiraBacklogPage page)
    {
        page.Touch();
        Raise(page);
    }

    private JiraMoveResult Refused(JiraBacklogPage page, string error)
    {
        if (Page != page) return new JiraMoveResult(JiraMoveOutcome.Refused);
        page.MoveError = error;
        Raise(page);
        return new JiraMoveResult(JiraMoveOutcome.Refused, error);
    }
}

using System.Text.Json;
using System.Text.Json.Serialization;
using PullYard.Core.Api;
using PullYard.Core.Util;

namespace PullYard.Core.Jira;

public sealed class JiraWriteGate
{
    public static JiraWriteGate Shared { get; } = new();

    private readonly HashSet<string> running = new();

    public event Action<string>? Changed;

    public event Action<JiraIssue>? Published;

    public event Action<JiraIssue, long?>? SprintMoved;

    public bool IsRunning(string url)
    {
        lock (running) return running.Contains(url);
    }

    public IDisposable? TryBegin(string url)
    {
        lock (running)
        {
            if (!running.Add(url)) return null;
        }
        var hold = new Hold(this, url);
        try
        {
            Changed?.Invoke(url);
            return hold;
        }
        catch
        {
            hold.Dispose();
            throw;
        }
    }

    public void Publish(JiraIssue issue) => Published?.Invoke(issue);

    public void PublishSprint(JiraIssue issue, long? sprint) => SprintMoved?.Invoke(issue, sprint);

    private sealed class Hold : IDisposable
    {
        private readonly JiraWriteGate gate;
        private readonly string url;
        private bool released;

        public Hold(JiraWriteGate gate, string url)
        {
            this.gate = gate;
            this.url = url;
        }

        public void Dispose()
        {
            lock (gate.running)
            {
                if (released) return;
                released = true;
                gate.running.Remove(url);
            }
            gate.Changed?.Invoke(url);
        }
    }
}

public sealed class JiraCache
{
    public const int Version = 1;
    public static readonly TimeSpan MaxAge = TimeSpan.FromDays(7);

    private static readonly JsonSerializerOptions Options = new()
    {
        IgnoreReadOnlyProperties = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    private readonly string directory;
    private readonly Func<DateTimeOffset> now;
    private readonly object gate = new();
    private readonly Dictionary<string, long> tickets = new();
    private Task pending = Task.CompletedTask;

    public static string DefaultDirectory => Path.Combine(AppInfo.DataDirectory, "Cache", "jira");

    public JiraCache(string directory, Func<DateTimeOffset>? now = null)
    {
        this.directory = directory;
        this.now = now ?? (() => DateTimeOffset.Now);
    }

    private sealed record Entry<T>(int Version, DateTimeOffset Time, T? Data);

    internal Task Idle
    {
        get
        {
            lock (gate) return pending;
        }
    }

    public static string BoardFile(string connection) => Safe(connection) + ".json";

    public static string BacklogFile(string connection, long board) => $"{Safe(connection)}-{board}-backlog.json";

    private static string Safe(string id) => new(id.Where(c => char.IsAsciiLetterOrDigit(c) || c == '-').ToArray());

    public Task<(T Data, DateTimeOffset Time)?> Read<T>(string file) where T : class => Task.Run(() => ReadNow<T>(file));

    private (T Data, DateTimeOffset Time)? ReadNow<T>(string file) where T : class
    {
        lock (gate)
        {
            try
            {
                var path = Path.Combine(directory, file);
                if (!File.Exists(path)) return null;
                var entry = JsonSerializer.Deserialize<Entry<T>>(File.ReadAllText(path), Options);
                return entry is { Version: Version, Data: { } data } && now() - entry.Time <= MaxAge ? (data, entry.Time) : null;
            }
            catch (Exception e) when (e is JsonException or IOException or UnauthorizedAccessException or NotSupportedException or ArgumentException)
            {
                return null;
            }
        }
    }

    public void Write<T>(string file, T data, DateTimeOffset time) where T : class
    {
        lock (gate)
        {
            var ticket = tickets[file] = tickets.GetValueOrDefault(file) + 1;
            pending = Task.WhenAll(pending, Task.Run(() => WriteNow(file, ticket, data, time)));
        }
    }

    private void WriteNow<T>(string file, long ticket, T data, DateTimeOffset time)
    {
        try
        {
            var text = JsonSerializer.Serialize(new Entry<T>(Version, time, data), Options);
            lock (gate)
            {
                if (tickets[file] != ticket) return;
                Directory.CreateDirectory(directory);
                var path = Path.Combine(directory, file);
                var tmp = $"{path}.{Guid.NewGuid():N}.tmp";
                try
                {
                    File.WriteAllText(tmp, text);
                    File.Move(tmp, path, true);
                }
                finally
                {
                    File.Delete(tmp);
                }
            }
        }
        catch (Exception e)
        {
            ErrorLog.Write(e, "jira cache write failed");
        }
    }

    public void Delete(string connection)
    {
        lock (gate)
        {
            foreach (var file in tickets.Keys.Where(f => BelongsTo(f, connection)).ToList()) tickets[file]++;
            try
            {
                if (!Directory.Exists(directory)) return;
                foreach (var path in Directory.GetFiles(directory, "*.json"))
                    if (BelongsTo(Path.GetFileName(path), connection)) File.Delete(path);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                ErrorLog.Write(e, "jira cache delete failed");
            }
        }
    }

    private static bool BelongsTo(string file, string connection)
    {
        if (file == BoardFile(connection)) return true;
        const string end = "-backlog.json";
        var start = Safe(connection) + "-";
        return file.Length > start.Length + end.Length
            && file.StartsWith(start, StringComparison.Ordinal) && file.EndsWith(end, StringComparison.Ordinal)
            && file[start.Length..^end.Length].All(char.IsAsciiDigit);
    }
}

public sealed record JiraBoardSnapshot(
    IReadOnlyList<JiraBoard> Boards,
    JiraBoard? Board,
    IReadOnlyList<JiraColumn>? Columns,
    IReadOnlyList<JiraSprint> Sprints,
    JiraSprint? Sprint,
    IReadOnlyList<JiraIssue> Issues,
    JiraPerson? Me,
    bool HasSprints,
    bool Truncated);

public enum JiraBoardState { NotConnected, NoToken, Loading, Failed, NoBoards, NoSprint, Empty, Ready }

public abstract class JiraLoadPage
{
    public string ConnectionId { get; }
    public DateTimeOffset? LoadedAt { get; protected set; }
    public bool IsLoading { get; private set; }
    public string? LoadError { get; internal set; }
    public string? MoveError { get; internal set; }

    internal JiraOperations Operations { get; } = new();
    internal int Generation { get; private set; }
    internal Task LoadTask { get; private set; } = Task.CompletedTask;
    internal bool Restored { get; set; }
    internal bool Stale { get; set; }
    private CancellationTokenSource? cancel;

    private protected JiraLoadPage(string connectionId)
    {
        ConnectionId = connectionId;
    }

    internal bool NeedsLoad(DateTimeOffset now) => Stale || LoadedAt is not { } loaded || now - loaded > JiraBoardStore.FreshFor;

    internal void Stop()
    {
        Generation++;
        cancel?.Cancel();
        cancel = null;
        IsLoading = false;
    }

    internal Task Load<T>(bool quiet, string host, Action changed, Func<int, CancellationToken, Task<T>> fetch, Action<T, int> commit) =>
        LoadTask = Run(quiet && !IsLoading, host, changed, fetch, commit);

    private async Task Run<T>(bool quiet, string host, Action changed, Func<int, CancellationToken, Task<T>> fetch, Action<T, int> commit)
    {
        cancel?.Cancel();
        using var source = new CancellationTokenSource();
        cancel = source;
        var generation = ++Generation;
        var started = Operations.Version;
        if (!quiet)
        {
            IsLoading = true;
            changed();
        }
        try
        {
            var data = await fetch(generation, source.Token);
            if (Generation != generation) return;
            LoadError = null;
            Stale = false;
            commit(data, started);
        }
        catch (Exception e)
        {
            if (Generation != generation) return;
            if (!quiet) LoadError = JiraConnections.Explain(e, host);
        }
        finally
        {
            if (Generation == generation)
            {
                cancel = null;
                IsLoading = false;
                changed();
            }
        }
    }
}

public sealed class JiraBoardPage : JiraLoadPage
{
    private static readonly JiraBoardSnapshot Nothing = new(Array.Empty<JiraBoard>(), null, null, Array.Empty<JiraSprint>(), null, Array.Empty<JiraIssue>(), null, false, false);

    private IReadOnlyList<JiraIssue>? view;
    private JiraGrouping? grouping;

    internal JiraBoardPage(string connectionId) : base(connectionId)
    {
    }

    public IReadOnlyList<JiraBoard> Boards => Data.Boards;
    public JiraBoard? Board => Data.Board;
    public IReadOnlyList<JiraSprint> Sprints => Data.Sprints;
    public JiraSprint? Sprint => Data.Sprint;
    public JiraPerson? Me => Data.Me;
    public bool Truncated => Data.Truncated;
    public bool ColumnsKnown => Data.Columns is { Count: > 0 };
    public bool HasToken { get; internal set; } = true;
    public IReadOnlyList<JiraIssue> Issues => view ??= Operations.Apply(Data.Issues);
    public JiraGrouping Grouping => grouping ??= JiraBoards.Group(Issues, Data.Columns);
    public int Done => Issues.Count(i => i.IsDone);
    public int Total => Issues.Count;

    public JiraBoardState State
    {
        get
        {
            if (LoadedAt is null) return !HasToken ? JiraBoardState.NoToken : LoadError is not null ? JiraBoardState.Failed : JiraBoardState.Loading;
            if (Board is null) return JiraBoardState.NoBoards;
            if (Data.HasSprints && Sprint is null) return JiraBoardState.NoSprint;
            return Issues.Count == 0 ? JiraBoardState.Empty : JiraBoardState.Ready;
        }
    }

    internal JiraBoardSnapshot Data { get; private set; } = Nothing;
    internal Dictionary<long, IReadOnlyList<JiraColumn>> KnownColumns { get; } = new();
    internal long? PickedSprint { get; set; }

    internal void Touch()
    {
        view = null;
        grouping = null;
    }

    internal void Set(JiraBoardSnapshot data, DateTimeOffset? time)
    {
        Data = data;
        LoadedAt = time;
        if (data.Board is { } board && data.Columns is { Count: > 0 } columns) KnownColumns[board.Id] = columns;
        Touch();
    }

    internal JiraBoardSnapshot Confirmed() => Data with
    {
        Issues = Operations.ConfirmedOnly().Apply(Data.Issues).Select(i => i with { Description = "", Links = null }).ToList()
    };
}

public enum JiraMoveOutcome { Nothing, Busy, Cancelled, Refused, Moved }

public sealed record JiraMoveResult(JiraMoveOutcome Outcome, string? Error = null, JiraIssue? Issue = null);

public sealed record JiraStatusQuestion(JiraIssue Issue, JiraColumn Target, IReadOnlyList<JiraTransition> Options);

public sealed class JiraBoardStore : IDisposable
{
    public const string ConnectionKey = "jira.board.connection";
    public const string BoardKeyPrefix = "jira.board.selected.";
    public const string TabKey = "jira.board.tab";
    public const string SprintTab = "sprint";
    public const string BacklogTab = "backlog";
    public static readonly TimeSpan FreshFor = TimeSpan.FromSeconds(60);

    private readonly JiraConnections connections;
    private readonly Settings settings;
    private readonly JiraWriteGate gate;
    private readonly JiraCache? cache;
    private readonly Func<DateTimeOffset> now;
    private readonly Dictionary<string, JiraBoardPage> pages = new();

    public JiraBoardStore(JiraConnections connections, Settings settings, JiraWriteGate gate, JiraCache? cache = null, Func<DateTimeOffset>? now = null)
    {
        this.connections = connections;
        this.settings = settings;
        this.gate = gate;
        this.cache = cache;
        this.now = now ?? (() => DateTimeOffset.Now);
        connections.Forgotten += Forget;
        gate.Published += OnPublished;
        gate.SprintMoved += OnSprintMoved;
    }

    public event Action? Changed;

    public JiraBoardPage? Page { get; private set; }

    public JiraBoardState State => Page?.State ?? JiraBoardState.NotConnected;

    public string Tab
    {
        get => settings.GetString(TabKey) == BacklogTab ? BacklogTab : SprintTab;
        set => settings.Set(TabKey, value == BacklogTab ? BacklogTab : SprintTab);
    }

    public IReadOnlyList<string> People => Page is { } page ? JiraPeople.Selected(JiraPeople.Saved(settings, page.ConnectionId), page.Me) : Array.Empty<string>();

    public string? BoardUrl => Page is { Board: { } board } page && connections.Connection(page.ConnectionId)?.BaseUrl is { } site
        ? $"{JiraAuth.BaseString(site)}/secure/RapidBoard.jspa?rapidView={board.Id}"
        : null;

    public void Dispose()
    {
        connections.Forgotten -= Forget;
        gate.Published -= OnPublished;
        gate.SprintMoved -= OnSprintMoved;
        Drop();
    }

    public void SetPeople(IEnumerable<string> people)
    {
        if (Page is not { } page) return;
        JiraPeople.Save(settings, page.ConnectionId, people);
        Raise(page);
    }

    public async Task Open()
    {
        var all = connections.Connections;
        var stored = settings.GetString(ConnectionKey);
        if ((all.FirstOrDefault(c => c.Id == stored) ?? all.FirstOrDefault())?.Id is not { } id)
        {
            Page?.Stop();
            Page = null;
            Changed?.Invoke();
            return;
        }
        var page = Show(id);
        if (!page.Restored)
        {
            page.Restored = true;
            Raise(page);
            if (cache is not null && await cache.Read<JiraBoardSnapshot>(JiraCache.BoardFile(id)) is { } saved) Restore(page, saved.Data, saved.Time);
        }
        if (Page != page) return;
        if (page.IsLoading) await page.LoadTask;
        else if (page.NeedsLoad(now())) await Load(page);
        else Raise(page);
    }

    private void Restore(JiraBoardPage page, JiraBoardSnapshot saved, DateTimeOffset time)
    {
        if (page.LoadedAt is not null || !Owns(page) || saved.Boards is null || saved.Sprints is null || saved.Issues is null) return;
        if (page.Board is { } chosen && chosen.Id != saved.Board?.Id) return;
        page.Set(saved with { Issues = saved.Issues.Select(i => i.WithConnection(page.ConnectionId)).ToList() }, time);
        Raise(page);
    }

    private JiraBoardPage Show(string id)
    {
        if (Page is { } shown && shown.ConnectionId == id) return shown;
        if (Page is { } old)
        {
            old.Stop();
            if (old.PickedSprint is not null) old.Stale = true;
            old.PickedSprint = null;
        }
        lock (pages)
        {
            if (!pages.TryGetValue(id, out var page)) pages[id] = page = new JiraBoardPage(id);
            return Page = page;
        }
    }

    private bool Owns(JiraBoardPage page)
    {
        lock (pages) return pages.TryGetValue(page.ConnectionId, out var known) && known == page;
    }

    public Task SelectConnection(string id)
    {
        settings.Set(ConnectionKey, id);
        return Open();
    }

    public Task SelectBoard(long id)
    {
        if (Page is not { } page || page.Board?.Id == id || page.Boards.FirstOrDefault(b => b.Id == id) is not { } board) return Task.CompletedTask;
        settings.Set(BoardKeyPrefix + page.ConnectionId, id.ToString(System.Globalization.CultureInfo.InvariantCulture));
        page.PickedSprint = null;
        page.LoadError = null;
        page.MoveError = null;
        page.Set(page.Data with { Board = board, Columns = page.KnownColumns.GetValueOrDefault(id), Sprints = Array.Empty<JiraSprint>(), Sprint = null, Issues = Array.Empty<JiraIssue>(), HasSprints = false, Truncated = false }, null);
        return Load(page);
    }

    public Task SelectSprint(long id)
    {
        if (Page is not { } page || page.Sprint?.Id == id || page.Sprints.FirstOrDefault(s => s.Id == id) is not { } sprint) return Task.CompletedTask;
        page.PickedSprint = id;
        page.LoadError = null;
        page.Set(page.Data with { Sprint = sprint, Issues = Array.Empty<JiraIssue>(), Truncated = false }, null);
        return Load(page);
    }

    public Task Refresh() => Page is { } page ? Load(page) : Open();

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

    private void Drop()
    {
        lock (pages)
        {
            foreach (var page in pages.Values) page.Stop();
            pages.Clear();
            Page = null;
        }
    }

    private void Forget(string id)
    {
        lock (pages)
        {
            if (pages.Remove(id, out var page)) page.Stop();
            if (Page?.ConnectionId == id) Page = null;
        }
        cache?.Delete(id);
    }

    private void Raise(JiraBoardPage page)
    {
        if (Page == page) Changed?.Invoke();
    }

    private Task Load(JiraBoardPage page, bool quiet = false)
    {
        if (connections.Client(page.ConnectionId) is not { } client)
        {
            page.Stop();
            page.HasToken = false;
            page.LoadError = NoToken(page.ConnectionId);
            Raise(page);
            return Task.CompletedTask;
        }
        page.HasToken = true;
        return page.Load(quiet, client.Base.Host, () => Raise(page), (generation, ct) => Fetch(client, page, generation, ct), (data, started) =>
        {
            page.Operations.Loaded(started, data.Issues);
            page.Set(data, now());
            Save(page);
        });
    }

    internal string NoToken(string connection) => $"{connections.Connection(connection)?.Name} has no token. Reconnect it in Settings → Jira.";

    private async Task<JiraBoardSnapshot> Fetch(JiraClient client, JiraBoardPage page, int generation, CancellationToken ct)
    {
        void Preview(JiraBoardSnapshot data)
        {
            if (page.Generation != generation || page.LoadedAt is not null) return;
            page.Set(data, null);
            Raise(page);
        }

        var asking = Optional<JiraPerson>(client.Me(ct)!);
        IReadOnlyList<JiraBoard> boards;
        JiraPerson? me;
        try
        {
            boards = (await client.Boards(ct)).Items;
        }
        finally
        {
            me = await asking ?? page.Me;
        }
        var stored = long.TryParse(settings.GetString(BoardKeyPrefix + page.ConnectionId), out var id) ? id : (long?)null;
        var projects = connections.Connection(page.ConnectionId)?.ProjectKeys ?? new List<string>();
        var none = new JiraBoardSnapshot(boards, null, null, Array.Empty<JiraSprint>(), null, Array.Empty<JiraIssue>(), me, false, false);
        if (JiraBoards.Pick(boards, page.Board?.Id, stored, projects) is not { } board) return none;
        var data = none with { Board = board, Columns = page.KnownColumns.GetValueOrDefault(board.Id) };
        Preview(data);

        var columns = Optional(client.Columns(board.Id, ct));
        IReadOnlyList<JiraSprint>? sprints = null;
        try
        {
            if (board.UsesSprints) sprints = await client.ActiveSprints(board.Id, ct);
        }
        catch (ApiException e) when (board.IsTeamManaged && e.Status == 400)
        {
        }
        finally
        {
            if (await columns is { } found) data = data with { Columns = found };
        }
        ct.ThrowIfCancellationRequested();
        if (sprints is null)
        {
            Preview(data);
            var open = await client.KanbanIssues(board.Id, ct);
            return data with { Issues = Owned(open.Items, page), Truncated = open.Truncated };
        }
        var sprint = JiraBoards.PickSprint(sprints, page.PickedSprint);
        data = data with { Sprints = sprints, Sprint = sprint, HasSprints = true };
        if (sprint is null) return data;
        Preview(data);
        var planned = await client.SprintIssues(board.Id, sprint.Id, ct: ct);
        return data with { Issues = Owned(planned.Items, page), Truncated = planned.Truncated };
    }

    private static IReadOnlyList<JiraIssue> Owned(IReadOnlyList<JiraIssue> issues, JiraBoardPage page) =>
        issues.Select(i => i.WithConnection(page.ConnectionId)).ToList();

    private static async Task<T?> Optional<T>(Task<T> task) where T : class
    {
        try
        {
            return await task.ConfigureAwait(false);
        }
        catch (Exception)
        {
            return null;
        }
    }

    private void Save(JiraBoardPage page)
    {
        if (cache is null || page.LoadedAt is not { } time) return;
        lock (pages)
        {
            if (Owns(page)) cache.Write(JiraCache.BoardFile(page.ConnectionId), page.Confirmed(), time);
        }
    }

    private void OnPublished(JiraIssue issue)
    {
        connections.Remember(issue);
        List<JiraBoardPage> known;
        lock (pages) known = pages.Values.ToList();
        foreach (var page in known)
        {
            page.Operations.Publish(new JiraIssueChange(issue), issue.Updated);
            page.Touch();
            if (page.Data.Issues.Any(i => i.Url == issue.Url)) Save(page);
            Raise(page);
        }
    }

    private void OnSprintMoved(JiraIssue issue, long? sprint)
    {
        lock (pages)
        {
            if (issue.ConnectionId is { } id && pages.TryGetValue(id, out var page)) page.Stale = true;
        }
        if (Page is { } shown && shown.ConnectionId == issue.ConnectionId) Load(shown, quiet: true).Forget();
    }

    public Task<JiraMoveResult> Move(string key, JiraColumn target, string? before, Func<JiraStatusQuestion, Task<JiraTransition?>> choose, JiraAskFields? ask = null)
    {
        if (Page is not { } page || !page.Grouping.CanMove) return Task.FromResult(new JiraMoveResult(JiraMoveOutcome.Nothing));
        return Move(page, key, target, JiraBoards.PlanMove(page.Issues, target, key, before), choose, ask);
    }

    public Task<JiraMoveResult> Step(string key, bool up, IReadOnlyList<JiraIssue> visible)
    {
        if (Page is not { } page || !page.Grouping.CanMove || page.Grouping.Groups.FirstOrDefault(g => g.Issues.Any(i => i.Key == key)) is not { } group)
            return Task.FromResult(new JiraMoveResult(JiraMoveOutcome.Nothing));
        return Move(page, key, group.Column, JiraBoards.PlanStep(page.Issues, group.Column, visible, key, up), _ => Task.FromResult<JiraTransition?>(null), null);
    }

    private async Task<JiraMoveResult> Move(JiraBoardPage page, string key, JiraColumn target, JiraMovePlan plan, Func<JiraStatusQuestion, Task<JiraTransition?>> choose, JiraAskFields? ask)
    {
        if (plan.IsNothing || page.Issues.FirstOrDefault(i => i.Key == key) is not { } issue) return new JiraMoveResult(JiraMoveOutcome.Nothing);
        var board = page.Board?.Id;
        if (connections.ClientFor(issue) is not { } client)
            return Refused(page, board, NoToken(page.ConnectionId));
        MoveEnd end;
        using (var hold = gate.TryBegin(issue.Url))
        {
            if (hold is null) return new JiraMoveResult(JiraMoveOutcome.Busy);
            end = await Perform(page, client, issue, target, plan, choose, ask);
        }
        if (end.Issue is not null) gate.Publish(end.Issue);
        if (end.Reload)
        {
            if (Page == page) Load(page, quiet: true).Forget();
            else page.Stale = true;
        }
        if (end.Outcome == JiraMoveOutcome.Refused) return Refused(page, board, end.Error);
        if (end.Outcome == JiraMoveOutcome.Moved) page.MoveError = null;
        Raise(page);
        return new JiraMoveResult(end.Outcome, null, end.Issue);
    }

    private JiraMoveResult Refused(JiraBoardPage page, long? board, string? error)
    {
        if (Page != page || page.Board?.Id != board) return new JiraMoveResult(JiraMoveOutcome.Refused);
        page.MoveError = error;
        Raise(page);
        return new JiraMoveResult(JiraMoveOutcome.Refused, error);
    }

    private sealed record MoveEnd(JiraMoveOutcome Outcome, JiraIssue? Issue = null, string? Error = null, bool Reload = false);

    private async Task<MoveEnd> Perform(JiraBoardPage page, JiraClient client, JiraIssue issue, JiraColumn target, JiraMovePlan plan, Func<JiraStatusQuestion, Task<JiraTransition?>> choose, JiraAskFields? ask)
    {
        var operations = page.Operations;
        var status = plan.Transition ? operations.Begin(Expected(page, issue, target)) : (int?)null;
        var place = plan.Rank is { } planned ? operations.Begin(new JiraPlaceChange(issue.Url, planned, target)) : (int?)null;
        Show(page);
        JiraTransition? step = null;
        var reload = false;
        try
        {
            if (status is { } shown)
            {
                var choice = JiraBoards.ChooseTransition(await client.Transitions(issue.Key), target);
                if (choice.IsRefused) throw new ApiException(JiraBoards.RefusedMove(issue.Key, issue.Status, target.Name));
                step = choice.Pick ?? await choose(new JiraStatusQuestion(issue, target, choice.Options));
                if (step is null)
                {
                    Undo();
                    return new MoveEnd(JiraMoveOutcome.Cancelled);
                }
                operations.Replace(shown, new JiraStatusChange(issue.Url, step.To, step.ToCategory, step.ToId));
                Show(page);
                if (!await JiraSteps.Take(client, issue, step, ask))
                {
                    Undo();
                    return new MoveEnd(JiraMoveOutcome.Cancelled);
                }
            }
            if (plan.Rank is { } rank)
            {
                try
                {
                    await client.Rank(issue.Key, rank);
                }
                catch (Exception) when (plan.Transition)
                {
                    operations.Refuse(place!.Value);
                    place = null;
                    reload = true;
                    Show(page);
                }
            }
        }
        catch (Exception e)
        {
            Undo();
            var unanswered = e is JiraUnansweredException;
            var known = unanswered ? await Reread(client, issue) : null;
            return new MoveEnd(JiraMoveOutcome.Refused, known, JiraConnections.Explain(e, client.Base.Host), unanswered);
        }
        var fresh = await Reread(client, issue);
        var updated = fresh ?? (step is null ? null : issue.After(step));
        if (status is { } done && updated is not null)
        {
            operations.Replace(done, new JiraIssueChange(updated));
            operations.Confirm(done, fresh?.Updated);
        }
        if (place is { } placed) operations.Confirm(placed, fresh?.Updated);
        Show(page);
        return new MoveEnd(JiraMoveOutcome.Moved, updated, null, reload);

        void Undo()
        {
            if (status is { } s) operations.Refuse(s);
            if (place is { } p) operations.Refuse(p);
            Show(page);
        }
    }

    private void Show(JiraBoardPage page)
    {
        page.Touch();
        Raise(page);
    }

    private static JiraStatusChange Expected(JiraBoardPage page, JiraIssue issue, JiraColumn target)
    {
        var known = page.Issues.FirstOrDefault(target.Holds);
        return new JiraStatusChange(issue.Url, known?.Status ?? target.Name, known?.StatusCategory ?? issue.StatusCategory, known?.StatusId ?? target.StatusIds[0]);
    }

    internal static async Task<JiraIssue?> Reread(JiraClient client, JiraIssue issue)
    {
        try
        {
            var fresh = (await client.Issue(issue.Key)).WithConnection(issue.ConnectionId);
            return fresh.Url == issue.Url ? fresh : null;
        }
        catch (Exception)
        {
            return null;
        }
    }
}

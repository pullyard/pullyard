using System.Globalization;
using PullYard.Core.Util;

namespace PullYard.Core.Jira;

public sealed record JiraRank(bool Before, string Key);

public sealed record JiraMovePlan(bool Transition, JiraRank? Rank, IReadOnlyList<JiraIssue> Order)
{
    public bool IsNothing => !Transition && Rank is null;
}

public sealed record JiraColumnGroup(JiraColumn Column, IReadOnlyList<JiraIssue> Issues);

public sealed record JiraGrouping(IReadOnlyList<JiraColumnGroup> Groups, int Unmapped, bool CanMove);

public sealed record JiraTransitionChoice(JiraTransition? Pick, IReadOnlyList<JiraTransition> Options)
{
    public bool IsRefused => Pick is null && Options.Count == 0;
}

public sealed record JiraChildProgress(int Done, int Total);

public static class JiraBoards
{
    private const int LongestTag = 24;
    private static readonly char[] Separators = { '_', '-', ':', '|', '–', '—', '/', ' ' };

    public static JiraBoard? Pick(IReadOnlyList<JiraBoard> boards, long? shown, long? stored, IReadOnlyCollection<string> projects)
    {
        bool Scrum(JiraBoard b) => b.Type.Equals("scrum", StringComparison.OrdinalIgnoreCase);
        return boards.FirstOrDefault(b => b.Id == shown)
            ?? boards.FirstOrDefault(b => b.Id == stored)
            ?? boards.FirstOrDefault(b => Scrum(b) && b.ProjectKey is { } key && projects.Contains(key))
            ?? boards.FirstOrDefault(Scrum)
            ?? boards.FirstOrDefault();
    }

    public static JiraSprint? PickSprint(IReadOnlyList<JiraSprint> active, long? picked) =>
        active.FirstOrDefault(s => s.Id == picked) ?? active.FirstOrDefault();

    public static JiraGrouping Group(IReadOnlyList<JiraIssue> issues, IReadOnlyList<JiraColumn>? columns)
    {
        var shown = columns?.Where(c => c.StatusIds.Count > 0).ToList() ?? new List<JiraColumn>();
        if (shown.Count == 0)
        {
            var byStatus = issues.GroupBy(i => i.Status)
                .Select(g => new JiraColumnGroup(new JiraColumn(g.Key, g.Select(i => i.StatusId).OfType<string>().Distinct().ToList()), g.ToList()))
                .ToList();
            return new JiraGrouping(byStatus, 0, false);
        }
        var groups = shown.Select(c => new JiraColumnGroup(c, issues.Where(c.Holds).ToList())).ToList();
        return new JiraGrouping(groups, issues.Count(i => !shown.Any(c => c.Holds(i))), true);
    }

    public static JiraMovePlan PlanMove(IReadOnlyList<JiraIssue> issues, JiraColumn target, string key, string? before)
    {
        var nothing = new JiraMovePlan(false, null, issues);
        if (issues.FirstOrDefault(i => i.Key == key) is not { } moved) return nothing;
        var same = target.Holds(moved);
        var column = issues.Where(target.Holds).ToList();
        var others = column.Where(i => i.Key != key).ToList();
        var next = others.FirstOrDefault(i => i.Key == before);
        if (same)
        {
            if (before == key) return nothing;
            var successor = column.ElementAtOrDefault(column.IndexOf(moved) + 1);
            if (successor?.Key == next?.Key) return nothing;
        }
        var rank = next is not null ? new JiraRank(true, next.Key) : others.Count > 0 ? new JiraRank(false, others[^1].Key) : null;
        return new JiraMovePlan(!same, rank, Placed(issues, moved, rank));
    }

    public static JiraMovePlan PlanStep(IReadOnlyList<JiraIssue> issues, JiraColumn column, IReadOnlyList<JiraIssue> visible, string key, bool up)
    {
        var nothing = new JiraMovePlan(false, null, issues);
        var shown = visible.Where(column.Holds).Select(i => i.Key).ToList();
        var neighbour = shown.IndexOf(key) is var index && index < 0 ? null : shown.ElementAtOrDefault(up ? index - 1 : index + 1);
        if (neighbour is null) return nothing;
        return PlanMove(issues, column, key, up ? neighbour : After(issues, column, neighbour, key));
    }

    internal static string? After(IReadOnlyList<JiraIssue> issues, JiraColumn column, string neighbour, string moved)
    {
        var all = issues.Where(i => column.Holds(i) && i.Key != moved).Select(i => i.Key).ToList();
        return all.ElementAtOrDefault(all.IndexOf(neighbour) + 1);
    }

    internal static List<JiraIssue> Placed(IReadOnlyList<JiraIssue> issues, JiraIssue moved, JiraRank? rank)
    {
        if (rank is null) return issues.ToList();
        var list = issues.Where(i => i.Url != moved.Url).ToList();
        var index = list.FindIndex(i => i.Key == rank.Key);
        if (index < 0) return issues.ToList();
        list.Insert(rank.Before ? index : index + 1, moved);
        return list;
    }

    public static JiraTransitionChoice ChooseTransition(IReadOnlyList<JiraTransition> transitions, JiraColumn target)
    {
        var fitting = transitions.Where(t => t.ToId is { } id && target.StatusIds.Contains(id)).DistinctBy(t => t.ToId).ToList();
        return fitting.Count == 1 ? new JiraTransitionChoice(fitting[0], fitting) : new JiraTransitionChoice(null, fitting);
    }

    public static string RefusedMove(string key, string status, string column) =>
        $"{key} can’t move from {status} to {column}. The Jira workflow doesn’t allow that step.";

    public static (IReadOnlyList<string> Tags, string Title) SplitTitle(string summary)
    {
        var rest = summary;
        var tags = new List<string>();
        while (true)
        {
            rest = rest.TrimStart(Separators);
            var close = rest.IndexOf(']');
            if (!rest.StartsWith('[') || close < 0) break;
            var tag = rest[1..close].Trim();
            if (tag.Length == 0 || new StringInfo(tag).LengthInTextElements > LongestTag) break;
            tags.Add(tag);
            rest = rest[(close + 1)..];
        }
        var title = Unwrapped(rest.TrimStart(Separators).Trim());
        return title.Length == 0 ? (Array.Empty<string>(), Unwrapped(summary.Trim())) : (tags, title);
    }

    private static string Unwrapped(string text)
    {
        if (text.Length <= 2 || text[0] != '[' || text[^1] != ']') return text;
        var depth = 0;
        for (var i = 0; i < text.Length; i++)
        {
            if (text[i] == '[') depth++;
            if (text[i] == ']' && --depth == 0 && i < text.Length - 1) return text;
        }
        var inner = text[1..^1].Trim();
        return depth != 0 || inner.Length == 0 ? text : inner;
    }

    public static IReadOnlyDictionary<string, JiraChildProgress> ChildProgress(IEnumerable<JiraIssue> issues)
    {
        var children = new Dictionary<string, Dictionary<string, bool>>();
        void Add(string parent, JiraIssue child)
        {
            if (!children.TryGetValue(parent, out var known)) children[parent] = known = new();
            known[child.Key] = child.IsDone;
        }
        foreach (var issue in issues)
        {
            foreach (var subtask in issue.Subtasks ?? Array.Empty<JiraIssue>()) Add(issue.Key, subtask);
            if (issue.ParentKey is { Length: > 0 } parent) Add(parent, issue);
        }
        return children.ToDictionary(c => c.Key, c => new JiraChildProgress(c.Value.Values.Count(done => done), c.Value.Count));
    }

    public static string ColumnCategory(IReadOnlyList<JiraIssue> cards, int index, int count)
    {
        if (cards.Count == 0) return index == 0 ? "new" : index == count - 1 ? "done" : "indeterminate";
        var done = cards.Count(c => c.IsDone);
        var progress = cards.Count(c => c.StatusCategory == "indeterminate");
        var open = cards.Count - done - progress;
        if (progress >= open && progress >= done) return "indeterminate";
        return open >= done ? "new" : "done";
    }
}

public static class JiraPeople
{
    public const string Unassigned = "\u0000unassigned";
    private const string FilterPrefix = "jira.board.assignees.v2.";

    public static string IdOf(JiraIssue issue) => issue.AssigneePerson?.Id ?? issue.Assignee ?? Unassigned;

    public static IReadOnlyList<JiraPerson> Assignees(IEnumerable<JiraIssue> issues, JiraPerson? me)
    {
        var people = issues.Select(i => i.AssigneePerson).OfType<JiraPerson>().Where(p => p.Id != me?.Id)
            .DistinctBy(p => p.Id).OrderBy(p => p.DisplayName, StringComparer.CurrentCultureIgnoreCase);
        return (me is null ? people : people.Prepend(me)).ToList();
    }

    public static bool HasUnassigned(IEnumerable<JiraIssue> issues) => issues.Any(i => IdOf(i) == Unassigned);

    public static bool Matches(JiraIssue issue, IReadOnlyCollection<string> people, string query)
    {
        if (people.Count > 0 && !people.Contains(IdOf(issue))) return false;
        var text = query.Trim();
        bool Has(string value) => value.Contains(text, StringComparison.OrdinalIgnoreCase);
        return text.Length == 0 || Has(issue.Key) || Has(issue.Summary) || issue.Labels?.Any(Has) == true;
    }

    public static IReadOnlyList<JiraIssue> Filter(IReadOnlyList<JiraIssue> issues, IReadOnlyCollection<string> people, string query) =>
        people.Count == 0 && string.IsNullOrWhiteSpace(query) ? issues : issues.Where(i => Matches(i, people, query)).ToList();

    public static IReadOnlyList<string> Selected(IReadOnlyList<string>? saved, JiraPerson? me) =>
        saved ?? (me is null ? Array.Empty<string>() : new[] { me.Id });

    public static IReadOnlyList<string>? Saved(Settings settings, string connection) =>
        settings.GetObject<List<string>>(FilterPrefix + connection);

    public static void Save(Settings settings, string connection, IEnumerable<string> people) =>
        settings.Set(FilterPrefix + connection, people.ToList());
}

public enum JiraOperationState { Pending, Confirmed }

public abstract record JiraChange(string Url);

public sealed record JiraStatusChange(string Url, string Status, string Category, string? StatusId) : JiraChange(Url);

public sealed record JiraPlaceChange(string Url, JiraRank Rank, JiraColumn Column) : JiraChange(Url);

public sealed record JiraSprintChange(string Url, long? Sprint) : JiraChange(Url);

public sealed record JiraIssueChange(JiraIssue Issue) : JiraChange(Issue.Url);

public sealed record JiraOperation(int Sequence, JiraChange Change, JiraOperationState State, int ConfirmedAt = 0, DateTimeOffset? Updated = null);

public sealed class JiraOperations
{
    private readonly List<JiraOperation> items = new();

    public int Version { get; private set; }

    public IReadOnlyList<JiraOperation> Items => items;

    public int Begin(JiraChange change)
    {
        items.Add(new JiraOperation(++Version, change, JiraOperationState.Pending));
        return Version;
    }

    public void Replace(int sequence, JiraChange change)
    {
        var index = items.FindIndex(o => o.Sequence == sequence);
        if (index >= 0) items[index] = items[index] with { Change = change };
    }

    public void Confirm(int sequence, DateTimeOffset? updated = null)
    {
        var index = items.FindIndex(o => o.Sequence == sequence);
        if (index >= 0) items[index] = items[index] with { State = JiraOperationState.Confirmed, ConfirmedAt = ++Version, Updated = updated };
    }

    public void Refuse(int sequence) => items.RemoveAll(o => o.Sequence == sequence);

    public void Publish(JiraChange change, DateTimeOffset? updated)
    {
        items.RemoveAll(o => o.State == JiraOperationState.Confirmed && Covers(change, o.Change));
        Confirm(Begin(change), updated);
    }

    private static bool Covers(JiraChange next, JiraChange known) =>
        next.Url == known.Url && (next.GetType() == known.GetType() || next is JiraIssueChange && known is JiraStatusChange);

    public void Loaded(int started, IEnumerable<JiraIssue> loaded)
    {
        var times = loaded.GroupBy(i => i.Url).ToDictionary(g => g.Key, g => g.First().Updated);
        items.RemoveAll(o => o.State == JiraOperationState.Confirmed
            && o.ConfirmedAt <= started
            && !(o.Updated is { } known && times.TryGetValue(o.Change.Url, out var found) && found < known));
    }

    public IReadOnlyList<JiraIssue> Apply(IReadOnlyList<JiraIssue> issues) => Apply(issues, items);

    public JiraOperations ConfirmedOnly()
    {
        var copy = new JiraOperations { Version = Version };
        copy.items.AddRange(items.Where(o => o.State == JiraOperationState.Confirmed));
        return copy;
    }

    public static IReadOnlyList<JiraIssue> Apply(IReadOnlyList<JiraIssue> issues, IEnumerable<JiraOperation> operations)
    {
        var list = issues;
        foreach (var operation in operations.OrderBy(o => o.Sequence))
        {
            if (list.FirstOrDefault(i => i.Url == operation.Change.Url) is not { } known) continue;
            list = operation.Change is JiraPlaceChange place
                ? JiraBoards.Placed(list, known, Rank(list, known, place))
                : list.Select(i => Changed(i, known, operation.Change)).ToList();
        }
        return list;
    }

    internal static JiraIssue Changed(JiraIssue issue, JiraIssue known, JiraChange change)
    {
        var updated = change switch
        {
            JiraStatusChange s => known with { Status = s.Status, StatusCategory = s.Category, StatusId = s.StatusId },
            JiraIssueChange full => (full.Issue with { Labels = full.Issue.Labels ?? known.Labels }).WithConnection(known.ConnectionId),
            _ => null
        };
        if (updated is null) return issue;
        return issue.Url == known.Url ? updated : JiraFamily.Replace(issue, updated);
    }

    private static JiraRank? Rank(IReadOnlyList<JiraIssue> list, JiraIssue moved, JiraPlaceChange place)
    {
        var column = list.Where(i => i.Url != moved.Url && place.Column.Holds(i)).ToList();
        if (column.Any(i => i.Key == place.Rank.Key)) return place.Rank;
        return column.Count > 0 ? new JiraRank(false, column[^1].Key) : null;
    }
}

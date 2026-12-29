namespace PullYard.Core.Jira;

public sealed record JiraLinkGroup(string Title, IReadOnlyList<JiraIssue> Issues);

public static class JiraFamily
{
    public static List<JiraIssue> Merge(IEnumerable<JiraIssue> children, IEnumerable<JiraIssue>? subtasks)
    {
        var seen = new HashSet<string>();
        return children.Concat(subtasks ?? Enumerable.Empty<JiraIssue>()).Where(i => seen.Add(i.Key)).ToList();
    }

    public static bool OnlySubtasks(IReadOnlyList<JiraIssue> children) => children.All(c => c.IsSubtask);

    public static int Done(IReadOnlyList<JiraIssue> children) => children.Count(c => c.IsDone);

    public static List<JiraLinkGroup> Groups(IReadOnlyList<JiraIssueLink>? links) =>
        (links ?? Array.Empty<JiraIssueLink>())
            .GroupBy(l => Title(l.Relation))
            .Select(g => new JiraLinkGroup(g.Key, g.Select(l => l.Issue).ToList()))
            .ToList();

    private static string Title(string relation) =>
        relation.Length == 0 ? relation : char.ToUpperInvariant(relation[0]) + relation[1..];

    public static JiraIssue Replace(JiraIssue owner, JiraIssue updated)
    {
        var related = owner.Parent?.Url == updated.Url
            || owner.Subtasks?.Any(i => i.Url == updated.Url) == true
            || owner.Links?.Any(l => l.Issue.Url == updated.Url) == true;
        if (!related) return owner;
        JiraIssue Row(JiraIssue row) => row.Url != updated.Url ? row : row with
        {
            Summary = updated.Summary,
            Status = updated.Status,
            StatusCategory = updated.StatusCategory,
            Type = updated.Type ?? row.Type
        };
        return owner with
        {
            Parent = owner.Parent is { } parent ? Row(parent) : null,
            Subtasks = owner.Subtasks?.Select(Row).ToList(),
            Links = owner.Links?.Select(l => l with { Issue = Row(l.Issue) }).ToList()
        };
    }
}

public sealed class JiraTrail
{
    private readonly List<JiraIssue> items;

    public JiraTrail(JiraIssue first)
    {
        items = new List<JiraIssue> { first };
    }

    public JiraIssue Current => items[^1];

    public JiraIssue? Previous => CanGoBack ? items[^2] : null;

    public bool CanGoBack => items.Count > 1;

    public bool Open(JiraIssue next)
    {
        if (next.Url == Current.Url) return false;
        items.Add(next);
        return true;
    }

    public bool Back()
    {
        if (!CanGoBack) return false;
        items.RemoveAt(items.Count - 1);
        return true;
    }
}

public sealed class JiraChanges
{
    private readonly Dictionary<string, (JiraIssue Issue, int Version)> items = new();

    public int Version { get; private set; }

    public void Add(JiraIssue updated) => items[updated.Url] = (updated, ++Version);

    public JiraIssue? Since(string url, int started) => items.TryGetValue(url, out var change) && change.Version > started ? change.Issue : null;

    public JiraIssue Fresh(JiraIssue fetched, int started)
    {
        var issue = Since(fetched.Url, started) ?? fetched;
        foreach (var change in items.Values.Where(c => c.Version > started && c.Issue.Url != fetched.Url)) issue = JiraFamily.Replace(issue, change.Issue);
        return issue;
    }
}

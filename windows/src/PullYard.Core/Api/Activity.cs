using System.Security.Cryptography;
using System.Text;
using PullYard.Core.Util;

namespace PullYard.Core.Api;

public enum NotifyKind { ReviewRequest, ReadyToMerge, CiFailed, ReviewDecision, Merged, AgentInput, AgentFinished }

public static class NotifyKinds
{
    public static IReadOnlyList<NotifyKind> All { get; } = Enum.GetValues<NotifyKind>();

    public static string Key(this NotifyKind kind) => "notify." + kind switch
    {
        NotifyKind.ReviewRequest => "reviewRequest",
        NotifyKind.ReadyToMerge => "readyToMerge",
        NotifyKind.CiFailed => "ciFailed",
        NotifyKind.ReviewDecision => "reviewDecision",
        NotifyKind.Merged => "merged",
        NotifyKind.AgentInput => "agentInput",
        _ => "agentFinished"
    };

    public static bool IsAgent(this NotifyKind kind) => kind is NotifyKind.AgentInput or NotifyKind.AgentFinished;

    public static bool Enabled(this NotifyKind kind, Settings settings)
    {
        if (settings.Contains(kind.Key())) return settings.GetBool(kind.Key(), true);
        if (kind.IsAgent() && settings.Contains(Keys.AgentsNotify)) return settings.GetBool(Keys.AgentsNotify, true);
        return true;
    }

    public static void SetEnabled(this NotifyKind kind, Settings settings, bool on) => settings.Set(kind.Key(), on);
}

public sealed record ActivityItem(string Id, ItemRef Ref, string Title, DateTimeOffset UpdatedAt, string? CiState, string? ReviewDecision)
{
    public string? NodeId { get; init; }
    public string? Mergeable { get; init; }
    public bool IsDraft { get; init; }
    public string? Approver { get; init; }
    public string? Base { get; init; }

    public bool IsReady => !IsDraft && ReviewDecision == "APPROVED" && CiState == "SUCCESS" && Mergeable != "CONFLICTING";

    public static ActivityItem From(SearchItem item) => new(item.Id, item.Ref, item.Title, item.UpdatedAt, item.CiState, item.ReviewDecision)
    {
        NodeId = item.NodeId,
        Mergeable = item.Mergeable,
        IsDraft = item.IsDraft ?? false,
        Approver = item.LastApproval?.Items.FirstOrDefault()?.Author?.Login,
        Base = item.BaseRefName
    };
}

public enum ActivityEventType { ReviewRequested, CiFailed, CiGreen, Approved, ChangesRequested, ReadyToMerge, Merged }

public sealed record ActivityEvent(ActivityEventType Type, ActivityItem Item)
{
    public NotifyKind Kind => Type switch
    {
        ActivityEventType.ReviewRequested => NotifyKind.ReviewRequest,
        ActivityEventType.CiFailed or ActivityEventType.CiGreen => NotifyKind.CiFailed,
        ActivityEventType.ReadyToMerge => NotifyKind.ReadyToMerge,
        ActivityEventType.Merged => NotifyKind.Merged,
        _ => NotifyKind.ReviewDecision
    };

    public bool Quiet => Type == ActivityEventType.CiGreen;

    public static string MergedKey(string url) => "merged|" + url;

    public string Key
    {
        get
        {
            if (Type == ActivityEventType.Merged) return MergedKey(Item.Id);
            var tag = Type switch
            {
                ActivityEventType.ReviewRequested => "rr",
                ActivityEventType.CiFailed => "ci",
                ActivityEventType.CiGreen => "green",
                ActivityEventType.ReadyToMerge => "ready",
                ActivityEventType.Approved => "approved",
                _ => "changes"
            };
            return $"{tag}|{Item.Id}|{Item.UpdatedAt.ToUnixTimeSeconds()}";
        }
    }
}

public sealed class ActivityTracker
{
    private static readonly HashSet<string> Failing = new() { "FAILURE", "ERROR" };

    private bool reviewsPrimed;
    private bool minePrimed;
    private HashSet<string> reviewIds = new();
    private int reviewTotal;
    private bool mineComplete;
    private Dictionary<string, ActivityItem> known = new();
    private HashSet<string> held = new();

    public IReadOnlyList<ActivityItem> Departed { get; private set; } = Array.Empty<ActivityItem>();

    public static bool IsFailing(string? state) => state is not null && Failing.Contains(state);

    public List<ActivityEvent> Update(IReadOnlyList<ActivityItem>? reviews, int total, IReadOnlyList<ActivityItem>? mine, int? mineTotal = null)
    {
        var events = new List<ActivityEvent>();
        Departed = Array.Empty<ActivityItem>();
        if (reviews is not null)
        {
            if (reviewsPrimed)
            {
                var fresh = reviews.Where(r => !reviewIds.Contains(r.Id));
                if (total > reviews.Count) fresh = fresh.Take(Math.Max(0, total - reviewTotal));
                events.AddRange(fresh.Select(r => new ActivityEvent(ActivityEventType.ReviewRequested, r)));
            }
            reviewIds = reviews.Select(r => r.Id).ToHashSet();
            reviewTotal = total;
            reviewsPrimed = true;
        }
        if (mine is not null)
        {
            var next = new Dictionary<string, ActivityItem>();
            var waiting = new HashSet<string>();
            foreach (var item in mine)
            {
                if (minePrimed && known.TryGetValue(item.Id, out var before))
                {
                    if (item.IsReady && !before.IsReady && item.Mergeable == "UNKNOWN" && !held.Contains(item.Id))
                    {
                        waiting.Add(item.Id);
                        next.TryAdd(item.Id, before);
                        continue;
                    }
                    events.AddRange(Changes(before, item));
                }
                next.TryAdd(item.Id, item);
            }
            var complete = (mineTotal ?? mine.Count) <= mine.Count;
            if (minePrimed && mineComplete && complete)
                Departed = known.Values.Where(i => !next.ContainsKey(i.Id)).OrderBy(i => i.Id, StringComparer.Ordinal).ToList();
            known = next;
            held = waiting;
            mineComplete = complete;
            minePrimed = true;
        }
        return events;
    }

    private static IEnumerable<ActivityEvent> Changes(ActivityItem before, ActivityItem item)
    {
        if (item.IsReady && !before.IsReady)
        {
            yield return new ActivityEvent(ActivityEventType.ReadyToMerge, item);
            yield break;
        }
        if (IsFailing(item.CiState) && !IsFailing(before.CiState)) yield return new ActivityEvent(ActivityEventType.CiFailed, item);
        else if (item.CiState == "SUCCESS" && IsFailing(before.CiState)) yield return new ActivityEvent(ActivityEventType.CiGreen, item);
        if (item.ReviewDecision == before.ReviewDecision) yield break;
        if (item.ReviewDecision == "APPROVED") yield return new ActivityEvent(ActivityEventType.Approved, item);
        else if (item.ReviewDecision == "CHANGES_REQUESTED") yield return new ActivityEvent(ActivityEventType.ChangesRequested, item);
    }
}

public sealed class MergedWatch
{
    public const int BatchSize = 50;
    public const int Retries = 3;
    public static readonly TimeSpan Window = TimeSpan.FromHours(6);

    private readonly List<(ActivityItem Item, int Failures)> waiting = new();

    public int Count => waiting.Count;

    public void Add(IEnumerable<ActivityItem> departed)
    {
        foreach (var item in departed)
            if (item.NodeId is { Length: > 0 } && waiting.All(w => w.Item.NodeId != item.NodeId)) waiting.Add((item, 0));
    }

    public MergedBatch? Take()
    {
        if (waiting.Count == 0) return null;
        var batch = waiting.Take(BatchSize).ToList();
        waiting.RemoveRange(0, batch.Count);
        return new MergedBatch(batch);
    }

    public void Failed(MergedBatch batch) =>
        waiting.AddRange(batch.Entries.Where(e => e.Failures < Retries).Select(e => (e.Item, e.Failures + 1)));

    public static List<ActivityEvent> Answer(MergedBatch batch, IEnumerable<DepartedPullRequest?> answer, DateTimeOffset now)
    {
        var events = new List<ActivityEvent>();
        var byId = answer.Where(a => a is { Id.Length: > 0 }).GroupBy(a => a!.Id).ToDictionary(g => g.Key, g => g.First()!);
        foreach (var (item, _) in batch.Entries)
        {
            if (!byId.TryGetValue(item.NodeId!, out var pr) || !pr.Merged || pr.MergedAt is not { } at || now - at > Window) continue;
            events.Add(new ActivityEvent(ActivityEventType.Merged, item with { Title = pr.Title.Length > 0 ? pr.Title : item.Title, Base = pr.BaseRefName ?? item.Base }));
        }
        return events;
    }
}

public sealed record MergedBatch(IReadOnlyList<(ActivityItem Item, int Failures)> Entries)
{
    public List<string> Ids => Entries.Select(e => e.Item.NodeId!).ToList();
}

public sealed class DepartedPullRequest
{
    public string Id { get; set; } = "";
    public bool Merged { get; set; }
    public DateTimeOffset? MergedAt { get; set; }
    public string Url { get; set; } = "";
    public string Title { get; set; } = "";
    public string? BaseRefName { get; set; }
}

public sealed class DepartedResponse
{
    public List<DepartedPullRequest?>? Nodes { get; set; }
}

public static class NotificationTag
{
    public static string Of(string key) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(key)))[..32].ToLowerInvariant();
}

public sealed class RecentEvents
{
    private readonly List<string> keys;

    public RecentEvents(IEnumerable<string>? keys = null, int limit = 300)
    {
        Limit = limit;
        var all = (keys ?? Enumerable.Empty<string>()).ToList();
        this.keys = all.Skip(Math.Max(0, all.Count - limit)).ToList();
    }

    public int Limit { get; }

    public IReadOnlyList<string> Keys => keys;

    public bool Contains(string key) => keys.Contains(key);

    public bool Insert(string key)
    {
        if (keys.Contains(key)) return false;
        keys.Add(key);
        if (keys.Count > Limit) keys.RemoveRange(0, keys.Count - Limit);
        return true;
    }
}

public sealed record ActivityTarget(string Url, string Repo, int Number, string? Account, bool Merge = false)
{
    public const string Prefix = "activity:";
    private const string MergePart = "merge";

    public string Encode() => Prefix + string.Join("|", Uri.EscapeDataString(Repo), Number.ToString(System.Globalization.CultureInfo.InvariantCulture), Uri.EscapeDataString(Account ?? ""), Uri.EscapeDataString(Url)) + (Merge ? "|" + MergePart : "");

    public static ActivityTarget? Decode(string? action)
    {
        if (action is null || !action.StartsWith(Prefix, StringComparison.Ordinal)) return null;
        var parts = action[Prefix.Length..].Split('|');
        if (parts.Length is not (4 or 5) || (parts.Length == 5 && parts[4] != MergePart) || !int.TryParse(parts[1], System.Globalization.NumberStyles.Integer, System.Globalization.CultureInfo.InvariantCulture, out var number)) return null;
        var repo = Uri.UnescapeDataString(parts[0]);
        var url = Uri.UnescapeDataString(parts[3]);
        if (repo.Length == 0 || url.Length == 0) return null;
        var account = Uri.UnescapeDataString(parts[2]);
        return new ActivityTarget(url, repo, number, account.Length == 0 ? null : account, parts.Length == 5);
    }
}

public static class TaskbarCount
{
    public const string EnabledKey = "taskbar.badge";
    public const string AgentsKey = "taskbar.badge.agents";

    public static int Count(int reviews, int agents, bool enabled, bool includesAgents)
    {
        if (!enabled) return 0;
        return Math.Max(0, reviews) + (includesAgents ? Math.Max(0, agents) : 0);
    }
}

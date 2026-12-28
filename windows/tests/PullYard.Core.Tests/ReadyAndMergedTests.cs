using PullYard.Core.Api;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

public class ReadyAndMergedTests
{
    private static readonly DateTimeOffset Now = new(2026, 1, 10, 12, 0, 0, TimeSpan.Zero);

    private static ActivityItem Item(int n, string? ci = "SUCCESS", string? decision = "APPROVED", string? mergeable = "MERGEABLE", bool draft = false, long updated = 1000) =>
        new($"https://github.com/o/r/pull/{n}", new ItemRef(new RepoRef("o", "r"), n), $"PR {n}", DateTimeOffset.FromUnixTimeSeconds(updated), ci, decision)
        {
            NodeId = "node" + n, Mergeable = mergeable, IsDraft = draft, Base = "main"
        };

    private static List<ActivityEventType> Tick(ActivityTracker t, params ActivityItem[] mine) => t.Update(null, 0, mine).Select(e => e.Type).ToList();

    private static DepartedPullRequest Merged(int n, double hoursAgo, bool merged = true) =>
        new() { Id = "node" + n, Merged = merged, MergedAt = merged ? Now.AddHours(-hoursAgo) : null, Title = $"Title {n}", BaseRefName = "release" };

    [Fact]
    public void ReadyOnFirstLoadIsSilent()
    {
        var t = new ActivityTracker();
        Assert.Empty(Tick(t, Item(1)));
        Assert.Empty(Tick(t, Item(1)));
    }

    [Theory]
    [InlineData("PENDING", "APPROVED", "MERGEABLE", false)]
    [InlineData(null, "APPROVED", "MERGEABLE", false)]
    [InlineData("SUCCESS", "REVIEW_REQUIRED", "MERGEABLE", false)]
    [InlineData("SUCCESS", null, "MERGEABLE", false)]
    [InlineData("SUCCESS", "APPROVED", "CONFLICTING", false)]
    [InlineData("SUCCESS", "APPROVED", "MERGEABLE", true)]
    public void EachMissingConditionBlocksReady(string? ci, string? decision, string mergeable, bool draft)
    {
        var missing = Item(1, ci, decision, mergeable, draft);
        Assert.False(missing.IsReady);
        var t = new ActivityTracker();
        Tick(t, Item(1, "PENDING", "REVIEW_REQUIRED", "CONFLICTING", true));
        Assert.DoesNotContain(ActivityEventType.ReadyToMerge, Tick(t, missing));
        Assert.Equal(new[] { ActivityEventType.ReadyToMerge }, Tick(t, Item(1)));
    }

    [Fact]
    public void ReadyBeatsApprovedAndGreen()
    {
        var t = new ActivityTracker();
        Tick(t, Item(1, "FAILURE", "REVIEW_REQUIRED"));
        Assert.Equal(new[] { ActivityEventType.ReadyToMerge }, Tick(t, Item(1)));
        Assert.Empty(Tick(t, Item(1)));
    }

    [Fact]
    public void UnknownMergeableIsHeldForOnePoll()
    {
        var t = new ActivityTracker();
        Tick(t, Item(1, "PENDING"));
        Assert.Empty(Tick(t, Item(1, mergeable: "UNKNOWN")));
        Assert.Equal(new[] { ActivityEventType.ReadyToMerge }, Tick(t, Item(1, mergeable: "UNKNOWN")));
        Assert.Empty(Tick(t, Item(1)));
    }

    [Fact]
    public void HeldReadyThatConflictsReportsWhatChanged()
    {
        var t = new ActivityTracker();
        Tick(t, Item(1, "FAILURE", "REVIEW_REQUIRED"));
        Assert.Empty(Tick(t, Item(1, mergeable: "UNKNOWN")));
        Assert.Equal(new[] { ActivityEventType.CiGreen, ActivityEventType.Approved }, Tick(t, Item(1, mergeable: "CONFLICTING")));
    }

    [Fact]
    public void GreenOnlyAfterFailure()
    {
        var t = new ActivityTracker();
        Tick(t, Item(1, "PENDING", null), Item(2, "FAILURE", null));
        var events = t.Update(null, 0, new[] { Item(1, "SUCCESS", null), Item(2, "SUCCESS", null) });
        var green = Assert.Single(events);
        Assert.Equal((ActivityEventType.CiGreen, 2, NotifyKind.CiFailed, true), (green.Type, green.Item.Ref.Number, green.Kind, green.Quiet));
    }

    [Fact]
    public void ReadyAgainAfterNewPush()
    {
        var t = new ActivityTracker();
        Tick(t, Item(1, "PENDING", updated: 1));
        var first = Assert.Single(t.Update(null, 0, new[] { Item(1, updated: 2) }));
        Tick(t, Item(1, "PENDING", updated: 3));
        var second = Assert.Single(t.Update(null, 0, new[] { Item(1, updated: 4) }));
        Assert.Equal(ActivityEventType.ReadyToMerge, second.Type);
        Assert.StartsWith("ready|https://github.com/o/r/pull/1|", first.Key);
        Assert.NotEqual(first.Key, second.Key);
    }

    [Fact]
    public void DepartedNeedsTwoGoodFetches()
    {
        var t = new ActivityTracker();
        Tick(t, Item(1), Item(2));
        Assert.Empty(t.Departed);
        t.Update(null, 0, null);
        Assert.Empty(t.Departed);
        Tick(t, Item(2));
        Assert.Equal(new[] { 1 }, t.Departed.Select(i => i.Ref.Number));
        Tick(t, Item(2));
        Assert.Empty(t.Departed);
    }

    [Fact]
    public void ListCutByPagingCountsAsNothingLeft()
    {
        var t = new ActivityTracker();
        t.Update(null, 0, new[] { Item(1), Item(2) }, 2);
        t.Update(null, 0, new[] { Item(3), Item(2) }, 3);
        Assert.Empty(t.Departed);
        t.Update(null, 0, new[] { Item(2) }, 1);
        Assert.Empty(t.Departed);
        t.Update(null, 0, Array.Empty<ActivityItem>(), 0);
        Assert.Equal(new[] { 2 }, t.Departed.Select(i => i.Ref.Number));
    }

    [Fact]
    public void MergedAnswerFiltersOldAndClosed()
    {
        var watch = new MergedWatch();
        watch.Add(new[] { Item(1), Item(2), Item(3), Item(4) });
        var batch = watch.Take()!;
        Assert.Equal(new[] { "node1", "node2", "node3", "node4" }, batch.Ids);
        var events = MergedWatch.Answer(batch, new[] { Merged(1, 1), Merged(2, 6.5), Merged(3, 0, merged: false), null }, Now);
        var merged = Assert.Single(events);
        Assert.Equal(("merged|https://github.com/o/r/pull/1", "Title 1", "release", NotifyKind.Merged), (merged.Key, merged.Item.Title, merged.Item.Base, merged.Kind));
        Assert.Null(watch.Take());
    }

    [Fact]
    public void MergedLookupRetriesThreeTimes()
    {
        var watch = new MergedWatch();
        watch.Add(new[] { Item(1) });
        for (var i = 0; i < 1 + MergedWatch.Retries; i++) watch.Failed(watch.Take()!);
        Assert.Null(watch.Take());
    }

    [Fact]
    public void MergedLookupAsksForFiftyAtMost()
    {
        var watch = new MergedWatch();
        watch.Add(Enumerable.Range(1, 60).Select(n => Item(n)));
        watch.Add(new[] { Item(60), Item(61) with { NodeId = null } });
        Assert.Equal(50, watch.Take()!.Ids.Count);
        Assert.Equal(10, watch.Take()!.Ids.Count);
    }

    [Fact]
    public void MergedIsSentOnceAcrossRestart()
    {
        var key = ActivityEvent.MergedKey(Item(1).Id);
        var before = new RecentEvents();
        Assert.True(before.Insert(key));
        var after = new RecentEvents(before.Keys);
        Assert.False(after.Insert(key));
        foreach (var n in Enumerable.Range(0, after.Limit)) after.Insert("x" + n);
        Assert.Equal(300, after.Keys.Count);
        Assert.False(after.Contains(key));
    }

    [Fact]
    public void TagsAreShortAndUnique()
    {
        var url = "https://github.com/a-very-long-organization-name/a-very-long-repository-name/pull/";
        var one = NotificationTag.Of("merged|" + url + "1");
        var two = NotificationTag.Of("merged|" + url + "2");
        Assert.Matches("^[0-9a-f]{32}$", one);
        Assert.NotEqual(one, two);
        Assert.Equal(one, NotificationTag.Of("merged|" + url + "1"));
    }

    [Fact]
    public void MergeTargetRoundTrip()
    {
        var target = new ActivityTarget("https://github.com/o/r/pull/1", "o/r", 1, null, true);
        Assert.Equal(target, ActivityTarget.Decode(target.Encode()));
        Assert.Null(ActivityTarget.Decode(target.Encode() + "d"));
    }

    [Fact]
    public void BadgeQueryAsksForWhatReadyNeeds()
    {
        foreach (var field in new[] { "nodeId: id", "mergeable", "reviewDecision", "isDraft", "statusCheckRollup", "baseRefName", "lastApproval" }) Assert.Contains(field, Q.BadgeFragment);
        var item = System.Text.Json.JsonSerializer.Deserialize<SearchItem>("""{"__typename":"PullRequest","nodeId":"N","number":4,"url":"https://github.com/o/r/pull/4","mergeable":"UNKNOWN","isDraft":true,"baseRefName":"main","repository":{"nameWithOwner":"o/r"},"lastApproval":{"nodes":[{"author":{"login":"sam"}}]}}""", Json.GraphQL)!;
        var activity = ActivityItem.From(item);
        Assert.Equal(("N", "UNKNOWN", true, "sam", "main"), (activity.NodeId, activity.Mergeable, activity.IsDraft, activity.Approver, activity.Base));
    }
}

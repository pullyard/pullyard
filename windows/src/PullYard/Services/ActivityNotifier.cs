using System.ComponentModel;
using Microsoft.UI.Xaml;
using PullYard.Core.Api;
using PullYard.Core.Util;
using PullYard.ViewModels;

namespace PullYard.Services;

public static class ActivityNotifier
{
    private const string Group = "activity";
    private static ActivityTracker tracker = new();
    private static string? scope;
    private static RecentEvents? recent;
    private static MergedWatch watch = new();
    private static bool attached;

    public static void Attach(AppViewModel app, Window window)
    {
        if (attached) return;
        attached = true;
        AppBadge.Attach(window);
        AppBadge.SetReviews(app.ReviewRequestCount);
        app.BadgesObserved += Observe;
        app.SessionReset += Reset;
        app.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(AppViewModel.ReviewRequestCount)) AppBadge.SetReviews(app.ReviewRequestCount);
        };
    }

    public static void Reset()
    {
        tracker = new ActivityTracker();
        watch = new MergedWatch();
        scope = null;
    }

    private static void Observe(string? account, List<SearchItem>? reviews, int reviewTotal, List<SearchItem>? mine, int mineTotal)
    {
        if (scope != account)
        {
            Reset();
            scope = account;
        }
        var events = tracker.Update(
            reviews?.Where(i => i.IsPR).Select(ActivityItem.From).ToList(),
            reviewTotal,
            mine?.Where(i => i.IsPR).Select(ActivityItem.From).ToList(),
            mineTotal);
        Deliver(events, account);
        if (NotifyKind.Merged.Enabled(Settings.Shared)) watch.Add(tracker.Departed);
        if (mine is not null) CheckMerged(account).Forget();
    }

    private static RecentEvents Recent => recent ??= new RecentEvents(Settings.Shared.GetObject<List<string>>(Keys.NotifyRecent));

    public static void MergedHere(string url)
    {
        if (Recent.Insert(ActivityEvent.MergedKey(url))) Settings.Shared.Set(Keys.NotifyRecent, Recent.Keys.ToList());
    }

    private static async Task CheckMerged(string? account)
    {
        var current = watch;
        if (AppViewModel.Shared.Api is not { } api || current.Take() is not { } batch) return;
        List<DepartedPullRequest?> answer;
        try
        {
            answer = await api.DepartedPullRequests(batch.Ids);
        }
        catch
        {
            current.Failed(batch);
            return;
        }
        if (!ReferenceEquals(watch, current) || !ReferenceEquals(AppViewModel.Shared.Api, api) || scope != account) return;
        Deliver(MergedWatch.Answer(batch, answer, DateTimeOffset.Now), account);
    }

    private static void Deliver(List<ActivityEvent> events, string? account)
    {
        var changed = false;
        foreach (var e in events.Where(e => e.Kind.Enabled(Settings.Shared)))
        {
            if (!Recent.Insert(e.Key)) continue;
            changed = true;
            Post(e, account);
        }
        if (changed) Settings.Shared.Set(Keys.NotifyRecent, Recent.Keys.ToList());
    }

    private static string Headline(ActivityEvent e) => e.Type switch
    {
        ActivityEventType.ReviewRequested => L.T("Activity_ReviewRequested", "Review requested"),
        ActivityEventType.CiFailed => L.T("Activity_ChecksFailed", "Checks failed"),
        ActivityEventType.CiGreen => L.T("Activity_ChecksGreen", "Checks green again"),
        ActivityEventType.Approved => L.T("Activity_Approved", "Approved"),
        ActivityEventType.ReadyToMerge => L.T("Activity_ReadyToMerge", "Ready to merge"),
        ActivityEventType.Merged => L.T("Activity_Merged", "Merged"),
        _ => L.T("Activity_ChangesRequested", "Changes requested")
    };

    private static string Body(ActivityEvent e) => e.Type switch
    {
        ActivityEventType.ReadyToMerge when e.Item.Approver is { Length: > 0 } login => L.F("Activity_ReadyBodyBy", "Approved by @{0} · checks green", login),
        ActivityEventType.ReadyToMerge => L.T("Activity_ReadyBody", "Approved · checks green"),
        ActivityEventType.Merged when e.Item.Base is { Length: > 0 } branch => L.F("Activity_MergedBody", "{0} into {1}", e.Item.Title, branch),
        _ => e.Item.Title
    };

    private static void Post(ActivityEvent e, string? account)
    {
        var item = e.Item;
        var target = new ActivityTarget(item.Id, item.Ref.Repo.Full, item.Ref.Number, account);
        var open = target.Encode();
        var openButton = (L.T("Activity_Open", "Open"), open);
        var buttons = e.Type switch
        {
            ActivityEventType.ReadyToMerge => new[] { (L.T("Activity_Merge", "Merge…"), (target with { Merge = true }).Encode()), openButton },
            ActivityEventType.Merged or ActivityEventType.CiGreen => new[] { openButton },
            _ => Array.Empty<(string, string)>()
        };
        Notifications.Show(Headline(e) + " · " + item.Ref.Repo.Name + "#" + item.Ref.Number, Body(e), open, NotificationTag.Of(e.Key), Group, e.Quiet, buttons);
    }

    public static bool Handle(string action)
    {
        if (ActivityTarget.Decode(action) is not { } target) return false;
        var app = AppViewModel.Shared;
        if (app.Phase != Phase.LoggedIn)
        {
            app.QueueActivity(action);
            return true;
        }
        if (target.Account is not null && target.Account != app.Account)
        {
            LinkBrowser.Open(target.Url);
            return true;
        }
        if (app.Forge is not null)
        {
            var item = app.ReviewRequests.Concat(app.MyPRs).FirstOrDefault(i => i.Url == target.Url);
            if (item is null)
            {
                LinkBrowser.Open(target.Url);
                return true;
            }
            if (app.Section.Kind is SectionKind.Claude or SectionKind.Jira)
                app.Section = Section.Prs(app.ForgeCaps.PullFilters.Count > 0 ? app.ForgeCaps.PullFilters[0].Filter() : PRFilter.Mine);
            app.ForgeSelection = item;
            if (target.Merge) app.RequestMerge(item.Ref);
            return true;
        }
        if (RepoRef.Parse(target.Repo) is { } repo)
        {
            var pull = new ItemRef(repo, target.Number);
            app.Open(Route.Pr(pull));
            if (target.Merge) app.RequestMerge(pull);
        }
        else LinkBrowser.Open(target.Url);
        return true;
    }
}

public static class AppBadge
{
    private static Window? window;
    private static int reviews;
    private static int agents;

    public static bool Enabled
    {
        get => Settings.Shared.GetBool(TaskbarCount.EnabledKey, true);
        set
        {
            Settings.Shared.Set(TaskbarCount.EnabledKey, value);
            Refresh();
        }
    }

    public static bool IncludesAgents
    {
        get => Settings.Shared.GetBool(TaskbarCount.AgentsKey, true);
        set
        {
            Settings.Shared.Set(TaskbarCount.AgentsKey, value);
            Refresh();
        }
    }

    public static void Attach(Window w)
    {
        window = w;
        Apply();
    }

    public static void SetReviews(int count)
    {
        reviews = count;
        Apply();
    }

    public static void SetAgents(int count)
    {
        agents = count;
        Apply();
    }

    public static void Refresh()
    {
        TaskbarBadge.Reset();
        Apply();
    }

    public static void Apply()
    {
        if (window is null) return;
        var total = TaskbarCount.Count(reviews, agents, Enabled, IncludesAgents);
        TaskbarBadge.Set(WindowInterop.Handle(window), total, L.F("Badge_Description", "{0} items need your attention", total));
    }
}

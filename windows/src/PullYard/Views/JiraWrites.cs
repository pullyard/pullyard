using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using PullYard.Core.Jira;
using PullYard.Core.Util;
using PullYard.Services;
using PullYard.ViewModels;

namespace PullYard.Views;

public static class JiraHub
{
    private static bool watching;

    public static JiraBoardStore Boards { get; }

    public static JiraBacklogStore Backlog { get; }

    public static JiraEditor Editor { get; }

    static JiraHub()
    {
        var connections = JiraService.Connections;
        var cache = JiraService.IsFixture || Demo.IsOn ? null : new JiraCache(JiraCache.DefaultDirectory);
        Boards = new JiraBoardStore(connections, JiraService.Prefs, JiraWriteGate.Shared, cache);
        Backlog = new JiraBacklogStore(connections, Boards, JiraWriteGate.Shared, cache);
        Editor = new JiraEditor(connections, JiraWriteGate.Shared);
    }

    public static void Watch()
    {
        if (watching) return;
        watching = true;
        var queue = DispatcherQueue.GetForCurrentThread();
        void Clear()
        {
            Boards.Clear();
            Backlog.Clear();
        }
        AppViewModel.Shared.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName != nameof(AppViewModel.Phase) || AppViewModel.Shared.Phase == Phase.LoggedIn) return;
            if (queue.HasThreadAccess) Clear();
            else queue.TryEnqueue(Clear);
        };
    }
}

public static class JiraMove
{
    private static JiraWriteGate Gate => JiraWriteGate.Shared;

    public static event Action<string>? Changed
    {
        add => Gate.Changed += value;
        remove => Gate.Changed -= value;
    }

    public static event Action<JiraIssue>? Moved
    {
        add => Gate.Published += value;
        remove => Gate.Published -= value;
    }

    public static bool IsRunning(JiraIssue issue) => Gate.IsRunning(issue.Url);

    public static JiraClient? Client(JiraIssue issue) =>
        JiraService.Connections.ClientFor(issue);

    public static async Task<(JiraIssue? Updated, string? Error)> Run(JiraIssue issue, JiraTransition transition, XamlRoot? root)
    {
        using var dialog = new JiraTransitionDialog(root);
        return await Run(issue, transition, dialog.Ask);
    }

    public static async Task<(JiraIssue? Updated, string? Error)> Run(JiraIssue issue, JiraTransition transition, JiraAskFields ask)
    {
        if (Client(issue) is null) return (null, Unavailable(issue));
        var result = await JiraHub.Editor.Move(issue, transition, ask);
        return result.Outcome == JiraEditOutcome.Saved ? (result.Issue, null) : (null, result.Error);
    }

    public static void Toast(JiraIssue issue, string? error)
    {
        if (!string.IsNullOrEmpty(error) && AppViewModel.Shared.Phase == Phase.LoggedIn) ShellView.Toast($"{issue.Key}: {error}", true);
    }

    public static string Unavailable(JiraIssue issue)
    {
        if (JiraService.Connections.Connection(issue.ConnectionId) is { BaseUrl: { } url } connection && JiraAuth.BaseString(url) == issue.SiteBase)
            return $"{connection.Name} has no token. Reconnect it in Settings → Jira.";
        var host = Uri.TryCreate(issue.Url, UriKind.Absolute, out var address) ? address.Host : issue.SiteBase;
        return L.F("Jira_NoAccessSite", "{0} isn’t one of your connected Jira sites. You can add it in Settings → Jira.", host);
    }
}

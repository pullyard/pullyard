using System.Collections.Specialized;
using System.ComponentModel;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using PullYard.Controls;
using PullYard.Core.Api;
using PullYard.Core.Claude;
using PullYard.Core.Util;
using PullYard.Services;
using PullYard.ViewModels;

namespace PullYard.Views;

public sealed class FixDestination : StackPanel
{
    private const string NewId = "new";
    private const string ExistingId = "existing";

    private readonly ClaudeWorkspace workspace = AppViewModel.Shared.Claude;
    private readonly RepoRef repo;
    private readonly Action changed;
    private readonly string group = Guid.NewGuid().ToString("N");
    private readonly StackPanel rows = Ui.V(2);
    private readonly TextBlock warning = Ui.Text("", 12, "amber", wrap: true);
    private readonly StackPanel list;
    private readonly Dictionary<string, (RadioButton Button, TextBlock State)> built = new();
    private readonly HashSet<ClaudeTab> watched = new();
    private SessionMatch match;
    private List<SessionChoice> open = new();
    private List<SessionChoice> past = new();
    private string shown = "";
    private bool offered;
    private bool existing;
    private bool picked;
    private bool lost;
    private bool filling;
    private bool detached;
    private bool loaded;
    private bool loading;
    private bool again;
    private bool sending;

    internal static FixDestination? Last { get; private set; }

    public bool Existing => offered && existing;

    public SessionChoice? Choice { get; private set; }

    public FixDestination(RepoRef repo, Action changed)
    {
        this.repo = repo;
        this.changed = changed;
        match = new SessionMatch(null, repo.Name);
        Spacing = 8;
        var destination = Dialogs.Segments(new[]
        {
            (NewId, L.T("Fix_NewSession", "New session"), (string?)null),
            (ExistingId, L.T("Fix_ExistingSession", "Existing session"), (string?)null)
        }, NewId, Pick, L.T("Fix_SendTo", "Send to"));
        destination.HorizontalAlignment = HorizontalAlignment.Left;
        AutomationProperties.SetLiveSetting(warning, AutomationLiveSetting.Polite);
        list = Ui.V(6,
            Ui.Text(L.T("Fix_SendTo", "Send to"), 12, "muted", FontWeights.SemiBold),
            Ui.Card(new ScrollViewer { Content = rows, MaxHeight = 190, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled }, 8, "raised", 6),
            warning);
        list.Visibility = Visibility.Collapsed;
        warning.Visibility = Visibility.Collapsed;
        Children.Add(destination);
        Children.Add(list);
        workspace.PropertyChanged += OnWorkspace;
        workspace.Tabs.CollectionChanged += OnTabs;
        Last = this;
    }

    public void Detach()
    {
        detached = true;
        workspace.PropertyChanged -= OnWorkspace;
        workspace.Tabs.CollectionChanged -= OnTabs;
        foreach (var tab in watched) tab.PropertyChanged -= OnTab;
        watched.Clear();
        if (Last == this) Last = null;
    }

    public void Offer(bool app)
    {
        offered = app;
        Visibility = app ? Visibility.Visible : Visibility.Collapsed;
    }

    public void Use(string? folder)
    {
        match = new SessionMatch(folder, repo.Name);
        past = new();
        loaded = false;
        if (!picked && Choice?.Past is not null) Choice = null;
        Refresh();
    }

    public async Task<ClaudeTab?> Send(string text)
    {
        if (sending) return null;
        Refresh();
        if (Choice is { } to)
        {
            sending = true;
            try
            {
                if (await workspace.SendTo(to, text, () => !detached && AppViewModel.Shared.Phase == Phase.LoggedIn && Choice?.Key == to.Key) is { } tab) return tab;
            }
            finally
            {
                sending = false;
            }
            if (detached) return null;
        }
        Choice = null;
        picked = true;
        lost = true;
        Fill();
        Sync();
        return null;
    }

    internal void Show(bool sessions)
    {
        if (((Border)Children[0]).Child is StackPanel { Children: { } buttons })
            foreach (var (button, i) in buttons.OfType<Microsoft.UI.Xaml.Controls.Primitives.ToggleButton>().Select((b, i) => (b, i))) button.IsChecked = i == (sessions ? 1 : 0);
        Pick(sessions ? ExistingId : NewId);
    }

    private void Pick(string id)
    {
        existing = id == ExistingId;
        list.Visibility = existing ? Visibility.Visible : Visibility.Collapsed;
        if (existing) workspace.ReloadProjects(force: false).Forget();
        Refresh();
        changed();
    }

    private void OnWorkspace(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(ClaudeWorkspace.Projects) or nameof(ClaudeWorkspace.LoadingProjects)) DispatcherQueue.TryEnqueue(Refresh);
    }

    private void OnTabs(object? sender, NotifyCollectionChangedEventArgs e) => DispatcherQueue.TryEnqueue(Refresh);

    private void OnTab(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(ClaudeTab.State) or nameof(ClaudeTab.Title) or nameof(ClaudeTab.SessionId)) DispatcherQueue.TryEnqueue(Refresh);
    }

    private void Refresh()
    {
        if (detached || !existing) return;
        open = SessionDestinations.Open(workspace.Tabs, match);
        past = past.Where(c => workspace.TabForSession(c.Past!.Id) is null).ToList();
        foreach (var tab in watched.Where(t => !workspace.Tabs.Contains(t)).ToList())
        {
            tab.PropertyChanged -= OnTab;
            watched.Remove(tab);
        }
        foreach (var tab in workspace.Tabs)
            if (watched.Add(tab)) tab.PropertyChanged += OnTab;
        Settle();
        LoadPast().Forget();
    }

    private async Task LoadPast()
    {
        again = true;
        if (loading) return;
        loading = true;
        try
        {
            while (again && !detached && existing)
            {
                again = false;
                var wanted = match;
                var tabs = workspace.Tabs.ToList();
                var projects = workspace.Projects;
                List<SessionChoice> found;
                try
                {
                    found = await Task.Run(() => SessionDestinations.Past(tabs, projects, wanted));
                }
                catch (Exception e)
                {
                    ErrorLog.Write(e, "past sessions check failed");
                    found = new();
                }
                if (detached || !ReferenceEquals(wanted, match)) continue;
                past = found.Where(c => workspace.TabForSession(c.Past!.Id) is null).ToList();
                loaded = true;
                Settle();
            }
        }
        finally
        {
            loading = false;
        }
    }

    private void Settle()
    {
        if (picked && (loaded || Choice?.Past is null))
        {
            var kept = SessionDestinations.Keep(Choice, open, past);
            lost |= Choice is not null && kept is null;
            Choice = kept;
        }
        else if (!picked && loaded)
        {
            Choice = SessionDestinations.Preselect(Choice, open, past, match);
        }
        Fill();
        Sync();
    }

    private void Fill()
    {
        var next = string.Join('\n', open.Concat(past).Select(c => $"{c.Key}\t{c.Title}\t{c.Folder}").Prepend($"{workspace.LoadingProjects || !loaded}\t{open.Count}"));
        if (next == shown)
        {
            filling = true;
            foreach (var choice in open.Concat(past))
            {
                if (!built.TryGetValue(choice.Key, out var row)) continue;
                row.State.Text = State(choice);
                row.Button.IsChecked = choice.Key == Choice?.Key;
            }
            filling = false;
            return;
        }
        shown = next;
        filling = true;
        built.Clear();
        rows.Children.Clear();
        if (open.Count + past.Count == 0)
        {
            rows.Children.Add(workspace.LoadingProjects || !loaded
                ? Ui.H(8, Ui.Spinner(14), Ui.Text(L.T("Fix_LoadingSessions", "Loading sessions…"), 13, "muted"))
                : Ui.Text(L.T("Fix_NoSessions", "No open agent sessions and no past sessions for this repository"), 13, "dim", wrap: true));
        }
        if (open.Count > 0) rows.Children.Add(Head(L.T("Fix_Open", "Open")));
        foreach (var choice in open) rows.Children.Add(Row(choice));
        if (past.Count > 0) rows.Children.Add(Head(L.F("Fix_RecentIn", "Recent in {0}", repo.Name)));
        foreach (var choice in past) rows.Children.Add(Row(choice));
        filling = false;
    }

    private static TextBlock Head(string text)
    {
        var head = Ui.Text(text, 12, "dim", FontWeights.SemiBold);
        head.Margin = new Thickness(4, 6, 0, 2);
        return head;
    }

    private static string State(SessionChoice choice) => choice.Tab is not { } tab
        ? choice.Past is { } session ? Fmt.Rel(session.Modified) : ""
        : tab.Chat is null
            ? L.T("Fix_StateTerminal", "Terminal")
            : tab.State switch
            {
                ClaudeTabState.Working => L.T("Fix_StateWorking", "Working"),
                ClaudeTabState.Waiting => L.T("Fix_StateWaiting", "Waiting for you"),
                ClaudeTabState.Active => L.T("Fix_StateIdle", "Idle"),
                ClaudeTabState.Sleeping => L.T("Fix_StateAsleep", "Asleep"),
                _ => L.T("Fix_StateStopped", "Stopped")
            };

    private Border Row(SessionChoice choice)
    {
        var title = choice.Title.Length > 0 ? choice.Title : L.T("Fix_Untitled", "Untitled session");
        var folder = Path.GetFileName(choice.Folder.TrimEnd('\\', '/'));
        var state = Ui.Text(State(choice), 12, "dim");
        var name = Ui.Text(title, 13, choice.CanReceive ? "text" : "dim");
        var button = new RadioButton
        {
            GroupName = group,
            Content = Ui.Columns((name, Ui.Star), (Ui.Text(folder, 12, "muted"), Ui.Auto), (state, Ui.Auto)),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            IsChecked = choice.Key == Choice?.Key,
            IsEnabled = choice.CanReceive,
            MinHeight = 28,
            Padding = new Thickness(8, 4, 8, 4)
        };
        built[choice.Key] = (button, state);
        Ui.Named(button, $"{title}, {folder}, {state.Text}", choice.CanReceive ? choice.Folder : L.T("Fix_TerminalTip", "Terminal sessions can’t receive prompts from here"));
        button.Checked += (_, _) =>
        {
            if (filling) return;
            Choice = choice;
            picked = true;
            lost = false;
            Sync();
        };
        var row = new Border { Child = button, Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent) };
        Ui.Tip(row, choice.CanReceive ? choice.Folder : L.T("Fix_TerminalTip", "Terminal sessions can’t receive prompts from here"));
        return row;
    }

    private void Sync()
    {
        warning.Text = lost && Choice is null
            ? L.T("Fix_SessionGone", "That session can’t receive prompts. Pick a chat session.")
            : Choice is { } to && !match.Contains(to.Folder) ? L.F("Fix_OtherFolder", "This session works in {0}", Fmt.HomeRelative(to.Folder)) : "";
        warning.Visibility = warning.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        changed();
    }
}

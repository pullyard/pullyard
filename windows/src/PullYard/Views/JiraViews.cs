using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using PullYard.Controls;
using PullYard.Core;
using PullYard.Core.Api;
using PullYard.Core.Jira;
using PullYard.Core.Util;
using PullYard.Services;
using PullYard.ViewModels;

namespace PullYard.Views;

public static class JiraService
{
    public static JiraConnections Connections { get; } = Create();

    private static JiraConnections Create()
    {
        var fixture = Program.SmokeTour ? AppInfo.Env("TOUR_JIRA") : "";
        return fixture.Length > 0 && File.Exists(fixture)
            ? new JiraConnections(new Settings(Path.Combine(Path.GetTempPath(), $"pullyard-tour-jira-{Guid.NewGuid():N}.json")), new JiraFixtureVault(), new HttpClient(new JiraFixture(fixture)))
            : new JiraConnections(Settings.Shared, new CredentialVault());
    }

    public const string TicketGlyph = "\uE8EC";

    public const string TokenUrl = "https://id.atlassian.com/manage-profile/security/api-tokens";

    public static string StatusColor(string category) => category switch
    {
        "done" => "green",
        "indeterminate" => "sky",
        _ => "muted"
    };

    public static string PriorityColor(string? priority) => (priority ?? "").ToLowerInvariant() switch
    {
        "highest" or "blocker" or "critical" => "red",
        "high" or "major" => "coral",
        "medium" => "amber",
        _ => "muted"
    };

    public static (string Glyph, string Color) TypeIcon(string? type)
    {
        var t = type?.ToLowerInvariant() ?? "";
        if (t.Contains("bug")) return ("", "red");
        if (t.Contains("epic")) return ("", "violet");
        if (t.Contains("story")) return ("", "green");
        if (t.Contains("sub")) return ("", "sky");
        return ("", "sky");
    }

    public static (string Glyph, string Color) TypeIcon(JiraIssue issue) => TypeIcon(issue.IsSubtask ? "sub-task" : issue.Type);
}

public sealed class JiraConnectForm : Grid
{
    private readonly JiraConnections store = JiraService.Connections;
    private readonly StackPanel body = Ui.V(12);
    private readonly TextBox ruleOrg = new() { PlaceholderText = L.T("Jira_RuleOrgPlaceholder", "GitHub organization"), MinWidth = 160 };
    private readonly ComboBox ruleTarget = new() { MinWidth = 140 };
    private string? editing;
    private bool reconnect;
    private bool adding;

    public JiraConnectForm()
    {
        Children.Add(body);
        Loaded += (_, _) =>
        {
            store.Changed -= OnChanged;
            store.Changed += OnChanged;
            Render();
        };
        Unloaded += (_, _) => store.Changed -= OnChanged;
        Render();
    }

    private void OnChanged() => DispatcherQueue.TryEnqueue(Render);

    private void Render()
    {
        body.Children.Clear();
        var list = store.Connections;
        if (list.Count == 0)
        {
            body.Children.Add(Ui.Text(L.T("Jira_ConnectHint", "Connect Jira to see the ticket for a pull request and move it between statuses. Your API token stays in Windows Credential Manager."), 13, "muted", wrap: true));
            body.Children.Add(new JiraConnectionEditor(null, false, Render, null));
            return;
        }
        var rows = Ui.V(8);
        foreach (var c in list)
        {
            if (editing == c.Id) rows.Children.Add(Ui.Card(new JiraConnectionEditor(c, reconnect, Close, Close), 10, "sunken", 12));
            else rows.Children.Add(Row(c));
        }
        body.Children.Add(rows);
        if (adding) body.Children.Add(Ui.Card(new JiraConnectionEditor(null, false, Close, Close), 10, "sunken", 12));
        else
        {
            var add = Ui.Button(L.T("Jira_AddConnection", "Add Jira connection"), () =>
            {
                adding = true;
                editing = null;
                Render();
            }, glyph: "\uE710");
            add.HorizontalAlignment = HorizontalAlignment.Left;
            body.Children.Add(add);
        }
        var orgRules = store.OrgOverrides;
        var repoRules = store.RepoOverrides;
        if (list.Count > 1 || orgRules.Count > 0 || repoRules.Count > 0) body.Children.Add(Rules(list, orgRules, repoRules));
    }

    private void Close()
    {
        editing = null;
        adding = false;
        reconnect = false;
        Render();
    }

    private FrameworkElement Row(JiraConnection c)
    {
        var ok = c.DisplayName is not null && store.Token(c.Id) is { Length: > 0 };
        var icon = ok ? Ui.Glyph("\uE930", 16, "green") : Ui.Glyph("\uE7BA", 16, "amber");
        Ui.Tip(icon, ok ? L.T("Jira_Connected", "Connected") : L.T("Jira_NeedsToken", "Needs a new token"));
        var name = Ui.H(6, Ui.Text(c.Name, 13, "text", FontWeights.SemiBold));
        if (c.DisplayName is { } who) name.Children.Add(Ui.Text(who, 12.5, "muted"));
        var summary = Ui.Caption(c.ProjectSummary);
        summary.TextTrimming = TextTrimming.CharacterEllipsis;
        Ui.Tip(summary, c.ProjectKeys.Count > 0 ? string.Join(", ", c.ProjectKeys) : c.Host);
        var id = c.Id;
        var more = Ui.IconButton("\uE712", L.F("Jira_ConnectionMenu", "{0} options", c.Name), () => { }, "text");
        more.Flyout = Ui.Menu(
            Ui.MenuItem(L.T("Jira_Edit", "Edit…"), () => Edit(id, false), "\uE70F"),
            Ui.MenuItem(L.T("Jira_Reconnect", "Reconnect with a new token…"), () => Edit(id, true), "\uE8D7"),
            Ui.MenuItem(L.T("Jira_RefreshProjects", "Refresh projects"), () => store.RefreshProjects(id).Forget(), "\uE72C"),
            Ui.Separator(),
            Ui.MenuItem(L.T("Jira_Remove", "Remove…"), () => Remove(c).Forget(), "\uE74D"));
        var row = Ui.Columns((icon, Ui.Auto), (Ui.V(1, name, summary), Ui.Star), (more, Ui.Auto));
        row.ColumnSpacing = 10;
        return row;
    }

    private void Edit(string id, bool token)
    {
        editing = id;
        reconnect = token;
        adding = false;
        Render();
    }

    private async Task Remove(JiraConnection c)
    {
        if (await Dialogs.Confirm(XamlRoot, L.F("Jira_RemoveQ", "Remove “{0}”?", c.Name), L.T("Jira_RemoveButton", "Remove"), true,
                L.T("Jira_RemoveHelp", "Its API token is deleted from Windows Credential Manager, and rules that point to it go too.")))
            store.Remove(c.Id);
    }

    private FrameworkElement Rules(List<JiraConnection> list, Dictionary<string, string> orgRules, Dictionary<string, string> repoRules)
    {
        var panel = Ui.V(6, Ui.Text(L.T("Jira_Rules", "Rules"), 13, "text", FontWeights.SemiBold),
            Ui.Text(L.T("Jira_RulesHint", "Tickets go to the site that owns their project key. A rule sends every ticket of a repository or organization to one connection."), 12, "muted", wrap: true));
        string NameOf(string id) => list.FirstOrDefault(c => c.Id == id)?.Name ?? L.T("Jira_RemovedConnection", "removed connection");
        foreach (var (full, id) in repoRules.OrderBy(kv => kv.Key))
        {
            var key = full;
            panel.Children.Add(RuleRow("\uE8B7", full, NameOf(id), () => store.SetRepoOverride(null, key)));
        }
        foreach (var (org, id) in orgRules.OrderBy(kv => kv.Key))
        {
            var key = org;
            panel.Children.Add(RuleRow("\uE716", L.F("Jira_AllOf", "All of {0}", org), NameOf(id), () => store.SetOrgOverride(null, key)));
        }
        ruleTarget.Items.Clear();
        foreach (var c in list) ruleTarget.Items.Add(new ComboBoxItem { Content = c.Name, Tag = c.Id });
        ruleTarget.SelectedIndex = 0;
        if (ruleOrg.Parent is Panel oldOrg) oldOrg.Children.Remove(ruleOrg);
        if (ruleTarget.Parent is Panel oldTarget) oldTarget.Children.Remove(ruleTarget);
        var addRule = Ui.Button(L.T("Jira_AddRule", "Add rule"), () =>
        {
            var org = ruleOrg.Text.Trim().TrimStart('@');
            if (org.Length == 0 || (ruleTarget.SelectedItem as ComboBoxItem)?.Tag is not string id) return;
            ruleOrg.Text = "";
            store.SetOrgOverride(id, org);
        });
        panel.Children.Add(new WrapPanel(8, ruleOrg, ruleTarget, addRule) { VerticalSpacing = 8 });
        panel.Margin = new Thickness(0, 6, 0, 0);
        return panel;
    }

    private static FrameworkElement RuleRow(string glyph, string scope, string target, Action remove)
    {
        var left = Ui.H(6, Ui.Glyph(glyph, 12, "muted"), Ui.Text(scope, 13, "text", mono: true), Ui.Glyph("\uE72A", 10, "dim"), Ui.Text(target, 13, "sky"));
        var x = Ui.IconButton("\uE711", L.F("Jira_RemoveRule", "Remove rule for {0}", scope), remove);
        return Ui.Columns((left, Ui.Star), (x, Ui.Auto));
    }
}

public sealed class JiraConnectionEditor : StackPanel
{
    private readonly JiraConnections store = JiraService.Connections;
    private readonly JiraConnection? existing;
    private readonly Action done;
    private readonly TextBox name = new() { PlaceholderText = L.T("Jira_NamePlaceholder", "Name, e.g. Work") };
    private readonly TextBox site = new() { PlaceholderText = L.T("Jira_SitePlaceholder", "Jira address — acme.atlassian.net") };
    private readonly TextBox email = new() { PlaceholderText = L.T("Jira_EmailPlaceholder", "Atlassian account email (empty for a Data Center token)") };
    private readonly PasswordBox token = new();
    private readonly TextBlock error = Ui.Text("", 12, "red", wrap: true, select: true);
    private readonly Button save;
    private bool busy;

    public JiraConnectionEditor(JiraConnection? existing, bool focusToken, Action done, Action? cancel)
    {
        this.existing = existing;
        this.done = done;
        Spacing = 10;
        name.Text = existing?.Name ?? "";
        site.Text = existing?.Site ?? "";
        email.Text = existing?.Email ?? "";
        token.PlaceholderText = existing is null ? L.T("Jira_TokenPlaceholder", "API token") : L.T("Jira_TokenKeep", "API token (leave empty to keep the current one)");
        token.KeyDown += (_, e) =>
        {
            if (e.Key == Windows.System.VirtualKey.Enter) Save().Forget();
        };
        save = Ui.Button(existing is null ? L.T("Jira_Connect", "Connect") : L.T("Common_Save", "Save"), () => Save().Forget(), accent: true);
        Children.Add(name);
        Children.Add(site);
        Children.Add(email);
        Children.Add(token);
        var actions = Ui.H(8, save);
        if (cancel is not null) actions.Children.Add(Ui.Button(L.T("Jira_Cancel", "Cancel"), cancel));
        Children.Add(Ui.Columns((actions, Ui.Star), (Ui.Link(L.T("Jira_CreateToken", "Create an API token at id.atlassian.com"), () => LinkBrowser.Open(JiraService.TokenUrl)), Ui.Auto)));
        error.Visibility = Visibility.Collapsed;
        Children.Add(error);
        if (focusToken) Loaded += (_, _) => token.Focus(FocusState.Programmatic);
    }

    private async Task Save()
    {
        if (busy || site.Text.Trim().Length == 0 || (existing is null && token.Password.Trim().Length == 0)) return;
        busy = true;
        error.Visibility = Visibility.Collapsed;
        save.IsEnabled = false;
        var label = save.Content;
        save.Content = Ui.Spinner(14);
        try
        {
            if (existing is null) await store.Add(name.Text, site.Text, email.Text, token.Password);
            else await store.Update(existing.Id, name.Text, site.Text, email.Text, token.Password);
            token.Password = "";
            busy = false;
            done();
            return;
        }
        catch (Exception e)
        {
            error.Text = e.Message;
            error.Visibility = Visibility.Visible;
        }
        busy = false;
        save.Content = label;
        save.IsEnabled = true;
    }
}

public static class JiraRepo
{
    public static string? RoutedName(RepoRef repo) =>
        JiraService.Connections.ConnectionForRepo(repo) is { } id ? JiraService.Connections.Connection(id)?.Name : null;

    public static FrameworkElement? Badge(string full)
    {
        var store = JiraService.Connections;
        if (!store.HasSeveral || RepoRef.Parse(full) is not { } repo || RoutedName(repo) is not { } name) return null;
        var badge = Ui.H(3, Ui.Glyph(JiraService.TicketGlyph, 10, "sky"), Ui.Text(name, 11, "sky"));
        Ui.Tip(badge, L.F("Jira_RepoUses", "Jira: {0}", name));
        return badge;
    }

    public static FrameworkElement? Chip(RepoRef repo)
    {
        var store = JiraService.Connections;
        if (!store.IsConfigured) return null;
        var label = RoutedName(repo) is { } name ? name : L.T("Jira_ByKey", "Jira: by key");
        var content = Ui.H(5, Ui.Glyph(JiraService.TicketGlyph, 11, "sky"), Ui.Text(label, 12, "sky", FontWeights.Medium));
        var button = new DropDownButton
        {
            Content = content,
            Padding = new Thickness(8, 2, 6, 3),
            MinHeight = 0,
            CornerRadius = new CornerRadius(11),
            Background = Palette.Brush("sky", 0.12),
            BorderThickness = new Thickness(0),
            VerticalAlignment = VerticalAlignment.Center
        };
        Ui.Tip(button, L.T("Jira_RepoChipTip", "Which Jira this repository uses"));
        Ui.Named(button, L.F("Jira_RepoUses", "Jira: {0}", label));
        button.Flyout = Menu(repo);
        return button;
    }

    private static MenuFlyout Menu(RepoRef repo)
    {
        var store = JiraService.Connections;
        var list = store.Connections;
        var (repoRule, orgRule) = store.Override(repo);
        var menu = new MenuFlyout();
        menu.Items.Add(new MenuFlyoutItem { Text = L.F("Jira_ForRepo", "Jira for {0}", repo.Full), IsEnabled = false });
        var ownerName = orgRule is not null ? list.FirstOrDefault(c => c.Id == orgRule)?.Name : null;
        var automatic = ownerName is not null ? L.F("Jira_SameAsOwner", "Same as owner ({0})", ownerName) : L.T("Jira_Automatic", "Automatic");
        menu.Items.Add(Ui.CheckItem(automatic, repoRule is null, () => store.SetRepoOverride(null, repo)));
        foreach (var c in list)
        {
            var id = c.Id;
            menu.Items.Add(Ui.CheckItem(c.Name, repoRule == id, () => store.SetRepoOverride(id, repo)));
        }
        if (list.Count > 1)
        {
            menu.Items.Add(Ui.Separator());
            menu.Items.Add(new MenuFlyoutItem { Text = L.F("Jira_AllOfOwner", "All of {0}", repo.Owner), IsEnabled = false });
            menu.Items.Add(Ui.CheckItem(L.T("Jira_ByProjectKey", "By project key"), orgRule is null, () => store.SetOrgOverride(null, repo.Owner)));
            foreach (var c in list)
            {
                var id = c.Id;
                menu.Items.Add(Ui.CheckItem(c.Name, orgRule == id, () => store.SetOrgOverride(id, repo.Owner)));
            }
        }
        return menu;
    }
}

public static class JiraUi
{
    public static SolidColorBrush LineBrush() => Palette.Brush("line");

    public static Border Panel(UIElement child, double radius = 12, double padding = 16) => new()
    {
        Background = Palette.Brush("raised"),
        BorderBrush = LineBrush(),
        BorderThickness = new Thickness(1),
        CornerRadius = new CornerRadius(radius),
        Padding = new Thickness(padding),
        HorizontalAlignment = HorizontalAlignment.Stretch,
        Child = child
    };

    public static Border StatusPill(string status, string category, bool chevron = false, bool busy = false)
    {
        var color = JiraService.StatusColor(category);
        var dot = busy
            ? (UIElement)Ui.Spinner(10)
            : new Border { Width = 6, Height = 6, CornerRadius = new CornerRadius(3), Background = Palette.Brush(color), VerticalAlignment = VerticalAlignment.Center };
        var ink = category switch
        {
            "done" => "doneInk",
            "indeterminate" => "progressInk",
            _ => "todoInk"
        };
        var label = Ui.Text(status.ToUpperInvariant(), 11.5, ink, FontWeights.Bold);
        label.MaxWidth = 200;
        var row = Ui.H(5, dot, label, chevron ? Ui.Glyph("", 8, ink) : null);
        return new Border
        {
            Background = Palette.Brush(color, 0.14),
            CornerRadius = new CornerRadius(11),
            Padding = new Thickness(10, 3, 10, 4),
            Child = row,
            VerticalAlignment = VerticalAlignment.Center
        };
    }

    public static Button Plain(UIElement content, Action onClick, string? tooltip = null)
    {
        var b = new Button
        {
            Content = content,
            Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            BorderThickness = new Thickness(0),
            Padding = new Thickness(0),
            HorizontalContentAlignment = HorizontalAlignment.Left
        };
        b.Click += (_, _) => onClick();
        Ui.Tip(b, tooltip);
        if (tooltip is not null) Ui.Named(b, Ui.SpokenName(tooltip));
        return b;
    }

    public static Button Small(string text, string glyph, Action onClick, bool accent = false, string? tooltip = null)
    {
        var b = Ui.Button(text, onClick, accent, glyph, tooltip);
        b.Padding = new Thickness(10, 4, 10, 5);
        return b;
    }

    public static T Quiet<T>(T button, double rest = 0) where T : Button
    {
        var clear = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        button.Background = rest > 0 ? Palette.Brush("text", rest) : clear;
        button.BorderThickness = new Thickness(0);
        button.Resources["ButtonBackgroundPointerOver"] = Palette.Brush("text", 0.06);
        button.Resources["ButtonBackgroundPressed"] = Palette.Brush("text", 0.09);
        button.Resources["ButtonBorderBrushPointerOver"] = clear;
        button.Resources["ButtonBorderBrushPressed"] = clear;
        return button;
    }

    public static Button CopyButton(string text, string value, string glyph, string? tooltip = null)
    {
        var version = 0;
        Button? button = null;
        async Task Flash()
        {
            if (button is null) return;
            var mine = ++version;
            var copied = L.T("Jira_Copied", "Copied");
            WindowInterop.Copy(value);
            button.Content = Ui.H(6, Ui.Glyph("\uE73E", 12, "green"), new TextBlock { Text = copied });
            Ui.Named(button, copied);
            Announce(button, copied);
            await Task.Delay(1200);
            if (mine != version) return;
            button.Content = Ui.H(6, Ui.Glyph(glyph, 12, "text"), new TextBlock { Text = text });
            Ui.Named(button, text);
        }
        button = Small(text, glyph, () => Flash().Forget(), tooltip: tooltip);
        return button;
    }

    public static void Announce(FrameworkElement source, string text)
    {
        var peer = FrameworkElementAutomationPeer.FromElement(source) ?? FrameworkElementAutomationPeer.CreatePeerForElement(source);
        peer?.RaiseNotificationEvent(AutomationNotificationKind.Other, AutomationNotificationProcessing.ImportantMostRecent, text, "jira-work-item");
    }

    public static void ShowError(TextBlock target, string? message, bool announce = true)
    {
        target.Text = message ?? "";
        target.Visibility = string.IsNullOrEmpty(message) ? Visibility.Collapsed : Visibility.Visible;
        if (announce && !string.IsNullOrEmpty(message)) Announce(target, message);
    }

    public static FrameworkElement Identity(JiraIssue issue)
    {
        var (glyph, color) = JiraService.TypeIcon(issue);
        var words = new WrapPanel(10, Ui.Text(issue.Key, 13, "text", FontWeights.SemiBold, mono: true), issue.Type is { } type ? Ui.Caption(type) : null) { VerticalSpacing = 4, VerticalAlignment = VerticalAlignment.Center };
        if (JiraService.Connections.HasSeveral && JiraService.Connections.Connection(issue.ConnectionId) is { } owner)
        {
            var site = Ui.Chip(owner.Name, "sky", JiraService.TicketGlyph);
            Ui.Tip(site, owner.Host);
            words.Children.Add(site);
        }
        if (string.IsNullOrEmpty(issue.Type) && !issue.IsSubtask) return words;
        var row = Ui.Columns((Ui.IconTile(glyph, color, 24), Ui.Auto), (words, Ui.Star));
        row.ColumnSpacing = 10;
        return row;
    }

    public static WrapPanel Meta(JiraIssue issue, bool complete = true)
    {
        var meta = new WrapPanel(8) { VerticalSpacing = 6 };
        if (issue.Assignee is { } a)
            meta.Children.Add(MetaChip(L.T("Jira_Assignee", "Assignee"), string.IsNullOrEmpty(issue.AssigneeAvatar) ? Ui.Glyph("\uE77B", 11, "muted") : Ui.Avatar(issue.AssigneeAvatar, 16), MetaText(a)));
        else if (complete)
            meta.Children.Add(MetaChip(L.T("Jira_Assignee", "Assignee"), Ui.Glyph("\uE77B", 11, "muted"), MetaText(L.T("Jira_Unassigned", "Unassigned"))));
        if (issue.Priority is { } p)
            meta.Children.Add(MetaChip(L.T("Jira_Priority", "Priority"), Ui.Glyph("\uE7C1", 11, JiraService.PriorityColor(p)), MetaText(p)));
        if (issue.Reporter is { } r && r != issue.Assignee)
            meta.Children.Add(MetaChip(L.T("Jira_Reporter", "Reporter"), Ui.Glyph("\uE789", 11, "muted"), MetaText(r)));
        if (issue.Updated is { } u)
            meta.Children.Add(MetaChip(L.T("Jira_UpdatedTip", "Updated"), Ui.Glyph("\uE823", 11, "muted"), MetaText(Fmt.Rel(u))));
        return meta;
    }

    private static Border MetaChip(string tooltip, params UIElement?[] children)
    {
        var chip = new Border
        {
            Background = Palette.Brush("text", 0.05),
            CornerRadius = new CornerRadius(11),
            Padding = new Thickness(8, 3, 9, 4),
            Child = Ui.H(5, children),
            VerticalAlignment = VerticalAlignment.Center
        };
        Ui.Tip(chip, tooltip);
        return chip;
    }

    private static TextBlock MetaText(string text)
    {
        var t = Ui.Text(text, 12, "muted");
        t.MaxWidth = 220;
        return t;
    }
}

public sealed class JiraTab : Grid
{
    private static WeakReference<JiraTab>? last;

    public static JiraTab? Last => last is not null && last.TryGetTarget(out var t) ? t : null;

    private readonly PRDetailViewModel model;
    private readonly JiraConnections account = JiraService.Connections;
    private readonly StackPanel content = Ui.V(16);
    private readonly Dictionary<string, JiraIssue> issues = new();
    private readonly Dictionary<string, string> errors = new();
    private readonly HashSet<string> pending = new();
    private readonly JiraChanges changes = new();
    private readonly HashSet<string> open = new();
    private readonly Dictionary<string, (JiraIssue Issue, bool Manual, bool Primary, JiraIssueCard Card)> cards = new();
    private readonly TextBox manual = new() { PlaceholderText = L.T("Jira_KeyPlaceholder", "Work item key, like ABC-123"), MaxWidth = 220, MinWidth = 180 };
    private readonly Button linkButton;
    private readonly HashSet<string> expanded = new();
    private JiraIssue? latest;
    private string sites = "";
    private string loadedFor = "";
    private int generation;
    private bool linking;
    private bool subscribed;

    public JiraTab(PRDetailViewModel model)
    {
        this.model = model;
        content.MaxWidth = 860;
        content.Padding = new Thickness(20);
        content.HorizontalAlignment = HorizontalAlignment.Stretch;
        var page = new Grid();
        page.Children.Add(content);
        Children.Add(new ScrollViewer
        {
            Content = page,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollMode = ScrollMode.Disabled
        });
        linkButton = Ui.Button(L.T("Jira_Link", "Link"), Link, accent: true);
        linkButton.IsEnabled = false;
        manual.TextChanged += (_, _) => linkButton.IsEnabled = JiraKeys.Normalize(manual.Text) is not null;
        manual.KeyDown += (_, e) =>
        {
            if (e.Key == Windows.System.VirtualKey.Enter) Link();
            else if (e.Key == Windows.System.VirtualKey.Escape) SetLinking(false);
        };
        Loaded += (_, _) =>
        {
            last = new WeakReference<JiraTab>(this);
            if (subscribed) return;
            subscribed = true;
            account.Changed += OnAccount;
            model.PropertyChanged += OnModel;
            JiraMove.Moved += Updated;
            Render();
        };
        Unloaded += (_, _) =>
        {
            subscribed = false;
            account.Changed -= OnAccount;
            model.PropertyChanged -= OnModel;
            JiraMove.Moved -= Updated;
        };
        Render();
    }

    private void OnAccount() => DispatcherQueue.TryEnqueue(Render);

    private void OnModel(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(PRDetailViewModel.Pr)) Render();
    }

    private void Render()
    {
        if (model.Pr is not { } pr) return;
        var known = account.Signature(Array.Empty<string>(), model.Ref.Repo);
        if (known != sites)
        {
            sites = known;
            Forget();
        }
        var keys = account.Keys(pr);
        var linked = account.LinkedKeys(pr.Url);
        content.Children.Clear();
        if (!account.IsConfigured)
        {
            content.Children.Add(JiraUi.Panel(Ui.V(10, Ui.H(8, Ui.IconTile("", "sky", 22), Ui.Text(L.T("Jira_Title", "Jira"), 14, "text", FontWeights.SemiBold)), new JiraConnectForm())));
            return;
        }
        content.Children.Add(Header(keys.Count));
        if (linking) content.Children.Add(LinkField());
        if (keys.Count == 0) content.Children.Add(EmptyState());
        for (var i = 0; i < keys.Count; i++) content.Children.Add(Entry(keys[i], i == 0, linked.Contains(keys[i])));
        var hiddenCount = account.HiddenKeys(pr.Url).Count;
        if (hiddenCount > 0)
            content.Children.Add(Ui.Link(hiddenCount == 1 ? L.T("Jira_ShowHiddenOne", "Show 1 hidden work item") : L.F("Jira_ShowHiddenMany", "Show {0} hidden work items", hiddenCount), ShowHidden));
        foreach (var stale in cards.Keys.Where(k => !keys.Contains(k)).ToList()) cards.Remove(stale);
        var signature = $"{account.IsConfigured}|{string.Join(",", keys)}";
        if (signature != loadedFor)
        {
            loadedFor = signature;
            Load(keys).Forget();
        }
    }

    private FrameworkElement Header(int count)
    {
        var title = Ui.Text(count == 1 ? L.T("Jira_LinkedOne", "1 linked work item") : L.F("Jira_LinkedMany", "{0} linked work items", count), 14, "text", FontWeights.SemiBold);
        var info = Ui.V(1, title, Ui.Caption(account.Names(issues.Values)));
        Button toggle;
        if (linking)
        {
            toggle = Ui.Button(L.T("Jira_Cancel", "Cancel"), () => SetLinking(false));
            toggle.Padding = new Thickness(10, 4, 10, 5);
            var escape = new Microsoft.UI.Xaml.Input.KeyboardAccelerator { Key = Windows.System.VirtualKey.Escape };
            escape.Invoked += (_, e) =>
            {
                e.Handled = true;
                SetLinking(false);
            };
            toggle.KeyboardAccelerators.Add(escape);
            toggle.KeyboardAcceleratorPlacementMode = Microsoft.UI.Xaml.Input.KeyboardAcceleratorPlacementMode.Hidden;
        }
        else toggle = JiraUi.Small(L.T("Jira_LinkTicket", "Link work item"), "", () => SetLinking(true));
        var refresh = Ui.IconButton("", L.T("Jira_Reload", "Reload from Jira"), Reload, "text");
        var actions = Ui.H(8, pending.Count > 0 ? Ui.Spinner(14) : null, toggle, refresh);
        var row = Ui.Columns((Ui.IconTile("", "sky", 26), Ui.Auto), (info, Ui.Star), (actions, Ui.Auto));
        row.ColumnSpacing = 10;
        return row;
    }

    private FrameworkElement LinkField()
    {
        if (manual.Parent is Panel old) old.Children.Remove(manual);
        if (linkButton.Parent is Panel oldButton) oldButton.Children.Remove(linkButton);
        var row = new WrapPanel(8, Ui.Glyph("", 13, "muted"), manual, linkButton, Ui.Caption(L.T("Jira_LinkSaved", "Saved for this pull request on this PC."), "dim")) { VerticalSpacing = 8 };
        return new Border
        {
            Background = Palette.Brush("text", 0.04),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(12),
            Child = row
        };
    }

    private FrameworkElement EmptyState()
    {
        var hint = Ui.Text(L.T("Jira_NoTicketHint", "PullYard looks for keys like ABC-123 in the title, branch name and description."), 13, "muted", wrap: true);
        hint.TextAlignment = TextAlignment.Center;
        var title = Ui.Text(L.T("Jira_NoTicket", "No Jira work item on this pull request"), 14, "text", FontWeights.SemiBold);
        var icon = Ui.Glyph("", 30, "dim");
        var panel = Ui.V(10, icon, title, hint);
        foreach (var c in panel.Children) ((FrameworkElement)c).HorizontalAlignment = HorizontalAlignment.Center;
        if (!linking)
        {
            var b = JiraUi.Small(L.T("Jira_LinkATicket", "Link a work item"), "", () => SetLinking(true));
            b.HorizontalAlignment = HorizontalAlignment.Center;
            panel.Children.Add(b);
        }
        panel.HorizontalAlignment = HorizontalAlignment.Stretch;
        panel.MaxWidth = 460;
        panel.Margin = new Thickness(0, 36, 0, 36);
        return panel;
    }

    private UIElement Entry(string key, bool primary, bool isManual)
    {
        if (issues.TryGetValue(key, out var issue))
        {
            if (primary || open.Contains(key)) return Card(key, issue, primary, isManual);
            return new JiraIssueRow(issue, isManual ? null : () => Hide(key), () =>
            {
                open.Add(key);
                Render();
            });
        }
        if (errors.TryGetValue(key, out var err))
        {
            var message = Ui.Text(err, 13, "muted", maxLines: 2, select: true);
            var left = Ui.H(8, Ui.Glyph("", 13, "amber"), Ui.Text(key, 13, "text", FontWeights.SemiBold, mono: true));
            var row = Ui.Columns((left, Ui.Auto), (message, Ui.Star), (isManual ? JiraUi.Small(L.T("Jira_Unlink", "Unlink"), "", () => Unlink(key)) : null, Ui.Auto));
            return JiraUi.Panel(row);
        }
        return JiraUi.Panel(Ui.H(10, Ui.Spinner(16), Ui.Text(key, 13, "muted", mono: true)));
    }

    private JiraIssueCard Card(string key, JiraIssue issue, bool primary, bool isManual)
    {
        if (cards.TryGetValue(key, out var hit) && ReferenceEquals(hit.Issue, issue) && hit.Manual == isManual && hit.Primary == primary) return hit.Card;
        Action? collapse = primary ? null : () =>
        {
            open.Remove(key);
            Render();
        };
        var card = new JiraIssueCard(issue, isManual, () => Unlink(key), isManual ? null : () => Hide(key), collapse, Moved, next => Open(next, issue.ConnectionId, key).Forget(), url => OpenLink(url, issue.ConnectionId, key), expanded.Contains(issue.Url), on =>
        {
            if (on) expanded.Add(issue.Url);
            else expanded.Remove(issue.Url);
        });
        cards[key] = (issue, isManual, primary, card);
        return card;
    }

    public void OpenItem(JiraIssue issue) => Open(issue, issue.ConnectionId, null).Forget();

    public void OpenLink(string url) => OpenLink(url, null, null);

    private void OpenLink(string url, string? preferred, string? from)
    {
        if (JiraLinks.Target(url, account.Connections) is { } target) Open(JiraLinks.Placeholder(target), preferred, from).Forget();
        else LinkBrowser.Open(url);
    }

    private async Task Open(JiraIssue issue, string? preferred, string? from)
    {
        var before = CardFor(from);
        await JiraDetailDialog.Show(XamlRoot, issue, preferred, Updated);
        if (before is null) return;
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (IsLoaded && !JiraDetailDialog.IsOpen && CardFor(from) is { } now && !ReferenceEquals(now, before)) now.OpenButton.Focus(FocusState.Programmatic);
        });
    }

    private JiraIssueCard? CardFor(string? key) => key is not null && cards.TryGetValue(key, out var hit) ? hit.Card : null;

    private void Moved(JiraIssue updated)
    {
        Updated(updated);
        JiraDetailDialog.Update(updated);
    }

    private void Updated(JiraIssue updated)
    {
        if (ReferenceEquals(updated, latest)) return;
        latest = updated;
        changes.Add(updated);
        account.Remember(updated);
        var changed = false;
        foreach (var (key, known) in issues.ToList())
        {
            if (known.Url != updated.Url && !Mentions(known, updated.Url)) continue;
            issues[key] = known.Url == updated.Url ? updated : JiraFamily.Replace(known, updated);
            changed = true;
        }
        if (changed) RenderIfLoaded();
    }

    private static bool Mentions(JiraIssue issue, string url) =>
        issue.Parent?.Url == url || issue.Subtasks?.Any(s => s.Url == url) == true || issue.Links?.Any(l => l.Issue.Url == url) == true;

    private void SetLinking(bool on)
    {
        linking = on;
        if (!on) manual.Text = "";
        Render();
        if (on) DispatcherQueue.TryEnqueue(() => manual.Focus(FocusState.Programmatic));
    }

    private void Reload()
    {
        Forget();
        account.ClearCache();
        Render();
    }

    private void Forget()
    {
        issues.Clear();
        errors.Clear();
        cards.Clear();
        pending.Clear();
        generation++;
        loadedFor = "";
    }

    private void Link()
    {
        if (model.Pr is not { } pr) return;
        if (account.Link(pr.Url, manual.Text) is null) return;
        manual.Text = "";
        linking = false;
        Render();
    }

    private void Hide(string key)
    {
        if (model.Pr is not { } pr) return;
        issues.Remove(key);
        errors.Remove(key);
        open.Remove(key);
        cards.Remove(key);
        account.Hide(pr.Url, key);
    }

    private void ShowHidden()
    {
        if (model.Pr is not { } pr) return;
        account.ShowHidden(pr.Url);
    }

    private void Unlink(string key)
    {
        if (model.Pr is not { } pr) return;
        issues.Remove(key);
        errors.Remove(key);
        open.Remove(key);
        cards.Remove(key);
        account.Unlink(pr.Url, key);
    }

    private async Task Load(List<string> keys)
    {
        foreach (var key in keys)
            if (!issues.ContainsKey(key) && account.CachedIssue(key, model.Ref.Repo) is { } hit) issues[key] = hit;
        var mine = generation;
        var todo = keys.Where(k => !issues.ContainsKey(k) && !errors.ContainsKey(k) && pending.Add(k)).ToList();
        RenderIfLoaded();
        if (todo.Count == 0) return;
        var tasks = todo.Select(async key =>
        {
            var started = changes.Version;
            JiraIssue? issue = null;
            var failure = "";
            try
            {
                var fetched = await account.FetchIssue(key, model.Ref.Repo);
                issue = changes.Fresh(fetched, started);
                if (!ReferenceEquals(issue, fetched)) account.Remember(issue);
            }
            catch (Exception e)
            {
                failure = e.Message;
            }
            if (mine != generation) return;
            pending.Remove(key);
            if (issue is null) errors[key] = failure;
            else
            {
                issues[key] = issue;
                errors.Remove(key);
            }
            RenderIfLoaded();
        });
        await Task.WhenAll(tasks);
    }

    private void RenderIfLoaded()
    {
        if (IsLoaded) Render();
    }
}

public sealed class JiraIssueRow : Button
{
    public JiraIssueRow(JiraIssue issue, Action? onHide, Action onOpen)
    {
        var (glyph, color) = JiraService.TypeIcon(issue);
        var summary = Ui.Text(issue.Summary, 13, "muted");
        var row = Ui.Columns(
            (Ui.Glyph(glyph, 13, color), Ui.Auto),
            (Ui.Text(issue.Key, 13, "text", FontWeights.SemiBold, mono: true), Ui.Auto),
            (summary, Ui.Star),
            (JiraUi.StatusPill(issue.Status, issue.StatusCategory), Ui.Auto),
            (Ui.Glyph("", 10, "dim"), Ui.Auto));
        row.ColumnSpacing = 10;
        var rest = Palette.Brush("text", 0.03);
        var hover = Palette.Brush("text", 0.06);
        Content = row;
        HorizontalAlignment = HorizontalAlignment.Stretch;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        Padding = new Thickness(14, 10, 14, 10);
        CornerRadius = new CornerRadius(10);
        Background = rest;
        BorderBrush = JiraUi.LineBrush();
        BorderThickness = new Thickness(1);
        Resources["ButtonBackgroundPointerOver"] = hover;
        Resources["ButtonBackgroundPressed"] = Palette.Brush("text", 0.09);
        Resources["ButtonBorderBrushPointerOver"] = JiraUi.LineBrush();
        Resources["ButtonBorderBrushPressed"] = JiraUi.LineBrush();
        Ui.Tip(this, L.T("Jira_ShowDetails", "Show details"));
        Click += (_, _) => onOpen();
        ContextFlyout = Ui.Menu(
            Ui.MenuItem(L.T("Jira_Open", "Open in Jira"), () => LinkBrowser.Open(issue.Url), ""),
            onHide is not null ? Ui.MenuItem(L.T("Jira_HideOnPr", "Hide on this pull request"), onHide, "") : null);
    }
}

public sealed class JiraIssueCard : Grid
{
    public Button OpenButton { get; }

    public JiraIssueCard(JiraIssue issue, bool manual, Action onUnlink, Action? onHide, Action? onCollapse, Action<JiraIssue> onChange, Action<JiraIssue> onOpen, Action<string> onLink, bool expanded, Action<bool> onExpand)
    {
        Background = Palette.Brush("raised");
        BorderBrush = JiraUi.LineBrush();
        BorderThickness = new Thickness(1);
        CornerRadius = new CornerRadius(14);
        Padding = new Thickness(18);
        HorizontalAlignment = HorizontalAlignment.Stretch;

        var stack = Ui.V(14);
        if (JiraLinks.ParentOf(issue) is { } parent) stack.Children.Add(new JiraParentPill(parent, () => onOpen(parent)));

        var error = Ui.Text("", 12, "red", wrap: true, select: true);
        error.Visibility = Visibility.Collapsed;
        JiraStatusButton? status = null;
        async Task Move(JiraTransition transition)
        {
            if (status is null || status.Moving) return;
            status.Moving = true;
            JiraUi.ShowError(error, null);
            var (updated, failure) = await JiraMove.Run(issue, transition);
            status.Moving = false;
            if (updated is not null) onChange(updated);
            else if (IsLoaded) JiraUi.ShowError(error, failure);
            else JiraMove.Toast(issue, failure);
        }
        status = new JiraStatusButton(issue, t => Move(t).Forget());
        OpenButton = Ui.IconButton("\uE740", L.T("Jira_OpenItem", "Open work item"), () => onOpen(issue), "text");
        var right = Ui.H(4, status, OpenButton, onCollapse is not null ? Ui.IconButton("\uE70E", L.T("Jira_Collapse", "Collapse"), onCollapse) : null);
        stack.Children.Add(Ui.Columns((JiraUi.Identity(issue), Ui.Star), (right, Ui.Auto)));

        var summary = Ui.Text(issue.Summary, 17, "text", FontWeights.SemiBold, wrap: true);
        summary.TextWrapping = TextWrapping.Wrap;
        var title = JiraUi.Quiet(JiraUi.Plain(summary, () => onOpen(issue)));
        title.Padding = new Thickness(6, 2, 6, 3);
        title.Margin = new Thickness(-6, -2, -6, -3);
        title.IsTabStop = false;
        Ui.Tip(title, L.T("Jira_OpenItem", "Open work item"));
        Ui.Named(title, issue.Summary, L.T("Jira_OpenItem", "Open work item"));
        stack.Children.Add(title);
        stack.Children.Add(JiraUi.Meta(issue));

        if (issue.Description.Length > 0) stack.Children.Add(new JiraDescription(issue.Description, onLink, expanded, onExpand));
        if (JiraRelated.Links(issue, onOpen) is { } links) stack.Children.Add(links);

        stack.Children.Add(error);
        stack.Children.Add(Ui.Line());

        var actions = new WrapPanel(8, JiraUi.Small(L.T("Jira_Open", "Open in Jira"), "\uE8A7", () => LinkBrowser.Open(issue.Url)), JiraUi.CopyButton(L.T("Jira_CopyLink", "Copy link"), issue.Url, "\uE71B")) { VerticalSpacing = 8 };
        UIElement? unlink = null;
        if (manual)
        {
            var b = JiraUi.Plain(Ui.H(6, Ui.Glyph("\uE738", 12, "red"), Ui.Text(L.T("Jira_Unlink", "Unlink"), 13, "red")), onUnlink);
            b.Padding = new Thickness(8, 4, 8, 5);
            Ui.Named(b, L.T("Jira_Unlink", "Unlink"));
            unlink = b;
        }
        else if (onHide is not null)
        {
            var b = JiraUi.Plain(Ui.H(6, Ui.Glyph("\uED1A", 12, "muted"), Ui.Text(L.T("Jira_Hide", "Hide"), 13, "muted")), onHide, L.T("Jira_HideTip", "Hide this work item on this pull request"));
            b.Padding = new Thickness(8, 4, 8, 5);
            unlink = b;
        }
        stack.Children.Add(Ui.Columns((actions, Ui.Star), (unlink, Ui.Auto)));
        Children.Add(stack);
    }
}

public static class JiraMove
{
    private static readonly HashSet<string> running = new();

    public static event Action<string>? Changed;

    public static event Action<JiraIssue>? Moved;

    public static bool IsRunning(JiraIssue issue) => running.Contains(issue.Url);

    public static JiraClient? Client(JiraIssue issue) =>
        JiraService.Connections.ClientFor(issue);

    public static async Task<(JiraIssue? Updated, string? Error)> Run(JiraIssue issue, JiraTransition transition)
    {
        if (Client(issue) is not { } client) return (null, Unavailable(issue));
        if (!running.Add(issue.Url)) return (null, null);
        Changed?.Invoke(issue.Url);
        JiraIssue? updated = null;
        try
        {
            await client.Transition(issue.Key, transition.Id);
            updated = issue with { Status = transition.To, StatusCategory = transition.ToCategory };
            var fresh = (await client.Issue(issue.Key)).WithConnection(issue.ConnectionId);
            if (fresh.Url == issue.Url) updated = fresh;
        }
        catch (Exception e)
        {
            if (updated is null) return (null, JiraConnections.Explain(e, client.Base.Host));
        }
        finally
        {
            running.Remove(issue.Url);
            Changed?.Invoke(issue.Url);
        }
        if (updated is not null) Moved?.Invoke(updated);
        return (updated, null);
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

public sealed class JiraStatusButton : Button
{
    private readonly JiraIssue issue;
    private readonly Action<JiraTransition> onMove;
    private readonly StackPanel panel = Ui.V(2);
    private List<JiraTransition>? transitions;
    private string? problem;
    private bool loading;
    private bool moving;

    public JiraIssue Issue => issue;

    public bool Moving
    {
        get => moving;
        set
        {
            if (moving == value) return;
            moving = value;
            Sync();
        }
    }

    private bool Busy => moving || JiraMove.IsRunning(issue);

    public JiraStatusButton(JiraIssue issue, Action<JiraTransition> onMove, bool moving = false)
    {
        this.issue = issue;
        this.onMove = onMove;
        this.moving = moving;
        var flyout = new Flyout { Content = panel, Placement = FlyoutPlacementMode.BottomEdgeAlignedRight };
        flyout.Opening += (_, _) =>
        {
            RenderTransitions();
            LoadTransitions().Forget();
        };
        Flyout = flyout;
        Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        BorderThickness = new Thickness(0);
        Padding = new Thickness(0);
        VerticalAlignment = VerticalAlignment.Center;
        Ui.Tip(this, L.T("Jira_ChangeStatus", "Change status"));
        Ui.Named(this, issue.Status, L.T("Jira_ChangeStatus", "Change status"));
        Loaded += (_, _) =>
        {
            JiraMove.Changed -= OnMove;
            JiraMove.Changed += OnMove;
            RenderStatus();
        };
        Unloaded += (_, _) => JiraMove.Changed -= OnMove;
        RenderStatus();
    }

    private void OnMove(string url)
    {
        if (url == issue.Url) Sync();
    }

    private void Sync()
    {
        if (!Busy)
        {
            transitions = null;
            problem = null;
        }
        RenderStatus();
        if (Flyout is not { IsOpen: true }) return;
        RenderTransitions();
        LoadTransitions().Forget();
    }

    private void RenderStatus()
    {
        Content = JiraUi.StatusPill(issue.Status, issue.StatusCategory, chevron: true, busy: Busy);
        IsHitTestVisible = !Busy;
    }

    private void RenderTransitions()
    {
        panel.Children.Clear();
        if (!Busy && !loading && problem is not null)
        {
            var text = Ui.Text(problem, 13, "red", wrap: true);
            text.MaxWidth = 260;
            panel.Children.Add(text);
            return;
        }
        if (Busy || transitions is not { Count: > 0 })
        {
            panel.Children.Add(Ui.Text(Busy || loading || transitions is null ? L.T("Jira_Loading", "Loading…") : L.T("Jira_NoTransitions", "No transitions available"), 13, "muted"));
            return;
        }
        var header = Ui.Text(L.T("Jira_MoveTo", "Move to"), 12, "dim", FontWeights.SemiBold);
        header.Margin = new Thickness(10, 0, 0, 4);
        panel.Children.Add(header);
        foreach (var t in transitions)
        {
            var item = new Button
            {
                Content = Ui.H(8, new Border { Width = 7, Height = 7, CornerRadius = new CornerRadius(4), Background = Palette.Brush(JiraService.StatusColor(t.ToCategory)), VerticalAlignment = VerticalAlignment.Center }, Ui.Text(t.Title, 13)),
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Left,
                Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
                BorderThickness = new Thickness(0),
                MinWidth = 180
            };
            Ui.Named(item, t.Title);
            var target = t;
            item.Click += (_, _) =>
            {
                Flyout?.Hide();
                if (!Busy) onMove(target);
            };
            panel.Children.Add(item);
        }
    }

    private async Task LoadTransitions()
    {
        if (Busy || loading || transitions is { Count: > 0 }) return;
        if (JiraMove.Client(issue) is not { } client)
        {
            problem = JiraMove.Unavailable(issue);
            RenderTransitions();
            return;
        }
        problem = null;
        loading = true;
        RenderTransitions();
        try
        {
            transitions = await client.Transitions(issue.Key);
        }
        catch (Exception e)
        {
            transitions = null;
            problem = JiraConnections.Explain(e, client.Base.Host);
        }
        loading = false;
        RenderTransitions();
    }
}

public sealed class JiraMergeFollowUp : Grid
{
    private readonly PullRequestDetail pr;
    private readonly RepoRef repo;
    private readonly JiraConnections account = JiraService.Connections;
    private readonly StackPanel body = Ui.V(6);
    private readonly JiraChanges changes = new();
    private Dictionary<string, JiraIssue> issues = new();
    private Dictionary<string, JiraTransition> moves = new();
    private string? working;
    private bool stale;
    private string? error;
    private bool dismissed;
    private bool subscribed;
    private int generation;
    private string signature = "";

    public JiraMergeFollowUp(PullRequestDetail pr, RepoRef repo)
    {
        this.pr = pr;
        this.repo = repo;
        Children.Add(new Border
        {
            Background = Palette.Brush("sky", 0.07),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(10, 6, 10, 6),
            Child = body
        });
        Visibility = Visibility.Collapsed;
        Loaded += (_, _) =>
        {
            if (!subscribed)
            {
                subscribed = true;
                account.Changed += OnAccount;
                JiraMove.Moved += OnMoved;
            }
            Reload();
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded || !subscribed) return;
            subscribed = false;
            account.Changed -= OnAccount;
            JiraMove.Moved -= OnMoved;
        };
    }

    private void OnMoved(JiraIssue updated)
    {
        if (updated.Url == working) return;
        changes.Add(updated);
        account.Remember(updated);
        var known = issues.Where(i => i.Value.Url == updated.Url).Select(i => i.Key).ToList();
        if (known.Count == 0 && !account.Keys(pr).Contains(updated.Key)) return;
        foreach (var key in known) issues[key] = updated;
        moves.Remove(updated.Url);
        if (working is not null) stale = true;
        Render();
        Reload(refresh: true);
    }

    private void OnAccount() => DispatcherQueue.TryEnqueue(() =>
    {
        if (subscribed) Reload();
    });

    private bool Reload(bool refresh = false)
    {
        if (!pr.Merged || dismissed || working is not null) return false;
        dismissed = JiraFollowUp.IsDismissed(Settings.Shared, pr.Url);
        var keys = dismissed || !account.IsConfigured ? new List<string>() : account.Keys(pr).Take(5).ToList();
        var next = keys.Count == 0 ? "" : account.Signature(keys, repo);
        var changed = next != signature;
        if (!changed && !refresh) return false;
        signature = next;
        generation++;
        if (changed)
        {
            issues = new();
            moves = new();
            error = null;
            Render();
        }
        if (keys.Count > 0) Load(keys, generation).Forget();
        return changed;
    }

    private async Task Load(List<string> keys, int mine)
    {
        var started = changes.Version;
        var found = new Dictionary<string, JiraIssue>();
        foreach (var key in keys)
        {
            try
            {
                found[key] = await account.FetchIssue(key, repo);
            }
            catch (Exception)
            {
                if (issues.TryGetValue(key, out var known)) found[key] = known;
            }
            if (mine != generation) return;
            if (found.TryGetValue(key, out var issue)) found[key] = changes.Fresh(issue, started);
        }
        var targets = new Dictionary<string, JiraTransition>();
        foreach (var issue in JiraFollowUp.Open(found.Values.DistinctBy(i => i.Url)))
        {
            if (JiraMove.Client(issue) is not { } client) continue;
            try
            {
                if (JiraFollowUp.DoneTransition(await client.Transitions(issue.Key)) is { } t) targets[issue.Url] = t;
            }
            catch (Exception)
            {
                if (moves.TryGetValue(issue.Url, out var known)) targets[issue.Url] = known;
            }
            if (mine != generation) return;
        }
        issues = found.ToDictionary(i => i.Key, i => changes.Fresh(i.Value, started));
        moves = targets.Where(t => changes.Since(t.Key, started) is null).ToDictionary(t => t.Key, t => t.Value);
        Render();
    }

    private void Render()
    {
        var pending = JiraFollowUp.Open(issues.Values.DistinctBy(i => i.Url));
        body.Children.Clear();
        if (!pr.Merged || dismissed || pending.Count == 0)
        {
            Visibility = Visibility.Collapsed;
            return;
        }
        Visibility = Visibility.Visible;
        var notNow = Ui.Link(L.T("Jira_FollowUpNotNow", "Not now"), Dismiss);
        notNow.VerticalAlignment = VerticalAlignment.Center;
        var single = pending.Count == 1;
        foreach (var issue in pending)
        {
            var buttons = Ui.H(8);
            if (moves.TryGetValue(issue.Url, out var t))
            {
                var move = Ui.Button(working == issue.Url ? L.T("Jira_FollowUpMoving", "Moving…") : L.F("Jira_FollowUpMove", "Move to {0}", t.To), () => Move(issue, t).Forget(), accent: true);
                move.Padding = new Thickness(10, 4, 10, 5);
                move.IsEnabled = working is null;
                buttons.Children.Add(move);
            }
            buttons.Children.Add(JiraUi.Small(L.T("Jira_Open", "Open in Jira"), "", () => LinkBrowser.Open(issue.Url)));
            if (single) buttons.Children.Add(notNow);
            var status = Ui.Text(L.F("Jira_FollowUpStill", "is still {0}", issue.Status), 13, "muted", maxLines: 1);
            var row = Ui.Columns((Ui.Glyph("", 13, "sky"), Ui.Auto), (Ui.Text(issue.Key, 13, "text", FontWeights.SemiBold, mono: true), Ui.Auto), (status, Ui.Star), (buttons, Ui.Auto));
            row.ColumnSpacing = 8;
            body.Children.Add(row);
        }
        var errorText = error is null ? null : Ui.Text(error, 12, "red", wrap: true, select: true);
        if (!single) body.Children.Add(Ui.Columns((errorText, Ui.Star), (notNow, Ui.Auto)));
        else if (errorText is not null) body.Children.Add(errorText);
    }

    private void Dismiss()
    {
        JiraFollowUp.Dismiss(Settings.Shared, pr.Url);
        dismissed = true;
        generation++;
        Render();
    }

    private async Task Move(JiraIssue issue, JiraTransition t)
    {
        if (working is not null) return;
        working = issue.Url;
        error = null;
        Render();
        var (updated, failure) = await JiraMove.Run(issue, t);
        if (updated is not null)
        {
            changes.Add(updated);
            account.Remember(updated);
            foreach (var key in issues.Where(i => i.Value.Url == updated.Url).Select(i => i.Key).ToList()) issues[key] = updated;
            moves.Remove(updated.Url);
            if (!updated.IsDone) stale = true;
            ShellView.Toast(L.F("Jira_FollowUpMoved", "{0} moved to {1}", issue.Key, t.To));
        }
        error = failure;
        working = null;
        var refresh = stale;
        stale = false;
        if (Reload(refresh)) JiraMove.Toast(issue, failure);
        else Render();
    }
}

using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using PullYard.Controls;
using PullYard.Core.Jira;
using PullYard.Services;
using PullYard.ViewModels;
using Windows.System;

namespace PullYard.Views;

public sealed class JiraParentPill : Button
{
    public JiraParentPill(JiraIssue parent, Action onOpen)
    {
        var (glyph, color) = JiraService.TypeIcon(parent);
        var key = Ui.Text(parent.Key, 12, "muted", FontWeights.SemiBold, mono: true);
        key.Margin = new Thickness(0, 1, 0, -1);
        var row = Ui.Columns(
            (Ui.Glyph("\uE74A", 10, "muted"), Ui.Auto),
            (Ui.Glyph(glyph, 12, color), Ui.Auto),
            (key, Ui.Auto),
            (parent.Summary.Length > 0 ? Ui.Text(parent.Summary, 12, "muted") : null, Ui.Star));
        row.ColumnSpacing = 6;
        Content = row;
        JiraUi.Quiet(this, 0.04);
        CornerRadius = new CornerRadius(11);
        Padding = new Thickness(10, 3, 10, 4);
        HorizontalAlignment = HorizontalAlignment.Left;
        Ui.Tip(this, parent.Type is { Length: > 0 } type
            ? L.F("Jira_OpenParentType", "Open the parent {0}", type.ToLower(System.Globalization.CultureInfo.CurrentCulture))
            : L.T("Jira_OpenParent", "Open the parent work item"));
        Ui.Named(this, L.F("Jira_ParentName", "Parent {0}, {1}", parent.Key, parent.Summary).Trim(' ', ','));
        Click += (_, _) => onOpen();
    }
}

public sealed class JiraDescription : Grid
{
    private const int CollapsedLines = 6;
    private readonly TextBlock text;
    private readonly HyperlinkButton more;
    private readonly Action<bool> onExpand;
    private bool expanded;

    public HyperlinkButton? Edit { get; }

    public JiraDescription(string description, Action<string> onLink, bool expanded, Action<bool> onExpand, Action? onEdit = null, bool canEdit = true)
    {
        this.expanded = expanded;
        this.onExpand = onExpand;
        var parts = JiraText.Parts(description);
        text = Ui.Text("", 13, "text", select: true);
        text.TextWrapping = TextWrapping.Wrap;
        text.MaxLines = expanded ? 0 : CollapsedLines;
        text.Inlines.Clear();
        foreach (var part in parts)
        {
            if (part.Url is not { } url)
            {
                text.Inlines.Add(new Run { Text = part.Text });
                continue;
            }
            var link = new Hyperlink { Foreground = Palette.Brush("link") };
            link.Inlines.Add(new Run { Text = part.Text });
            link.Click += (_, _) => onLink(url);
            Ui.Tip(link, url);
            Ui.Named(link, part.Text, url);
            text.Inlines.Add(link);
        }
        more = Ui.Link("", Toggle);
        text.IsTextTrimmedChanged += (_, _) => Sync();
        text.SizeChanged += (_, _) => Sync();
        Sync();
        var heading = Ui.Text(L.T("Jira_Description", "Description"), 12, "dim", FontWeights.SemiBold);
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
        Background = Palette.Brush("sunken");
        CornerRadius = new CornerRadius(10);
        Padding = new Thickness(12);
        if (onEdit is null)
        {
            Children.Add(Ui.V(6, heading, text, more));
            return;
        }
        Edit = Ui.Link(L.T("Jira_EditText", "Edit"), onEdit);
        Edit.IsEnabled = canEdit;
        Ui.Named(Edit, L.T("Jira_EditDescription", "Edit description"));
        Children.Add(Ui.V(6, Ui.Columns((heading, Ui.Star), (Edit, Ui.Auto)), text, more));
    }

    private void Toggle()
    {
        expanded = !expanded;
        text.MaxLines = expanded ? 0 : CollapsedLines;
        text.UpdateLayout();
        Sync();
        onExpand(expanded);
    }

    private void Sync()
    {
        more.Content = expanded ? L.T("Jira_ShowLess", "Show less") : L.T("Jira_ShowMore", "Show more");
        more.Visibility = expanded || text.IsTextTrimmed ? Visibility.Visible : Visibility.Collapsed;
    }
}

public sealed class JiraRelatedRow : Button
{
    private const double CompactBelow = 440;
    private readonly Grid row;
    private readonly TextBlock summary;
    private bool compact;

    public string Url { get; }

    public JiraRelatedRow(JiraIssue issue, Action onOpen)
    {
        Url = issue.Url;
        var (glyph, color) = JiraService.TypeIcon(issue);
        var key = Ui.Text(issue.Key, 13, issue.IsDone ? "dim" : "text", FontWeights.SemiBold, mono: true);
        key.Margin = new Thickness(0, 1, 0, -1);
        if (issue.IsDone) key.TextDecorations = Windows.UI.Text.TextDecorations.Strikethrough;
        summary = Ui.Text(issue.Summary, 13, issue.IsDone ? "muted" : "text");
        FrameworkElement? avatar = null;
        if (issue.Assignee is { } assignee)
        {
            avatar = Ui.Avatar(issue.AssigneeAvatar, 18);
            Ui.Tip(avatar, assignee);
        }
        var status = issue.Status.Length > 0 ? JiraUi.StatusPill(issue.Status, issue.StatusCategory) : null;
        row = Ui.Columns(
            (Ui.Glyph(glyph, 13, color), Ui.Auto),
            (key, Ui.Auto),
            (summary, Ui.Star),
            (Ui.H(8, avatar, status), Ui.Auto),
            (Ui.Glyph("\uE76C", 10, "dim"), Ui.Auto));
        row.ColumnSpacing = 10;
        row.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        row.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        Content = row;
        JiraUi.Quiet(this);
        HorizontalAlignment = HorizontalAlignment.Stretch;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        CornerRadius = new CornerRadius(8);
        Padding = new Thickness(8, 7, 8, 7);
        Ui.Tip(this, L.F("Jira_OpenKey", "Open {0}", issue.Key));
        Ui.Named(this, string.Join(", ", new[] { issue.Key, issue.Summary, issue.Status }.Where(s => s.Length > 0)));
        ContextFlyout = Ui.Menu(
            Ui.MenuItem(L.T("Jira_Open", "Open in Jira"), () => LinkBrowser.Open(issue.Url), "\uE8A7"),
            Ui.MenuItem(L.T("Jira_CopyKeyMenu", "Copy Key"), () => WindowInterop.Copy(issue.Key), "\uE8C8"));
        Click += (_, _) => onOpen();
        SizeChanged += (_, e) => Fit(e.NewSize.Width);
    }

    private void Fit(double width)
    {
        var next = width < CompactBelow * TextZoom.Scale;
        if (next == compact) return;
        compact = next;
        row.RowSpacing = compact ? 3 : 0;
        Grid.SetRow(summary, compact ? 1 : 0);
        Grid.SetColumn(summary, compact ? 1 : 2);
        Grid.SetColumnSpan(summary, compact ? 4 : 1);
    }
}

public static class JiraRelated
{
    private const int Batch = 40;

    public static TextBlock Heading(string text)
    {
        var heading = Ui.Text(text, 13, "text", FontWeights.SemiBold);
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
        return heading;
    }

    public static Border Section(UIElement header, params UIElement?[] children)
    {
        var stack = Ui.V(6, new Border { Padding = new Thickness(8, 0, 8, 0), Child = header });
        foreach (var child in children)
            if (child is not null) stack.Children.Add(child);
        return new Border
        {
            Background = Palette.Brush("sunken"),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(4, 12, 4, 8),
            Child = stack
        };
    }

    public static StackPanel Rows(IReadOnlyList<JiraIssue> issues, Action<JiraIssue> onOpen, string? keep = null, int least = 0)
    {
        var panel = Ui.V(0);
        var kept = keep is null ? -1 : issues.ToList().FindIndex(i => i.Url == keep);
        Fill(panel, issues, 0, Math.Max(Math.Max(Batch, least), kept + 1), onOpen);
        return panel;
    }

    private static void Fill(StackPanel panel, IReadOnlyList<JiraIssue> issues, int from, int count, Action<JiraIssue> onOpen)
    {
        foreach (var issue in issues.Skip(from).Take(count)) panel.Children.Add(new JiraRelatedRow(issue, () => onOpen(issue)));
        var next = from + count;
        if (next < issues.Count) panel.DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () => Fill(panel, issues, next, Batch, onOpen));
    }

    public static int Drawn(UIElement? element) => element switch
    {
        Border border => Drawn(border.Child),
        Panel panel => panel.Children.Select(Drawn).Append(panel.Children.Count(child => child is JiraRelatedRow)).Max(),
        _ => 0
    };

    public static JiraRelatedRow? Find(UIElement? element, string url) => element switch
    {
        JiraRelatedRow row => row.Url == url ? row : null,
        Border border => Find(border.Child, url),
        Panel panel => panel.Children.Select(child => Find(child, url)).FirstOrDefault(row => row is not null),
        _ => null
    };

    public static Border? Links(JiraIssue issue, Action<JiraIssue> onOpen, string? keep = null, int least = 0)
    {
        var groups = JiraFamily.Groups(issue.Links);
        if (groups.Count == 0) return null;
        var list = Ui.V(10);
        foreach (var group in groups)
        {
            var title = Ui.Text(group.Title, 12, "dim", FontWeights.SemiBold);
            title.Margin = new Thickness(8, 0, 8, 0);
            AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level3);
            list.Children.Add(Ui.V(2, title, Rows(group.Issues, onOpen, keep, least)));
        }
        var count = groups.Sum(g => g.Issues.Count);
        return Section(Ui.H(8, Heading(L.T("Jira_LinkedItems", "Linked work items")), Ui.Caption(count.ToString())), list);
    }

    public static Border? Children(IReadOnlyList<JiraIssue> issues, JiraChildren? answer, bool loading, Action<JiraIssue> onOpen, Action onRetry, string? keep = null, int least = 0)
    {
        var failed = answer?.Failed == true;
        if (issues.Count == 0 && !failed) return null;
        var title = issues.Count > 0 && JiraFamily.OnlySubtasks(issues) ? L.T("Jira_Subtasks", "Subtasks") : L.T("Jira_Children", "Child work items");
        var header = new WrapPanel(10, Heading(title)) { VerticalSpacing = 4 };
        if (answer is { Failed: false, Truncated: false })
        {
            var done = JiraFamily.Done(issues);
            var text = L.F("Jira_DoneOf", "{0} of {1} done", done, issues.Count);
            header.Children.Add(Ui.Caption(text));
            header.Children.Add(Progress(done, issues.Count, text));
        }
        TextBlock? limit = null;
        if (answer is { Truncated: true, Failed: false })
        {
            limit = Ui.Text(L.F("Jira_ChildrenLimit", "Showing the first {0} child work items.", issues.Count), 12, "muted", wrap: true);
            limit.Margin = new Thickness(8, 0, 8, 4);
        }
        FrameworkElement? error = null;
        if (failed && loading)
        {
            error = Ui.Named(Ui.Spinner(16), L.T("Jira_Loading", "Loading…"));
            error.HorizontalAlignment = HorizontalAlignment.Left;
            error.Margin = new Thickness(8, 6, 8, 8);
        }
        else if (failed)
        {
            error = new WrapPanel(10,
                Ui.Text(L.T("Jira_ChildrenFailed", "Couldn’t load all child work items."), 12, "red", wrap: true),
                JiraUi.Small(L.T("Jira_TryAgain", "Try again"), "\uE72C", onRetry))
            {
                VerticalSpacing = 6,
                Margin = new Thickness(8, 0, 8, 4)
            };
        }
        return Section(header, issues.Count > 0 ? Rows(issues, onOpen, keep, least) : null, limit, error);
    }

    private static FrameworkElement Progress(int done, int total, string name)
    {
        var bar = new ProgressBar
        {
            Minimum = 0,
            Maximum = total,
            Value = done,
            MinHeight = 5,
            CornerRadius = new CornerRadius(2.5),
            Foreground = Palette.Brush("green"),
            Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            VerticalAlignment = VerticalAlignment.Center
        };
        Ui.Named(bar, name);
        var track = new Grid { Width = 120, Height = 5, VerticalAlignment = VerticalAlignment.Center };
        track.Children.Add(new Border { Background = Palette.Brush("text", 0.12), CornerRadius = new CornerRadius(2.5) });
        track.Children.Add(bar);
        return track;
    }
}

public sealed class JiraDetailDialog : Grid, IJiraFieldHost
{
    private const double MaxDialogWidth = 920;
    private const double WindowMargin = 32;
    private const double DialogChrome = 50;

    private sealed class Entry
    {
        public Entry(JiraIssue issue, string? preferred)
        {
            Issue = issue;
            Preferred = preferred;
        }

        public JiraIssue Issue { get; set; }
        public string? Preferred { get; }
        public JiraDetail? Detail { get; set; }
        public JiraChildren? Children { get; set; }
        public bool Loading { get; set; }
        public bool LoadingChildren { get; set; }
        public bool Moving { get; set; }
        public string? MoveError { get; set; }
        public bool MoveErrorUnseen { get; set; }
        public bool Expanded { get; set; }
        public JiraEditInfo? Edit { get; set; }
        public string? EditError { get; set; }
        public int EditVersion { get; set; }
        public JiraFieldId? Saving { get; set; }
        public JiraDescriptionEditor? Editor { get; set; }
        public JiraImplementView? Form { get; set; }

        public bool Locked => Moving || Saving is not null || JiraMove.IsRunning(Issue);
        public bool HasDraft => Editor?.Changed == true || Form?.Changed == true;
        public bool Loaded => Detail?.State == JiraDetailState.Loaded;
        public bool NoAccess => Detail?.State == JiraDetailState.NoAccess;
        public bool Failed => Detail?.State == JiraDetailState.Failed;
    }

    private sealed record Page(FrameworkElement View, Action Back, Action Focus, string Title);

    private static JiraDetailDialog? current;

    private readonly JiraConnections store = JiraService.Connections;
    private readonly XamlRoot root;
    private readonly ContentDialog dialog;
    private readonly Action<JiraIssue> onChange;
    private readonly JiraTrail trail;
    private readonly Dictionary<string, Entry> entries = new();
    private readonly JiraChanges changes = new();
    private readonly CancellationTokenSource stop = new();
    private readonly TaskCompletionSource finished = new();
    private readonly Button back;
    private readonly Button close;
    private readonly StackPanel top;
    private readonly Border parentHost = new();
    private readonly Border identityHost = new();
    private readonly Border statusHost = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock statusError = Ui.Text("", 12, "red", wrap: true, select: true);
    private readonly Grid header;
    private readonly ScrollViewer scroll;
    private readonly StackPanel body = Ui.V(14);
    private readonly StackPanel facts = Ui.V(14);
    private readonly Border childrenHost = new();
    private readonly Border linksHost = new();
    private readonly Border footer = new();
    private readonly Grid main = new() { RowSpacing = 14 };
    private readonly Border pageHost = new() { Visibility = Visibility.Collapsed };
    private readonly List<Page> pages = new();
    private readonly bool implement;
    private bool startImplement;
    private Page? discard;
    private JiraFieldsPage? asking;
    private WrapPanel? chips;
    private Button? noAccessClose;
    private Entry shown;
    private Entry? rendered;
    private string? keep;
    private int leastChildren;
    private int leastLinks;
    private bool opened;
    private bool closing;

    public static bool IsOpen => current is not null;

    public static void CloseOpen() => current?.Close();

    internal static void EditDescription()
    {
        if (current is { } open) open.BeginEdit(open.shown);
    }

    public static async Task Show(XamlRoot? root, JiraIssue issue, string? preferred, Action<JiraIssue> onChange, bool implement = false, bool startImplement = false)
    {
        while (current is { } other)
        {
            if (!other.closing)
            {
                other.Go(issue, preferred);
                return;
            }
            await other.finished.Task;
        }
        if (root is null || AppViewModel.Shared.Phase != Phase.LoggedIn) return;
        var view = new JiraDetailDialog(root, issue, preferred, onChange, implement, startImplement);
        current = view;
        try
        {
            view.Enter(issue, preferred);
            await Dialogs.ShowAsync(view.dialog);
        }
        finally
        {
            view.Finish();
        }
    }

    private JiraDetailDialog(XamlRoot root, JiraIssue issue, string? preferred, Action<JiraIssue> onChange, bool implement, bool startImplement)
    {
        this.root = root;
        this.implement = implement;
        this.startImplement = startImplement;
        this.onChange = onChange;
        trail = new JiraTrail(issue);
        shown = new Entry(issue, preferred);
        entries[issue.Url] = shown;

        back = JiraUi.Quiet(new Button { HorizontalAlignment = HorizontalAlignment.Left, CornerRadius = new CornerRadius(8), Padding = new Thickness(8, 4, 10, 5), Margin = new Thickness(-8, 0, 0, 0) });
        back.Click += (_, _) => Leave(false);
        close = Ui.IconButton("\uE711", L.T("Jira_CloseTip", "Close (Esc)"), () => Leave(true), "text");
        close.VerticalAlignment = VerticalAlignment.Center;
        Ui.Named(close, L.T("Jira_Close", "Close"));
        header = Ui.Columns((identityHost, Ui.Star), (statusHost, Ui.Auto), (close, Ui.Auto));
        top = Ui.V(10, back, parentHost, header);

        body.Children.Add(facts);
        body.Children.Add(childrenHost);
        body.Children.Add(linksHost);
        scroll = new ScrollViewer
        {
            Content = body,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Padding = new Thickness(0, 0, 14, 0),
            Margin = new Thickness(0, 0, -14, 0),
            IsTabStop = false
        };
        body.SizeChanged += (_, _) => SyncScroll();
        scroll.SizeChanged += (_, _) => SyncScroll();

        main.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        main.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        main.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        SetRow(scroll, 1);
        SetRow(footer, 2);
        main.Children.Add(top);
        main.Children.Add(scroll);
        main.Children.Add(footer);
        Children.Add(main);
        Children.Add(pageHost);
        KeyDown += OnKey;

        dialog = Dialogs.Create(root, "", this, maxWidth: MaxDialogWidth);
        dialog.CloseButtonText = "";
        dialog.Title = null;
        dialog.DefaultButton = ContentDialogButton.None;
        dialog.Resources["ContentDialogMinWidth"] = 280.0;
        dialog.Resources["ContentDialogMaxHeight"] = 10000.0;
        dialog.Opened += OnOpened;
        dialog.Closing += OnClosing;
        dialog.AddHandler(PointerPressedEvent, new PointerEventHandler(OnPointer), true);
        root.Changed += OnRootChanged;
        AppViewModel.Shared.PropertyChanged += OnApp;
        JiraMove.Moved += Apply;
        JiraMove.Changed += OnLock;
        Fit();
    }

    private void OnApp(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName != nameof(AppViewModel.Phase) || AppViewModel.Shared.Phase == Phase.LoggedIn) return;
        if (DispatcherQueue.HasThreadAccess) Close();
        else DispatcherQueue.TryEnqueue(Close);
    }

    private void OnRootChanged(XamlRoot sender, XamlRootChangedEventArgs args) => Fit();

    private void Fit()
    {
        var size = root.Size;
        Width = Math.Max(230, Math.Min(MaxDialogWidth, size.Width - WindowMargin * 2) - DialogChrome);
        MaxHeight = Math.Max(200, size.Height - WindowMargin * 2 - DialogChrome);
    }

    private void SyncScroll() => DispatcherQueue.TryEnqueue(() => scroll.IsTabStop = scroll.ScrollableHeight > 0);

    private void OnOpened(ContentDialog sender, ContentDialogOpenedEventArgs args)
    {
        if (closing)
        {
            dialog.Hide();
            return;
        }
        opened = true;
        Arrive();
    }

    private void OnClosing(ContentDialog sender, ContentDialogClosingEventArgs args)
    {
        if (!closing && (trail.CanGoBack || pages.Count > 0 || HasDrafts))
        {
            args.Cancel = true;
            Leave(false);
            return;
        }
        closing = true;
        stop.Cancel();
        asking?.Give(null);
    }

    private bool HasDrafts => entries.Values.Any(e => e.HasDraft);

    private void Leave(bool all)
    {
        if (closing) return;
        if (pages.Count > 0)
        {
            pages[^1].Back();
            return;
        }
        if (!all && trail.CanGoBack)
        {
            if (shown.HasDraft) AskDiscard(Back);
            else Back();
        }
        else if (HasDrafts) AskDiscard(Close);
        else Close();
    }

    private void AskDiscard(Action leave, Entry? starting = null)
    {
        var from = shown;
        var whole = starting is not null || !trail.CanGoBack || leave == Close;
        Page? page = null;
        void Stay()
        {
            ClosePage(page!);
            discard = null;
            if (from.Editor is { } editor) editor.FocusText();
            else if (starting is null && from.Form?.Changed == true && !BlocksImplement(from)) OpenImplement(from);
        }
        var title = Ui.Text(L.T("Jira_DiscardChanges", "Discard your changes?"), 17, "text", FontWeights.SemiBold, wrap: true);
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level1);
        var keepEditing = Ui.Button(L.T("Jira_KeepEditing", "Keep Editing"), Stay, accent: true);
        var drop = Ui.Button(L.T("Jira_Discard", "Discard"), () =>
        {
            foreach (var entry in entries.Values.Distinct().Where(e => whole || ReferenceEquals(e, from)))
            {
                entry.Editor = null;
                if (!ReferenceEquals(entry, starting)) entry.Form = null;
            }
            ClosePage(page!);
            discard = null;
            if (starting is not null) Refresh(from, RenderFields);
            leave();
        });
        page = discard = new Page(Ui.V(16, title, Ui.H(8, drop, keepEditing)), Stay, () => keepEditing.Focus(FocusState.Programmatic), title.Text);
        OpenPage(page);
    }

    private void OpenPage(Page page)
    {
        pages.Add(page);
        ShowPage();
    }

    private void ClosePage(Page page)
    {
        if (!pages.Remove(page)) return;
        ShowPage();
    }

    private void ShowPage()
    {
        var page = pages.LastOrDefault();
        pageHost.Child = page?.View;
        pageHost.Visibility = page is null ? Visibility.Collapsed : Visibility.Visible;
        main.Visibility = page is null ? Visibility.Visible : Visibility.Collapsed;
        AutomationProperties.SetName(dialog, page?.Title ?? Heading(shown.Issue));
        if (!opened || closing) return;
        UpdateLayout();
        if (page is null)
        {
            FocusAnchor();
            return;
        }
        page.Focus();
        JiraUi.Announce(close, page.Title);
    }

    private void OnLock(string url)
    {
        if (url == shown.Issue.Url) Refresh(shown, RenderFields, whole: false);
    }

    private void Close()
    {
        if (closing) return;
        closing = true;
        stop.Cancel();
        asking?.Give(null);
        (statusHost.Child as JiraStatusButton)?.Flyout?.Hide();
        foreach (var chip in FieldButtons()) chip.Flyout?.Hide();
        dialog.Hide();
    }

    private void Finish()
    {
        closing = true;
        stop.Cancel();
        asking?.Give(null);
        JiraMove.Moved -= Apply;
        JiraMove.Changed -= OnLock;
        root.Changed -= OnRootChanged;
        AppViewModel.Shared.PropertyChanged -= OnApp;
        dialog.Opened -= OnOpened;
        dialog.Closing -= OnClosing;
        if (ReferenceEquals(current, this)) current = null;
        foreach (var entry in entries.Values.Distinct().Where(e => e.MoveErrorUnseen)) JiraMove.Toast(entry.Issue, entry.MoveError);
        finished.TrySetResult();
    }

    private void OnKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.OriginalKey == VirtualKey.Escape)
        {
            if (pages.Count == 0 && shown.Editor is { Changed: false, Saving: false })
            {
                e.Handled = true;
                EndEdit(shown);
                return;
            }
            if (!trail.CanGoBack && pages.Count == 0 && !HasDrafts) return;
            e.Handled = true;
            Leave(false);
        }
        else if (e.OriginalKey == VirtualKey.GoBack || (e.Key == VirtualKey.Left && e.KeyStatus.IsMenuKeyDown))
        {
            e.Handled = true;
            if (trail.CanGoBack || pages.Count > 0) Leave(false);
        }
    }

    private void OnPointer(object sender, PointerRoutedEventArgs e)
    {
        if (!e.GetCurrentPoint(this).Properties.IsXButton1Pressed) return;
        e.Handled = true;
        if (trail.CanGoBack || pages.Count > 0) Leave(false);
    }

    private void Go(JiraIssue issue) => Go(issue, shown.Issue.ConnectionId);

    private void Go(JiraIssue issue, string? preferred)
    {
        if (closing || pages.Count > 0 || issue.Url == shown.Issue.Url || !trail.Open(issue)) return;
        Enter(issue, preferred);
        Arrive();
    }

    private void Follow(string url)
    {
        if (JiraLinks.Target(url, store.Connections) is { } target) Go(JiraLinks.Placeholder(target));
        else LinkBrowser.Open(url);
    }

    private void Back()
    {
        if (closing || !trail.Back()) return;
        shown = entries[trail.Current.Url];
        RenderAll();
        Arrive();
    }

    private void Enter(JiraIssue issue, string? preferred)
    {
        if (!entries.TryGetValue(issue.Url, out var entry)) entries[issue.Url] = entry = new Entry(issue, preferred);
        else if (!entry.Loaded && Facts(issue) > Facts(entry.Issue)) entry.Issue = issue;
        shown = entry;
        if (!entry.Loading && (entry.Detail is null || entry.Failed)) Load(entry).Forget();
        else RenderAll();
    }

    private static int Facts(JiraIssue issue) =>
        new[] { issue.Summary.Length > 0, issue.Status.Length > 0, issue.Type is not null, issue.Updated is not null, issue.Description.Length > 0 }.Count(known => known);

    private void Arrive()
    {
        if (!opened) return;
        UpdateLayout();
        scroll.ChangeView(null, 0, null, true);
        if (pages.Count > 0)
        {
            pages[^1].Focus();
            JiraUi.Announce(close, pages[^1].Title);
            return;
        }
        FocusAnchor();
        JiraUi.Announce(Anchor, Spoken(shown));
    }

    private static string Heading(JiraIssue issue) => $"{issue.Key} {issue.Summary}".Trim();

    private static string Spoken(Entry entry)
    {
        if (entry.NoAccess) return NoAccessTitle(entry.Issue);
        var heading = Heading(entry.Issue);
        if (entry.Loading) return heading + ". " + L.T("Jira_LoadingDetails", "Loading work item details");
        return entry.Failed ? heading + ". " + entry.Detail?.Message : heading;
    }

    private IEnumerable<JiraFieldButton> FieldButtons() => chips?.Children.OfType<JiraFieldButton>() ?? Enumerable.Empty<JiraFieldButton>();

    private Button Anchor => back.Visibility == Visibility.Visible ? back : noAccessClose ?? close;

    private void FocusAnchor() => Anchor.Focus(FocusState.Programmatic);

    private static bool Within(object? element, DependencyObject host)
    {
        for (var node = element as UIElement as DependencyObject; node is not null; node = VisualTreeHelper.GetParent(node))
            if (ReferenceEquals(node, host)) return true;
        return false;
    }

    private void Refresh(Entry entry, Action render, bool whole = true)
    {
        if (closing || !ReferenceEquals(entry, shown)) return;
        var focused = opened ? FocusManager.GetFocusedElement(root) : null;
        var state = (focused as Control)?.FocusState ?? FocusState.Unfocused;
        var row = focused as JiraRelatedRow;
        var host = Within(focused, childrenHost) ? childrenHost : Within(focused, linksHost) ? linksHost : null;
        var inText = focused is Hyperlink;
        var inside = inText || Within(focused, this);
        var editing = shown.Editor?.Holds(focused) == true;
        var same = ReferenceEquals(rendered, entry);
        var offset = scroll.VerticalOffset;
        keep = row?.Url;
        leastChildren = same ? JiraRelated.Drawn(childrenHost.Child) : 0;
        leastLinks = same ? JiraRelated.Drawn(linksHost.Child) : 0;
        render();
        keep = null;
        leastChildren = 0;
        leastLinks = 0;
        if (opened) UpdateLayout();
        if (inside && (whole || !inText)) Refocus(focused, state, row, host, editing);
        if (!opened || !same) return;
        UpdateLayout();
        if (inside || Math.Abs(scroll.VerticalOffset - offset) > 0.5) scroll.ChangeView(null, offset, null, true);
    }

    private void Refocus(object? focused, FocusState state, JiraRelatedRow? row, Border? host, bool editing)
    {
        if (pages.Count > 0) return;
        if (Within(focused, this) && focused is not Control { IsEnabled: false } && !(shown.NoAccess && ReferenceEquals(focused, close))) return;
        if (row is not null && host is not null && JiraRelated.Find(host.Child, row.Url) is { } same) same.Focus(state == FocusState.Unfocused ? FocusState.Programmatic : state);
        else if (focused is JiraStatusButton && statusHost.Child is JiraStatusButton status) status.Focus(FocusState.Programmatic);
        else if (focused is JiraFieldButton old && FieldButtons().FirstOrDefault(b => b.Field == old.Field) is { IsEnabled: true } chip) chip.Focus(state == FocusState.Unfocused ? FocusState.Programmatic : state);
        else if (editing && shown.Editor is { } editor) editor.FocusText();
        else FocusAnchor();
    }

    private async Task Load(Entry entry)
    {
        if (entry.Loading || closing) return;
        entry.Loading = true;
        entry.Detail = null;
        entry.Children = null;
        var started = changes.Version;
        Refresh(entry, RenderAll);
        JiraDetail detail;
        try
        {
            detail = await store.LoadDetail(entry.Issue, entry.Preferred, stop.Token);
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested)
        {
            return;
        }
        catch (Exception e)
        {
            detail = new JiraDetail(JiraDetailState.Failed, null, e.Message, true);
        }
        if (stop.IsCancellationRequested) return;
        entry.Loading = false;
        entry.Detail = detail;
        if (detail is { State: JiraDetailState.Loaded, Issue: { } issue })
        {
            entry.Issue = changes.Fresh(issue, started);
            if (!ReferenceEquals(entry.Issue, issue)) store.Remember(entry.Issue);
            entries[issue.Url] = entry;
        }
        Refresh(entry, RenderAll);
        if (opened && ReferenceEquals(entry, shown)) JiraUi.Announce(Anchor, Spoken(entry));
        if (!entry.Loaded) return;
        if (startImplement && ReferenceEquals(entry, shown))
        {
            startImplement = false;
            OpenImplement(entry);
        }
        entry.Form?.Update(entry.Issue);
        LoadEdit(entry).Forget();
        await LoadChildren(entry);
    }

    private async Task LoadEdit(Entry entry)
    {
        if (closing || !entry.Loaded) return;
        var version = ++entry.EditVersion;
        if (entry.EditError is not null)
        {
            entry.EditError = null;
            Refresh(entry, RenderFields);
        }
        JiraEditInfo? info = null;
        string? error = null;
        try
        {
            info = await JiraHub.Editor.Load(entry.Issue, JiraHub.Boards.Page, stop.Token);
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested)
        {
            return;
        }
        catch (Exception e)
        {
            error = JiraConnections.Explain(e, new Uri(entry.Issue.Url).Host);
        }
        if (stop.IsCancellationRequested || version != entry.EditVersion) return;
        entry.Edit = info;
        entry.EditError = error;
        if (!ReferenceEquals(entry, shown)) return;
        if (FieldButtons().FirstOrDefault(b => b.Flyout?.IsOpen == true) is not { } busy)
        {
            Refresh(entry, RenderFields);
            return;
        }
        void Later(object? sender, object e)
        {
            busy.Flyout.Closed -= Later;
            Refresh(entry, RenderFields);
        }
        busy.Flyout.Closed += Later;
    }

    public async Task Save(JiraFieldId field, Func<JiraIssue, JiraEditInfo, Task<JiraEditResult>> write, Func<JiraEditInfo, JiraEditInfo> after)
    {
        var entry = shown;
        var result = await Write(entry, field, write, after);
        if (result.Outcome != JiraEditOutcome.Refused || string.IsNullOrEmpty(result.Error)) return;
        entry.MoveError = result.Error;
        if (closing) JiraMove.Toast(entry.Issue, result.Error);
        else if (ReferenceEquals(entry, shown))
        {
            RenderStatus();
            JiraUi.Announce(Anchor, result.Error);
        }
        else entry.MoveErrorUnseen = true;
    }

    private async Task<JiraEditResult> Write(Entry entry, JiraFieldId field, Func<JiraIssue, JiraEditInfo, Task<JiraEditResult>> write, Func<JiraEditInfo, JiraEditInfo> after)
    {
        if (closing || entry.Locked || entry.Edit is not { } info) return new JiraEditResult(JiraEditOutcome.Busy);
        entry.Saving = field;
        entry.MoveError = null;
        if (ReferenceEquals(entry, shown)) RenderStatus();
        Refresh(entry, RenderFields);
        JiraEditResult result;
        try
        {
            result = await write(entry.Issue, info);
        }
        finally
        {
            entry.Saving = null;
        }
        if (result.Outcome == JiraEditOutcome.Saved)
        {
            entry.Edit = after(entry.Edit ?? info);
            if (result.Issue is { } updated) onChange(updated);
        }
        if (closing || !ReferenceEquals(entry, shown)) return result;
        var idle = opened && pages.Count == 0 && ReferenceEquals(FocusManager.GetFocusedElement(root), Anchor);
        Refresh(entry, RenderFields);
        if (idle) FieldButtons().FirstOrDefault(b => b.Field == field)?.Focus(FocusState.Programmatic);
        return result;
    }

    private void BeginEdit(Entry entry)
    {
        if (closing || entry.Locked || entry.Editor is not null || entry.Edit is not { CanDescribe: true } started) return;
        entry.Editor = new JiraDescriptionEditor(entry.Issue, started, async (text, overwrite) =>
        {
            var result = await Write(entry, JiraFieldId.Description, (issue, _) => JiraHub.Editor.SetDescription(issue, started, text, overwrite), info => info with { Description = text });
            if (closing) JiraMove.Toast(entry.Issue, result.Outcome == JiraEditOutcome.Conflict ? L.T("Jira_Conflict", "Someone changed this description in Jira while you were editing.") : result.Error);
            return result;
        }, () => EndEdit(entry));
        Refresh(entry, RenderFields);
        if (ReferenceEquals(entry, shown)) entry.Editor.FocusText();
    }

    private void EndEdit(Entry entry)
    {
        entry.Editor = null;
        if (discard is { } page && !HasDrafts)
        {
            discard = null;
            ClosePage(page);
        }
        Refresh(entry, RenderFields);
        if (ReferenceEquals(entry, shown) && opened && !closing && pages.Count == 0) FocusDescription();
    }

    private void FocusDescription()
    {
        var target = facts.Children.OfType<JiraDescription>().FirstOrDefault()?.Edit as Control ?? facts.Children.OfType<Button>().FirstOrDefault();
        if (target is not { IsEnabled: true } || !target.Focus(FocusState.Programmatic)) FocusAnchor();
    }

    private bool BlocksImplement(Entry entry) => entries.Values.Any(e => e.Editor?.Changed == true || (!ReferenceEquals(e, entry) && e.HasDraft));

    private void OpenImplement(Entry entry)
    {
        if (closing || !entry.Loaded || pages.Count > 0) return;
        if (BlocksImplement(entry))
        {
            AskDiscard(() => OpenImplement(entry), entry);
            return;
        }
        Page? page = null;
        void Return() => ClosePage(page!);
        entry.Form ??= new JiraImplementView(entry.Issue);
        var form = entry.Form;
        form.OnBack = Return;
        form.OnStarted = Close;
        page = new Page(form, () =>
        {
            if (!form.Starting) Return();
        }, form.FocusFirst, L.T("Jira_Implement", "Implement with agent"));
        OpenPage(page);
    }

    private async Task LoadChildren(Entry entry)
    {
        if (entry.LoadingChildren || closing) return;
        entry.LoadingChildren = true;
        var started = changes.Version;
        Refresh(entry, RenderChildren, whole: false);
        JiraChildren children;
        try
        {
            children = await store.LoadChildren(entry.Issue, stop.Token);
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested)
        {
            return;
        }
        catch (Exception)
        {
            children = new JiraChildren(entry.Issue.Subtasks ?? Array.Empty<JiraIssue>(), false, true);
        }
        if (stop.IsCancellationRequested) return;
        entry.LoadingChildren = false;
        entry.Children = children with { Issues = children.Issues.Select(i => changes.Since(i.Url, started) ?? i).ToList() };
        Refresh(entry, RenderChildren, whole: false);
    }

    private async Task Move(Entry entry, JiraTransition transition)
    {
        if (entry.Locked || closing) return;
        var started = changes.Version;
        entry.Moving = true;
        entry.MoveError = null;
        if (ReferenceEquals(entry, shown)) RenderStatus();
        Refresh(entry, RenderFields, whole: false);
        JiraIssue? updated;
        string? failure;
        using (var later = new JiraTransitionDialog(root))
        {
            (updated, failure) = await JiraMove.Run(entry.Issue, transition, question => Ask(question, later));
        }
        entry.Moving = false;
        CloseQuestion();
        if (updated is not null)
        {
            onChange(changes.Fresh(updated, started));
            Refresh(entry, RenderFields, whole: false);
            if (ReferenceEquals(entry, shown) && !closing) RenderStatus();
            return;
        }
        entry.MoveError = failure;
        entry.MoveErrorUnseen = !closing && !string.IsNullOrEmpty(failure);
        if (closing) JiraMove.Toast(entry.Issue, failure);
        else if (ReferenceEquals(entry, shown))
        {
            RenderStatus();
            Refresh(entry, RenderFields, whole: false);
            if (!string.IsNullOrEmpty(failure)) JiraUi.Announce(Anchor, failure);
        }
    }

    private async Task<IReadOnlyDictionary<string, string>?> Ask(JiraFieldQuestion question, JiraTransitionDialog later)
    {
        if (closing)
        {
            await finished.Task;
            return AppViewModel.Shared.Phase == Phase.LoggedIn ? await later.Ask(question) : null;
        }
        if (asking is { } open) return await open.Ask(question.Error);
        var view = asking = new JiraFieldsPage(question);
        var page = new Page(view, view.Cancel, view.FocusFirst, JiraFieldsForm.Title(question));
        view.Tag = page;
        var answer = view.Ask(question.Error);
        OpenPage(page);
        return await answer;
    }

    private void CloseQuestion()
    {
        if (asking is not { } view) return;
        asking = null;
        view.Give(null);
        if (view.Tag is Page page) ClosePage(page);
    }

    private void Apply(JiraIssue updated)
    {
        if (closing) return;
        changes.Add(updated);
        var again = new List<Entry>();
        var before = shown.Issue;
        var changed = false;
        foreach (var entry in entries.Values.Distinct())
        {
            if (entry.Issue.Url == updated.Url)
            {
                entry.MoveError = null;
                if (entry.Loaded) again.Add(entry);
            }
            entry.Issue = entry.Issue.Url == updated.Url ? updated : JiraFamily.Replace(entry.Issue, updated);
            if (entry.Children is { } children && children.Issues.Any(i => i.Url == updated.Url))
            {
                changed |= ReferenceEquals(entry, shown);
                entry.Children = children with { Issues = children.Issues.Select(i => i.Url == updated.Url ? updated : i).ToList() };
            }
        }
        if (changed || !ReferenceEquals(before, shown.Issue)) Refresh(shown, RenderAll);
        foreach (var entry in again)
        {
            entry.Form?.Update(entry.Issue);
            LoadEdit(entry).Forget();
        }
    }

    private void RenderAll()
    {
        var entry = shown;
        var issue = entry.Issue;
        if (pages.Count == 0) AutomationProperties.SetName(dialog, Heading(issue));
        AutomationProperties.SetName(scroll, Heading(issue));
        rendered = shown;
        noAccessClose = null;
        RenderBack();
        if (shown.NoAccess)
        {
            chips = null;
            facts.Children.Clear();
            parentHost.Child = null;
            parentHost.Visibility = Visibility.Collapsed;
            header.Visibility = Visibility.Collapsed;
            top.Visibility = back.Visibility;
            footer.Child = null;
            footer.Visibility = Visibility.Collapsed;
            linksHost.Child = null;
            linksHost.Visibility = Visibility.Collapsed;
            facts.Children.Add(NoAccess(issue, shown.Detail?.SiteConnected == true));
            RenderChildren();
            return;
        }
        top.Visibility = Visibility.Visible;
        header.Visibility = Visibility.Visible;
        var parent = JiraLinks.ParentOf(issue);
        parentHost.Child = parent is null ? null : new JiraParentPill(parent, () => Go(parent));
        parentHost.Visibility = parent is null ? Visibility.Collapsed : Visibility.Visible;
        identityHost.Child = JiraUi.Identity(issue);

        RenderStatus();

        RenderFields();

        var links = JiraRelated.Links(issue, Go, keep, leastLinks);
        linksHost.Child = links;
        linksHost.Visibility = links is null ? Visibility.Collapsed : Visibility.Visible;
        RenderChildren();

        footer.Visibility = Visibility.Visible;
        var start = implement ? JiraUi.Small(L.T("Jira_Implement", "Implement with agent"), "\uE768", () => OpenImplement(entry), accent: true) : null;
        if (start is not null) start.IsEnabled = entry.Loaded;
        footer.Child = Ui.V(14, Ui.Line(), new WrapPanel(8,
            start,
            JiraUi.Small(L.T("Jira_Open", "Open in Jira"), "\uE8A7", () => LinkBrowser.Open(issue.Url)),
            JiraUi.CopyButton(L.T("Jira_CopyLink", "Copy link"), issue.Url, "\uE71B"),
            JiraUi.CopyButton(L.F("Jira_CopyKey", "Copy {0}", issue.Key), issue.Key, "\uE8C8", L.T("Jira_CopyKeyTip", "Copy the work item key")))
        {
            VerticalSpacing = 8
        });
    }

    private void RenderFields()
    {
        var entry = shown;
        if (entry.NoAccess) return;
        var issue = entry.Issue;
        var locked = entry.Locked;
        var next = new List<UIElement>();
        if (issue.Summary.Length > 0)
        {
            var summary = Ui.Text(issue.Summary, 17, "text", FontWeights.SemiBold, wrap: true, select: true);
            summary.TextWrapping = TextWrapping.Wrap;
            AutomationProperties.SetHeadingLevel(summary, AutomationHeadingLevel.Level1);
            next.Add(summary);
        }
        next.Add(statusError);
        var complete = entry.Loaded || issue.Updated is not null;
        chips = null;
        if (complete || issue.Assignee is not null || issue.Priority is not null || issue.Reporter is not null)
            next.Add(chips = JiraFieldChips.Build(issue, entry.Edit, complete, entry.Saving, locked, this));
        Action? edit = entry.Loaded && entry.Edit?.CanDescribe == true ? () => BeginEdit(entry) : null;
        if (entry.Editor is { } editor)
        {
            editor.Locked = locked && !editor.Saving;
            next.Add(editor);
        }
        else if (issue.Description.Length > 0) next.Add(new JiraDescription(issue.Description, Follow, entry.Expanded, on => entry.Expanded = on, edit, !locked));
        else if (entry.Loading) next.Add(Placeholder());
        else if (edit is not null)
        {
            var add = JiraUi.Small(L.T("Jira_AddDescription", "Add description"), "\uE70F", edit);
            add.HorizontalAlignment = HorizontalAlignment.Left;
            add.IsEnabled = !locked;
            next.Add(add);
        }
        if (entry.Failed) next.Add(Failure(entry.Detail?.Message, () => Load(entry).Forget()));
        else if (entry.EditError is { } problem) next.Add(Failure(problem, () => LoadEdit(entry).Forget()));
        for (var i = facts.Children.Count - 1; i >= 0; i--)
            if (!next.Contains(facts.Children[i])) facts.Children.RemoveAt(i);
        for (var i = 0; i < next.Count; i++)
            if (i >= facts.Children.Count || !ReferenceEquals(facts.Children[i], next[i])) facts.Children.Insert(i, next[i]);
    }

    private void RenderBack()
    {
        if (trail.Previous is not { } previous)
        {
            back.Visibility = Visibility.Collapsed;
            return;
        }
        var issue = entries.TryGetValue(previous.Url, out var entry) ? entry.Issue : previous;
        var below = !shown.NoAccess && JiraLinks.ParentOf(shown.Issue)?.Url == issue.Url;
        var text = L.F("Jira_BackTo", "Back to {0} {1}", issue.Key, below ? "" : issue.Summary).Trim();
        var row = Ui.Columns((Ui.Glyph("\uE72B", 12, "link"), Ui.Auto), (Ui.Text(text, 13, "link"), Ui.Star));
        back.Content = row;
        Ui.Tip(back, L.F("Jira_BackTip", "Back to {0} (Esc)", issue.Key));
        Ui.Named(back, text);
        back.Visibility = Visibility.Visible;
    }

    private void RenderStatus()
    {
        var entry = shown;
        var issue = entry.Issue;
        JiraUi.ShowError(statusError, entry.MoveError, announce: false);
        entry.MoveErrorUnseen = false;
        var old = statusHost.Child as JiraStatusButton;
        if (entry.Loaded && issue.Status.Length > 0 && old is not null && ReferenceEquals(old.Issue, issue))
        {
            old.Moving = entry.Moving;
            return;
        }
        old?.Flyout?.Hide();
        if (issue.Status.Length == 0) statusHost.Child = null;
        else if (!entry.Loaded) statusHost.Child = JiraUi.StatusPill(issue.Status, issue.StatusCategory, busy: entry.Moving);
        else statusHost.Child = new JiraStatusButton(issue, t => Move(entry, t).Forget(), entry.Moving);
    }

    private void RenderChildren()
    {
        var entry = shown;
        var section = entry.NoAccess
            ? null
            : JiraRelated.Children(entry.Children?.Issues ?? entry.Issue.Subtasks ?? Array.Empty<JiraIssue>(), entry.Children, entry.LoadingChildren, Go, () => LoadChildren(entry).Forget(), keep, leastChildren);
        childrenHost.Child = section;
        childrenHost.Visibility = section is null ? Visibility.Collapsed : Visibility.Visible;
    }

    private static FrameworkElement Placeholder()
    {
        static Grid Bar(double filled)
        {
            var bar = Ui.Columns(
                (new Border { Height = 10, CornerRadius = new CornerRadius(5), Background = Palette.Brush("text", 0.08) }, new GridLength(filled, GridUnitType.Star)),
                (null, new GridLength(1 - filled, GridUnitType.Star)));
            bar.ColumnSpacing = 0;
            return bar;
        }
        var spinner = Ui.Spinner(16);
        spinner.HorizontalAlignment = HorizontalAlignment.Left;
        AutomationProperties.SetAccessibilityView(spinner, AccessibilityView.Raw);
        var block = new Border
        {
            Background = Palette.Brush("sunken"),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(12),
            Child = Ui.V(10, spinner, Bar(0.92), Bar(0.78), Bar(0.5))
        };
        return Ui.Named(block, L.T("Jira_LoadingDetails", "Loading work item details"));
    }

    private static FrameworkElement Failure(string? text, Action again)
    {
        var message = Ui.Text(text, 13, "red", wrap: true, select: true);
        message.TextWrapping = TextWrapping.Wrap;
        var retry = JiraUi.Small(L.T("Jira_TryAgain", "Try again"), "\uE72C", again);
        retry.HorizontalAlignment = HorizontalAlignment.Left;
        return Ui.V(10, message, retry);
    }

    private static string NoAccessTitle(JiraIssue issue) => L.F("Jira_NoAccess", "You don’t have access to {0}", issue.Key);

    private FrameworkElement NoAccess(JiraIssue issue, bool connected)
    {
        var host = Uri.TryCreate(issue.Url, UriKind.Absolute, out var url) ? url.Host : issue.SiteBase;
        var tile = Ui.IconTile("\uE72E", "muted", 44);
        tile.HorizontalAlignment = HorizontalAlignment.Center;
        AutomationProperties.SetAccessibilityView(tile, AccessibilityView.Raw);
        var title = Ui.Text(NoAccessTitle(issue), 14, "text", FontWeights.SemiBold, wrap: true);
        title.TextAlignment = TextAlignment.Center;
        title.HorizontalAlignment = HorizontalAlignment.Center;
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level1);
        var detail = Ui.Text(connected
            ? L.F("Jira_NoAccessConnected", "Your Jira account on {0} can’t view this work item, or it no longer exists.", host)
            : L.F("Jira_NoAccessSite", "{0} isn’t one of your connected Jira sites. You can add it in Settings → Jira.", host), 13, "muted", wrap: true, select: true);
        detail.TextAlignment = TextAlignment.Center;
        detail.HorizontalAlignment = HorizontalAlignment.Center;
        noAccessClose = Ui.Button(L.T("Jira_Close", "Close"), () => Leave(true));
        noAccessClose.Padding = new Thickness(10, 4, 10, 5);
        var actions = Ui.H(8, JiraUi.Small(L.T("Jira_Open", "Open in Jira"), "\uE8A7", () => LinkBrowser.Open(issue.Url)), noAccessClose);
        actions.HorizontalAlignment = HorizontalAlignment.Center;
        var panel = Ui.V(12, tile, Ui.V(4, title, detail), actions);
        panel.HorizontalAlignment = HorizontalAlignment.Center;
        panel.MaxWidth = 560;
        panel.Margin = new Thickness(0, 24, 0, 24);
        return panel;
    }
}

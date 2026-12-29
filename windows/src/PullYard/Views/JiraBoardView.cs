using System.Globalization;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using PullYard.Controls;
using PullYard.Core.Jira;
using PullYard.Core.Util;
using PullYard.Services;
using PullYard.ViewModels;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace PullYard.Views;

public sealed class JiraBoardView : Grid
{
    private const int MostFaces = 5;
    private const int PeopleWithSearch = 8;

    private static WeakReference<JiraBoardView>? last;

    public static JiraBoardView? Last => last is not null && last.TryGetTarget(out var view) ? view : null;

    private readonly AppViewModel app = AppViewModel.Shared;
    private readonly JiraConnections connections = JiraService.Connections;
    private readonly JiraBoardStore boards = JiraHub.Boards;
    private readonly JiraBacklogStore backlog = JiraHub.Backlog;
    private readonly LiveRefresh live;

    private readonly WrapPanel header = new(10) { VerticalSpacing = 8, Margin = new Thickness(20, 12, 20, 10) };
    private readonly DropDownButton siteButton = DropDown(13);
    private readonly DropDownButton boardButton = DropDown(18);
    private readonly TextBlock boardName = Ui.Text("", 18, "text", FontWeights.SemiBold);
    private readonly Border tabsHost = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly DropDownButton sprintButton = DropDown(13);
    private readonly TextBlock sprintName = Ui.Text("", 13, "text");
    private readonly TextBlock sprintDone = Ui.Caption("");
    private readonly ProgressBar sprintBar = new() { Width = 56, MinHeight = 4, Minimum = 0, VerticalAlignment = VerticalAlignment.Center };
    private readonly StackPanel people = Ui.H(4);
    private readonly TextBox search = new() { Width = 200, VerticalAlignment = VerticalAlignment.Center };
    private readonly RefreshPill refresh;

    private readonly StackPanel notices = Ui.V(6);
    private readonly Grid body = new();
    private readonly ScrollViewer page;
    private readonly StackPanel strip = Ui.H(14);
    private readonly ContentControl state = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch, IsTabStop = false };
    private readonly JiraBacklogView backlogView;
    private readonly List<JiraColumnView> columns = new();
    private readonly Dictionary<string, JiraCardItem> cards = new();
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer pull;

    private string tabsKey = "";
    private string peopleKey = "";
    private string noticeKey = "";
    private string stateKey = "";
    private string columnsKey = "";
    private string shownConnection = "";
    private JiraColumnView? over;
    private double pointer;
    private double offset;
    private (JiraIssue Issue, string Error)? refused;
    private bool queued;
    private bool subscribed;

    public JiraBoardView()
    {
        JiraHub.Watch();
        live = new LiveRefresh(this, Reopen);
        refresh = new RefreshPill(Refresh);
        backlogView = new JiraBacklogView(this);
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        BuildHeader();
        Children.Add(header);
        notices.Padding = new Thickness(20, 0, 20, 10);
        notices.Visibility = Visibility.Collapsed;
        SetRow(notices, 1);
        Children.Add(notices);

        strip.Padding = new Thickness(20, 0, 20, 14);
        page = new ScrollViewer
        {
            Content = strip,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollMode = ScrollMode.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollMode = ScrollMode.Disabled,
            IsTabStop = false
        };
        page.ViewChanged += (_, _) =>
        {
            if (page.IsLoaded) offset = page.HorizontalOffset;
        };
        body.Children.Add(page);
        body.Children.Add(backlogView);
        body.Children.Add(state);
        SetRow(body, 2);
        Children.Add(body);

        pull = DispatcherQueue.CreateTimer();
        pull.Interval = TimeSpan.FromMilliseconds(16);
        pull.Tick += (_, _) => Pull();

        AddKeys();
        Loaded += (_, _) => Attach();
        Unloaded += (_, _) => Detach();
        Render();
    }

    private static DropDownButton DropDown(double size)
    {
        var button = new DropDownButton
        {
            Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            BorderThickness = new Thickness(0),
            Padding = new Thickness(8, 4, 8, 5),
            MinHeight = 0,
            VerticalAlignment = VerticalAlignment.Center
        };
        return TextZoom.Track(button, size);
    }

    private void Attach()
    {
        last = new WeakReference<JiraBoardView>(this);
        if (!subscribed)
        {
            subscribed = true;
            boards.Changed += Queue;
            backlog.Changed += Queue;
            JiraMove.Changed += OnLock;
            connections.Changed += OnConnections;
            TextZoom.Changed += OnZoom;
            app.RefreshRequested += OnRefresh;
            app.LiveTick += live.Tick;
        }
        Render();
        Reopen();
        if (offset <= 0) return;
        var wanted = offset;
        DispatcherQueue.TryEnqueue(() => page.ChangeView(wanted, null, null, true));
    }

    private void Detach()
    {
        if (IsLoaded || !subscribed) return;
        subscribed = false;
        boards.Changed -= Queue;
        backlog.Changed -= Queue;
        JiraMove.Changed -= OnLock;
        connections.Changed -= OnConnections;
        TextZoom.Changed -= OnZoom;
        app.RefreshRequested -= OnRefresh;
        app.LiveTick -= live.Tick;
        EndDrag();
    }

    private void OnConnections() => DispatcherQueue.TryEnqueue(() =>
    {
        if (!subscribed) return;
        Render();
        Reopen();
    });

    private void OnLock(string url)
    {
        if (DispatcherQueue.HasThreadAccess) Queue();
        else DispatcherQueue.TryEnqueue(Queue);
    }

    private void OnZoom()
    {
        foreach (var column in columns) column.Width = JiraColumnView.ColumnWidth * TextZoom.Scale;
    }

    private void OnRefresh() => Refresh().Forget();

    private bool OnBacklog => boards.Tab == JiraBoardStore.BacklogTab;

    private void Reopen()
    {
        if (app.Phase == Phase.LoggedIn) (OnBacklog ? backlog.Open() : boards.Open()).Forget();
    }

    private Task Refresh() => app.Phase != Phase.LoggedIn ? Task.CompletedTask : OnBacklog ? backlog.Refresh() : boards.Refresh();

    private void Queue()
    {
        if (queued) return;
        queued = true;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (queued) Render();
        });
    }

    private void BuildHeader()
    {
        siteButton.Flyout = Lazy(SiteItems);
        boardButton.Content = boardName;
        boardName.MaxWidth = 320;
        Ui.Tip(boardButton, L.T("Jira_ChooseBoard", "Choose a board"));
        boardButton.Flyout = Lazy(BoardItems);
        sprintName.MaxWidth = 220;
        sprintBar.Foreground = Palette.Brush("green");
        sprintBar.Background = Palette.Brush("text", 0.12);
        AutomationProperties.SetAccessibilityView(sprintBar, AccessibilityView.Raw);
        sprintButton.Content = Ui.H(8, sprintName, sprintBar, sprintDone);
        sprintButton.Flyout = Lazy(SprintItems);
        people.VerticalAlignment = VerticalAlignment.Center;
        search.TextChanged += (_, _) => Render();
        search.KeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Escape || search.Text.Length == 0) return;
            e.Handled = true;
            search.Text = "";
        };
        foreach (var part in new FrameworkElement[] { siteButton, boardButton, tabsHost, sprintButton, people, search, refresh }) header.Children.Add(part);
    }

    private static MenuFlyout Lazy(Func<IEnumerable<MenuFlyoutItemBase>> items)
    {
        var menu = new MenuFlyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
        menu.Opening += (_, _) =>
        {
            menu.Items.Clear();
            foreach (var item in items()) menu.Items.Add(item);
        };
        menu.Items.Add(Ui.Separator());
        return menu;
    }

    private IEnumerable<MenuFlyoutItemBase> SiteItems() => connections.Connections.Select(c =>
    {
        var id = c.Id;
        var item = Ui.CheckItem(c.Name, id == boards.Page?.ConnectionId, () => Switch(id));
        Ui.Tip(item, SiteTip(c));
        return item;
    });

    private static string SiteTip(JiraConnection connection) => string.Join(" · ", new[] { connection.Host, connection.Email }.Where(t => t.Length > 0));

    private void Switch(string id)
    {
        refused = null;
        boards.SelectConnection(id).Forget();
        if (OnBacklog) backlog.Open().Forget();
    }

    private IEnumerable<MenuFlyoutItemBase> BoardItems()
    {
        var shown = boards.Page;
        foreach (var board in shown?.Boards ?? Array.Empty<JiraBoard>())
        {
            var id = board.Id;
            var type = board.Type.Length > 0 ? CultureInfo.InvariantCulture.TextInfo.ToTitleCase(board.Type) : "";
            yield return Ui.CheckItem(string.Join(" · ", new[] { board.Name, board.ProjectKey, type }.Where(t => !string.IsNullOrEmpty(t))), id == shown?.Board?.Id, () =>
            {
                refused = null;
                boards.SelectBoard(id).Forget();
                if (OnBacklog) backlog.Open().Forget();
            });
        }
        if (shown?.Boards.Count > 0) yield return Ui.Separator();
        yield return OpenBoardItem();
    }

    private MenuFlyoutItem OpenBoardItem()
    {
        var url = boards.BoardUrl;
        return Ui.MenuItem(L.T("Jira_OpenBoard", "Open Board in Jira"), () => LinkBrowser.Open(url), "\uE8A7", url is not null);
    }

    private IEnumerable<MenuFlyoutItemBase> SprintItems()
    {
        if (boards.Page is not { } shown) yield break;
        if (shown.Sprints.Count > 1)
        {
            yield return new MenuFlyoutItem { Text = L.T("Jira_ActiveSprints", "Active Sprints"), IsEnabled = false };
            foreach (var sprint in shown.Sprints)
            {
                var id = sprint.Id;
                yield return Ui.CheckItem(sprint.Name, id == shown.Sprint?.Id, () => boards.SelectSprint(id).Forget());
            }
            yield return Ui.Separator();
        }
        if (shown.Sprint?.End is { } end)
            yield return new MenuFlyoutItem { Text = L.F("Jira_SprintEnds", "Ends {0}", Day(end)), IsEnabled = false };
        yield return OpenBoardItem();
        yield return Ui.MenuItem(L.T("Common_Refresh", "Refresh"), OnRefresh, "\uE72C");
    }

    public static string Day(DateTimeOffset date) => date.ToLocalTime().ToString("d MMM", CultureInfo.InvariantCulture);

    private void AddKeys()
    {
        KeyboardAcceleratorPlacementMode = KeyboardAcceleratorPlacementMode.Hidden;
        void Key(VirtualKey key, VirtualKeyModifiers modifiers, Func<bool> action)
        {
            var accelerator = new KeyboardAccelerator { Key = key, Modifiers = modifiers };
            accelerator.Invoked += (_, e) => e.Handled = action();
            KeyboardAccelerators.Add(accelerator);
        }
        const VirtualKeyModifiers move = VirtualKeyModifiers.Menu | VirtualKeyModifiers.Shift;
        Key(VirtualKey.F, VirtualKeyModifiers.Control, () => search.Focus(FocusState.Keyboard));
        Key(VirtualKey.Left, move, () => MoveFocused(-1));
        Key(VirtualKey.Right, move, () => MoveFocused(1));
        Key(VirtualKey.Up, move, () => StepFocused(true));
        Key(VirtualKey.Down, move, () => StepFocused(false));
    }

    private void Render()
    {
        queued = false;
        var focused = XamlRoot is { } root ? FocusManager.GetFocusedElement(root) : null;
        var held = focused is ListViewItem && !OnBacklog ? columns.Select(c => (Column: c, Item: c.Focused(focused))).FirstOrDefault(c => c.Item is not null) : default;
        var place = held.Item is null ? -1 : held.Column.IndexOf(held.Item);
        var strength = (focused as Control)?.FocusState ?? FocusState.Unfocused;

        var connection = boards.Page?.ConnectionId ?? "";
        if (connection != shownConnection)
        {
            shownConnection = connection;
            cards.Clear();
            if (search.Text.Length > 0) search.Text = "";
        }
        RenderHeader();
        RenderNotices();
        RenderBody();

        if (held.Item is { } item && ColumnOf(item) is { } now && (now != held.Column || now.IndexOf(item) != place)) now.Focus(item, strength);
    }

    private JiraColumnView? ColumnOf(JiraCardItem item) => columns.FirstOrDefault(c => c.IndexOf(item) >= 0);

    private IReadOnlyList<JiraIssue> Everything =>
        (boards.Page?.Issues ?? Array.Empty<JiraIssue>()).Concat(backlog.Page?.Issues ?? Array.Empty<JiraIssue>()).ToList();

    private static void Show(UIElement element, bool on) => element.Visibility = on ? Visibility.Visible : Visibility.Collapsed;

    private void RenderHeader()
    {
        var shown = boards.Page;
        var connected = connections.IsConfigured;
        Show(header, connected);
        if (!connected) return;
        var site = connections.Connection(shown?.ConnectionId);
        Show(siteButton, connections.HasSeveral);
        siteButton.Content = site?.Name ?? "Jira";
        if (site is not null) Ui.Tip(siteButton, SiteTip(site));

        boardName.Text = shown?.Board?.Name ?? (shown is null || shown.LoadedAt is null && shown.LoadError is null ? L.T("Jira_Loading", "Loading…") : L.T("Jira_NoBoards", "No boards"));
        Ui.Named(boardButton, boardName.Text, L.T("Jira_ChooseBoard", "Choose a board"));
        boardButton.IsEnabled = shown?.Boards.Count > 0;

        var first = shown?.Board?.IsKanban == true ? L.T("Jira_BoardTab", "Board") : L.T("Jira_ActiveSprint", "Active sprint");
        var tabs = $"{first}|{boards.Tab}";
        if (tabs != tabsKey)
        {
            tabsKey = tabs;
            var second = L.T("Jira_Backlog", "Backlog");
            tabsHost.Child = Dialogs.Segments(new (string, string, string?)[] { (JiraBoardStore.SprintTab, first, null), (JiraBoardStore.BacklogTab, second, null) }, boards.Tab, SetTab, $"{first}, {second}");
        }

        Show(sprintButton, !OnBacklog && shown?.Sprint is not null);
        if (shown?.Sprint is { } sprint)
        {
            sprintName.Text = sprint.Name;
            sprintBar.Maximum = Math.Max(1, shown.Total);
            sprintBar.Value = shown.Done;
            sprintDone.Text = L.F("Jira_DoneOf", "{0} of {1} done", shown.Done, shown.Total);
            Ui.Named(sprintButton, $"{sprint.Name}, {sprintDone.Text}");
        }

        RenderPeople();
        var hint = OnBacklog ? L.T("Jira_SearchBacklog", "Search backlog") : L.T("Jira_SearchBoard", "Search board");
        if (search.PlaceholderText != hint)
        {
            search.PlaceholderText = hint;
            Ui.Named(search, hint);
        }
        JiraLoadPage? load = OnBacklog ? backlog.Page : shown;
        refresh.Update(load?.LoadedAt, load?.IsLoading == true, OnBacklog ? backlog.Error : shown?.LoadError);
    }

    private void SetTab(string tab)
    {
        if (tab == boards.Tab) return;
        boards.Tab = tab;
        tabsKey = $"{(boards.Page?.Board?.IsKanban == true ? L.T("Jira_BoardTab", "Board") : L.T("Jira_ActiveSprint", "Active sprint"))}|{tab}";
        Render();
        Reopen();
    }

    private void RenderPeople()
    {
        var all = JiraPeople.Assignees(Everything, boards.Page?.Me);
        var chosen = boards.People;
        var faces = all.OrderBy(p => chosen.Contains(p.Id) ? 0 : 1).Take(MostFaces).ToList();
        var key = $"{string.Join('\n', faces.Select(p => $"{p.Id} {p.DisplayName} {p.Avatar}"))}|{string.Join('\n', chosen)}|{all.Count}";
        if (key == peopleKey) return;
        peopleKey = key;
        var focused = (XamlRoot is { } root ? FocusManager.GetFocusedElement(root) as FrameworkElement : null)?.Tag as string;
        people.Children.Clear();
        foreach (var person in faces)
        {
            var id = person.Id;
            var alone = chosen.Count == 1 && chosen[0] == id;
            var on = chosen.Contains(id);
            var tip = alone ? L.T("Jira_ShowEveryoneTip", "Show everyone") : L.F("Jira_OnlyPerson", "Only {0}", person.DisplayName);
            var face = PersonButton(JiraUi.Face(person.DisplayName, person.Avatar, 24), tip, on, "face:" + id);
            face.Click += (_, _) => boards.SetPeople(alone ? Array.Empty<string>() : new[] { id });
            people.Children.Add(face);
        }
        var more = all.Count - faces.Count;
        UIElement label = more > 0 ? Ui.Text($"+{more}", 12, "muted", FontWeights.SemiBold) : Ui.Glyph("\uE716", 14, "muted");
        var list = PersonButton(label, L.T("Jira_AllAssignees", "All assignees"), chosen.Contains(JiraPeople.Unassigned), "face:all");
        var flyout = new Flyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
        flyout.Opening += (_, _) => flyout.Content = PeopleList(flyout);
        list.Flyout = flyout;
        people.Children.Add(list);
        if (chosen.Count > 0)
        {
            var clear = Ui.IconButton("\uE711", L.T("Jira_ClearPeople", "Clear assignee filter"), ClearPeople);
            clear.Tag = "face:clear";
            people.Children.Add(clear);
        }
        if (focused is not null && focused.StartsWith("face:", StringComparison.Ordinal))
            ((people.Children.OfType<Button>().FirstOrDefault(b => b.Tag as string == focused)) ?? list).Focus(FocusState.Programmatic);
    }

    private static Button PersonButton(UIElement content, string tip, bool on, string tag)
    {
        var button = JiraUi.Quiet(new Button
        {
            Content = content,
            Tag = tag,
            Padding = new Thickness(2),
            MinWidth = 32,
            MinHeight = 32,
            CornerRadius = new CornerRadius(16),
            VerticalAlignment = VerticalAlignment.Center
        });
        button.BorderBrush = on ? Palette.Brush("accent") : new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        button.BorderThickness = new Thickness(2);
        if (on)
        {
            button.Resources["ButtonBorderBrushPointerOver"] = Palette.Brush("accent");
            button.Resources["ButtonBorderBrushPressed"] = Palette.Brush("accent");
        }
        Ui.Tip(button, tip);
        Ui.Named(button, tip);
        if (on) AutomationProperties.SetItemStatus(button, L.T("Jira_Selected", "Selected"));
        return button;
    }

    private void ClearPeople() => boards.SetPeople(Array.Empty<string>());

    private UIElement PeopleList(Flyout flyout)
    {
        var all = Everything;
        var me = boards.Page?.Me;
        var persons = JiraPeople.Assignees(all, me);
        var rows = Ui.V(0);
        var panel = Ui.V(8);
        panel.Width = 260;
        var filter = new TextBox { PlaceholderText = L.T("Jira_FilterPeople", "Filter people") };
        Ui.Named(filter, filter.PlaceholderText);

        void Toggle(string id, bool on)
        {
            var next = boards.People.Where(p => p != id).ToList();
            if (on) next.Add(id);
            boards.SetPeople(next);
        }

        void Fill()
        {
            rows.Children.Clear();
            var text = filter.Text.Trim();
            void Row(string id, string name, FrameworkElement icon, bool mine)
            {
                if (text.Length > 0 && !name.Contains(text, StringComparison.CurrentCultureIgnoreCase)) return;
                var box = new CheckBox
                {
                    Content = Ui.H(8, icon, Ui.Text(name, 13), mine ? Ui.Caption(L.T("Jira_You", "you"), "dim") : null),
                    IsChecked = boards.People.Contains(id),
                    HorizontalAlignment = HorizontalAlignment.Stretch
                };
                Ui.Named(box, mine ? $"{name}, {L.T("Jira_You", "you")}" : name);
                box.Click += (_, _) => Toggle(id, box.IsChecked == true);
                rows.Children.Add(box);
            }
            foreach (var person in persons) Row(person.Id, person.DisplayName, JiraUi.Face(person.DisplayName, person.Avatar, 20), person.Id == me?.Id);
            if (JiraPeople.HasUnassigned(all) || boards.People.Contains(JiraPeople.Unassigned))
                Row(JiraPeople.Unassigned, L.T("Jira_Unassigned", "Unassigned"), Ui.Glyph("\uE77B", 14, "dim"), false);
            if (rows.Children.Count == 0) rows.Children.Add(Ui.Caption(L.T("Jira_NobodyMatches", "Nobody matches")));
        }

        filter.TextChanged += (_, _) => Fill();
        Fill();
        if (persons.Count > PeopleWithSearch) panel.Children.Add(filter);
        panel.Children.Add(new ScrollViewer { Content = rows, MaxHeight = 340, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
        var clear = JiraUi.Small(L.T("Jira_ClearList", "Clear"), "\uE711", () =>
        {
            ClearPeople();
            flyout.Hide();
        });
        clear.HorizontalAlignment = HorizontalAlignment.Left;
        panel.Children.Add(clear);
        return panel;
    }

    private void RenderNotices()
    {
        if (JiraDrag.Current is not null) return;
        var shown = boards.Page;
        JiraLoadPage? load = OnBacklog ? backlog.Page : shown;
        var loadError = load?.LoadedAt is not null ? load.LoadError : null;
        var moveError = load?.MoveError;
        var ready = !OnBacklog && boards.State == JiraBoardState.Ready;
        var unknown = ready && shown?.ColumnsKnown == false;
        var unmapped = ready ? shown!.Grouping.Unmapped : 0;
        var limit = ready && shown!.Truncated;
        var hidden = OnBacklog ? backlog.State == JiraBacklogState.Ready && Filtering && backlog.Page!.Issues.Count > 0 && !backlog.Page.Issues.Any(Matches) : ready && Filtering && !shown!.Issues.Any(Matches);
        var key = $"{loadError}|{moveError}|{Refused(moveError)}|{unknown}|{unmapped}|{limit}|{hidden}";
        if (key == noticeKey) return;
        noticeKey = key;
        notices.Children.Clear();
        if (loadError is not null) notices.Children.Add(ErrorBar(loadError, null, null));
        if (moveError is not null)
        {
            notices.Children.Add(ErrorBar(moveError, Refused(moveError), OnBacklog ? backlog.DismissError : boards.DismissError));
        }
        if (unknown) notices.Children.Add(Note(L.T("Jira_ColumnsUnknown", "Jira didn’t send this board’s columns, so cards are grouped by status and can’t be moved here.")));
        if (limit) notices.Children.Add(Note(L.T("Jira_BoardLimit", "Showing the first 1,000 work items.")));
        if (unmapped == 1) notices.Children.Add(Note(L.T("Jira_UnmappedOne", "1 work item has a status that isn’t on this board.")));
        else if (unmapped > 1) notices.Children.Add(Note(L.F("Jira_Unmapped", "{0} work items have a status that isn’t on this board.", unmapped)));
        if (hidden) notices.Children.Add(Note(L.T("Jira_NoMatches", "No work items match your filter."), Ui.Link(L.T("Jira_ShowEveryone", "Show Everyone"), ShowEveryone, 13)));
        Show(notices, notices.Children.Count > 0);
    }

    private string? Refused(string? error) => refused is { } known && known.Error == error ? known.Issue.Url : null;

    private static FrameworkElement Note(string text, UIElement? action = null) => Ui.H(10, Ui.Text(text, 13, "muted"), action);

    private static Border ErrorBar(string text, string? url, Action? close)
    {
        var message = Ui.Text(text, 13, "text", wrap: true, select: true);
        AutomationProperties.SetLiveSetting(message, AutomationLiveSetting.Polite);
        var actions = Ui.H(4,
            url is null ? null : JiraUi.Small(L.T("Jira_Open", "Open in Jira"), "\uE8A7", () => LinkBrowser.Open(url)),
            close is null ? null : Ui.IconButton("\uE711", L.T("Jira_DismissError", "Close"), close));
        var row = Ui.Columns((Ui.Glyph("\uE7BA", 14, "red"), Ui.Auto), (message, Ui.Star), (actions, Ui.Auto));
        row.ColumnSpacing = 10;
        return new Border
        {
            Child = row,
            Background = Palette.Brush("red", 0.1),
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(12, 7, 8, 7)
        };
    }

    public bool Filtering => boards.People.Count > 0 || search.Text.Trim().Length > 0;

    public bool Matches(JiraIssue issue) => JiraPeople.Matches(issue, boards.People, search.Text);

    public bool OnlyMe => boards.People is { Count: 1 } one && one[0] == boards.Page?.Me?.Id;

    public void ShowEveryone()
    {
        search.Text = "";
        ClearPeople();
    }

    private void RenderBody()
    {
        if (OnBacklog)
        {
            Show(page, false);
            RenderBacklog();
            return;
        }
        Show(backlogView, false);
        var shown = boards.Page;
        var status = connections.IsConfigured && shown is null ? JiraBoardState.Loading : boards.State;
        Show(page, status == JiraBoardState.Ready);
        switch (status)
        {
            case JiraBoardState.Ready:
                SetState("", null);
                RenderColumns(shown!);
                break;
            case JiraBoardState.NotConnected:
                SetState("connect", NotConnected);
                break;
            case JiraBoardState.NoToken:
                SetState("token" + shown?.LoadError, () => NoToken(shown?.LoadError));
                break;
            case JiraBoardState.Failed:
                SetState("failed" + shown?.LoadError, () => Centered(L.T("Jira_BoardFailed", "Couldn’t load the board"), shown?.LoadError, L.T("Jira_TryAgainButton", "Try Again"), OnRefresh, "\uE7BA"));
                break;
            case JiraBoardState.NoBoards:
                SetState("boards", NoBoards);
                break;
            case JiraBoardState.NoSprint:
                SetState("sprint", () => Centered(L.T("Jira_NoSprint", "No active sprint"), L.T("Jira_NoSprintHint", "Start one in Jira, or check Backlog for what’s planned."), L.T("Jira_OpenBacklog", "Open Backlog"), () => SetTab(JiraBoardStore.BacklogTab)));
                break;
            case JiraBoardState.Empty:
                SetState("empty", () => Centered(L.T("Jira_BoardEmpty", "Nothing on this board"), L.T("Jira_BoardEmptyHint", "This board has no open work items.")));
                break;
            default:
                var names = shown?.ColumnsKnown == true ? shown.Grouping.Groups.Select(g => g.Column.Name).ToList() : null;
                SetState("loading" + string.Join('\n', names ?? new List<string>()), () => Placeholder(names));
                break;
        }
    }

    private void RenderBacklog()
    {
        var shown = backlog.Page;
        var status = connections.IsConfigured && boards.Page is null ? JiraBacklogState.Loading : backlog.State;
        Show(backlogView, status == JiraBacklogState.Ready);
        switch (status)
        {
            case JiraBacklogState.Ready:
                SetState("", null);
                backlogView.Render(shown!);
                break;
            case JiraBacklogState.NotConnected:
                SetState("connect", NotConnected);
                break;
            case JiraBacklogState.NoToken:
                SetState("token" + boards.Page?.LoadError, () => NoToken(boards.Page?.LoadError));
                break;
            case JiraBacklogState.Failed:
                SetState("backlog failed" + backlog.Error, () => Centered(L.T("Jira_BacklogFailed", "Couldn’t load the backlog"), backlog.Error, L.T("Jira_TryAgainButton", "Try Again"), OnRefresh, "\uE7BA"));
                break;
            case JiraBacklogState.NoBoards:
                SetState("boards", NoBoards);
                break;
            case JiraBacklogState.NoBacklog:
                SetState("no backlog", () => Centered(L.T("Jira_NoBacklog", "No backlog"), L.T("Jira_NoBacklogHint", "This board doesn’t use a backlog.")));
                break;
            default:
                SetState("loading backlog", JiraBacklogView.Placeholder);
                break;
        }
    }

    private void SetState(string key, Func<FrameworkElement>? build)
    {
        if (key == stateKey) return;
        stateKey = key;
        state.Content = build?.Invoke();
        Show(state, build is not null);
    }

    private FrameworkElement NotConnected() => Centered(L.T("Jira_ConnectTitle", "Connect Jira"), L.T("Jira_ConnectBoardHint", "Add a Jira account in Settings → Jira to see your boards here."), L.T("Jira_OpenSettings", "Open Settings"), app.RequestSettings);

    private FrameworkElement NoToken(string? text) => Centered(text ?? L.T("Jira_NeedsToken", "Needs a new token"), null, L.T("Jira_OpenSettings", "Open Settings"), app.RequestSettings, "\uE8D7");

    private static FrameworkElement NoBoards() => Centered(L.T("Jira_NoBoards", "No boards"), L.T("Jira_NoBoardsHint", "This Jira account has no boards you can see."));

    private static FrameworkElement Centered(string title, string? message, string? action = null, Action? run = null, string glyph = "\uF246")
    {
        var tile = Ui.IconTile(glyph, "muted", 48);
        tile.HorizontalAlignment = HorizontalAlignment.Center;
        AutomationProperties.SetAccessibilityView(tile, AccessibilityView.Raw);
        var heading = Ui.Text(title, 15, "text", FontWeights.SemiBold, wrap: true, select: true);
        heading.TextAlignment = TextAlignment.Center;
        heading.HorizontalAlignment = HorizontalAlignment.Center;
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level1);
        AutomationProperties.SetLiveSetting(heading, AutomationLiveSetting.Polite);
        var panel = Ui.V(12, tile, heading);
        if (!string.IsNullOrEmpty(message))
        {
            var detail = Ui.Text(message, 13, "muted", wrap: true, select: true);
            detail.TextAlignment = TextAlignment.Center;
            detail.HorizontalAlignment = HorizontalAlignment.Center;
            panel.Children.Add(detail);
        }
        if (action is not null && run is not null)
        {
            var button = Ui.Button(action, run);
            button.HorizontalAlignment = HorizontalAlignment.Center;
            panel.Children.Add(button);
        }
        panel.HorizontalAlignment = HorizontalAlignment.Center;
        panel.VerticalAlignment = VerticalAlignment.Center;
        panel.MaxWidth = 420;
        panel.Margin = new Thickness(24);
        return panel;
    }

    private static FrameworkElement Placeholder(IReadOnlyList<string>? names)
    {
        var row = Ui.H(14);
        row.Padding = new Thickness(20, 0, 20, 14);
        for (var i = 0; i < (names?.Count ?? 4); i++)
        {
            var column = Ui.V(8, names is null ? new Border { Height = 12, Width = 90, Margin = new Thickness(6, 13, 0, 9), CornerRadius = new CornerRadius(6), HorizontalAlignment = HorizontalAlignment.Left, Background = Palette.Brush("text", 0.08) } : Ui.Text(names[i], 13, "muted", FontWeights.SemiBold));
            if (names is not null) ((FrameworkElement)column.Children[0]).Margin = new Thickness(6, 11, 6, 9);
            for (var card = 0; card < 3; card++) column.Children.Add(new Border { Height = 84, CornerRadius = new CornerRadius(10), Background = Palette.Brush("text", 0.05) });
            row.Children.Add(new Border { Width = JiraColumnView.ColumnWidth * TextZoom.Scale, Padding = new Thickness(8, 0, 8, 8), CornerRadius = new CornerRadius(12), Background = Palette.Brush("sunken"), Child = column });
        }
        return Ui.Named(new ScrollViewer { Content = row, HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden, HorizontalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled }, L.T("Jira_LoadingBoard", "Loading board"));
    }

    private void RenderColumns(JiraBoardPage shown)
    {
        var grouping = shown.Grouping;
        var key = $"{shown.ConnectionId}|{shown.Board?.Id}|{string.Join('\n', grouping.Groups.Select(g => g.Column.Name))}";
        if (key != columnsKey)
        {
            columnsKey = key;
            columns.Clear();
            strip.Children.Clear();
            foreach (var group in grouping.Groups)
            {
                var column = new JiraColumnView(this, group.Column);
                columns.Add(column);
                strip.Children.Add(column);
            }
        }
        var progress = JiraBoards.ChildProgress(shown.Issues);
        var hide = OnlyMe;
        for (var i = 0; i < columns.Count; i++)
        {
            var group = grouping.Groups[i];
            var visible = group.Issues.Where(Matches).Select(issue => Card(cards, issue, progress.GetValueOrDefault(issue.Key), hide, false)).ToList();
            columns[i].Show(group.Column, visible, JiraBoards.ColumnCategory(group.Issues, i, columns.Count), grouping.CanMove);
        }
        Prune(cards, shown.Issues);
    }

    public static JiraCardItem Card(Dictionary<string, JiraCardItem> known, JiraIssue issue, JiraChildProgress? progress, bool hideAvatar, bool compact)
    {
        var look = JiraCardLook.Of(issue, progress, JiraMove.IsRunning(issue), hideAvatar);
        if (!known.TryGetValue(issue.Url, out var item)) return known[issue.Url] = new JiraCardItem(issue, look, compact);
        item.Update(issue, look);
        return item;
    }

    public static void Prune(Dictionary<string, JiraCardItem> known, IReadOnlyList<JiraIssue> issues)
    {
        if (known.Count <= issues.Count) return;
        var present = issues.Select(i => i.Url).ToHashSet();
        foreach (var url in known.Keys.Where(k => !present.Contains(k)).ToList()) known.Remove(url);
    }

    public void OpenItem(JiraIssue issue) => JiraDetailDialog.Show(XamlRoot, issue, issue.ConnectionId, _ => { }, implement: true).Forget();

    public void Implement(JiraIssue issue) => JiraDetailDialog.Show(XamlRoot, issue, issue.ConnectionId, _ => { }, implement: true, startImplement: true).Forget();

    public bool FocusBeside(JiraColumnView from, int index, int delta)
    {
        for (var i = columns.IndexOf(from) + delta; i >= 0 && i < columns.Count; i += delta)
            if (columns[i].Items.Count > 0) return columns[i].Focus(columns[i].Items[Math.Clamp(index, 0, columns[i].Items.Count - 1)], FocusState.Keyboard);
        return false;
    }

    private (JiraColumnView Column, JiraCardItem Item)? FocusedCard()
    {
        if (OnBacklog || XamlRoot is null || FocusManager.GetFocusedElement(XamlRoot) is not ListViewItem focused) return null;
        foreach (var column in columns)
            if (column.Focused(focused) is { } item) return (column, item);
        return null;
    }

    private bool MoveFocused(int delta)
    {
        if (FocusedCard() is not { } focused) return false;
        var target = columns.IndexOf(focused.Column) + delta;
        if (target >= 0 && target < columns.Count) Move(focused.Item.Issue, columns[target].Column, null).Forget();
        return true;
    }

    private bool StepFocused(bool up)
    {
        if (FocusedCard() is not { } focused) return false;
        Step(focused.Item.Issue, focused.Column, up).Forget();
        return true;
    }

    public MenuFlyout CardMenu(JiraCardItem item, JiraColumnView column)
    {
        var issue = item.Issue;
        var free = boards.Page?.Grouping.CanMove == true && !JiraMove.IsRunning(issue);
        var index = column.IndexOf(item);
        var targets = new MenuFlyoutSubItem { Text = L.T("Jira_MoveTo", "Move to"), IsEnabled = free };
        foreach (var other in columns)
        {
            var target = other.Column;
            targets.Items.Add(Ui.MenuItem(target.Name, () => Move(issue, target, null).Forget(), enabled: other != column));
        }
        return Menu(issue, targets,
            Ui.MenuItem(L.T("Jira_MoveUp", "Move Up"), () => Step(issue, column, true).Forget(), enabled: free && index > 0),
            Ui.MenuItem(L.T("Jira_MoveDown", "Move Down"), () => Step(issue, column, false).Forget(), enabled: free && index < column.Items.Count - 1));
    }

    public MenuFlyout Menu(JiraIssue issue, params MenuFlyoutItemBase?[] moves)
    {
        var menu = Ui.Menu(Ui.MenuItem(L.T("Jira_OpenCard", "Open"), () => OpenItem(issue), "\uE8A7"));
        foreach (var move in moves)
            if (move is not null) menu.Items.Add(move);
        menu.Items.Add(Ui.Separator());
        menu.Items.Add(Ui.MenuItem(L.T("Jira_ImplementMenu", "Implement with Agent…"), () => Implement(issue), "\uE768"));
        menu.Items.Add(Ui.MenuItem(L.T("Jira_Open", "Open in Jira"), () => LinkBrowser.Open(issue.Url), "\uE774"));
        menu.Items.Add(Ui.MenuItem(L.T("Jira_CopyKeyMenu", "Copy Key"), () => WindowInterop.Copy(issue.Key), "\uE8C8"));
        menu.Items.Add(Ui.MenuItem(L.T("Jira_CopyLinkMenu", "Copy Link"), () => WindowInterop.Copy(issue.Url), "\uE71B"));
        return menu;
    }

    public async Task Move(JiraIssue issue, JiraColumn target, string? before)
    {
        using var dialog = new JiraTransitionDialog(XamlRoot);
        var moving = boards.Move(issue.Key, target, before, Choose, dialog.Ask);
        Render();
        End(issue, await moving, target.Name);
    }

    private async Task Step(JiraIssue issue, JiraColumnView column, bool up)
    {
        var moving = boards.Step(issue.Key, up, column.Items.Select(i => i.Issue).ToList());
        Render();
        End(issue, await moving, column.Column.Name);
    }

    public void End(JiraIssue issue, JiraMoveResult result, string place)
    {
        if (result.Outcome == JiraMoveOutcome.Refused && result.Error is { } reason) refused = (issue, reason);
        else if (result.Outcome == JiraMoveOutcome.Moved) refused = null;
        if (subscribed) Render();
        if (result.Outcome == JiraMoveOutcome.Moved) JiraUi.Announce(refresh, L.F("Jira_FollowUpMoved", "{0} moved to {1}", issue.Key, place));
        else if (result.Error is { } error) JiraUi.Announce(refresh, error);
    }

    private Task<JiraTransition?> Choose(JiraStatusQuestion question)
    {
        Render();
        var answer = new TaskCompletionSource<JiraTransition?>();
        var column = columns.FirstOrDefault(c => c.Items.Any(i => i.Issue.Url == question.Issue.Url));
        var anchor = column?.ContainerFor(column.Items.First(i => i.Issue.Url == question.Issue.Url)) ?? column?.Anchor;
        if (anchor is null || !anchor.IsLoaded) return Task.FromResult<JiraTransition?>(null);
        var menu = new MenuFlyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
        menu.Items.Add(new MenuFlyoutItem { Text = L.F("Jira_MoveKey", "Move {0} to", question.Issue.Key), IsEnabled = false });
        foreach (var option in question.Options)
        {
            var pick = option;
            menu.Items.Add(Ui.MenuItem(option.To, () => answer.TrySetResult(pick)));
        }
        menu.Items.Add(Ui.Separator());
        menu.Items.Add(Ui.MenuItem(L.T("Jira_Cancel", "Cancel"), () => answer.TrySetResult(null)));
        menu.Closed += (_, _) => DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () => answer.TrySetResult(null));
        menu.ShowAt(anchor);
        return answer.Task;
    }

    public JiraDrag? Accepted(DataPackageView data) => JiraDrag.Accepted(data, boards.Page?.ConnectionId);

    public bool BeginDrag(JiraCardItem item, DataPackage data)
    {
        if (JiraMove.IsRunning(item.Issue)) return false;
        JiraDrag.Begin(data, item.Issue);
        foreach (var column in columns) column.ShowEmpty();
        return true;
    }

    public void EndDrag()
    {
        pull.Stop();
        over = null;
        if (JiraDrag.Current is null) return;
        JiraDrag.End();
        foreach (var column in columns) column.ShowEmpty();
        Queue();
    }

    public void DragAt(JiraColumnView column, DragEventArgs e)
    {
        over = column;
        pointer = e.GetPosition(page).X;
        if (!pull.IsRunning) pull.Start();
    }

    public void DragLeft(JiraColumnView column)
    {
        if (!ReferenceEquals(over, column)) return;
        over = null;
        pull.Stop();
    }

    private void Pull()
    {
        var step = JiraLists.Pull(pointer, page.ActualWidth);
        if (step != 0) page.ChangeView(page.HorizontalOffset + step, null, null, true);
        over?.Pull();
    }

    public void Dropped(JiraDrag drag, JiraColumn target, string? before) => DispatcherQueue.TryEnqueue(() =>
    {
        if (boards.Page is not { } shown || shown.ConnectionId != drag.Connection || shown.Issues.FirstOrDefault(i => i.Url == drag.Url) is not { } issue) return;
        Move(issue, target, before).Forget();
    });

    internal JiraBoardStore Boards => boards;

    internal JiraBacklogView BacklogView => backlogView;

    internal void Find(string text) => search.Text = text;

    internal void OpenTab(string tab)
    {
        SetTab(tab);
        tabsKey = "";
        Render();
    }
}

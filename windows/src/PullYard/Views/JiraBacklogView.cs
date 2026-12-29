using System.Collections.ObjectModel;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using PullYard.Controls;
using PullYard.Core.Jira;
using PullYard.Core.Util;
using PullYard.Services;
using Windows.ApplicationModel.DataTransfer;

namespace PullYard.Views;

public sealed record JiraSectionLook(string Name, string? Dates, int Total, int Visible, bool Filtered, bool Active, JiraSectionCounts Counts, string? Goal, bool Truncated, bool Open, bool Target)
{
    public string Amount => Filtered
        ? L.F("Jira_VisibleOf", "({0} of {1} work items)", Visible, Total)
        : Total == 1 ? L.T("Jira_WorkItemOne", "(1 work item)") : L.F("Jira_WorkItems", "({0} work items)", Total);

    public string Spoken => string.Join(", ", new[] { Name, Dates, Active ? L.T("Jira_Active", "Active") : null, Amount.Trim('(', ')'), Open ? L.T("A11y_Expanded", "Expanded") : L.T("A11y_Collapsed", "Collapsed") }.Where(t => !string.IsNullOrEmpty(t)));
}

public sealed class JiraSectionItem : IRowContent
{
    public JiraSectionItem(long? sprint, JiraSectionLook look)
    {
        Sprint = sprint;
        Look = look;
    }

    public long? Sprint { get; }

    public JiraSectionLook Look { get; private set; }

    public event Action? Changed;

    public string SpokenName => Look.Spoken;

    public void Update(JiraSectionLook look)
    {
        if (look == Look) return;
        Look = look;
        Changed?.Invoke();
    }

    public UIElement BuildRow() => new JiraSectionHeader(this);
}

public sealed class JiraSectionNote : IRowContent
{
    public JiraSectionNote(long? sprint, string text)
    {
        Sprint = sprint;
        Text = text;
    }

    public long? Sprint { get; }

    public string Text { get; }

    public string SpokenName => Text;

    public UIElement BuildRow()
    {
        var text = Ui.Text(Text, 13, "muted");
        text.Margin = new Thickness(38, 10, 12, 12);
        return text;
    }
}

public sealed class JiraSectionHeader : Grid
{
    private readonly JiraSectionItem item;
    private JiraSectionLook? drawn;

    public JiraSectionHeader(JiraSectionItem item)
    {
        this.item = item;
        CornerRadius = new CornerRadius(8);
        Padding = new Thickness(12, 9, 12, 9);
        Margin = new Thickness(0, 10, 0, 2);
        Loaded += (_, _) =>
        {
            item.Changed -= Draw;
            item.Changed += Draw;
            Draw();
        };
        Unloaded += (_, _) => item.Changed -= Draw;
        Draw();
    }

    private void Draw()
    {
        var look = item.Look;
        if (look == drawn) return;
        drawn = look;
        Children.Clear();
        Background = look.Target ? Palette.Brush("accent", 0.18) : Palette.Brush("sunken");
        Ui.Tip(this, look.Goal ?? (look.Open ? L.T("Jira_Collapse", "Collapse") : L.T("Jira_Expand", "Expand")));
        var words = Ui.H(8,
            Ui.Text(look.Name, 13, "text", FontWeights.SemiBold),
            look.Dates is null ? null : Ui.Text(look.Dates, 12, "muted"),
            Ui.Text(look.Amount, 12, "muted"),
            look.Active ? Ui.Chip(L.T("Jira_Active", "Active"), "sky") : null);
        var counts = Ui.H(4, Count(look.Counts.ToDo, "muted"), Count(look.Counts.InProgress, "sky"), Count(look.Counts.Done, "green"));
        Ui.Tip(counts, L.T("Jira_CountsTip", "To do · In progress · Done"));
        var row = Ui.Columns((Ui.Glyph(look.Open ? "\uE70D" : "\uE76C", 10), Ui.Auto), (words, Ui.Star), (counts, Ui.Auto));
        row.ColumnSpacing = 10;
        Children.Add(row);
        if (JiraLists.ContainerOf(this) is { } container) AutomationProperties.SetName(container, item.SpokenName);
    }

    private static Border Count(int count, string color)
    {
        var text = Ui.Text(count.ToString(Fmt.Culture), 12, color == "muted" ? "todoInk" : color == "sky" ? "progressInk" : "doneInk", FontWeights.SemiBold);
        text.HorizontalAlignment = HorizontalAlignment.Center;
        return new Border { MinWidth = 24, Padding = new Thickness(6, 1, 6, 2), CornerRadius = new CornerRadius(9), Background = Palette.Brush(color, 0.14), Child = text };
    }
}

public sealed class JiraBacklogView : Grid
{
    private const string BacklogKey = "backlog";

    private readonly JiraBoardView board;
    private readonly JiraBacklogStore store = JiraHub.Backlog;
    private readonly ListView list;
    private readonly HashSet<string> collapsed = new();
    private readonly Dictionary<string, JiraSectionItem> headers = new();
    private readonly Dictionary<string, JiraSectionNote> notes = new();
    private readonly Dictionary<string, JiraCardItem> cards = new();
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer pull;
    private ObservableCollection<object> rows = new();
    private string shownPage = "";
    private string? target;
    private double pointer;

    public JiraBacklogView(JiraBoardView board)
    {
        this.board = board;
        Visibility = Visibility.Collapsed;
        Padding = new Thickness(12, 0, 12, 0);
        list = ListSupport.Create("GenericRowTemplate", ListViewSelectionMode.None);
        var style = new Style(typeof(ListViewItem)) { BasedOn = ListSupport.StretchItem };
        style.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(0)));
        list.ItemContainerStyle = style;
        list.Padding = new Thickness(8, 0, 8, 14);
        list.ItemsSource = rows;
        Ui.Named(list, L.T("Jira_Backlog", "Backlog"));
        list.ItemClick += (_, e) =>
        {
            if (e.ClickedItem is JiraCardItem card) board.OpenItem(card.Issue);
            else if (e.ClickedItem is JiraSectionItem section) Toggle(section);
        };
        list.ContainerContentChanging += (_, e) =>
        {
            if (e.ItemContainer is not ListViewItem container) return;
            container.IsTabStop = e.Item is not JiraSectionNote;
            AutomationProperties.SetHeadingLevel(container, e.Item is JiraSectionItem ? AutomationHeadingLevel.Level2 : AutomationHeadingLevel.None);
        };
        list.DragItemsStarting += (_, e) =>
        {
            if (e.Items.FirstOrDefault() is JiraCardItem card && !card.Issue.IsSubtask && !JiraMove.IsRunning(card.Issue)) JiraDrag.Begin(e.Data, card.Issue);
            else e.Cancel = true;
        };
        list.DragItemsCompleted += (_, _) => EndDrag();
        list.AllowDrop = true;
        list.DragOver += OnDragOver;
        list.DragLeave += (_, _) => Aim(null);
        list.Drop += OnDrop;
        JiraLists.OnContext(list, item => item is JiraCardItem card ? CardMenu(card) : null);
        Children.Add(list);
        pull = DispatcherQueue.CreateTimer();
        pull.Interval = TimeSpan.FromMilliseconds(16);
        pull.Tick += (_, _) =>
        {
            var step = JiraLists.Pull(pointer, list.ActualHeight);
            if (step != 0 && JiraLists.Scroller(list) is { } view) view.ChangeView(null, view.VerticalOffset + step, null, true);
        };
        Unloaded += (_, _) => EndDrag();
    }

    private static string KeyOf(long? sprint) => sprint?.ToString(System.Globalization.CultureInfo.InvariantCulture) ?? BacklogKey;

    private static string NameOf(JiraBacklogSection section) => section.Sprint?.Name ?? L.T("Jira_Backlog", "Backlog");

    public void Render(JiraBacklogPage page)
    {
        var focused = XamlRoot is { } root ? FocusManager.GetFocusedElement(root) as ListViewItem : null;
        var held = focused is null ? null : list.ItemFromContainer(focused);
        var place = held is null ? -1 : rows.IndexOf(held);
        var strength = focused?.FocusState ?? FocusState.Unfocused;

        var key = $"{page.ConnectionId}|{page.Board.Id}";
        if (key != shownPage)
        {
            shownPage = key;
            collapsed.Clear();
            headers.Clear();
            notes.Clear();
            cards.Clear();
        }
        list.CanDragItems = page.CanMove;
        var filtered = board.Filtering;
        var hide = board.OnlyMe;
        var wanted = new List<object>();
        foreach (var section in page.Sections)
        {
            var id = KeyOf(section.SprintId);
            var visible = filtered ? section.Issues.Where(board.Matches).ToList() : section.Issues;
            var open = !collapsed.Contains(id);
            var look = new JiraSectionLook(NameOf(section), section.Sprint is { } sprint ? JiraBacklogs.Dates(sprint) : null, section.Issues.Count, visible.Count, filtered,
                section.Sprint?.IsActive == true, JiraBacklogs.Counts(section.Issues), section.Sprint?.Goal, section.Truncated, open, target == id);
            if (headers.TryGetValue(id, out var header)) header.Update(look);
            else headers[id] = header = new JiraSectionItem(section.SprintId, look);
            wanted.Add(header);
            if (!open) continue;
            wanted.AddRange(visible.Select(issue => JiraBoardView.Card(cards, issue, null, hide, true)));
            var text = visible.Count > 0
                ? section.Truncated ? L.F("Jira_SectionLimit", "Showing the first {0} work items.", section.Issues.Count.ToString("N0", Fmt.Culture)) : null
                : section.Issues.Count > 0 ? L.T("Jira_NothingMatches", "Nothing here matches the filter")
                : section.Sprint is null ? L.T("Jira_BacklogEmpty", "Your backlog is empty")
                : L.T("Jira_SprintEmpty", "Plan this sprint by dragging work items here");
            if (text is null) continue;
            if (!notes.TryGetValue(id, out var note) || note.Text != text) notes[id] = note = new JiraSectionNote(section.SprintId, text);
            wanted.Add(note);
        }
        rows = JiraLists.Fill(list, rows, wanted);
        JiraBoardView.Prune(cards, page.Issues);
        if (held is not null && rows.IndexOf(held) is var now && now >= 0 && now != place) JiraLists.Focus(list, held, strength);
    }

    private void Toggle(JiraSectionItem section)
    {
        var id = KeyOf(section.Sprint);
        if (!collapsed.Remove(id)) collapsed.Add(id);
        if (store.Page is { } page) Render(page);
    }

    internal void Collapse(long? sprint)
    {
        collapsed.Add(KeyOf(sprint));
        if (store.Page is { } page) Render(page);
    }

    private MenuFlyout CardMenu(JiraCardItem card)
    {
        var issue = card.Issue;
        if (store.Page is not { CanMove: true } page) return board.Menu(issue);
        var here = page.Sections.FirstOrDefault(s => s.Issues.Any(i => i.Url == issue.Url));
        var targets = new MenuFlyoutSubItem { Text = L.T("Jira_MoveTo", "Move to"), IsEnabled = !issue.IsSubtask && !JiraMove.IsRunning(issue) };
        foreach (var section in page.Sections)
        {
            var sprint = section.SprintId;
            var name = NameOf(section);
            targets.Items.Add(Ui.MenuItem(name, () => Move(issue, sprint, name).Forget(), enabled: section != here));
        }
        return board.Menu(issue, targets, issue.IsSubtask ? new MenuFlyoutItem { Text = JiraBacklogs.SubtaskNote, IsEnabled = false } : null);
    }

    private async Task Move(JiraIssue issue, long? sprint, string name)
    {
        var moving = store.Move(issue.Key, sprint);
        board.End(issue, await moving, name);
    }

    private JiraBacklogSection? SectionAt(DragEventArgs e)
    {
        if (store.Page is not { } page) return null;
        var item = JiraLists.ContainerOf(e.OriginalSource) is { } container ? list.ItemFromContainer(container) : null;
        var y = e.GetPosition(list).Y;
        if (item is null && list.ItemsPanelRoot is ItemsStackPanel { FirstVisibleIndex: >= 0 } panel)
        {
            for (var i = panel.FirstVisibleIndex; i <= panel.LastVisibleIndex && i < rows.Count; i++)
            {
                if (list.ContainerFromIndex(i) is not ListViewItem row) continue;
                if (row.TransformToVisual(list).TransformPoint(new Windows.Foundation.Point(0, 0)).Y > y) break;
                item = rows[i];
            }
        }
        return item switch
        {
            JiraSectionItem header => page.Sections.FirstOrDefault(s => s.SprintId == header.Sprint),
            JiraSectionNote note => page.Sections.FirstOrDefault(s => s.SprintId == note.Sprint),
            JiraCardItem card => page.Sections.FirstOrDefault(s => s.Issues.Any(i => i.Url == card.Issue.Url)),
            _ => null
        };
    }

    private JiraBacklogSection? Destination(DragEventArgs e) =>
        board.Accepted(e.DataView) is { } drag && store.Page is { CanMove: true } && SectionAt(e) is { } section && section.Issues.All(i => i.Url != drag.Url) ? section : null;

    private void OnDragOver(object sender, DragEventArgs e)
    {
        pointer = e.GetPosition(list).Y;
        if (board.Accepted(e.DataView) is not null && !pull.IsRunning) pull.Start();
        e.Handled = true;
        if (Destination(e) is not { } section)
        {
            Mark(null);
            e.AcceptedOperation = DataPackageOperation.None;
            return;
        }
        e.AcceptedOperation = DataPackageOperation.Move;
        e.DragUIOverride.Caption = L.F("Jira_FollowUpMove", "Move to {0}", NameOf(section));
        e.DragUIOverride.IsGlyphVisible = false;
        Mark(KeyOf(section.SprintId));
    }

    private void Mark(string? next)
    {
        if (next == target) return;
        if (target is not null && headers.TryGetValue(target, out var old)) old.Update(old.Look with { Target = false });
        target = next;
        if (next is not null && headers.TryGetValue(next, out var header)) header.Update(header.Look with { Target = true });
    }

    private void Aim(string? next)
    {
        Mark(next);
        pull.Stop();
    }

    private void OnDrop(object sender, DragEventArgs e)
    {
        var drag = board.Accepted(e.DataView);
        var section = Destination(e);
        EndDrag();
        if (drag is null || section is null) return;
        e.Handled = true;
        var issue = store.Page?.Issues.FirstOrDefault(i => i.Url == drag.Url);
        if (issue is not null) DispatcherQueue.TryEnqueue(() => Move(issue, section.SprintId, NameOf(section)).Forget());
    }

    private void EndDrag()
    {
        Aim(null);
        board.EndDrag();
    }

    public static FrameworkElement Placeholder()
    {
        var stack = Ui.V(8);
        stack.Padding = new Thickness(20, 10, 20, 0);
        for (var section = 0; section < 2; section++)
        {
            stack.Children.Add(new Border { Height = 36, CornerRadius = new CornerRadius(8), Background = Palette.Brush("sunken") });
            for (var row = 0; row < 4; row++) stack.Children.Add(new Border { Height = 32, Margin = new Thickness(12, 0, 12, 0), CornerRadius = new CornerRadius(8), Background = Palette.Brush("text", 0.05) });
        }
        return Ui.Named(new ScrollViewer { Content = stack, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden }, L.T("Jira_LoadingBacklog", "Loading backlog"));
    }
}

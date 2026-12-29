using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using PullYard.Controls;
using PullYard.Core.Jira;
using PullYard.Services;

namespace PullYard.Views;

public sealed record JiraCardLook(
    string Key,
    string Summary,
    string Status,
    string Category,
    string? Type,
    bool IsSubtask,
    string? Priority,
    string? ParentKey,
    string? ParentSummary,
    string Labels,
    JiraChildProgress? Children,
    string? Assignee,
    string? Avatar,
    bool Busy,
    bool HideAvatar)
{
    public static JiraCardLook Of(JiraIssue issue, JiraChildProgress? children, bool busy, bool hideAvatar) => new(
        issue.Key, issue.Summary, issue.Status, issue.StatusCategory, issue.Type, issue.IsSubtask, issue.Priority,
        issue.ParentKey, issue.ParentSummary ?? issue.Parent?.Summary, string.Join('\n', issue.Labels ?? Array.Empty<string>()),
        children, issue.Assignee, issue.AssigneeAvatar, busy, hideAvatar);

    public string Spoken => $"{Key}, {Summary}, {Status}";
}

public sealed class JiraCardItem : IRowContent
{
    private readonly bool compact;

    public JiraCardItem(JiraIssue issue, JiraCardLook look, bool compact = false)
    {
        Issue = issue;
        Look = look;
        this.compact = compact;
    }

    public JiraIssue Issue { get; private set; }

    public JiraCardLook Look { get; private set; }

    public string SpokenName => Look.Spoken;

    public event Action? Changed;

    public void Update(JiraIssue issue, JiraCardLook look)
    {
        Issue = issue;
        if (look == Look) return;
        Look = look;
        Changed?.Invoke();
    }

    public UIElement BuildRow() => compact ? new JiraBacklogRow(this) : new JiraBoardCard(this);
}

public abstract class JiraCardSurface : Grid
{
    protected JiraCardItem Item { get; }

    protected JiraCardSurface(JiraCardItem item)
    {
        Item = item;
        Loaded += (_, _) =>
        {
            item.Changed -= Redraw;
            item.Changed += Redraw;
            Redraw();
        };
        Unloaded += (_, _) => item.Changed -= Redraw;
    }

    private JiraCardLook? drawn;

    protected void Redraw()
    {
        if (drawn == Item.Look) return;
        drawn = Item.Look;
        Children.Clear();
        Opacity = Item.Look.Busy ? 0.6 : 1;
        Ui.Tip(this, $"{Item.Look.Key} · {Item.Look.Summary} · {Item.Look.Status}");
        Draw(Item.Look);
        DependencyObject? parent = this;
        while (parent is not null && parent is not SelectorItem) parent = VisualTreeHelper.GetParent(parent);
        if (parent is SelectorItem container) AutomationProperties.SetName(container, Item.SpokenName);
    }

    protected abstract void Draw(JiraCardLook look);

    protected FontIcon TypeIcon(double size)
    {
        var (glyph, color) = JiraService.TypeIcon(Item.Issue);
        var icon = Ui.Glyph(glyph, size, color);
        Ui.Tip(icon, Item.Look.Type);
        return icon;
    }

    protected static TextBlock Key(JiraCardLook look, double size)
    {
        var key = Ui.Text(look.Key, size, "muted", FontWeights.SemiBold, mono: true);
        if (look.Category == "done") key.TextDecorations = Windows.UI.Text.TextDecorations.Strikethrough;
        return key;
    }

    protected static FontIcon? Priority(JiraCardLook look)
    {
        if (look.Priority is not { } priority) return null;
        var icon = Ui.Glyph("\uE7C1", 12, JiraService.PriorityColor(priority));
        Ui.Tip(icon, L.F("Jira_PriorityIs", "Priority: {0}", priority));
        return icon;
    }

    protected static FrameworkElement Face(JiraCardLook look, double size)
    {
        var name = look.Assignee ?? L.T("Jira_Unassigned", "Unassigned");
        var face = look.Assignee is null ? Ui.Glyph("\uE77B", size * 0.7, "dim") : JiraUi.Face(look.Assignee, look.Avatar, size);
        Ui.Tip(face, name);
        return face;
    }
}

public sealed class JiraBoardCard : JiraCardSurface
{
    private const int MostTags = 3;

    public JiraBoardCard(JiraCardItem item) : base(item)
    {
        Background = Palette.Brush("raised");
        BorderBrush = Palette.Brush("line");
        BorderThickness = new Thickness(1);
        CornerRadius = new CornerRadius(10);
        Padding = new Thickness(12, 10, 12, 10);
        PointerEntered += (_, _) => BorderBrush = Palette.Brush("lineStrong");
        PointerExited += (_, _) => BorderBrush = Palette.Brush("line");
        Redraw();
    }

    protected override void Draw(JiraCardLook look)
    {
        var (tags, title) = JiraBoards.SplitTitle(look.Summary);
        var chips = Ui.H(4);
        foreach (var tag in tags.Take(MostTags))
        {
            var chip = Ui.Chip(tag);
            chip.MaxWidth = 76;
            Ui.Tip(chip, tag);
            chips.Children.Add(chip);
        }
        var top = Ui.Columns(
            (TypeIcon(13), Ui.Auto),
            (Key(look, 12), Ui.Auto),
            (chips, Ui.Star),
            (look.Busy ? Ui.Spinner(14) : null, Ui.Auto),
            (Priority(look), Ui.Auto));
        top.ColumnSpacing = 6;
        top.MinHeight = 18;
        var stack = Ui.V(7, top, Ui.Text(title, 13, "text", maxLines: 3));

        if (look.ParentKey is { Length: > 0 } parent)
        {
            var row = Ui.Columns((Ui.Glyph("\uE74A", 10), Ui.Auto), (Ui.Text(parent, 12, "muted", mono: true), Ui.Auto), (Ui.Text(look.ParentSummary, 12, "muted"), Ui.Star));
            row.ColumnSpacing = 6;
            Ui.Tip(row, L.F("Jira_ParentTip", "Parent: {0} · {1}", parent, look.ParentSummary));
            stack.Children.Add(row);
        }

        if (look.Labels.Length > 0)
        {
            var labels = new WrapPanel(4) { VerticalSpacing = 4 };
            foreach (var label in look.Labels.Split('\n')) labels.Children.Add(Ui.Chip(label, "slate"));
            stack.Children.Add(labels);
        }

        FrameworkElement? progress = null;
        if (look.Children is { Total: > 0 } children)
        {
            progress = Ui.H(5, Ui.Glyph("\uE9D5", 11, children.Done == children.Total ? "green" : "muted"), Ui.Text($"{children.Done}/{children.Total}", 12, "muted"));
            Ui.Tip(progress, L.F("Jira_SubtasksDone", "{0} of {1} subtasks done", children.Done, children.Total));
        }
        var face = look.HideAvatar ? null : Face(look, 20);
        if (progress is not null || face is not null) stack.Children.Add(Ui.Columns((progress, Ui.Star), (face, Ui.Auto)));
        Children.Add(stack);
    }
}

public sealed class JiraBacklogRow : JiraCardSurface
{
    public JiraBacklogRow(JiraCardItem item) : base(item)
    {
        MinHeight = 40;
        Padding = new Thickness(12, 0, 12, 0);
        Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        Redraw();
    }

    protected override void Draw(JiraCardLook look)
    {
        var status = JiraUi.StatusPill(look.Status, look.Category);
        var row = Ui.Columns(
            (TypeIcon(13), Ui.Auto),
            (Key(look, 12.5), Ui.Auto),
            (Ui.Text(look.Summary, 13, look.Category == "done" ? "muted" : "text"), Ui.Star),
            (look.Busy ? Ui.Spinner(14) : null, Ui.Auto),
            (status, Ui.Auto),
            (Priority(look), Ui.Auto),
            (look.HideAvatar ? null : Face(look, 20), Ui.Auto));
        row.ColumnSpacing = 10;
        row.VerticalAlignment = VerticalAlignment.Center;
        Children.Add(row);
    }
}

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
using Windows.System;

namespace PullYard.Views;

public enum JiraFieldId { Assignee, Reporter, Priority, Sprint, Description }

public interface IJiraFieldHost
{
    Task Save(JiraFieldId field, Func<JiraIssue, JiraEditInfo, Task<JiraEditResult>> write, Func<JiraEditInfo, JiraEditInfo> after);
}

public sealed class JiraFieldButton : Button
{
    public JiraFieldId Field { get; }

    public JiraFieldButton(JiraFieldId field, UIElement icon, string text, string name, string change, bool busy, bool enabled, Func<Flyout, UIElement> content)
    {
        Field = field;
        Content = Ui.H(5, icon, JiraUi.MetaText(text), busy ? Ui.Spinner(10) : Ui.Glyph("\uE70D", 8, "muted"));
        JiraUi.Quiet(this, 0.05);
        CornerRadius = new CornerRadius(11);
        Padding = new Thickness(8, 3, 9, 4);
        MinHeight = 0;
        VerticalAlignment = VerticalAlignment.Center;
        IsEnabled = enabled && !busy;
        Ui.Tip(this, change);
        Ui.Named(this, $"{name}: {text}", change);
        var flyout = new Flyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
        flyout.Opening += (_, _) => flyout.Content = content(flyout);
        flyout.Closed += (_, _) =>
        {
            (flyout.Content as IDisposable)?.Dispose();
            flyout.Content = null;
        };
        Flyout = flyout;
    }
}

public static class JiraFieldChips
{
    public static WrapPanel Build(JiraIssue issue, JiraEditInfo? info, bool complete, JiraFieldId? saving, bool locked, IJiraFieldHost host)
    {
        var editor = JiraHub.Editor;
        var chips = new WrapPanel(8) { VerticalSpacing = 6 };
        void Add(JiraFieldId field, UIElement icon, string text, string name, string change, bool editable, Func<Flyout, UIElement> content) =>
            chips.Children.Add(editable ? new JiraFieldButton(field, icon, text, name, change, saving == field, !locked, content) : JiraUi.MetaChip(name, icon, JiraUi.MetaText(text)));

        var assignTo = info?.CanAssign == true;
        if (issue.Assignee is not null || complete || assignTo)
        {
            var face = string.IsNullOrEmpty(issue.AssigneeAvatar) ? Ui.Glyph("\uE77B", 11, "muted") : Ui.Avatar(issue.AssigneeAvatar, 16);
            Add(JiraFieldId.Assignee, face, issue.Assignee ?? L.T("Jira_Unassigned", "Unassigned"), L.T("Jira_Assignee", "Assignee"), L.T("Jira_ChangeAssignee", "Change assignee"), assignTo,
                flyout => new JiraPeopleList(issue, info!.Assignee, false, flyout, person => host.Save(JiraFieldId.Assignee, (i, e) => editor.Assign(i, e, person), e => e with { Assignee = person }).Forget()));
        }

        var prioritize = info?.CanPrioritize == true;
        if (issue.Priority is not null || prioritize)
            Add(JiraFieldId.Priority, Ui.Glyph("\uE7C1", 11, JiraService.PriorityColor(issue.Priority)), issue.Priority ?? L.T("Jira_NoPriority", "No priority"), L.T("Jira_Priority", "Priority"), L.T("Jira_ChangePriority", "Change priority"), prioritize,
                flyout => Priorities(info!, flyout, host));

        var report = info?.CanReport == true;
        if (report || issue.Reporter is not null && issue.Reporter != issue.Assignee)
            Add(JiraFieldId.Reporter, Ui.Glyph("\uE789", 11, "muted"), issue.Reporter ?? L.T("Jira_NoReporter", "No reporter"), L.T("Jira_Reporter", "Reporter"), L.T("Jira_ChangeReporter", "Change reporter"), report,
                flyout => new JiraPeopleList(issue, info!.Reporter, true, flyout, person =>
                {
                    if (person is not null) host.Save(JiraFieldId.Reporter, (i, e) => editor.SetReporter(i, e, person), e => e with { Reporter = person }).Forget();
                }));

        if (info is { SprintKnown: true } && (info.CanPlan || info.Sprint is not null))
            Add(JiraFieldId.Sprint, Ui.Glyph("\uE787", 11, "muted"), info.Sprint?.Name ?? L.T("Jira_Backlog", "Backlog"), L.T("Jira_Sprint", "Sprint"), L.T("Jira_ChangeSprint", "Change sprint"), info.CanPlan,
                flyout => new JiraSprintList(issue, info, flyout, host));

        if (issue.Updated is { } updated)
            chips.Children.Add(JiraUi.MetaChip(L.T("Jira_UpdatedTip", "Updated"), Ui.Glyph("\uE823", 11, "muted"), JiraUi.MetaText(Fmt.Rel(updated))));
        return chips;
    }

    private static UIElement Priorities(JiraEditInfo info, Flyout flyout, IJiraFieldHost host)
    {
        var rows = Rows();
        foreach (var option in info.Priorities)
        {
            var pick = option;
            rows.Children.Add(Row(Ui.Glyph("\uE7C1", 12, JiraService.PriorityColor(option.Name)), option.Name, null, option.Id == info.PriorityId, () =>
            {
                flyout.Hide();
                host.Save(JiraFieldId.Priority, (i, e) => JiraHub.Editor.SetPriority(i, e, pick.Id), e => e with { PriorityId = pick.Id }).Forget();
            }));
        }
        return new ScrollViewer { Content = rows, MaxHeight = 360 };
    }

    public static StackPanel Rows()
    {
        var rows = Ui.V(0);
        rows.MinWidth = 220;
        rows.XYFocusKeyboardNavigation = XYFocusKeyboardNavigationMode.Enabled;
        return rows;
    }

    public static Button Row(UIElement? icon, string text, string? note, bool current, Action pick)
    {
        var words = Ui.H(6, Ui.Text(text, 13, "text", current ? FontWeights.SemiBold : FontWeights.Normal), note is null ? null : Ui.Caption(note));
        var row = Ui.Columns((icon, Ui.Auto), (words, Ui.Star), (current ? Ui.Glyph("\uE73E", 12, "accent") : null, Ui.Auto));
        row.ColumnSpacing = 10;
        var button = JiraUi.Quiet(new Button
        {
            Content = row,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(8, 6, 8, 7)
        });
        Ui.Named(button, note is null ? text : $"{text}, {note}");
        if (current) AutomationProperties.SetItemStatus(button, L.T("Jira_Current", "Current value"));
        button.Click += (_, _) => pick();
        return button;
    }
}

public sealed class JiraPeopleList : StackPanel, IDisposable
{
    private readonly JiraIssue issue;
    private readonly JiraPerson? current;
    private readonly bool everyone;
    private readonly Flyout flyout;
    private readonly Action<JiraPerson?> pick;
    private readonly JiraPeopleSearch search;
    private readonly TextBox box = new() { PlaceholderText = L.T("Jira_SearchPeople", "Search people") };
    private readonly StackPanel rows = JiraFieldChips.Rows();
    private readonly Border busy = new() { HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 34, 0), IsHitTestVisible = false };
    private JiraPerson? me;
    private bool disposed;

    public JiraPeopleList(JiraIssue issue, JiraPerson? current, bool everyone, Flyout flyout, Action<JiraPerson?> pick)
    {
        this.issue = issue;
        this.current = current;
        this.everyone = everyone;
        this.flyout = flyout;
        this.pick = pick;
        search = new JiraPeopleSearch((query, ct) => JiraHub.Editor.SearchPeople(issue, query, current, everyone, ct));
        Width = 280;
        Spacing = 8;
        Ui.Named(box, box.PlaceholderText);
        box.TextChanged += (_, _) => Find().Forget();
        box.KeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Down || rows.Children.OfType<Button>().FirstOrDefault() is not { } first) return;
            e.Handled = true;
            first.Focus(FocusState.Keyboard);
        };
        var searching = new Grid();
        searching.Children.Add(box);
        searching.Children.Add(busy);
        Children.Add(searching);
        Children.Add(new ScrollViewer { Content = rows, MaxHeight = 320, MinHeight = 120, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
        Loaded += (_, _) => box.Focus(FocusState.Programmatic);
        Find().Forget();
    }

    public void Dispose()
    {
        disposed = true;
        search.Dispose();
    }

    private async Task Find()
    {
        if (disposed) return;
        var query = box.Text;
        busy.Child = Ui.Named(Ui.Spinner(14), L.T("Jira_Loading", "Loading…"));
        IReadOnlyList<JiraPerson>? found;
        try
        {
            me ??= await JiraHub.Editor.Me(issue);
            if (disposed || query != box.Text) return;
            found = await search.Run(query);
        }
        catch (Exception e)
        {
            if (disposed || query != box.Text) return;
            busy.Child = null;
            rows.Children.Clear();
            var text = Ui.Text(JiraConnections.Explain(e, new Uri(issue.Url).Host), 13, "red", wrap: true, select: true);
            AutomationProperties.SetLiveSetting(text, AutomationLiveSetting.Polite);
            rows.Children.Add(text);
            return;
        }
        if (disposed || found is null) return;
        busy.Child = null;
        Fill(found, query.Trim().Length == 0);
    }

    private void Fill(IReadOnlyList<JiraPerson> found, bool all)
    {
        rows.Children.Clear();
        foreach (var person in found)
        {
            var choice = person;
            rows.Children.Add(JiraFieldChips.Row(JiraUi.Face(person.DisplayName, person.Avatar, 22), person.DisplayName, person.Id == me?.Id ? L.T("Jira_YouField", "You") : null, person.Id == current?.Id, () => Pick(choice)));
        }
        if (all && !everyone) rows.Children.Add(JiraFieldChips.Row(JiraUi.Nobody(14, 22), L.T("Jira_Unassigned", "Unassigned"), null, current is null, () => Pick(null)));
        if (rows.Children.Count > 0) return;
        var none = Ui.Text(L.T("Jira_NobodyMatches", "Nobody matches"), 13, "muted");
        AutomationProperties.SetLiveSetting(none, AutomationLiveSetting.Polite);
        rows.Children.Add(none);
    }

    private void Pick(JiraPerson? person)
    {
        flyout.Hide();
        if (person?.Id != current?.Id) pick(person);
    }
}

public sealed class JiraSprintList : StackPanel, IDisposable
{
    private readonly CancellationTokenSource stop = new();

    public JiraSprintList(JiraIssue issue, JiraEditInfo info, Flyout flyout, IJiraFieldHost host)
    {
        MinWidth = 240;
        Children.Add(Ui.Named(Ui.Spinner(16), L.T("Jira_Loading", "Loading…")));
        Load(issue, info, flyout, host).Forget();
    }

    public void Dispose() => stop.Cancel();

    private async Task Load(JiraIssue issue, JiraEditInfo info, Flyout flyout, IJiraFieldHost host)
    {
        UIElement content;
        try
        {
            var sprints = await JiraHub.Editor.Sprints(issue, info.SprintBoard!.Value, stop.Token);
            var rows = JiraFieldChips.Rows();
            void Add(JiraSprint? sprint, string name, string? note) => rows.Children.Add(JiraFieldChips.Row(Ui.Glyph(sprint is null ? "\uE8FD" : "\uE787", 12), name, note, info.Sprint?.Id == sprint?.Id, () =>
            {
                flyout.Hide();
                if (info.Sprint?.Id != sprint?.Id) host.Save(JiraFieldId.Sprint, (i, e) => JiraHub.Editor.SetSprint(i, e, sprint?.Id), e => e with { Sprint = sprint }).Forget();
            }));
            foreach (var sprint in sprints) Add(sprint, sprint.Name, sprint.End is { } end ? L.F("Jira_SprintEndsNote", "ends {0}", JiraBoardView.Day(end)) : null);
            Add(null, L.T("Jira_Backlog", "Backlog"), L.T("Jira_OutOfSprint", "out of any sprint"));
            content = new ScrollViewer { Content = rows, MaxHeight = 360 };
        }
        catch (Exception e)
        {
            if (stop.IsCancellationRequested) return;
            content = Ui.Text(JiraConnections.Explain(e, new Uri(issue.Url).Host), 13, "red", wrap: true, select: true);
        }
        if (stop.IsCancellationRequested) return;
        Children.Clear();
        Children.Add(content);
        if (content is ScrollViewer { Content: StackPanel list }) (list.Children.FirstOrDefault() as Button)?.Focus(FocusState.Programmatic);
    }
}

public sealed class JiraDescriptionEditor : StackPanel
{
    private readonly JiraEditInfo started;
    private readonly Func<string, bool, Task<JiraEditResult>> save;
    private readonly Action done;
    private readonly TextBox box;
    private readonly string opened;
    private readonly Button saveButton;
    private readonly Button cancel;
    private readonly TextBlock error = Ui.Text("", 12, "red", wrap: true, select: true);
    private readonly Border conflict = new() { Visibility = Visibility.Collapsed };
    private bool saving;
    private bool locked;

    public JiraDescriptionEditor(JiraIssue issue, JiraEditInfo info, Func<string, bool, Task<JiraEditResult>> save, Action done)
    {
        started = info;
        this.save = save;
        this.done = done;
        Spacing = 8;
        var heading = Ui.Text(L.T("Jira_Description", "Description"), 12, "dim", FontWeights.SemiBold);
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
        box = Dialogs.Editor("", info.Description, 180);
        opened = box.Text;
        Ui.Named(box, heading.Text);
        box.TextChanged += (_, _) => Sync();
        box.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Enter || !Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down)) return;
            e.Handled = true;
            Save(false).Forget();
        };
        saveButton = Ui.Button(L.T("Common_Save", "Save"), () => Save(false).Forget(), accent: true, tooltip: L.T("Jira_SaveTip", "Save (Ctrl+Enter)"));
        cancel = Ui.Button(L.T("Jira_Cancel", "Cancel"), done);
        error.Visibility = Visibility.Collapsed;
        Children.Add(heading);
        Children.Add(box);
        Children.Add(Ui.Text(L.T("Jira_Formatting", "Jira formatting: *bold*, # numbered, * bullet, h3. heading"), 12, "muted", wrap: true));
        if (Uri.TryCreate(issue.Url, UriKind.Absolute, out var site) && JiraEditRules.IsCloudAddress(site))
            Children.Add(Ui.Text(L.T("Jira_FormattingLoss", "Mentions, images and panels may be lost when you save here."), 12, "amber", wrap: true));
        Children.Add(error);
        Children.Add(conflict);
        Children.Add(Ui.H(8, saveButton, cancel));
        Sync();
    }

    public bool Changed => box.Text != opened && !JiraEditRules.SameText(box.Text, started.Description);

    public bool Saving => saving;

    public bool Locked
    {
        set
        {
            locked = value;
            Sync();
        }
    }

    public bool Holds(object? element) => ReferenceEquals(element, box);

    public void FocusText() => box.Focus(FocusState.Programmatic);

    private void Sync()
    {
        box.IsReadOnly = saving;
        saveButton.IsEnabled = Changed && !saving && !locked;
        saveButton.Content = saving ? L.T("Jira_Saving", "Saving…") : L.T("Common_Save", "Save");
        cancel.IsEnabled = !saving;
    }

    private async Task Save(bool overwrite)
    {
        if (saving || locked || !Changed) return;
        saving = true;
        conflict.Visibility = Visibility.Collapsed;
        JiraUi.ShowError(error, null);
        Sync();
        var result = await save(box.Text, overwrite);
        saving = false;
        Sync();
        switch (result.Outcome)
        {
            case JiraEditOutcome.Saved:
                done();
                break;
            case JiraEditOutcome.Conflict:
                ShowConflict();
                break;
            case JiraEditOutcome.Refused:
                JiraUi.ShowError(error, result.Error);
                break;
        }
    }

    private void ShowConflict()
    {
        var text = L.T("Jira_Conflict", "Someone changed this description in Jira while you were editing.");
        var overwrite = Ui.Button(L.T("Jira_Overwrite", "Overwrite"), () => Save(true).Forget());
        var stay = Ui.Button(L.T("Jira_Cancel", "Cancel"), () =>
        {
            conflict.Visibility = Visibility.Collapsed;
            FocusText();
        });
        conflict.Child = Ui.V(8, Ui.Text(text, 13, "text", wrap: true), new WrapPanel(8,
            overwrite,
            JiraUi.CopyButton(L.T("Jira_CopyMine", "Copy My Text"), box.Text, "\uE8C8"),
            stay) { VerticalSpacing = 8 });
        conflict.Background = Palette.Brush("amber", 0.12);
        conflict.CornerRadius = new CornerRadius(8);
        conflict.Padding = new Thickness(12, 9, 12, 10);
        conflict.Visibility = Visibility.Visible;
        stay.Focus(FocusState.Programmatic);
        JiraUi.Announce(stay, text);
    }
}

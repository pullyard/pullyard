using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using PullYard.Controls;
using PullYard.Core.Git;
using PullYard.Core.Util;
using PullYard.Services;
using PullYard.ViewModels;

namespace PullYard.Views;

public sealed class WorktreePicker : StackPanel
{
    private readonly int number;
    private readonly TextBlock title = Ui.Text("", 13, "text", FontWeights.SemiBold);
    private readonly TextBlock detail = Ui.Text("", 12, "muted", mono: true);
    private readonly TextBlock note = Ui.Text("", 12, "dim", wrap: true);
    private readonly TextBlock changes = Ui.Text(L.T("Worktree_Uncommitted", "This worktree has uncommitted changes."), 12, "amber", wrap: true);
    private readonly TextBlock busy = Ui.Text(L.T("Worktree_OtherSession", "Another session works in this worktree."), 12, "amber", wrap: true);
    private readonly Button change;
    private readonly Button remove;
    private string? folder;
    private FixWorktrees? found;
    private WorktreeEntry? entry;
    private Flyout? opened;
    private int loads;
    private int checks;

    internal static WorktreePicker? Last { get; private set; }

    public FixPlace Place { get; private set; } = Preferred;

    public string? Selected => Place == FixPlace.Existing ? entry?.Path : null;

    public WorktreePicker(int number, Action<string> onRemove)
    {
        this.number = number;
        Spacing = 4;
        change = Ui.Button(L.T("Worktree_Change", "Change"), Open);
        Ui.Named(change, L.T("Worktree_ChangeName", "Change worktree"));
        remove = Ui.Button(L.T("Worktree_Remove", "Remove worktree"), () =>
        {
            if (OnDisk is { } path) onRemove(path);
        });
        var text = Ui.V(2, Ui.H(8, Ui.Text(L.T("Worktree_Label", "Worktree"), 12, "muted", FontWeights.SemiBold), title), detail);
        Children.Add(Ui.Card(Ui.Columns((text, Ui.Star), (remove, Ui.Auto), (change, Ui.Auto)), 8, "raised", 8));
        Children.Add(note);
        Children.Add(changes);
        Children.Add(busy);
        changes.Visibility = Visibility.Collapsed;
        busy.Visibility = Visibility.Collapsed;
        Last = this;
        Sync();
    }

    private static FixPlace Preferred => Settings.Shared.GetBool(Keys.AgentFixIsolatedWorktree, true) ? FixPlace.Isolated : FixPlace.Main;

    private string? OnDisk => Place switch
    {
        FixPlace.Isolated => found is { PullRequestExists: true } f ? f.PullRequestPath : null,
        FixPlace.Existing => entry?.Path,
        _ => null
    };

    public void Detach()
    {
        loads++;
        checks++;
        if (Last == this) Last = null;
    }

    public async Task Use(string? next)
    {
        var mine = ++loads;
        if (next != folder)
        {
            entry = null;
            if (Place == FixPlace.Existing) Place = Preferred;
        }
        folder = next;
        found = null;
        Sync();
        if (next is null) return;
        var loaded = await Task.Run(() => FixWorktrees.Load(next, number));
        if (mine != loads) return;
        found = loaded;
        if (Place == FixPlace.Existing)
        {
            entry = loaded.Others.FirstOrDefault(o => o.Path == entry?.Path);
            if (entry is null) Place = Preferred;
        }
        Sync();
        await Warn();
    }

    internal void Shut() => opened?.Hide();

    internal void Open()
    {
        if (folder is null) return;
        var flyout = new Flyout();
        opened = flyout;
        var content = Ui.V(4);
        content.Width = 412;

        ListView Group(IEnumerable<(FixPlace Place, WorktreeEntry? Entry)> choices)
        {
            var group = new ListView { SelectionMode = ListViewSelectionMode.None, IsItemClickEnabled = true };
            var rows = new Dictionary<object, (FixPlace Place, WorktreeEntry? Entry)>();
            foreach (var choice in choices)
            {
                var (name, line) = Describe(choice.Place, choice.Entry);
                var full = line;
                if (choice.Entry is { } listed) line = $"{Fmt.Middle(Branch(listed), 20)} · {Fmt.Middle(Fmt.HomeRelative(listed.Path), 27)}";
                else if (choice.Place == FixPlace.Main) line = Fmt.Middle(line, 48);
                var current = choice.Place == Place && choice.Entry?.Path == (Place == FixPlace.Existing ? entry?.Path : null);
                var row = Ui.Columns((Ui.V(2, Ui.Text(name, 13, "text", FontWeights.SemiBold), Ui.Text(line, 12, "muted", mono: true)), Ui.Star), (current ? Ui.Glyph("\uE73E", 13) : null, Ui.Auto));
                row.Padding = new Thickness(0, 6, 0, 6);
                var item = new ListViewItem { Content = row, HorizontalContentAlignment = HorizontalAlignment.Stretch };
                Ui.Tip(item, full);
                Ui.Named(item, current ? L.F("Worktree_Current", "{0}, {1}, selected", name, full) : $"{name}, {full}");
                rows[row] = choice;
                group.Items.Add(item);
            }
            group.ItemClick += (_, e) =>
            {
                if (!rows.TryGetValue(e.ClickedItem is ListViewItem { Content: { } inner } ? inner : e.ClickedItem, out var choice)) return;
                Choose(choice.Place, choice.Entry);
                flyout.Hide();
            };
            return group;
        }

        content.Children.Add(Group(new[] { (FixPlace.Isolated, (WorktreeEntry?)null), (FixPlace.Main, null) }));
        if (found is null) content.Children.Add(Ui.H(8, Ui.Spinner(14), Ui.Text(L.T("Common_Loading", "Loading…"), 12, "muted")));
        else if (found.Others.Count > 0)
        {
            content.Children.Add(Ui.Text(L.T("Worktree_Existing", "Existing worktrees"), 12, "dim", FontWeights.SemiBold));
            content.Children.Add(Group(found.Others.Select(o => (FixPlace.Existing, (WorktreeEntry?)o))));
        }
        flyout.Content = new ScrollViewer { Content = content, MaxHeight = 380 };
        flyout.ShowAt(change);
    }

    private void Choose(FixPlace place, WorktreeEntry? chosen)
    {
        Place = place;
        entry = chosen;
        if (place != FixPlace.Existing) Settings.Shared.Set(Keys.AgentFixIsolatedWorktree, place == FixPlace.Isolated);
        Sync();
        Warn().Forget();
    }

    private static string Branch(WorktreeEntry of) => of.Branch ?? L.T("Worktree_Detached", "detached HEAD");

    private (string Title, string Detail) Describe(FixPlace place, WorktreeEntry? of) => place switch
    {
        FixPlace.Isolated => (found is { PullRequestExists: true }
            ? L.F("Worktree_ForPR", "PR #{0} worktree", number)
            : L.F("Worktree_NewForPR", "New worktree for PR #{0}", number), L.F("Worktree_Untouched", "{0} · your checkout stays untouched", PRWorktrees.Branch(number))),
        FixPlace.Existing when of is not null => (of.Name, $"{Branch(of)} · {Fmt.HomeRelative(of.Path)}"),
        _ => (L.T("Worktree_MainCheckout", "Main checkout"), Fmt.HomeRelative(folder ?? ""))
    };

    private void Sync()
    {
        (title.Text, detail.Text) = Describe(Place, entry);
        changes.Visibility = Visibility.Collapsed;
        busy.Visibility = Visibility.Collapsed;
        remove.Visibility = OnDisk is null ? Visibility.Collapsed : Visibility.Visible;
        Ui.Tip(remove, OnDisk is { } path ? L.F("Worktree_RemoveHelp", "Check {0} for unsaved work, then remove it", Fmt.HomeRelative(path)) : null);
        if (folder is null) return;
        var where = Fmt.HomeRelative(found?.PullRequestPath ?? PRWorktrees.NewPath(folder, number));
        note.Text = Place switch
        {
            FixPlace.Isolated when found is { PullRequestExists: true } => L.F("Worktree_Reuses", "Reuses {0} on branch {1} at the pull request head. The checkout step in the prompt is replaced when it starts.", where, PRWorktrees.Branch(number)),
            FixPlace.Isolated => L.F("Worktree_Creates", "Creates {0} on branch {1} at the pull request head. The checkout step in the prompt is replaced when it starts.", where, PRWorktrees.Branch(number)),
            FixPlace.Existing when entry is { } of => L.F("Worktree_InExisting", "The agent works in {0} ({1}) and checks out the pull request branch there.", Fmt.HomeRelative(of.Path), Branch(of)),
            _ => L.F("Worktree_InMain", "The agent works right in {0} and checks out the pull request branch there.", Fmt.HomeRelative(folder))
        };
    }

    private async Task Warn()
    {
        var mine = ++checks;
        if (OnDisk is not { } path) return;
        try
        {
            busy.Text = L.T("Worktree_OtherSession", "Another session works in this worktree.");
            busy.Visibility = AppViewModel.Shared.Claude.WorksIn(path) ? Visibility.Visible : Visibility.Collapsed;
        }
        catch (Exception e)
        {
            ErrorLog.Write(e, "worktree session check failed");
            busy.Text = L.T("Worktree_OtherSessionUnchecked", "Couldn’t check whether another session works in this worktree.");
            busy.Visibility = Visibility.Visible;
        }
        var changed = await Task.Run(() => SessionWorktrees.HasChanges(path));
        if (mine != checks) return;
        changes.Text = changed is null
            ? L.T("Worktree_UncommittedUnchecked", "Couldn’t check this worktree for uncommitted changes.")
            : L.T("Worktree_Uncommitted", "This worktree has uncommitted changes.");
        changes.Visibility = changed == false ? Visibility.Collapsed : Visibility.Visible;
    }
}

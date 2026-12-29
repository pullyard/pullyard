using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using PullYard.Controls;
using PullYard.Core.Claude;
using PullYard.Core.Git;
using PullYard.Core.Util;
using PullYard.Services;
using PullYard.ViewModels;

namespace PullYard.Views;

public sealed class ComposerWorktree
{
    private static readonly Dictionary<string, Task<bool>> Known = new(StringComparer.OrdinalIgnoreCase);
    private static List<ClaudeProject>? knownFor;

    private readonly ClaudeTab tab;
    private readonly ChatSession chat;
    private readonly Action changed;
    private bool available;
    private bool dirty;
    private bool? choice;

    public FrameworkElement Status { get; }
    public bool Creating { get; private set; }

    private readonly TextBlock note = Ui.Text("", 12, "amber", wrap: true);
    private readonly StackPanel progress = Ui.H(8, Ui.Spinner(), Ui.Text(L.T("Composer_CreatingWorktree", "Creating worktree…"), 12, "muted"));

    public ComposerWorktree(ClaudeTab tab, Action changed)
    {
        this.tab = tab;
        chat = tab.Chat!;
        this.changed = changed;
        Status = Ui.V(4, progress, note);
        Update();
        Refresh().Forget();
    }

    private static Task<bool> CanCreate(string folder)
    {
        var projects = AppViewModel.Shared.Claude.Projects;
        if (!ReferenceEquals(projects, knownFor))
        {
            Known.Clear();
            knownFor = projects;
        }
        if (!Known.TryGetValue(folder, out var known)) Known[folder] = known = Task.Run(() => SessionWorktrees.CanCreate(folder));
        return known;
    }

    private bool Fresh => !chat.Items.Any(i => i is UserItem or TextItem or ToolItem);
    public bool Visible => available && (Fresh || Creating);
    public bool On => Visible && (choice ?? Settings.Shared.GetBool(Keys.AgentsUseWorktree, true));

    public async Task Refresh()
    {
        if (!Fresh) return;
        try
        {
            available = await CanCreate(tab.Folder);
            dirty = available && await Task.Run(() => SessionWorktrees.HasChanges(tab.Folder));
        }
        catch (Exception e)
        {
            ErrorLog.Write(e, "worktree availability check failed");
            available = false;
        }
        Update();
        changed();
    }

    public void Update()
    {
        progress.Visibility = Creating ? Visibility.Visible : Visibility.Collapsed;
        note.Text = L.F("Composer_WorktreeDirty", "Uncommitted changes in {0} are not in the new worktree.", tab.ProjectName);
        note.Visibility = On && dirty && !Creating ? Visibility.Visible : Visibility.Collapsed;
        Status.Visibility = progress.Visibility == Visibility.Visible || note.Visibility == Visibility.Visible ? Visibility.Visible : Visibility.Collapsed;
    }

    public FrameworkElement Toggle()
    {
        var help = L.T("Composer_WorktreeHelp", "Start this session in its own git worktree on a new claude/… branch, under .claude/worktrees");
        return Switch("\uE8B7", L.T("Composer_Worktree", "Worktree"), help, On, !Creating, on =>
        {
            choice = on;
            Settings.Shared.Set(Keys.AgentsUseWorktree, on);
            Update();
            changed();
        });
    }

    public static ToggleButton Switch(string glyph, string text, string help, bool on, bool enabled, Action<bool> pick)
    {
        var b = new ToggleButton
        {
            Content = Ui.H(4, Ui.Glyph(glyph, 11, on ? "text" : "muted"), Ui.Text(text, 12, on ? "text" : "muted")),
            IsChecked = on,
            IsEnabled = enabled,
            Padding = new Thickness(6, 2, 6, 2),
            BorderThickness = new Thickness(0)
        };
        b.Resources["ToggleButtonBackground"] = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        b.Resources["ToggleButtonBackgroundChecked"] = Palette.Brush("accent", 0.18);
        b.Resources["ToggleButtonBackgroundCheckedPointerOver"] = Palette.Brush("accent", 0.26);
        b.Resources["ToggleButtonBackgroundCheckedPressed"] = Palette.Brush("accent", 0.3);
        b.Click += (_, _) => pick(b.IsChecked == true);
        Ui.Tip(b, help);
        Ui.Named(b, text, help);
        return b;
    }

    public async Task<bool> Start(string text, IReadOnlyList<ChatImage> images, string draft = "", IReadOnlyList<ChatImage>? draftImages = null)
    {
        if (Creating) return false;
        Creating = true;
        Update();
        changed();
        var workspace = AppViewModel.Shared.Claude;
        try
        {
            var (title, worktree) = await Task.Run(async () =>
            {
                var name = await SessionTitler.Title(text, tab.ConfigDir);
                return (name, await SessionWorktrees.Create(tab.Folder, name));
            });
            if (!workspace.Tabs.Contains(tab)) return true;
            var moved = workspace.MoveToFolder(tab, worktree.WorkFolder, title, text, images, draft, draftImages);
            if (worktree.Warning is { } warning) moved.Chat?.Notice(WorktreeDialogs.HookText(warning), false);
            return true;
        }
        catch (Exception e)
        {
            choice = false;
            chat.Notice(L.F("Composer_WorktreeFailed", "Couldn’t create a worktree: {0}", e.Message), true);
            return false;
        }
        finally
        {
            Creating = false;
            Update();
            changed();
        }
    }

    internal void Preview(bool creating, bool uncommitted)
    {
        available = true;
        dirty = uncommitted;
        choice = true;
        Creating = creating;
        Update();
        changed();
    }
}

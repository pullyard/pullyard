using Microsoft.UI.Dispatching;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using PullYard.Controls;
using PullYard.Core.Claude;
using PullYard.Core.Git;
using PullYard.Core.Util;
using PullYard.Services;
using PullYard.ViewModels;

namespace PullYard.Views;

public static class WorktreeDialogs
{
    private static ClaudeWorkspace Ws => AppViewModel.Shared.Claude;

    public static string OnlyOursText => L.T("Worktree_OnlyOurs", "PullYard removes only worktrees under .claude/worktrees.");

    public static WorktreeUse Use()
    {
        var queue = DispatcherQueue.GetForCurrentThread();
        return new WorktreeUse
        {
            SessionOpen = path => OnUi(queue, () => Ws.WorksIn(path)),
            IsProject = path => (Settings.Shared.GetObject<Dictionary<string, string>>(Keys.LocalRepoPaths) ?? new()).Values.Any(p => WorktreePaths.Same(p, path)),
            Release = path => OnUi(queue, () =>
            {
                Ws.ReleaseGit(path);
                return true;
            })
        };
    }

    private static Task<T> OnUi<T>(DispatcherQueue queue, Func<T> read)
    {
        if (queue.HasThreadAccess) return Task.FromResult(read());
        var done = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        var queued = queue.TryEnqueue(() =>
        {
            try
            {
                done.SetResult(read());
            }
            catch (Exception e)
            {
                done.SetException(e);
            }
        });
        if (!queued) done.SetException(new IOException("The window is closing"));
        return done.Task;
    }

    private static string Names(IReadOnlyList<string> names, int shown)
    {
        var text = string.Join(", ", names.Take(shown));
        return names.Count > shown ? L.F("Worktree_AndMore", "{0} and {1} more", text, names.Count - shown) : text;
    }

    public static List<string> Lines(WorktreeReport r)
    {
        var lines = new List<string>();
        if (r.Changed.Count == 1) lines.Add(L.F("Worktree_ChangedOne", "1 changed file is not committed: {0}", r.Changed[0]));
        else if (r.Changed.Count > 1) lines.Add(L.F("Worktree_ChangedMany", "{0} changed files are not committed: {1}", r.Changed.Count, Names(r.Changed, 5)));
        if (!r.FingerprintComplete && r.HasChanges) lines.Add(L.T("Worktree_TooMany", "There are too many files to delete them safely here. Commit, move or delete them first."));
        if (r.Operation is { } op) lines.Add(L.F("Worktree_Unfinished", "A {0} is not finished.", op));
        if (r.Ignored.Count > 0) lines.Add(L.F("Worktree_IgnoredFiles", "Ignored files will be deleted too: {0}", Names(r.Ignored, 3)));
        if (r.BuildFiles) lines.Add(L.T("Worktree_BuildFiles", "Build files will be deleted too."));
        if (r.Branch is { } branch)
        {
            if (r.OwnCommits == 1) lines.Add(L.F("Worktree_OwnOne", "The branch {0} has 1 commit that is nowhere else. The branch stays.", branch));
            else if (r.OwnCommits > 1) lines.Add(L.F("Worktree_OwnMany", "The branch {0} has {1} commits that are nowhere else. The branch stays.", branch, r.OwnCommits));
            else if (r.DeletesBranch) lines.Add(L.F("Worktree_BranchGoes", "The branch {0} is deleted; its commits are in other branches or on the remote.", branch));
            else lines.Add(L.F("Worktree_BranchStays", "The branch {0} stays.", branch));
        }
        else if (r.SavedBranch is { } saved)
        {
            lines.Add(r.OwnCommits == 1
                ? L.F("Worktree_LooseOne", "1 commit is on no branch. It is saved as {0}.", saved)
                : L.F("Worktree_LooseMany", "{0} commits are on no branch. They are saved as {1}.", r.OwnCommits, saved));
        }
        var earlier = string.Join(", ", r.SavedLostBranches);
        if (r.LostTips.Count > 1)
            lines.Add(L.F("Worktree_EarlierBranches", "{0} earlier commits from this worktree are on no branch. They are saved as {1} branches: {2}.", r.LostCommits.Count, r.LostTips.Count, earlier));
        else if (r.LostTips.Count == 1)
            lines.Add(r.LostCommits.Count == 1
                ? L.F("Worktree_EarlierOne", "1 earlier commit from this worktree is on no branch. It is saved as {0}.", earlier)
                : L.F("Worktree_EarlierMany", "{0} earlier commits from this worktree are on no branch. They are saved as {1}.", r.LostCommits.Count, earlier));
        if (r.Stashes == 1) lines.Add(L.T("Worktree_StashOne", "1 stash made on this branch stays in the repository."));
        else if (r.Stashes > 1) lines.Add(L.F("Worktree_StashMany", "{0} stashes made on this branch stay in the repository.", r.Stashes));
        lines.Add(L.T("Worktree_SessionStays", "The session stays in the list and can be read, but not continued."));
        lines.Add(L.T("Worktree_MainStays", "Your main checkout is not touched."));
        return lines;
    }

    public static string HookText(string problem) => L.F("Worktree_HookFailed", "The worktree is ready, but the repository’s post-checkout hook failed: {0}", problem);

    public static string BlockText(WorktreeReport r) => r.Block switch
    {
        WorktreeBlock.OpenSession => L.T("Worktree_BlockOpen", "An open session works in this worktree. Close it first."),
        WorktreeBlock.InUse => L.F("Worktree_BlockInUse", "Another program is using {0}.", r.Path),
        WorktreeBlock.Locked when r.BlockDetail.Length == 0 => L.T("Worktree_BlockLockedPlain", "The worktree is locked."),
        WorktreeBlock.Locked => L.F("Worktree_BlockLocked", "The worktree is locked: {0}", r.BlockDetail),
        WorktreeBlock.Submodules => L.T("Worktree_BlockSubmodules", "This worktree has submodules. Remove it with git after checking them."),
        WorktreeBlock.NestedRepository => L.F("Worktree_BlockNested", "Another repository or worktree is inside: {0}. Move or remove it first.", r.BlockDetail),
        WorktreeBlock.TooManyCommits => L.F("Worktree_BlockCommits", "{0} separate lines of earlier commits from this worktree are on no branch. That is too many to save as branches here. Save the ones you need with git and remove the worktree with git.", r.BlockDetail),
        _ => OnlyOursText
    };

    private static string Plain(string detail) => detail.Trim().TrimEnd('.');

    private static string CheckFailed(string detail) => detail.Contains(GitResult.Missing, StringComparison.Ordinal)
        ? L.T("Worktree_NoGit", "Git was not found, so the worktree could not be checked. Install Git and try again. Nothing was deleted.")
        : L.F("Worktree_CheckFailed", "Couldn’t check {0}. Nothing was deleted.", Plain(detail));

    private static string FailureText(RemovalResult r, string path)
    {
        var text = r.Outcome switch
        {
            RemovalOutcome.CheckFailed => CheckFailed(r.Detail),
            RemovalOutcome.Changed => L.F("Worktree_ChangedMeanwhile", "Files in {0} changed in the meantime. Nothing was deleted.", path),
            RemovalOutcome.SaveFailed => L.F("Worktree_SaveFailed", "The commits could not be saved on a branch: {0}. Nothing was deleted.", Plain(r.Detail)),
            RemovalOutcome.LinkFailed => L.F("Worktree_LinkFailed", "The link {0} points outside the worktree and could not be removed. The worktree stays.", r.Detail),
            RemovalOutcome.InUse => L.F("Worktree_BlockInUse", "Another program is using {0}.", r.Detail),
            RemovalOutcome.RenameStuck => L.F("Worktree_RenameStuck", "Another program is using the worktree, so its folder kept a temporary name. Rename it back:\n{0}", r.Detail),
            RemovalOutcome.FilesLeft => L.F("Worktree_FilesLeft", "Some files in {0} are still in use. Close the program that uses them and delete the folder.", r.Detail),
            _ => L.F("Worktree_NotRemoved", "The worktree was not removed: {0}", r.Detail)
        };
        var saved = string.Join(", ", new[] { r.SavedBranch }.OfType<string>().Concat(r.SavedLostBranches));
        return saved.Length > 0 ? text + "\n" + L.F("Worktree_SavedAs", "Its commits are saved as {0}.", saved) : text;
    }

    public static async Task<bool> Remove(XamlRoot? root, string path, GitRunner? git = null)
    {
        if (root is null) return false;
        var name = Path.GetFileName(path.TrimEnd('\\', '/'));
        var use = Use();
        var body = Ui.V(8);
        body.MinHeight = 120;
        var removed = false;
        var busy = false;
        var closed = false;
        WorktreeReport? report = null;
        var d = Dialogs.Create(root, L.F("Worktree_RemoveTitle", "Remove the worktree “{0}”?", name), body, maxWidth: 620);

        void Show(IEnumerable<UIElement> rows, string primary, string close, bool destructive = false)
        {
            body.Children.Clear();
            body.Children.Add(Ui.Text(path, 12, "muted", wrap: true, mono: true, select: true));
            foreach (var row in rows) body.Children.Add(row);
            d.PrimaryButtonText = primary;
            d.CloseButtonText = close;
            d.DefaultButton = primary.Length == 0 || destructive ? ContentDialogButton.Close : ContentDialogButton.Primary;
            if (primary.Length > 0) d.PrimaryButtonStyle = destructive ? DestructiveStyle(d) : (Style)Application.Current.Resources["AccentButtonStyle"];
        }

        void Wait(string text) => Show(new UIElement[] { Ui.H(8, Ui.Spinner(), Ui.Text(text, 13, "muted")) }, "", L.T("Common_Cancel", "Cancel"));

        void Fail(string text) => Show(new UIElement[] { Ui.Text(text, 13, "red", wrap: true, select: true) }, L.T("Worktree_TryAgain", "Try Again"), L.T("Common_Close", "Close"));

        void Present(WorktreeReport r, string? note = null)
        {
            report = null;
            if (r.Block is not null)
            {
                Show(new UIElement[] { Ui.Text(BlockText(r), 13, "amber", wrap: true) }, "", L.T("Common_Close", "Close"));
                return;
            }
            var rows = new List<UIElement>();
            if (note is not null) rows.Add(Ui.Text(note, 13, "amber", wrap: true));
            rows.AddRange(Lines(r).Select(l => (UIElement)Ui.Text(l, 13, "text", wrap: true, select: true)));
            if (r.HasChanges && !r.FingerprintComplete)
            {
                Show(rows, "", L.T("Worktree_Keep", "Keep Worktree"));
                return;
            }
            report = r;
            if (r.HasChanges) Show(rows, L.T("Worktree_DeleteChanges", "Delete Changes Too"), L.T("Worktree_Keep", "Keep Worktree"), destructive: true);
            else Show(rows, L.T("Worktree_RemoveButton", "Remove Worktree"), L.T("Common_Cancel", "Cancel"));
        }

        async Task Check(string? note = null)
        {
            report = null;
            Wait(L.T("Worktree_Checking", "Checking for unsaved work…"));
            try
            {
                var found = await Task.Run(() => WorktreeSafety.Inspect(path, use, git));
                if (!closed) Present(found, note);
            }
            catch (Exception e)
            {
                Fail(CheckFailed(e.Message));
            }
        }

        async Task Delete(WorktreeReport seen)
        {
            busy = true;
            report = null;
            Wait(L.T("Worktree_RemovingNow", "Removing the worktree…"));
            RemovalResult result;
            try
            {
                result = await Task.Run(() => WorktreeRemoval.Remove(seen, seen.HasChanges, use, git));
            }
            catch (Exception e)
            {
                result = new RemovalResult(RemovalOutcome.GitFailed, e.Message);
            }
            busy = false;
            if (result.Removed)
            {
                removed = true;
                d.Hide();
            }
            else if (result is { Outcome: RemovalOutcome.Blocked, Report: { } blocked }) Present(blocked);
            else if (result.Outcome == RemovalOutcome.Changed) await Check(FailureText(result, path));
            else if (result.Outcome == RemovalOutcome.FilesLeft)
            {
                removed = true;
                Show(new UIElement[] { Ui.Text(FailureText(result, path), 13, "amber", wrap: true, select: true) }, "", L.T("Common_Close", "Close"));
            }
            else Fail(FailureText(result, path));
        }

        d.PrimaryButtonClick += (_, args) =>
        {
            args.Cancel = true;
            if (busy) return;
            if (report is { } seen) Delete(seen).Forget();
            else Check().Forget();
        };
        d.Closing += (_, args) =>
        {
            if (busy) args.Cancel = true;
        };
        d.Closed += (_, _) => closed = true;
        Check().Forget();
        await Dialogs.ShowAsync(d);
        if (removed) await Ws.ReloadProjects();
        return removed;
    }

    private static Style DestructiveStyle(ContentDialog d)
    {
        Ui.FillResources(d.Resources, "red", accentOnly: true);
        return (Style)Application.Current.Resources["AccentButtonStyle"];
    }

    public static async Task List(XamlRoot? root, string project, GitRunner? git = null)
    {
        while (root is not null)
        {
            string? chosen = null;
            var closed = false;
            var body = Ui.V(10, Ui.H(8, Ui.Spinner(), Ui.Text(L.T("Common_Loading", "Loading…"), 13, "muted")));
            var d = Dialogs.Create(root, L.T("Worktree_ListTitle", "Worktrees"), new ScrollViewer { Content = body, MaxHeight = 520 }, close: L.T("Common_Close", "Close"), maxWidth: 720);
            d.Closed += (_, _) => closed = true;

            async Task Fill()
            {
                var use = Use();
                try
                {
                    var entries = await Task.Run(() => WorktreeSafety.Removable(project, use, git));
                    if (closed) return;
                    body.Children.Clear();
                    if (entries.Count == 0) body.Children.Add(Ui.Text(L.T("Worktree_ListEmpty", "This project has no worktrees that PullYard can remove."), 13, "muted", wrap: true));
                    foreach (var entry in entries)
                    {
                        var path = entry.Path;
                        var state = Ui.Text("…", 12, "dim");
                        var last = Ws.AllSessions.Where(s => WorktreePaths.Locate(s.Cwd) is { } place && string.Equals(WorktreePaths.Clean(place.Path), path, StringComparison.OrdinalIgnoreCase))
                            .Select(s => (DateTimeOffset?)s.Modified).Max();
                        var remove = Ui.Button(L.T("Worktree_RemoveMenu", "Remove Worktree…"), () =>
                        {
                            chosen = path;
                            d.Hide();
                        });
                        var shown = Ui.Text(Fmt.Middle(Fmt.HomeRelative(path), 58), 12, "dim", mono: true);
                        Ui.Tip(shown, path);
                        Ui.Named(shown, path);
                        var details = Ui.V(2,
                            Ui.H(8, Ui.Text(entry.Name, 13, "text", FontWeights.SemiBold), state, last is { } at ? Ui.Caption(L.F("Worktree_LastSession", "Last session {0}", Fmt.Rel(at)), "dim") : null),
                            Ui.Text(entry.Branch ?? L.T("Worktree_Detached", "detached HEAD"), 12, "muted", mono: true),
                            shown);
                        body.Children.Add(Ui.Card(Ui.Columns((details, Ui.Star), (remove, Ui.Auto)), 8, "raised", 10));
                        Describe(path, state).Forget();
                    }
                }
                catch (Exception e)
                {
                    if (closed) return;
                    body.Children.Clear();
                    body.Children.Add(Ui.Text(e.Message, 13, "red", wrap: true, select: true));
                }
            }

            async Task Describe(string path, TextBlock state)
            {
                try
                {
                    state.Text = await Task.Run(() => SessionWorktrees.Changed(path, git)) ? L.T("Worktree_HasChanges", "changed files") : L.T("Worktree_Clean", "clean");
                }
                catch (GitException)
                {
                    state.Text = L.T("Worktree_Unknown", "couldn’t check");
                }
            }

            Fill().Forget();
            await Dialogs.ShowAsync(d);
            if (chosen is null) return;
            await Remove(root, chosen, git);
        }
    }

    public static MenuFlyoutItem? MenuItem(ClaudeSessionInfo session, Func<XamlRoot?> root)
    {
        var place = WorktreePaths.Locate(session.Cwd);
        if (place is null)
        {
            if (!File.Exists(Path.Combine(session.Cwd, ".git"))) return null;
            var off = Ui.MenuItem(L.T("Worktree_RemoveMenu", "Remove Worktree…"), () => { }, "\uE74D", enabled: false);
            Ui.Tip(off, OnlyOursText);
            return off;
        }
        var item = Ui.MenuItem(L.T("Worktree_RemoveMenu", "Remove Worktree…"), () => Remove(root(), place.Path).Forget(), "\uE74D", enabled: Directory.Exists(place.Path));
        if (item.IsEnabled) Verify(item, place).Forget();
        else Ui.Tip(item, OnlyOursText);
        return item;
    }

    private static async Task Verify(MenuFlyoutItem item, WorktreePlace place)
    {
        var use = Use();
        try
        {
            if (await Task.Run(async () => WorktreeList.Find(await WorktreeSafety.Removable(place.Root, use), place.Path) is not null)) return;
        }
        catch (Exception e) when (e is GitException or IOException or UnauthorizedAccessException)
        {
            return;
        }
        item.IsEnabled = false;
        Ui.Tip(item, OnlyOursText);
    }
}

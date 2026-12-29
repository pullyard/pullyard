using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using PullYard.Core.Api;
using PullYard.Core.Claude;
using PullYard.Core.Git;
using PullYard.Core.Util;
using PullYard.ViewModels;
using PullYard.Views;

namespace PullYard.Services;

public static class AgentTour
{
    public static async Task Run(XamlRoot root, Func<string, Task> shot, Func<string, int, Task> step, Action<string> fail)
    {
        var app = AppViewModel.Shared;
        var ws = app.Claude;
        var before = ws.SelectedTab;
        var home = Path.Combine(Path.GetTempPath(), "PullYard", "tour-" + Guid.NewGuid().ToString("N")[..8]);
        var repo = Path.Combine(home, "web-app");
        var saved = new[] { Keys.AgentsUseWorktree, Keys.AgentsAutoSendNow, Keys.AgentFixIsolatedWorktree }.ToDictionary(k => k, k => Settings.Shared.Contains(k) ? Settings.Shared.GetBool(k, false) : (bool?)null);
        ClaudeTab? tab = null;

        async Task Dialog(string name, Task shown, params string[] texts)
        {
            await step(name, 200);
            if (!await Until(() => OpenDialog(root) is { } d && texts.All(t => Shows(d, t)))) fail($"{name}: did not show {string.Join(" and ", texts)}");
            await shot(name);
            OpenDialog(root)?.Hide();
            await Task.WhenAny(shown, Task.Delay(5000));
            await step("close", 500);
        }

        try
        {
            Settings.Shared.Set(Keys.AgentsUseWorktree, true);
            Settings.Shared.Set(Keys.AgentsAutoSendNow, false);
            await Task.Run(() => Prepare(repo));
            var clean = await Task.Run(() => SessionWorktrees.Create(repo, "Tidy search styles"));
            var changed = await Task.Run(() => SessionWorktrees.Create(repo, "Cancel stale searches"));
            await Task.Run(() => Change(changed.Path));
            File.WriteAllText(Path.Combine(repo, "search.ts"), "export const delay = 250;\n");

            app.Section = Section.Claude;
            tab = new ClaudeTab(repo, ClaudeTabKind.Chat, "New session", "", ws.GitFor(repo), null);
            ws.Tabs.Add(tab);
            ws.SelectedTab = tab;
            var ready = await Until(() => ChatView.Last is { } v && v.Worktree.Visible && v.Worktree.Status.Visibility == Visibility.Visible);
            if (!ready) fail("21a-worktree-toggle: the worktree switch did not appear");
            await step("21a-worktree-toggle", 1500);
            await shot("21a-worktree-toggle");
            ChatView.Last?.Worktree.Preview(true, true);
            await step("21b-worktree-creating", 500);
            await shot("21b-worktree-creating");
            ChatView.Last?.Worktree.Preview(false, true);

            await Dialog("21c-worktree-remove-clean", WorktreeDialogs.Remove(root, clean.Path), "Your main checkout is not touched.");
            await Dialog("21d-worktree-remove-changes", WorktreeDialogs.Remove(root, changed.Path), "1 changed file is not committed", ".env", "1 commit that is nowhere else", "1 stash");
            await Dialog("21e-worktree-check-failed", WorktreeDialogs.Remove(root, changed.Path, new GitRunner { Program = Path.Combine(home, "missing-git") }), "Git was not found", "Nothing was deleted.");
            await Dialog("21f-worktrees-list", WorktreeDialogs.List(root, repo), clean.Name, changed.Name, "clean");

            var chat = tab.Chat!;
            chat.Running = true;
            chat.Busy = true;
            chat.TurnStartedAt = DateTimeOffset.Now;
            chat.Items.Add(new UserItem("tour1", "Searching quickly shows results for an older query. Cancel stale requests.", Array.Empty<ChatImage>()));
            chat.Items.Add(new TextItem("tour2", false, "I’ll read the search hook first, then cancel the request that is no longer needed.") { Finalized = true });
            chat.MarkAllDirty();
            chat.Send("Keep the delay at 250 ms.");
            await step("22a-send-now-queued", 2500);
            await shot("22a-send-now-queued");
            foreach (var id in chat.QueuedIds) chat.CancelQueued(id);
            Settings.Shared.Set(Keys.AgentsAutoSendNow, true);
            ChatView.Last?.UpdateComposer();
            await step("22b-auto-send-now", 1500);
            await shot("22b-auto-send-now");
            await Fix(root, repo, clean, changed, shot, step, fail);
        }
        catch (Exception e)
        {
            fail("agents: " + e);
        }
        finally
        {
            OpenDialog(root)?.Hide();
            if (tab is not null) ws.Close(tab);
            if (before is not null && ws.Tabs.Contains(before)) ws.SelectedTab = before;
            foreach (var (key, value) in saved)
            {
                if (value is { } v) Settings.Shared.Set(key, v);
                else Settings.Shared.Remove(key);
            }
            ws.ReleaseGit(home);
            await Task.Run(() => Discard(home));
        }
        await step("agents closed", 500);
    }

    private static async Task Fix(XamlRoot root, string repo, SessionWorktree clean, SessionWorktree changed, Func<string, Task> shot, Func<string, int, Task> step, Action<string> fail)
    {
        if (AppViewModel.Shared.Api is not { } api) return;
        var ws = AppViewModel.Shared.Claude;
        var projects = ws.Projects;
        var target = Settings.Shared.GetString(Keys.ClaudeTarget);
        var folders = Settings.Shared.GetObject<Dictionary<string, string>>(Keys.LocalRepoPaths);
        var item = new ItemRef(new RepoRef("acme", "web-app"), 31);
        var tabs = new[]
        {
            new ClaudeTab(clean.Path, ClaudeTabKind.Chat, "Tidy search styles", "tour-idle", ws.GitFor(clean.Path), null),
            new ClaudeTab(repo, ClaudeTabKind.Terminal, "Dev server", "tour-terminal", ws.GitFor(repo), null)
        };
        var shown = Task.CompletedTask;

        async Task Expect(string name, params string[] texts)
        {
            if (!await Until(() => texts.All(t => VisualTreeHelper.GetOpenPopupsForXamlRoot(root).Any(p => p.Child is { } child && Shows(child, t))))) fail($"{name}: did not show {string.Join(" and ", texts)}");
        }

        try
        {
            await Git(repo, "remote", "add", "origin", "https://github.com/acme/web-app.git");
            Settings.Shared.Set(Keys.ClaudeTarget, nameof(ClaudeTarget.App));
            Settings.Shared.Set(Keys.AgentFixIsolatedWorktree, true);
            LocalRepoStore.Save(item.Repo, repo);
            foreach (var tab in tabs) ws.Tabs.Add(tab);
            tabs[0].Chat!.Running = true;
            var thread = new ReviewThread { Id = "tour-thread", Path = "search.ts", Line = 1 };
            thread.Comments.Items = new List<ThreadComment> { new() { Id = "tour-comment", Author = new Actor { Login = "kim-park" }, Body = "Please cancel the older request here." } };
            var pr = new PullRequestDetail
            {
                Id = "tour-fix", Number = item.Number, Title = "Cancel stale search requests", Url = "https://github.com/acme/web-app/pull/31", State = "OPEN",
                HeadRefName = "cancel-stale-requests", BaseRefName = "main", HeadRefOid = new string('a', 40), HeadRepository = new RepoName { NameWithOwner = item.Repo.Full }
            };
            pr.ReviewThreads.Items = new List<ReviewThread> { thread };
            shown = Dialogs.FixWithClaude(root, new PRDetailViewModel(item, new GitHubPRBackend(api), null) { Pr = pr });
            await step("24a-fix-existing-session", 200);
            if (!await Until(() => FixDestination.Last is not null && WorktreePicker.Last is not null)) fail("24a-fix-existing-session: the sheet did not open");
            FixDestination.Last?.Show(true);
            await Until(() => !ws.LoadingProjects);
            ws.Projects = new List<ClaudeProject>
            {
                new() { Id = repo, Path = repo, Sessions = { new ClaudeSessionInfo { Id = "tour-past", Title = "Keep filters in the link", Cwd = repo, Modified = DateTimeOffset.Now.AddDays(-2) } } }
            };
            await Expect("24a-fix-existing-session", "Tidy search styles", "Dev server", "Recent in web-app", "Keep filters in the link", "It keeps its own folder and mode.");
            FixDestination.Last?.StartBringIntoView();
            await step("24a-fix-existing-session settled", 700);
            await shot("24a-fix-existing-session");

            FixDestination.Last?.Show(false);
            await Expect("24b-fix-worktree-picker", "New worktree for PR #31");
            WorktreePicker.Last?.StartBringIntoView();
            await step("24b-fix-worktree-picker", 700);
            WorktreePicker.Last?.Open();
            await Expect("24b-fix-worktree-picker", "Main checkout", "Existing worktrees", clean.Name, changed.Name);
            await shot("24b-fix-worktree-picker");
        }
        finally
        {
            WorktreePicker.Last?.Shut();
            OpenDialog(root)?.Hide();
            await Task.WhenAny(shown, Task.Delay(5000));
            foreach (var tab in tabs)
                if (ws.Tabs.Contains(tab)) ws.Close(tab);
            ws.Projects = projects;
            if (target is null) Settings.Shared.Remove(Keys.ClaudeTarget);
            else Settings.Shared.Set(Keys.ClaudeTarget, target);
            if (folders is null) Settings.Shared.Remove(Keys.LocalRepoPaths);
            else Settings.Shared.Set(Keys.LocalRepoPaths, folders);
        }
    }

    private static async Task Git(string dir, params string[] args)
    {
        var all = new[] { "-c", "user.name=Demo", "-c", "user.email=demo@example.com", "-c", "commit.gpgsign=false" }.Concat(args).ToArray();
        var r = await GitRunner.Shared.Run(dir, all);
        if (!r.Ok) throw new GitException($"git {args[0]} failed: {r.Reason}");
    }

    private static async Task Prepare(string repo)
    {
        Directory.CreateDirectory(repo);
        await Git(repo, "init", "--quiet", "-b", "main");
        File.WriteAllText(Path.Combine(repo, ".gitignore"), ".env\nnode_modules/\n");
        File.WriteAllText(Path.Combine(repo, "search.ts"), "export const delay = 300;\n");
        await Git(repo, "add", ".");
        await Git(repo, "commit", "--quiet", "-m", "Search");
    }

    private static async Task Change(string path)
    {
        var file = Path.Combine(path, "search.ts");
        File.WriteAllText(file, "export const delay = 100;\n");
        await Git(path, "stash", "push", "--quiet");
        File.WriteAllText(file, "export const delay = 200;\n");
        await Git(path, "commit", "--quiet", "-am", "Shorter delay");
        File.WriteAllText(file, "export const delay = 250;\n");
        File.WriteAllText(Path.Combine(path, ".env"), "SEARCH_URL=http://localhost\n");
        Directory.CreateDirectory(Path.Combine(path, "node_modules", "vite"));
        File.WriteAllText(Path.Combine(path, "node_modules", "vite", "index.js"), "");
    }

    private static void Discard(string home)
    {
        try
        {
            foreach (var f in Directory.EnumerateFiles(home, "*", SearchOption.AllDirectories)) File.SetAttributes(f, FileAttributes.Normal);
            Directory.Delete(home, true);
        }
        catch (Exception e)
        {
            ErrorLog.Write(e, "tour repository was not deleted");
        }
    }

    private static ContentDialog? OpenDialog(XamlRoot root) =>
        VisualTreeHelper.GetOpenPopupsForXamlRoot(root).Select(p => p.Child).OfType<ContentDialog>().FirstOrDefault();

    private static async Task<bool> Until(Func<bool> ready)
    {
        for (var i = 0; i < 100; i++)
        {
            if (ready()) return true;
            await Task.Delay(100);
        }
        return ready();
    }

    private static bool Shows(DependencyObject node, string text)
    {
        if (node is UIElement { Visibility: Visibility.Collapsed }) return false;
        if (node is TextBlock block && block.Text.Contains(text, StringComparison.Ordinal)) return true;
        var count = VisualTreeHelper.GetChildrenCount(node);
        for (var i = 0; i < count; i++)
            if (Shows(VisualTreeHelper.GetChild(node, i), text)) return true;
        return false;
    }
}

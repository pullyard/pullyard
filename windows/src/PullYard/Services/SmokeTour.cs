using System.Reflection;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using PullYard.Core;
using PullYard.Core.Api;
using PullYard.Core.Claude;
using PullYard.Core.Jira;
using PullYard.Core.Shell;
using PullYard.Core.Stacks;
using PullYard.Core.Util;
using PullYard.Controls;
using PullYard.ViewModels;
using PullYard.Views;

namespace PullYard.Services;

public static class SmokeTour
{
    private const string JiraName = "Acme";
    private const string JiraHost = "acme.atlassian.net";
    private const string JiraEmail = "alex@example.com";
    private const string JiraKey = "WEB-42";

    private static string LogPath => Path.Combine(AppInfo.DataDirectory, "tour.log");

    private static void Log(string text)
    {
        try
        {
            File.AppendAllText(LogPath, $"{DateTimeOffset.Now:HH:mm:ss.fff} {text}\n");
        }
        catch
        {
        }
    }

    public static async Task Run(MainWindow window)
    {
        var app = AppViewModel.Shared;
        try
        {
            Place(window);
            Log("start");
            DiagnosticsService.SetRecording(true);
            await Step("launch", 9000);
            if (app.Phase != Phase.LoggedIn)
            {
                Log($"phase {app.Phase}");
                await Step("login view", 3000);
                Finish(0);
                return;
            }
            await Shot("01-review-requests");
            var pr = app.DetailRoot;
            Log($"detail {pr?.Key ?? "none"}");
            await Step("pr conversation", 9000);
            await Shot("03-pr-conversation");
            if (ShortLink.Of(pr) is { } shortLink)
            {
                ShellView.CopyShortLink(shortLink);
                await Step("short link", 300);
                await Shot("03b-pr-short-link");
                await Step("short link toast", 1500);
            }
            var root = window.Content.XamlRoot;
            string? blameRef = null;
            string? blamePath = null;
            if (pr is { Kind: RouteKind.PullRequest, Item: { } item } && app.PrModel(item) is { } model)
            {
                model.Tab = PRTab.Files;
                await Step("pr files", 12000);
                await Shot("04-pr-files");
                blameRef = model.Pr?.HeadRefOid;
                blamePath = model.Files.Where(f => f.Status == "modified" && !f.Id.EndsWith(".md", StringComparison.OrdinalIgnoreCase)).OrderBy(f => f.Additions + f.Deletions).FirstOrDefault()?.Id;
                model.Tab = PRTab.Commits;
                await Step("pr commits", 3000);
                await Shot("05-pr-commits");
                model.Tab = PRTab.Checks;
                await Step("pr checks", 4000);
                await Shot("06-pr-checks");
                await StackScreens(model, item, root);
                await JiraScreens(model, root);
                model.Tab = PRTab.Conversation;
                await Step("pr conversation again", 2000);
                Dialogs.Review(root, model).Forget();
                await Step("review sheet", 2500);
                await Shot("07-review-sheet");
                CloseDialogs(root);
                await Step("close", 800);
                Dialogs.Merge(root, model).Forget();
                await Step("merge sheet", 2500);
                await Shot("08-merge-sheet");
                CloseDialogs(root);
                await Step("close", 800);
                Dialogs.FixWithClaude(root, model).Forget();
                await Step("fix with claude", 3000);
                await Shot("09-fix-with-claude");
                CloseDialogs(root);
                await Step("close", 800);
            }
            var ciLink = AppInfo.Env("TOUR_CI_PR");
            if (GitHubUrl.Parse(ciLink.Length > 0 ? ciLink : "https://github.com/sharkdp/bat/pull/3918") is { Kind: RouteKind.PullRequest, Item: { } ciItem } ciRoute)
            {
                Log($"ci {ciItem}");
                app.Open(ciRoute);
                await Step("ci pr", 9000);
                if (app.PrModel(ciItem) is { } ciModel)
                {
                    await Shot("09b-ci-banner");
                    ciModel.Tab = PRTab.Checks;
                    await Step("ci checks", 3000);
                    await Shot("09c-ci-checks");
                    Dialogs.FixCi(root, ciModel).Forget();
                    await Step("ci fix", 9000);
                    await Shot("09d-ci-fix");
                    CloseDialogs(root);
                    await Step("close", 800);
                    ciModel.Tab = PRTab.Conversation;
                }
            }
            app.Section = Section.MyPrsByRepo;
            await Step("prs by project", 5000);
            await Shot("02-prs-by-project");
            app.Section = Section.Issues(IssueFilter.Assigned);
            await Step("issues", 4000);
            await Shot("10-issues");
            app.Section = Section.Notifications;
            await Step("notifications", 3000);
            await Shot("12-notifications");
            if (pr?.Repo is { } repo)
            {
                app.Section = Section.Repos;
                app.Select(Route.ForRepo(repo));
                await Step("repo code", 8000);
                await Shot("14-repo");
                if (blameRef is { Length: > 0 } && blamePath is not null)
                {
                    Log($"blame {blamePath}");
                    RepoDetailView.OpenFile(repo, blameRef, blamePath, true);
                    await Step("repo blame", 10000);
                    await Shot("14b-repo-blame");
                }
            }
            if (pr is { Kind: RouteKind.PullRequest, Item: { } stacked } && app.PrModel(stacked) is { CurrentNode: { } node } stackModel)
            {
                StackStore.Shared.Seed(stackModel.CacheAccount, (stackModel.Api?.Host ?? ""), stacked.Repo, TourStack(node, stacked.Repo.Full));
                app.Section = Section.Stacks;
                await Step("stacks", 7000);
                stackModel.Tab = PRTab.Stack;
                app.Select(Route.Pr(stacked));
                await Step("stacks pr", 4000);
                await Shot("15b-stacks");
            }
            app.Section = Section.Projects;
            await Step("projects", 3000);
            await Shot("15-projects");
            app.Section = Section.Claude;
            await Step("claude", 5000);
            await Shot("16-claude");
            var prompt = AppInfo.Env("TOUR_PROMPT");
            var tab = app.Claude.NewSession(Demo.Folder ?? Path.GetTempPath(), prompt.Length > 0 ? prompt : null, "Cancel stale searches", null, ClaudeTabKind.Chat);
            await Step("claude chat", 1500);
            Feed(tab.Chat);
            await Step("claude chat feed", 4000);
            await Shot("16-claude-chat");
            if (ThemeService.IsBrand && ThemeService.IsDark) await LogoFrames(window);
            app.Section = Section.Prs(PRFilter.ReviewRequested);
            await SidebarScreens(root);
            app.RequestSettings();
            await Step("settings", 3000);
            await Shot("17-preferences");
            SettingsDialog.ScrollToEnd();
            await Step("settings support", 3000);
            DiagnosticsWindow.Show();
            await Step("diagnostics", 4000);
            Finish(App.ExitCode);
        }
        catch (Exception e)
        {
            Log("error " + e);
            Finish(5);
        }
    }

    private static async Task SidebarScreens(XamlRoot root)
    {
        var layout = SidebarLayout.Shared;
        layout.BeginPreview();
        try
        {
            var groups = SidebarModel.Groups(AppViewModel.Shared);
            var keys = SidebarModel.Keys(groups);
            layout.Rename(Section.Prs(PRFilter.ReviewRequested).SidebarId(), "To review", PRFilter.ReviewRequested.Title());
            layout.SetHidden(Section.Prs(PRFilter.Mentioned).SidebarId(), true);
            layout.DropSection(keys, layout.VisibleSections(keys), SidebarIds.CodeSection, SidebarIds.PullsSection);
            await Step("sidebar arranged", 500);
            if (ShellView.Current is { IsPaneOpen: false } narrow) narrow.TogglePane();
            await Appears("sidebar custom", () => ShellView.Current, "To review");
            await Shot("19a-sidebar-custom");
            SidebarDialogs.Customize(root).Forget();
            await Appears("sidebar customize", () => OpenDialog(root), "General", "To review");
            await Shot("19b-sidebar-customize");
            CloseDialogs(root);
            await Step("close", 800);
            layout.Rail = true;
            await Step("sidebar rail", 2000);
            if (ShellView.Current?.IsPaneOpen != false) Fail("sidebar rail: the pane is still open");
            await Shot("19c-sidebar-rail");
        }
        catch (Exception e)
        {
            Fail("sidebar: " + e);
        }
        finally
        {
            CloseDialogs(root);
            layout.EndPreview();
        }
        await Step("sidebar restored", 1000);
    }

    private static async Task StackScreens(PRDetailViewModel model, ItemRef item, XamlRoot root)
    {
        if (model.CurrentNode is not { } current) return;
        var notesFile = Path.Combine(AppInfo.DataDirectory, "stack-notes.json");
        if (File.Exists(notesFile) && File.ReadAllText(notesFile) is { } saved) Log("notes file " + saved[..Math.Min(400, saved.Length)]);
        Settings.Shared.Set(Keys.StackView, "list");
        Settings.Shared.Set(Keys.StackSupportAsked, false);
        var nodes = TourStack(current, item.Repo.Full);
        StackStore.Shared.Seed(model.CacheAccount, (model.Api?.Host ?? ""), item.Repo, nodes);
        StackNotes.Shared.Replace(NoteKey(model, 9003), new[] { new StackNote(Guid.NewGuid(), StackNoteKind.Note, "Rebase after the API client lands.", DateTimeOffset.Now) });
        Memory("before stack tab");
        await model.LoadStack();
        Log($"stack {model.StackTree?.Count ?? 0} nodes");
        model.Tab = PRTab.Stack;
        await Step("stack list", 3000);
        await Shot("06b-pr-stack-list");
        Memory("stack list");
        StackTab.Last?.SetGraph(true);
        await Step("stack support", 2000);
        await Shot("06c-stack-support");
        CloseDialogs(root);
        await Step("stack graph", 1500);
        await Shot("06d-pr-stack-graph");
        Memory("stack graph");
        if (StackTab.Last is { CurrentNumber: { } n } tab)
        {
            StackNotes.Shared.Replace(NoteKey(model, n), new[]
            {
                new StackNote(Guid.NewGuid(), StackNoteKind.Decision, "Merge the API client first, then rebase the screens.", DateTimeOffset.Now),
                new StackNote(Guid.NewGuid(), StackNoteKind.Question, "Do we still need the debounce once stale requests are cancelled?", DateTimeOffset.Now.AddMinutes(-5))
            });
            tab.ShowNotes(n);
            await Step("stack notes", 1500);
            await Shot("06e-pr-stack-notes");
            tab.ShowNotes(null);
            await Step("stack notes closed", 1000);
            tab.FitGraph();
            await Step("stack fit", 2500);
            await Shot("06f-pr-stack-fit");
            Memory("stack fit");
            tab.SetGraph(false);
        }
        model.Tab = PRTab.Conversation;
        await Step("stack closed", 1500);
        Memory("stack tab closed");
        TextZoom.ZoomIn();
        TextZoom.ZoomIn();
        await Step("text zoom", 1500);
        await Shot("06g-text-zoom-120");
        TextZoom.Set(1.5);
        model.Tab = PRTab.Stack;
        await Step("stack zoomed", 1500);
        StackTab.Last?.SetGraph(true);
        await Step("stack graph zoomed", 1000);
        StackTab.Last?.FocusGraph();
        await Step("stack graph zoomed focus", 2000);
        await Shot("06h-pr-stack-graph-zoom-150");
        StackTab.Last?.SetGraph(false);
        model.Tab = PRTab.Conversation;
        TextZoom.Reset();
        await Step("text zoom reset", 800);
    }

    private static async Task JiraScreens(PRDetailViewModel model, XamlRoot root)
    {
        var fixture = AppInfo.Env("TOUR_JIRA");
        if (fixture.Length == 0)
        {
            Log("jira skipped");
            return;
        }
        if (!File.Exists(fixture) || model.Pr is not { } pr)
        {
            Fail(File.Exists(fixture) ? "jira: no pull request" : $"jira: no fixture at {fixture}");
            return;
        }
        var store = JiraService.Connections;
        ForgetJira(store, pr.Url);
        try
        {
            await store.Add(JiraName, JiraHost, JiraEmail, "demo");
            store.Link(pr.Url, JiraKey);
            model.Tab = PRTab.Jira;
            await Appears("jira card", () => JiraTab.Last, "Is blocked by");
            await Shot("06j-jira-card");
            var item = await store.FetchIssue(JiraKey, model.Ref.Repo);
            JiraTab.Last?.OpenItem(item);
            await Appears("jira item", () => OpenDialog(root), "1 of 2 done");
            await Shot("06k-jira-item");
            if (item.Subtasks?.FirstOrDefault() is { } subtask) JiraTab.Last?.OpenItem(subtask);
            await Appears("jira subtask", () => OpenDialog(root), $"Back to {JiraKey}", "Sam Lee");
            await Shot("06l-jira-subtask");
            await CloseJira();
            JiraTab.Last?.OpenLink($"https://{JiraHost}/browse/WEB-50");
            await Appears("jira empty", () => OpenDialog(root), "Release notes");
            await Shot("06m-jira-empty");
            await CloseJira();
            JiraTab.Last?.OpenLink($"https://{JiraHost}/browse/WEB-60");
            await Appears("jira failed", () => OpenDialog(root), "WEB-60", "Try again");
            await Shot("06n-jira-failed");
            await CloseJira();
            JiraTab.Last?.OpenLink("https://other.atlassian.net/browse/X1-2");
            await Appears("jira no access", () => OpenDialog(root), "access to X1-2");
            await Shot("06o-jira-no-access");
            await CloseJira();
        }
        catch (Exception e)
        {
            Fail("jira: " + e);
        }
        finally
        {
            JiraDetailDialog.CloseOpen();
            ForgetJira(store, pr.Url);
            model.Tab = PRTab.Conversation;
        }
        await Step("jira closed", 800);
    }

    private static void ForgetJira(JiraConnections store, string prUrl)
    {
        store.Unlink(prUrl, JiraKey);
        foreach (var c in store.Connections.Where(x => x.Name == JiraName && x.Host == JiraHost && x.Email == JiraEmail)) store.Remove(c.Id);
    }

    private static async Task CloseJira()
    {
        JiraDetailDialog.CloseOpen();
        if (!await Until(() => !JiraDetailDialog.IsOpen)) Fail("jira: the window did not close");
        await Step("jira close", 500);
    }

    private static ContentDialog? OpenDialog(XamlRoot root) =>
        VisualTreeHelper.GetOpenPopupsForXamlRoot(root).Select(p => p.Child).OfType<ContentDialog>().FirstOrDefault();

    private static async Task Appears(string name, Func<DependencyObject?> find, params string[] texts)
    {
        Log("stage " + name);
        if (!await Until(() => find() is { } view && texts.All(t => Shows(view, t)))) Fail($"{name}: did not show {string.Join(" and ", texts)}");
        await Task.Delay(1000);
    }

    private static async Task<bool> Until(Func<bool> ready)
    {
        for (var i = 0; i < 80; i++)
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

    private static void Fail(string reason)
    {
        Log("failed " + reason);
        if (App.ExitCode == 0) App.ExitCode = 6;
    }

    private static string NoteKey(PRDetailViewModel model, int number) => StackNotes.Key(model.CacheAccount, (model.Api?.Host ?? ""), model.Ref.Repo, number);

    private static void Memory(string label)
    {
        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();
        using var p = System.Diagnostics.Process.GetCurrentProcess();
        Log($"memory {label}: working set {p.WorkingSet64 / 1024 / 1024} MB, private {p.PrivateMemorySize64 / 1024 / 1024} MB, managed {GC.GetTotalMemory(false) / 1024 / 1024} MB");
    }

    private static List<StackNode> TourStack(StackNode current, string repo)
    {
        var now = DateTimeOffset.Now;
        StackNode Node(int number, string title, string head, string @base, string? ci = null, string? review = null, bool draft = false) =>
            new(number, title, "OPEN", draft, head, @base, repo, "octocat", now.AddMinutes(-(number - 8990)), review, ci, (0xa1b2c3 + number).ToString("x7"), $"Update {title}");
        var nodes = new List<StackNode>
        {
            Node(9000, "COM-1640 Shared API client", current.BaseRefName, "release", "SUCCESS", "APPROVED"),
            current with { UpdatedAt = now },
            Node(9001, "Search endpoint", "search-api", current.BaseRefName, "PENDING"),
            Node(9002, "PAY-7 Search screen", "search-ui", current.BaseRefName, "FAILURE"),
            Node(9003, "Cancel stale searches", "search-cancel", "search-api", "SUCCESS", "CHANGES_REQUESTED"),
            Node(9004, "Debounce typing", "search-debounce", "search-cancel", draft: true)
        };
        for (var i = 1; i <= 8; i++) nodes.Add(Node(9009 + i, $"Search screen part {i}", $"search-ui-{i}", "search-ui", i % 3 == 1 ? "SUCCESS" : null));
        return nodes;
    }

    private static void Place(MainWindow window)
    {
        var area = DisplayArea.GetFromWindowId(window.AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        if (area.Width < 1600 || area.Height < 1000)
        {
            if (window.AppWindow.Presenter is OverlappedPresenter presenter) presenter.Maximize();
            return;
        }
        window.AppWindow.MoveAndResize(new Windows.Graphics.RectInt32(area.X + (area.Width - 1600) / 2, area.Y + (area.Height - 1000) / 2, 1600, 1000));
    }

    private static async Task LogoFrames(MainWindow window)
    {
        if (window.Content is not Grid root) return;
        Motion.Forced = true;
        var logo = new LogoLoader(420);
        var wake = new WakeLoader(64);
        Motion.Forced = false;
        var stack = Ui.V(48, logo, wake);
        stack.HorizontalAlignment = HorizontalAlignment.Center;
        stack.VerticalAlignment = VerticalAlignment.Center;
        wake.HorizontalAlignment = HorizontalAlignment.Center;
        var overlay = new Grid { Background = Palette.Brush("panel") };
        overlay.Children.Add(stack);
        Grid.SetRowSpan(overlay, Math.Max(1, root.RowDefinitions.Count));
        Grid.SetColumnSpan(overlay, Math.Max(1, root.ColumnDefinitions.Count));
        root.Children.Add(overlay);
        await Step("logo frames", 1500);
        for (var i = 0; i < 12; i++)
        {
            logo.Freeze(i * 0.25);
            wake.Freeze(i * 0.05);
            await Task.Delay(300);
            await Shot($"logo-{i:00}");
        }
        root.Children.Remove(overlay);
    }

    private static async Task Shot(string name)
    {
        Log("shot " + name);
        await Task.Delay(1500);
    }

    private static void CloseDialogs(XamlRoot root)
    {
        foreach (var popup in VisualTreeHelper.GetOpenPopupsForXamlRoot(root))
        {
            if (popup.Child is ContentDialog dialog) dialog.Hide();
        }
    }

    private static void Feed(ChatSession? chat)
    {
        var path = AppInfo.Env("TOUR_CHAT");
        if (chat is null || path.Length == 0 || !File.Exists(path)) return;
        var consume = typeof(ChatSession).GetMethod("Consume", BindingFlags.Instance | BindingFlags.NonPublic);
        if (consume is null) return;
        foreach (var line in File.ReadAllLines(path)) consume.Invoke(chat, new object[] { line });
    }

    private static async Task Step(string name, int ms)
    {
        Log("stage " + name);
        await Task.Delay(ms);
    }

    private static void Finish(int code)
    {
        Log($"finish {code}");
        App.ExitCode = code;
        App.Quit();
    }
}

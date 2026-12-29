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
using PullYard.Core.Update;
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
                await ConversationScreens(model);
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
            await AllPrsScreens(root);
            app.Section = Section.Claude;
            await Step("claude", 5000);
            await Shot("16-claude");
            var prompt = AppInfo.Env("TOUR_PROMPT");
            var tab = app.Claude.NewSession(Demo.Folder ?? Path.GetTempPath(), prompt.Length > 0 ? prompt : null, "Cancel stale searches", null, ClaudeTabKind.Chat);
            await Step("claude chat", 1500);
            Feed(tab.Chat);
            await Step("claude chat feed", 4000);
            await Shot("16-claude-chat");
            await AgentTour.Run(root, Shot, Step, Fail);
            await JiraTour.Run(root, Shot, Step, Fail);
            if (ThemeService.IsBrand && ThemeService.IsDark) await LogoFrames(window);
            app.Section = Section.Prs(PRFilter.ReviewRequested);
            await SidebarScreens(root);
            await WhatsNewScreen(root);
            app.RequestSettings();
            await Step("settings", 3000);
            await Shot("17-preferences");
            SettingsDialog.ScrollToNotifications();
            await Appears("notification settings", () => OpenDialog(root), "My pull requests ready to merge", "My pull requests merged");
            await Shot("24e-notification-settings");
            SettingsDialog.ScrollToEnd();
            await Step("settings support", 3000);
            DiagnosticsWindow.Show();
            await Step("diagnostics", 4000);
            await SidebarChanges();
            Finish(App.ExitCode);
        }
        catch (Exception e)
        {
            Log("error " + e);
            Finish(5);
        }
    }

    private sealed class TourPrs : IAllPrsSource
    {
        private static RepoConnection Page(params (string Name, int Open)[] repos) => new()
        {
            Nodes = repos.Select(r => new RepoSummary { NameWithOwner = r.Name, PullRequests = new Count { TotalCount = r.Open } }).ToList()
        };

        public Task<RepoConnection> Repos(string? after) => Task.FromResult(Page(("acme/web", 3), ("acme/api", 5), ("acme/design-system", 0), ("northwind/web", 2), ("sam-lee/dotfiles", 0)));

        public Task<List<RepoOwner>> Organizations() => Task.FromResult(new List<RepoOwner> { new("acme"), new("northwind") });

        public Task<RepoConnection?> OwnerRepos(string login, string? after) => Task.FromResult<RepoConnection?>(Page(($"{login}/web", 3)));

        public Task<RepoInfo?> Info(RepoRef repo) => Task.FromResult<RepoInfo?>(new RepoInfo { NameWithOwner = repo.Full });

        public Task<List<PrAuthor>> Authors(string repo) => Task.FromResult(new[] { "sam-lee", "sam-lee", "kim-park", "dependabot[bot]" }.Select(l => new PrAuthor(l)).ToList());

        public Task<Dictionary<string, int>> OpenCounts(IReadOnlyList<string> repos) => Task.FromResult(repos.ToDictionary(r => r, r => r == "acme/api" ? 5 : 3));

        public static List<SearchItem> List(string repo)
        {
            SearchItem Item(int number, string title, string author, string? review, string ci, bool draft = false) => new()
            {
                Typename = "PullRequest",
                Number = number,
                Title = title,
                Url = $"https://github.com/{repo}/pull/{number}",
                PrState = "OPEN",
                IsDraft = draft,
                CreatedAt = DateTimeOffset.Now.AddDays(-3),
                UpdatedAt = DateTimeOffset.Now.AddMinutes(-number),
                Author = new Actor { Login = author },
                Repository = new RepoName { NameWithOwner = repo },
                ReviewDecision = review,
                Additions = number * 3,
                Deletions = number,
                Commits = new Nodes<RollupCommitNode> { Items = { new RollupCommitNode { Commit = new RollupCommit { StatusCheckRollup = new RollupState { State = ci } } } } }
            };
            return new List<SearchItem>
            {
                Item(12, "Search screen keeps its filters", "sam-lee", "APPROVED", "SUCCESS"),
                Item(25, "Cancel stale requests", "kim-park", "REVIEW_REQUIRED", "PENDING"),
                Item(31, "Bump the image library", "dependabot[bot]", null, "FAILURE", true)
            };
        }
    }

    private static PullRequestDetail TourConversation()
    {
        var start = DateTimeOffset.Now.AddHours(-9);
        TimelineItem Item(string type, string id, string login, int hour, string html, string? state = null) => new()
        {
            Typename = type, Id = id, Author = new Actor { Login = login }, CreatedAt = start.AddHours(hour), BodyHTML = html, State = state
        };
        ReviewThread Thread(string id, string review, params (string Login, string Html)[] comments)
        {
            var thread = new ReviewThread { Id = id, Path = "src/session/store.ts", Line = 48, ViewerCanReply = true, ViewerCanResolve = true };
            thread.Comments.Items = comments.Select((c, i) => new ThreadComment { Id = $"{id}-{i}", Author = new Actor { Login = c.Login }, BodyHTML = c.Html, CreatedAt = start.AddHours(4 + i), PullRequestReview = new IdOnly { Id = review } }).ToList();
            return thread;
        }
        var pr = new PullRequestDetail { Id = "tour", Number = 128, Title = "Keep the session when the network drops", Author = new Actor { Login = "alex-rivera" }, CreatedAt = start, BodyHTML = "<p>Retries the refresh once and keeps the last good token.</p>", BaseRefName = "main" };
        pr.TimelineItems.Items = new List<TimelineItem>
        {
            Item("IssueComment", "c1", "codecov[bot]", 1, "<p>Coverage is 86.2%, up 0.4% from main.</p>"),
            Item("PullRequestReview", "r1", "coderabbitai", 2, "<p>Two suggestions on the retry path.</p>", "COMMENTED"),
            Item("PullRequestReview", "r2", "copilot-pull-request-reviewer", 3, "<p>One question about the timeout.</p>", "COMMENTED"),
            Item("IssueComment", "c2", "sam-lee", 6, "<p>Tested on a slow connection, works well.</p>"),
            Item("PullRequestReview", "r3", "kim-park", 8, "<p>Good to go.</p>", "APPROVED")
        };
        pr.ReviewThreads.Items = new List<ReviewThread>
        {
            Thread("t1", "r1", ("coderabbitai", "<p>This can retry forever.</p>")),
            Thread("t2", "r2", ("copilot-pull-request-reviewer", "<p>Is 30 seconds enough here?</p>"), ("alex-rivera", "<p>Yes, the server closes after 20.</p>"))
        };
        return pr;
    }

    private static async Task ConversationScreens(PRDetailViewModel model)
    {
        var bots = HtmlView.HideBots;
        try
        {
            HtmlView.HideBots = false;
            model.Html = PullYard.Core.Html.ConversationHtml.Render(TourConversation());
            await Appears("conversation order", () => ShellView.Current, "Newest", "Oldest");
            await Step("conversation newest first", 1500);
            await Shot("24c-pr-newest-first");
            HtmlView.HideBots = true;
            await Step("conversation bots hidden", 1500);
            await Shot("24d-pr-bots-hidden");
        }
        catch (Exception e)
        {
            Fail("conversation: " + e);
        }
        finally
        {
            HtmlView.HideBots = bots;
            model.Reorder();
        }
        await Step("conversation restored", 800);
    }

    private static async Task WhatsNewScreen(XamlRoot root)
    {
        try
        {
            var release = new WhatsNewRelease("2.15.0", "November 20, 2026", "Pick up where you left off", "Drafts that survive a restart and a window that reopens where you were.", new[]
            {
                new WhatsNewGroup(WhatsNewKind.New, "New", new[]
                {
                    new WhatsNewItem("Drafts are kept", "Pending review comments and replies come back after a restart."),
                    new WhatsNewItem("Back to where you were", "PullYard reopens the section and the pull request you had open."),
                    new WhatsNewItem(null, "The sidebar can be resized, and text size is a setting.")
                }),
                new WhatsNewGroup(WhatsNewKind.Fixed, "Fixed", new[] { new WhatsNewItem(null, "Signing out of one account switches to the next one.") })
            });
            WhatsNewDialog.Preview(root, release).Forget();
            await Appears("whats new", () => OpenDialog(root), "Drafts are kept", "4 changes", "Full changelog");
            await Shot("25a-whats-new");
        }
        catch (Exception e)
        {
            Fail("whats new: " + e);
        }
        finally
        {
            CloseDialogs(root);
        }
        await Step("whats new closed", 800);
    }

    private static async Task AllPrsScreens(XamlRoot root)
    {
        var app = AppViewModel.Shared;
        const string query = "repo:acme/web";
        DependencyObject? Popup() => VisualTreeHelper.GetOpenPopupsForXamlRoot(root).Select(p => p.Child).LastOrDefault();
        try
        {
            AllPrsHub.BeginPreview(new TourPrs(), Array.Empty<string>());
            app.Section = Section.AllPrs;
            await Appears("all prs empty", () => AllPrsView.Last, "Choose your projects", "No projects chosen");
            AllPrsView.Last?.HidePanels();
            await Step("all prs picker closed", 600);
            await Shot("23c-all-prs-empty");
            app.Section = Section.Projects;
            await Step("all prs again", 800);
            SearchListViewModel.Preview(query, TourPrs.List("acme/web"));
            AllPrsHub.BeginPreview(new TourPrs(), new[] { "acme/web", "acme/api", "northwind/web" });
            app.Section = Section.AllPrs;
            await Appears("all prs", () => AllPrsView.Last, "3 projects", "northwind/web", "Cancel stale requests");
            await Shot("23a-all-prs");
            AllPrsView.Last?.ShowProjects();
            await Appears("all prs picker", Popup, "Owner", "design-system");
            await Shot("23b-all-prs-picker");
            AllPrsView.Last?.HidePanels();
            await Step("all prs picker closed", 600);
            AllPrsView.Last?.ShowAuthors();
            await Appears("all prs author", Popup, "FILTER BY AUTHOR", "kim-park");
            await Shot("23d-all-prs-author");
        }
        catch (Exception e)
        {
            Fail("all prs: " + e);
        }
        finally
        {
            AllPrsView.Last?.HidePanels();
            app.Section = Section.Projects;
            AllPrsHub.EndPreview();
            SearchListViewModel.EndPreviews();
        }
        await Step("all prs closed", 600);
    }

    private static string Details(Exception e) => string.Join("; ", e.Data.Keys.Cast<object>().Select(k => $"{k}={e.Data[k]}")) + " " + e;

    private static async Task SidebarChanges()
    {
        var layout = SidebarLayout.Shared;
        var failures = 0;
        var keys = SidebarModel.Keys(SidebarModel.Groups(AppViewModel.Shared));
        layout.BeginPreview();
        await Step("sidebar changes", 500);
        for (var i = 0; i < 24; i++)
        {
            try
            {
                layout.SetHidden(Section.Prs(PRFilter.Mentioned).SidebarId(), i % 2 == 0);
                if (i % 3 == 1) layout.Rename(SidebarIds.Overview, $"Home {i}", "Overview");
                if (i % 4 == 2) layout.MoveSection(keys, layout.VisibleSections(keys), SidebarIds.CodeSection, i % 8 == 2 ? -1 : 1);
                await Task.Delay(i % 3 * 200);
                layout.Rail = !layout.Rail;
            }
            catch (Exception e)
            {
                if (failures++ == 0) Log($"sidebar changes {i}: {Details(e)}");
            }
            await Task.Delay(300);
        }
        Log($"sidebar changes: {failures} of 24 failed");
        try
        {
            layout.EndPreview();
        }
        catch (Exception e)
        {
            Log("sidebar changes end: " + Details(e));
        }
        await Step("sidebar changes done", 500);
        if (failures > 0) Fail($"sidebar changes: {failures} of 24");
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
            for (var i = 0; i < 24; i++)
            {
                try
                {
                    layout.Rail = !layout.Rail;
                }
                catch (Exception e)
                {
                    Fail($"sidebar rail {i}: {Details(e)}");
                }
                await Step("sidebar rail again", i % 3 * 250 + 50);
                if (i % 3 > 0 && ShellView.Current?.IsPaneOpen == layout.Rail) Fail($"sidebar rail {i}: the pane does not follow the button");
            }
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

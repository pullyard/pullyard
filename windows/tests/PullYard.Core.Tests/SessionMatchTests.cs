using System.Text.Json.Nodes;
using PullYard.Core.Claude;
using PullYard.Core.Git;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

public sealed class SessionMatchTests : WorktreeSandbox
{
    private readonly GitWorkingCopy copy = new("/code/repo");

    private ClaudeTab Tab(string folder, ClaudeTabKind kind = ClaudeTabKind.Chat, string id = "", int minute = 0) =>
        new(folder, kind, "t", id, copy, null) { StartedAt = DateTimeOffset.UnixEpoch.AddMinutes(minute) };

    private static ClaudeSessionInfo Session(string id, string cwd, int day, bool archived = false, string file = "") =>
        new() { Id = id, Cwd = cwd, Title = id, Modified = DateTimeOffset.UnixEpoch.AddDays(day), Archived = archived, File = file };

    private static List<ClaudeProject> Projects(params ClaudeSessionInfo[] sessions) => new() { new ClaudeProject { Id = "p", Path = "p", Sessions = sessions.ToList() } };

    [Theory]
    [InlineData("/code/repo", "/code/repo", true)]
    [InlineData("/code/repo/", "/code/repo", true)]
    [InlineData("/code/repo", "/code/repo/src/a", true)]
    [InlineData("/code/repo", "/code/repo/.claude/worktrees/x", true)]
    [InlineData("/code/repo", "/code/repo-worktrees/pr-7", true)]
    [InlineData("/code/repo", "/code/repo-worktrees", false)]
    [InlineData("/code/repo", "/code/repo2", false)]
    [InlineData("/code/repo", "/code/repo2/src", false)]
    [InlineData("/code/repo", "/code/repo-worktrees2/pr-7", false)]
    [InlineData("/code/repo", "/code", false)]
    [InlineData("/code/repo", "/code/repo/../other", false)]
    [InlineData("/code/repo", "/other/code/repo", false)]
    [InlineData("/code/repo", "", false)]
    [InlineData(@"C:\Code\Repo", @"c:\code\repo\SRC", true)]
    [InlineData(@"C:\Code\Repo", "C:/code/repo", true)]
    [InlineData(@"C:\Code\Repo", @"c:\code\repo-Worktrees\pr-7", true)]
    [InlineData(@"C:\Code\Repo", @"D:\Code\Repo", false)]
    [InlineData(@"C:\Code\Repo", @"C:\Code\Repo2", false)]
    [InlineData(@"\\wsl.localhost\Ubuntu\home\me\repo", @"\\wsl.localhost\Ubuntu\home\me\repo\src", true)]
    public void MatchesWholePathParts(string clone, string path, bool expected) => Assert.Equal(expected, new SessionMatch(clone, "repo").Contains(path));

    [Fact]
    public void WithoutACloneTheLastFolderNameCounts()
    {
        var match = new SessionMatch(null, "Repo");
        Assert.True(match.Contains("/anywhere/repo"));
        Assert.True(match.Contains(@"D:\x\REPO\"));
        Assert.False(match.Contains("/anywhere/repo/src"));
        Assert.False(match.Contains("/anywhere/repo2"));
        Assert.False(new SessionMatch(null, "").Contains("/"));
    }

    [Fact]
    public void ListsMatchingOpenSessionsFirstAndPastOnesNewestFirst()
    {
        var match = new SessionMatch("/code/repo", "repo");
        var tabs = new[] { Tab("/code/other", minute: 9), Tab("/code/repo", id: "open", minute: 1), Tab("/code/repo/src", minute: 5) };
        Assert.Equal(new[] { tabs[2], tabs[1], tabs[0] }, SessionDestinations.Open(tabs, match).Select(c => c.Tab));
        var sessions = Enumerable.Range(1, 14).Select(i => Session($"s{i}", "/code/repo", i)).Concat(new[]
        {
            Session("open", "/code/repo", 90), Session("archived", "/code/repo", 91, archived: true), Session("foreign", "/code/repo2", 92), Session("gone", "/code/repo/gone", 93)
        });
        var past = SessionDestinations.Past(tabs, Projects(sessions.ToArray()), match, p => !p.EndsWith("gone"));
        Assert.Equal(Enumerable.Range(5, 10).Reverse().Select(i => $"s{i}"), past.Select(c => c.Past!.Id));
    }

    [Fact]
    public void PreselectsInOrder()
    {
        var match = new SessionMatch("/code/repo", "repo");
        SessionChoice? Pick(SessionChoice? current, ClaudeTab[] tabs, params ClaudeSessionInfo[] sessions) =>
            SessionDestinations.Preselect(current, SessionDestinations.Open(tabs, match), SessionDestinations.Past(tabs, Projects(sessions), match, _ => true), match);
        var foreign = Tab("/code/other");
        var terminal = Tab("/code/repo", ClaudeTabKind.Terminal);
        var own = Tab("/code/repo");
        var old = Session("old", "/code/repo", 1);
        var recent = Session("recent", "/code/repo", 2);
        var archived = Session("archived", "/code/repo", 3, archived: true);
        Assert.Same(foreign, Pick(new SessionChoice(foreign, null), new[] { foreign, own }, recent)!.Tab);
        Assert.Equal("old", Pick(new SessionChoice(null, old), new[] { own }, old, recent)!.Past!.Id);
        Assert.Same(own, Pick(null, new[] { foreign, terminal, own }, recent)!.Tab);
        Assert.Same(own, Pick(new SessionChoice(Tab("/code/repo"), null), new[] { own }, recent)!.Tab);
        Assert.Equal("recent", Pick(null, new[] { foreign, terminal }, old, recent, archived)!.Past!.Id);
        Assert.Same(foreign, Pick(null, new[] { terminal, foreign }, archived)!.Tab);
        Assert.Null(Pick(null, new[] { terminal }));
        Assert.Null(Pick(new SessionChoice(terminal, null), new[] { terminal }));
    }

    [Fact]
    public void AChosenSessionThatVanishedIsNotReplacedByAnother()
    {
        var match = new SessionMatch("/code/repo", "repo");
        var gone = Tab("/code/repo");
        var other = SessionDestinations.Open(new[] { Tab("/code/repo") }, match);
        Assert.Null(SessionDestinations.Keep(new SessionChoice(gone, null), other, new List<SessionChoice>()));
        var reopened = Tab("/code/repo", id: "s1");
        Assert.Same(reopened, SessionDestinations.Keep(new SessionChoice(null, Session("s1", "/code/repo", 1)), SessionDestinations.Open(new[] { reopened }, match), new List<SessionChoice>())!.Tab);
        var terminal = Tab("/code/repo", ClaudeTabKind.Terminal, "s1");
        Assert.Null(SessionDestinations.Keep(new SessionChoice(null, Session("s1", "/code/repo", 1)), SessionDestinations.Open(new[] { terminal }, match), new List<SessionChoice>()));
    }

    [Fact]
    public async Task SendingQueuesInABusySessionAndLeavesItsAccountAndModeAlone()
    {
        var workspace = new ClaudeWorkspace();
        var tab = new ClaudeTab("/code/repo", ClaudeTabKind.Chat, "t", "s1", copy, "/accounts/work");
        var chat = tab.Chat!;
        var sent = new List<JsonObject>();
        chat.Ledger = null;
        chat.AutoSendNow = () => false;
        chat.Transport = o => { sent.Add(o); return true; };
        chat.Running = true;
        chat.Busy = true;
        chat.PermissionMode = "plan";
        chat.ModelValue = "opus";
        workspace.Tabs.Add(tab);
        Assert.Same(tab, await workspace.SendTo(new SessionChoice(tab, null), "fix it"));
        Assert.Empty(sent);
        Assert.Single(chat.QueuedIds);
        Assert.Same(tab, workspace.SelectedTab);
        Assert.Equal(("plan", "opus", "/accounts/work", "/code/repo"), (chat.PermissionMode, chat.ModelValue, tab.ConfigDir, tab.Folder));
        Assert.Single(workspace.Tabs);
        chat.CancelQueued(chat.QueuedIds[0]);
        chat.Busy = false;
        await workspace.SendTo(new SessionChoice(null, Session("s1", "/code/repo", 1)), "again");
        Assert.Equal("user", Assert.Single(sent).Str("type"));
        Assert.Single(workspace.Tabs);
    }

    [Fact]
    public async Task SessionsThatCannotReceiveAreRefused()
    {
        var workspace = new ClaudeWorkspace();
        var terminal = Tab("/code/repo", ClaudeTabKind.Terminal, "s1");
        workspace.Tabs.Add(terminal);
        Assert.Null(await workspace.SendTo(new SessionChoice(terminal, null), "x"));
        Assert.Null(await workspace.SendTo(new SessionChoice(null, Session("s1", "/code/repo", 1)), "x"));
        Assert.Null(await workspace.SendTo(new SessionChoice(Tab("/code/repo"), null), "x"));
        Assert.Null(await workspace.SendTo(new SessionChoice(null, Session("s2", Path.Combine(Root, "gone"), 1)), "x"));
        Assert.Single(workspace.Tabs);
        Assert.Null(workspace.SelectedTab);
    }

    [Fact]
    public async Task APastSessionIsNotOpenedAfterTheChoiceChangedOrTwice()
    {
        Directory.CreateDirectory(Root);
        var past = new SessionChoice(null, Session("s1", Root, 1));
        var workspace = new ClaudeWorkspace();
        Assert.Null(await workspace.SendTo(past, "x", () => false));
        Assert.Empty(workspace.Tabs);
        var open = Tab(Root, id: "s1");
        var sent = 0;
        open.Chat!.Ledger = null;
        open.Chat.Transport = o => { sent += o.Str("type") == "user" ? 1 : 0; return true; };
        open.Chat.Running = true;
        Assert.Same(open, await workspace.SendTo(past, "x", () =>
        {
            workspace.Tabs.Add(open);
            return true;
        }));
        Assert.Equal(1, sent);
        Assert.Single(workspace.Tabs);
    }

    [Fact]
    public void ReadsTheLastModeOfAPastSession()
    {
        Directory.CreateDirectory(Root);
        var file = Path.Combine(Root, "s.jsonl");
        Assert.Null(SessionDestinations.LastMode(file));
        File.WriteAllText(file, "{\"type\":\"user\"}\n");
        Assert.Null(SessionDestinations.LastMode(file));
        File.WriteAllText(file, "{\"permissionMode\":\"auto\"}\n{\"permissionMode\":\"plan\"}\n{\"message\":{\"permissionMode\":\"auto\"}}\n{\"permissionMode\":\n");
        Assert.Equal("plan", SessionDestinations.LastMode(file));
        File.AppendAllText(file, "{\"permissionMode\":\"bypassPermissions\"}\n");
        Assert.Equal("bypassPermissions", SessionDestinations.LastMode(file));
        File.AppendAllText(file, "{\"permissionMode\":\"manual\"}\n{\"isSidechain\":true,\"permissionMode\":\"auto\"}\n");
        Assert.Equal("default", SessionDestinations.LastMode(file));
    }

    [Fact]
    public void WorktreeChoicesLeaveOutMainBareMissingAndTheOneOfThePullRequest()
    {
        const string raw = "worktree /code/repo\nHEAD a\nbranch refs/heads/main\n\nworktree /code/repo/.claude/worktrees/x\nHEAD b\nbranch refs/heads/claude/x\n\nworktree /code/bare\nbare\n\n"
            + "worktree /code/stale\nHEAD c\ndetached\nprunable gitdir file points to non-existent location\n\nworktree /code/missing\nHEAD c\ndetached\n\nworktree /code/repo/.claude/worktrees/pr-7\nHEAD d\nbranch refs/heads/pullyard/pr-7\n\nworktree /code/loose\nHEAD e\ndetached\n";
        var choices = FixWorktrees.Choices(WorktreeList.Parse(raw), "/code/repo", "/code/repo/.claude/worktrees/pr-7", p => p != "/code/missing");
        Assert.Equal(new[] { ("x", "claude/x"), ("loose", null) }, choices.Select(c => (c.Name, c.Branch)));
    }

    [Fact]
    public async Task ExistingWorktreesAreCheckedBeforeTheyAreUsed()
    {
        await Setup();
        var wt = await SessionWorktrees.Create(Clone, "x");
        var found = await FixWorktrees.Load(Clone, 7);
        Assert.Equal((false, PRWorktrees.NewPath(Clone, 7), wt.Name), (found.PullRequestExists, found.PullRequestPath, Assert.Single(found.Others).Name));
        Assert.True(await FixWorktrees.IsUsable(Clone, wt.Path));
        File.Delete(Path.Combine(wt.Path, ".git"));
        Assert.False(await FixWorktrees.IsUsable(Clone, wt.Path));
        Directory.Delete(wt.Path, true);
        Assert.False(await FixWorktrees.IsUsable(Clone, wt.Path));
        Assert.Empty((await FixWorktrees.Load(Root, 7)).Others);
        Assert.False(await FixWorktrees.IsUsable(Clone, Origin));
        Assert.Equal("You are working in the git worktree `/r/w`. Run commands and edit files there.\n\nDo it", FixWorktrees.Prompt("Do it", "/r/w"));
    }
}

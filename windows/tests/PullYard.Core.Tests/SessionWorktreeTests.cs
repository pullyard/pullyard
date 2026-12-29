using PullYard.Core.Claude;
using PullYard.Core.Git;
using Xunit;

namespace PullYard.Core.Tests;

public sealed class SessionWorktreeTests : WorktreeSandbox
{
    [Theory]
    [InlineData("Second test", "second-test")]
    [InlineData("Fix login crash on iOS 18!", "fix-login-crash-on-ios")]
    [InlineData("one two three four five six seven eight", "one-two-three-four-five")]
    [InlineData("!!! ???", "session")]
    [InlineData("", "session")]
    [InlineData("Падение приложения", "padenie-prilozenia")]
    [InlineData("Crème brûlée", "creme-brulee")]
    [InlineData("Straße Łódź", "strasse-lodz")]
    [InlineData("修正 bug 🙂", "bug")]
    public void Slugs(string text, string expected) => Assert.Equal(expected, WorktreeNames.Slug(text));

    [Fact]
    public void LongNamesShortenTheSlugNotTheHex()
    {
        var slug = WorktreeNames.Slug(new string('x', 200));
        Assert.True(slug.Length <= 40);
        Assert.False(WorktreeNames.Slug(new string('x', 39) + " yy").EndsWith('-'));
        var folder = new string('p', 160);
        var name = WorktreeNames.Make("fix the login crash", "abc123", folder, 180);
        Assert.Equal("fix-the-logi-abc123", name);
        Assert.True(folder.Length + 1 + name.Length <= 180);
        Assert.EndsWith("-abc123", WorktreeNames.Make("fix", "abc123", new string('p', 300), 180));
    }

    [Theory]
    [InlineData("\"Fix the build.\"", "Fix the build")]
    [InlineData("Title: refactor sidebar", "Refactor sidebar")]
    [InlineData("**Jira video crash**\nmore", "Jira video crash")]
    [InlineData("  ", null)]
    public void CleansTitles(string raw, string? expected) => Assert.Equal(expected, SessionTitler.Clean(raw));

    [Fact]
    public void TitleLimitsAndFallback()
    {
        Assert.Null(SessionTitler.Clean(new string('a', 61)));
        Assert.NotNull(SessionTitler.Clean(new string('a', 60)));
        Assert.Equal("Second test", SessionTitler.Fallback("second test"));
        Assert.Equal("Почему падает апп когда открываю видео", SessionTitler.Fallback("почему падает апп когда открываю видео в jira"));
        Assert.Equal("New session", SessionTitler.Fallback(" ... "));
        Assert.True(SessionTitler.Fallback(new string('a', 100)).Length <= 48);
    }

    [Fact]
    public async Task CreatesAWorktreeAndLeavesTheCheckoutAlone()
    {
        await Setup();
        File.WriteAllText(Path.Combine(Clone, "a.txt"), "changed");
        var before = await Git(Clone, "status", "--porcelain");
        Assert.True(await SessionWorktrees.CanCreate(Clone));
        Assert.True(await SessionWorktrees.HasChanges(Clone));
        var wt = await SessionWorktrees.Create(Clone, "Fix login");
        Assert.Equal(Path.Combine(Clone, ".claude", "worktrees", wt.Name), wt.Path);
        Assert.Matches("^fix-login-[0-9a-f]{6}$", wt.Name);
        Assert.Equal("claude/" + wt.Name, wt.Branch);
        Assert.Equal(wt.Path, wt.WorkFolder);
        Assert.Equal(wt.Branch, await Git(wt.Path, "branch", "--show-current"));
        Assert.Equal("", await Git(Clone, "for-each-ref", "--format=%(upstream)", "refs/heads/" + wt.Branch));
        Assert.Equal("main", await Git(Clone, "branch", "--show-current"));
        Assert.Equal(before, await Git(Clone, "status", "--porcelain"));
        Assert.Equal("a", File.ReadAllText(Path.Combine(wt.Path, "a.txt")));
        await SessionWorktrees.Create(Clone, "Fix login");
        var exclude = File.ReadAllLines(Path.Combine(Clone, ".git", "info", "exclude"));
        Assert.Single(exclude, l => l == SessionWorktrees.ExcludeLine);
        Assert.False(await SessionWorktrees.CanCreate(wt.Path));
    }

    [Fact]
    public async Task ExcludeKeepsTheFileAndItsLineEndings()
    {
        await Setup();
        var file = Path.Combine(Clone, ".git", "info", "exclude");
        File.WriteAllText(file, "one\r\ntwo");
        SessionWorktrees.Exclude(Path.Combine(Clone, ".git"));
        SessionWorktrees.Exclude(Path.Combine(Clone, ".git"));
        Assert.Equal("one\r\ntwo\r\n/.claude/worktrees/\r\n", File.ReadAllText(file));
        Directory.Delete(Path.GetDirectoryName(file)!, true);
        SessionWorktrees.Exclude(Path.Combine(Clone, ".git"));
        Assert.Equal("/.claude/worktrees/\n", File.ReadAllText(file));
    }

    [Fact]
    public async Task StartsInTheSameSubfolder()
    {
        await Setup();
        var wt = await SessionWorktrees.Create(Path.Combine(Clone, "sub"), "x");
        Assert.Equal(Path.Combine(Clone, ".claude", "worktrees", wt.Name), wt.Path);
        Assert.Equal(Path.Combine(wt.Path, "sub"), wt.WorkFolder);
        Directory.CreateDirectory(Path.Combine(Clone, "local"));
        var other = await SessionWorktrees.Create(Path.Combine(Clone, "local"), "x");
        Assert.Equal(other.Path, other.WorkFolder);
    }

    [Fact]
    public async Task HandlesSpacesQuotesAndCyrillicInThePath()
    {
        await Setup();
        var odd = Path.Combine(Root, "work", "it's проект 1");
        await Git(Root, "clone", "--quiet", Origin, odd);
        var wt = await SessionWorktrees.Create(odd, "Падение");
        Assert.StartsWith(odd, wt.Path);
        Assert.True(File.Exists(Path.Combine(wt.Path, "a.txt")));
        Assert.Single(await WorktreeSafety.Removable(odd, new WorktreeUse()));
    }

    [Fact]
    public async Task RefusesFoldersWithoutCommitsOrRepositories()
    {
        Directory.CreateDirectory(Root);
        var plain = Path.Combine(Root, "plain");
        Directory.CreateDirectory(plain);
        Assert.False(await SessionWorktrees.CanCreate(plain));
        Assert.Equal($"{plain} is not a git repository", (await Assert.ThrowsAsync<GitException>(() => SessionWorktrees.Create(plain, "x"))).Message);
        var empty = Path.Combine(Root, "empty");
        Directory.CreateDirectory(empty);
        await Git(empty, "init", "--quiet");
        Assert.Equal("The repository has no commits yet", (await Assert.ThrowsAsync<GitException>(() => SessionWorktrees.Create(empty, "x"))).Message);
        Assert.False(await SessionWorktrees.CanCreate(@"\\wsl$\Ubuntu\home\me\r"));
        Assert.False(await SessionWorktrees.CanCreate(@"\\wsl.localhost\Ubuntu\home\me\r"));
    }

    [Fact]
    public async Task FailedAddIsReportedAndDeletesNothing()
    {
        await Setup();
        var git = new GitRunner { Hook = (_, a) => a[0] == "worktree" && a[1] == "add" ? GitResult.Exited(128, "fatal: disk full\n") : null };
        Assert.Equal("fatal: disk full", (await Assert.ThrowsAsync<GitException>(() => SessionWorktrees.Create(Clone, "x", git))).Message);
        var silent = new GitRunner { Hook = (_, a) => a[0] == "worktree" && a[1] == "add" ? GitResult.Exited(1, "") : null };
        Assert.Equal("git worktree add failed", (await Assert.ThrowsAsync<GitException>(() => SessionWorktrees.Create(Clone, "x", silent))).Message);
        var late = new GitRunner();
        late.Hook = (dir, a) =>
        {
            if (a[0] != "worktree" || a[1] != "add") return null;
            GitRunner.Shared.Run(dir, a.ToArray()).Wait();
            return GitResult.TimedOut;
        };
        var error = (await Assert.ThrowsAsync<GitException>(() => SessionWorktrees.Create(Clone, "late", late))).Message;
        Assert.Contains("timed out", error);
        Assert.Contains("left in place", error);
        Assert.Single(await WorktreeSafety.Removable(Clone, new WorktreeUse()));
    }

    [Fact]
    public void LocatesWorktreeFolders()
    {
        Assert.Equal(new WorktreePlace("/code/r", "/code/r/.claude/worktrees/x", "x"), WorktreePaths.Locate("/code/r/.claude/worktrees/x/sub"));
        Assert.Equal(new WorktreePlace(@"C:\r", @"C:\r\.claude\worktrees\x", "x"), WorktreePaths.Locate(@"C:\r\.claude\worktrees\x"));
        Assert.Null(WorktreePaths.Locate("/code/r/.claude/worktrees"));
        var clone = Path.Combine(Root, "r");
        var legacy = Path.Combine(Root, "r-worktrees", "pr-7");
        Assert.Null(WorktreePaths.Locate(legacy));
        Directory.CreateDirectory(Path.Combine(clone, ".git"));
        Assert.Equal(new WorktreePlace(clone, legacy, "pr-7"), WorktreePaths.Locate(Path.Combine(legacy, "src")));
        Assert.Equal(clone, ClaudeSessionParser.ProjectRoot(legacy));
        Assert.Null(WorktreePaths.Locate(Path.Combine(Root, "r-worktrees")));
    }

    [Fact]
    public void ParsesTheWorktreeList()
    {
        var list = WorktreeList.Parse("worktree /r\r\nHEAD aa\r\nbranch refs/heads/main\r\n\r\nworktree /r/w one\nHEAD bb\ndetached\nlocked on a disk\n\nworktree /r/two\nHEAD cc\nbranch refs/heads/claude/two\nlocked\nprunable gitdir file points to non-existent location\n");
        Assert.Equal(3, list.Count);
        Assert.True(list[0].Main);
        Assert.Equal("main", list[0].Branch);
        Assert.Equal(("/r/w one", true, "on a disk"), (list[1].Path, list[1].Detached, list[1].Locked));
        Assert.Equal(("claude/two", "", true), (list[2].Branch, list[2].Locked, list[2].Prunable));
    }

    [Fact]
    public async Task RunnerTellsFailuresApart()
    {
        Directory.CreateDirectory(Root);
        Assert.Equal(GitOutcome.Exit, (await GitRunner.Shared.Run(Root, "rev-parse", "HEAD")).Outcome);
        Assert.Equal(GitResult.NotStarted(GitResult.Missing), await new GitRunner { Program = Path.Combine(Root, "nothing") }.Run(Root, "status"));
        Assert.Equal(GitOutcome.Timeout, (await GitRunner.Shared.Run(Root, new[] { "-c", "alias.nap=!sleep 20", "nap" }, TimeSpan.FromMilliseconds(400))).Outcome);
        Assert.Equal(TimeSpan.FromSeconds(120), GitRunner.DefaultTimeout(new[] { "-c", "a=b", "worktree", "remove", "x" }));
        Assert.Equal(TimeSpan.FromSeconds(60), GitRunner.DefaultTimeout(new[] { "fetch" }));
        Assert.Equal(TimeSpan.FromSeconds(10), GitRunner.DefaultTimeout(new[] { "rev-parse" }));
        Assert.Equal(TimeSpan.FromSeconds(30), GitRunner.DefaultTimeout(new[] { "worktree", "list" }));
    }
}

using PullYard.Core.Claude;
using Xunit;

namespace PullYard.Core.Tests;

public sealed class AgentLinkTests : IDisposable
{
    private readonly string root = Path.Combine(Path.GetTempPath(), "link-" + Guid.NewGuid().ToString("N"));
    private readonly List<string> touched = new();
    private readonly List<IReadOnlyList<string>> starts = new();

    public AgentLinkTests() => Directory.CreateDirectory(root);

    public void Dispose() => Directory.Delete(root, true);

    private AgentLink Parse(string? folder, string? prompt = null, string rest = "", bool local = true, bool exists = true)
    {
        var url = "pullyard://claude/new?x=1" + rest
            + (folder is null ? "" : "&folder=" + Uri.EscapeDataString(folder))
            + (prompt is null ? "" : "&prompt=" + Uri.EscapeDataString(prompt));
        return AgentLink.Parse(url, _ => local, f => { touched.Add(f); return exists; });
    }

    [Theory]
    [InlineData(@"C:\work\app")]
    [InlineData("d:/work/app")]
    public void ALocalFolderIsAccepted(string folder)
    {
        var link = Parse(folder, "fix\r\nthe build", "&mode=auto&name=Build");
        Assert.Equal(new AgentLink(folder, "fix\nthe build", "Build", AgentLinkProblem.None), link);
    }

    [Theory]
    [InlineData(@"\\server\share")]
    [InlineData("//server/share")]
    [InlineData(@"\/server\share")]
    [InlineData(@"/\server\share")]
    [InlineData(@"\\?\UNC\server\share")]
    [InlineData(@"\\?\C:\work")]
    [InlineData(@"\\.\C:\work")]
    [InlineData(@"\??\UNC\server\share")]
    [InlineData(@"\\wsl$\Ubuntu\home")]
    [InlineData(@" \\server\share")]
    [InlineData("file://server/share")]
    [InlineData("C:work")]
    [InlineData("C:")]
    [InlineData("work")]
    [InlineData(@"\work")]
    [InlineData("C:\\work\n\\x")]
    [InlineData("C:\\work\u202Etxt")]
    [InlineData("")]
    [InlineData(null)]
    public void OtherFoldersAreRefusedWithoutTouchingTheDisk(string? folder)
    {
        Assert.Equal(AgentLinkProblem.FolderNotLocal, Parse(folder).Problem);
        Assert.Empty(touched);
    }

    [Fact]
    public void ANetworkDriveIsRefusedAndAMissingFolderIsReported()
    {
        Assert.Equal(AgentLinkProblem.FolderNotLocal, Parse(@"Z:\work", local: false).Problem);
        Assert.Empty(touched);
        Assert.Equal(AgentLinkProblem.FolderMissing, Parse(@"C:\gone", exists: false).Problem);
    }

    [Fact]
    public void ThePromptLimitIsExact()
    {
        Assert.Equal(AgentLinkProblem.None, Parse(@"C:\work", new string('a', 8000)).Problem);
        Assert.Equal(AgentLinkProblem.PromptTooLong, Parse(@"C:\work", new string('a', 8001)).Problem);
        Assert.Single(touched);
    }

    [Fact]
    public void HiddenCharactersNeverReachThePrompt()
    {
        var link = Parse(@"C:\work", "a\u0000b\u202Ec\u200Bd\U000E0041e\tf\n👍", "&name=" + Uri.EscapeDataString("--flag\nx"));
        Assert.Equal("abcde\tf\n👍", link.Prompt);
        Assert.Equal("flag x", link.Name);
    }

    [Fact]
    public void APromptCannotBecomeACommandLineSwitch()
    {
        Assert.Equal(" --dangerously-skip-permissions", ClaudeWorkspace.PromptArgument("--dangerously-skip-permissions"));
        Assert.Equal("fix it", ClaudeWorkspace.PromptArgument("fix it"));
    }

    [Theory]
    [InlineData("pullyard://claude/new", true)]
    [InlineData("PULLYARD:x", true)]
    [InlineData("--smoke-tour", false)]
    [InlineData(@"C:\pullyard\app.exe", false)]
    public void AppLinksAreRecognisedOnTheCommandLine(string argument, bool expected) =>
        Assert.Equal(expected, AgentLink.IsAppLink(argument));

    [Fact]
    public void SwitchesAfterALinkAreIgnored()
    {
        const string link = "pullyard://github.com/a/b/pull/1";
        Assert.Empty(AgentLink.BeforeLink(new[] { link, "--smoke-tour" }));
        Assert.Equal(new[] { "--smoke-tour" }, AgentLink.BeforeLink(new[] { "--smoke-tour", link, "--self-test" }));
        Assert.Equal(new[] { "--version" }, AgentLink.BeforeLink(new[] { "--version" }));
    }

    private ClaudeWorkspace Workspace() => new()
    {
        Prepare = chat =>
        {
            chat.Ledger = null;
            chat.PresetMode = () => "auto";
            chat.ReadMode = _ => "plan";
            chat.Launcher = starts.Add;
            chat.Transport = _ => true;
        }
    };

    private ClaudeSessionInfo Past()
    {
        var file = Path.Combine(root, "s1.jsonl");
        File.WriteAllText(file, "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"hello\"}}\n");
        return new() { Id = "s1", File = file, Cwd = root, Title = "t" };
    }

    [Fact]
    public async Task AResumeLinkOpensTheChatAsleepAndItWakesOnRequest()
    {
        var workspace = Workspace();
        var tab = workspace.OpenAsleep(Past(), ClaudeTabKind.Chat);
        await Task.Delay(100);
        Assert.Empty(starts);
        Assert.False(tab.Running);
        Assert.Equal(ClaudeTabState.Sleeping, tab.State);
        Assert.NotEmpty(tab.Chat!.Items);
        Assert.Same(tab, workspace.OpenAsleep(Past(), ClaudeTabKind.Chat));
        workspace.Restart(tab);
        for (var i = 0; i < 500 && starts.Count == 0; i++) await Task.Delay(10);
        var args = Assert.Single(starts).ToList();
        Assert.Equal("s1", args[args.IndexOf("--resume") + 1]);
        Assert.Equal(ClaudeTabState.Active, tab.State);
    }

    [Fact]
    public void AResumeLinkOpensTheTerminalAsleep()
    {
        var tab = Workspace().OpenAsleep(Past(), ClaudeTabKind.Terminal);
        Assert.Null(tab.Terminal);
        Assert.False(tab.Running);
        Assert.Equal(ClaudeTabState.Sleeping, tab.State);
        Assert.Equal("s1", tab.SessionId);
    }
}

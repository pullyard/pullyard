using System.Text.Json.Nodes;
using PullYard.Core.Claude;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

public sealed class ResumeModeTests : IDisposable
{
    private readonly string root = Path.Combine(Path.GetTempPath(), "resume-" + Guid.NewGuid().ToString("N"));
    private readonly List<IReadOnlyList<string>> starts = new();
    private readonly List<string> sent = new();
    private string preset = "default";
    private Func<string, string?> read = SessionDestinations.LastMode;

    public ResumeModeTests() => Directory.CreateDirectory(root);

    public void Dispose() => Directory.Delete(root, true);

    private void Prepare(ChatSession chat)
    {
        chat.Ledger = null;
        chat.PresetMode = () => preset;
        chat.ReadMode = f => read(f);
        chat.Launcher = starts.Add;
        chat.Transport = o =>
        {
            if (o.Str("type") == "user") sent.Add(o.Obj("message").Arr("content").Objects().Last().Str("text")!);
            return true;
        };
    }

    private ChatSession Chat()
    {
        var chat = new ChatSession(root, root);
        Prepare(chat);
        return chat;
    }

    private string History(string? mode)
    {
        var file = Path.Combine(root, "s1.jsonl");
        File.WriteAllText(file, mode is null ? "{\"type\":\"user\"}\n" : $"{{\"type\":\"user\",\"permissionMode\":\"{mode}\"}}\n");
        return file;
    }

    private static string? Mode(IReadOnlyList<string> args)
    {
        var at = args.ToList().IndexOf("--permission-mode");
        return at < 0 ? null : args[at + 1];
    }

    private static async Task Until(Func<bool> ready)
    {
        for (var i = 0; i < 500 && !ready(); i++) await Task.Delay(10);
        Assert.True(ready());
    }

    [Theory]
    [InlineData("plan", "auto", false, "plan")]
    [InlineData("dontAsk", "default", false, "dontAsk")]
    [InlineData("manual", "auto", false, "default")]
    [InlineData("default", "plan", false, "plan")]
    [InlineData("acceptEdits", "auto", true, "acceptEdits")]
    [InlineData("auto", "acceptEdits", true, "acceptEdits")]
    [InlineData("auto", "auto", false, "auto")]
    [InlineData("bypassPermissions", "auto", false, "auto")]
    [InlineData("bypassPermissions", "default", false, "default")]
    [InlineData(null, "auto", false, "auto")]
    [InlineData(null, "plan", false, "plan")]
    [InlineData(null, "auto", true, "default")]
    [InlineData(null, "acceptEdits", true, "default")]
    [InlineData(null, "plan", true, "plan")]
    [InlineData("future", "auto", true, "default")]
    public async Task PastSessionsStartInTheStricterMode(string? own, string settings, bool withText, string expected)
    {
        preset = settings;
        var chat = Chat();
        await chat.Resume("s1", false, null, null, History(own), withText);
        var args = Assert.Single(starts);
        Assert.Equal(expected, Mode(args));
        Assert.Equal(expected, chat.PermissionMode);
        Assert.Equal("s1", args[args.ToList().IndexOf("--resume") + 1]);
        Assert.DoesNotContain("--fork-session", args);
    }

    [Fact]
    public void NewSessionsStayAsTheyAre()
    {
        Assert.Null(Mode(ChatSession.Arguments(null, false, null, null, "default")));
        Assert.Equal("plan", Mode(ChatSession.Arguments(null, false, null, null, "plan")));
        var fork = ChatSession.Arguments("s1", true, "opus", "high", "default");
        Assert.Equal("default", Mode(fork));
        Assert.Equal(new[] { "--resume", "s1", "--fork-session" }, fork.TakeLast(3));
    }

    [Fact]
    public async Task TheStartWaitsAndADoubleWakeStartsOnce()
    {
        using var gate = new ManualResetEventSlim();
        read = _ => { gate.Wait(); return "plan"; };
        preset = "auto";
        var chat = Chat();
        var first = chat.Resume("s1", false, null, null, History("plan"));
        chat.Wake();
        chat.Wake();
        chat.Send("hello");
        Assert.Empty(starts);
        Assert.Empty(sent);
        gate.Set();
        await first;
        await Task.Delay(50);
        Assert.Equal("plan", Mode(Assert.Single(starts)));
        Assert.Equal("hello", Assert.Single(sent));
    }

    [Fact]
    public async Task StopWhileWaitingStartsNothingAndALaterWakeKeepsTheRule()
    {
        using var gate = new ManualResetEventSlim();
        read = _ => { gate.Wait(); return null; };
        preset = "auto";
        var chat = Chat();
        var first = chat.Resume("s1", false, null, null, History(null), withText: true);
        chat.Stop();
        gate.Set();
        await first;
        Assert.Empty(starts);
        Assert.False(chat.Running);
        chat.Wake();
        await Until(() => starts.Count == 1);
        Assert.Equal("default", Mode(starts[0]));
    }

    [Fact]
    public async Task AModePickedByHandWins()
    {
        using var gate = new ManualResetEventSlim();
        read = _ => { gate.Wait(); return "plan"; };
        var chat = Chat();
        var first = chat.Resume("s1", false, null, null, History("plan"));
        chat.SetPermissionMode("auto");
        gate.Set();
        await first;
        Assert.Equal("auto", Mode(Assert.Single(starts)));
        chat.Running = false;
        chat.Wake();
        Assert.Equal(new[] { "auto", "auto" }, starts.Select(Mode));
    }

    [Fact]
    public async Task WakeIsNeverLooserThanTheChatOrTheSettings()
    {
        preset = "auto";
        var chat = Chat();
        chat.Start(null, false, null, null, "acceptEdits");
        chat.SessionId = "unknown-session";
        chat.Running = false;
        chat.Wake();
        await Until(() => starts.Count == 2);
        Assert.Equal("acceptEdits", Mode(starts[1]));
        chat.Running = false;
        preset = "default";
        chat.Wake();
        await Until(() => starts.Count == 3);
        Assert.Equal("default", Mode(starts[2]));
    }

    private ClaudeWorkspace Workspace() => new() { Prepare = Prepare };

    private ClaudeSessionInfo Past(string? mode) => new() { Id = "s1", File = History(mode), Cwd = root, Title = "t" };

    [Fact]
    public async Task TheWorkspaceUsesTheRuleForTheListAndForSentText()
    {
        preset = "auto";
        var workspace = Workspace();
        var tab = workspace.Resume(Past(null), kind: ClaudeTabKind.Chat);
        await Until(() => tab.Running);
        Assert.Equal("auto", Mode(starts[0]));
        workspace.Close(tab);

        var other = Workspace();
        var target = await other.SendTo(new SessionChoice(null, Past(null)), "fix it");
        await Until(() => sent.Count == 1);
        Assert.Same(target, Assert.Single(other.Tabs));
        Assert.Equal(2, starts.Count);
        Assert.Equal("default", Mode(starts[1]));
        Assert.Equal("fix it", sent[0]);
    }

    [Fact]
    public async Task AForkOfAnOpenChatKeepsItsModeAndClosingWhileWaitingStartsNothing()
    {
        var workspace = Workspace();
        var tab = workspace.Resume(Past("plan"), kind: ClaudeTabKind.Chat);
        await Until(() => tab.Running);
        tab.Chat!.SetPermissionMode("auto");
        var fork = workspace.Resume(Past("plan"), fork: true, kind: ClaudeTabKind.Chat);
        await Until(() => fork.Running);
        Assert.Equal("auto", Mode(starts[1]));
        Assert.Contains("--fork-session", starts[1]);

        using var gate = new ManualResetEventSlim();
        read = _ => { gate.Wait(); return "plan"; };
        var second = Workspace();
        var waiting = second.Resume(Past("plan"), fork: true, kind: ClaudeTabKind.Chat);
        second.Restart(waiting);
        second.Close(waiting);
        gate.Set();
        await Task.Delay(100);
        Assert.Equal(2, starts.Count);
    }
}

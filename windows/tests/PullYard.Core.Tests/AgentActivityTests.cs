using System.Text.Json.Nodes;
using PullYard.Core.Claude;
using Xunit;

namespace PullYard.Core.Tests;

public sealed class AgentActivityTests
{
    private static readonly string Repo = Path.Combine(Path.GetTempPath(), "activity", "r");
    private static readonly string Tree = Path.Combine(Repo, ".claude", "worktrees", "x");

    private static ToolItem Tool(string key, string value) => new(Guid.NewGuid().ToString(), "Bash") { Input = new JsonObject { [key] = value } };

    [Fact]
    public void FindsAgentsThatMovedIntoAWorktree()
    {
        Assert.True(AgentActivity.WorksIn(new[] { Tool("file_path", Path.Combine(Tree, "a.cs")) }, Repo, Tree));
        Assert.True(AgentActivity.WorksIn(new[] { Tool("command", "git status && cd .claude/worktrees && cd 'x' && ls") }, Repo, Tree));
        Assert.True(AgentActivity.WorksIn(new[] { Tool("command", $"dotnet test \"{Tree}\"") }, Repo, Tree));
        Assert.False(AgentActivity.WorksIn(new[] { Tool("command", "cd src; ls"), Tool("file_path", Path.Combine(Repo, "a.cs")) }, Repo, Tree));
        Assert.False(AgentActivity.WorksIn(new[] { Tool("file_path", Tree + "-2") }, Repo, Tree));
    }

    [Fact]
    public void OnlyRecentWorkCounts()
    {
        var items = new List<ChatItem> { Tool("file_path", Path.Combine(Tree, "a.cs")) };
        for (var i = 0; i < AgentActivity.Window; i++) items.Add(new NoticeItem(i.ToString(), "", false));
        Assert.False(AgentActivity.WorksIn(items, Repo, Tree));
    }
}

using PullYard.Core.Api;
using PullYard.Core.Html;
using Xunit;

namespace PullYard.Core.Tests;

public class ConversationOrderTests
{
    private static TimelineItem Comment(string id, string login, string html, string? type = null) =>
        new() { Typename = "IssueComment", Id = id, Author = new Actor { Login = login, Typename = type }, BodyHTML = html };

    private static ReviewThread Thread(string id, string? review, params string[] logins)
    {
        var t = new ReviewThread { Id = id, Path = "a.cs" };
        t.Comments.Items = logins.Select((l, i) => new ThreadComment { Id = $"{id}{i}", Author = new Actor { Login = l }, BodyHTML = $"{id}-comment-{i}", PullRequestReview = review is null ? null : new IdOnly { Id = review } }).ToList();
        return t;
    }

    private static PullRequestDetail Pr(params TimelineItem[] items)
    {
        var pr = new PullRequestDetail { BodyHTML = "the-description", Author = new Actor { Login = "alex" } };
        pr.TimelineItems.Items = items.ToList();
        return pr;
    }

    private static void InOrder(string html, params string[] markers)
    {
        var at = markers.Select(m => html.IndexOf(m, StringComparison.Ordinal)).ToList();
        Assert.DoesNotContain(-1, at);
        Assert.Equal(at.OrderBy(i => i), at);
    }

    [Fact]
    public void BothOrders()
    {
        var pr = Pr(Comment("1", "codecov", "first-item"), Comment("2", "sam", "second-item"));
        pr.TimelineItems.TotalCount = 9;
        pr.ReviewThreads.Items = new() { Thread("t", null, "sam", "alex") };
        InOrder(ConversationHtml.Render(pr, true), "the-description", "Hide bots (1)", "id=\"py-latest\"", "second-item", "first-item", "Review threads", "t-comment-0", "t-comment-1", "Showing the latest");
        var oldest = ConversationHtml.Render(pr, false);
        InOrder(oldest, "the-description", "Hide bots (1)", "Showing the latest", "first-item", "second-item", "Review threads", "t-comment-0", "t-comment-1");
        Assert.DoesNotContain("py-latest", oldest);
        Assert.Equal(ConversationHtml.Render(pr, true), ConversationHtml.Render(pr));
    }

    [Fact]
    public void IssuesHaveOrderAndBotButton()
    {
        var issue = new IssueDetail { BodyHTML = "the-description" };
        issue.TimelineItems.Items = new() { Comment("1", "vercel", "first-item"), Comment("2", "sam", "second-item") };
        InOrder(ConversationHtml.Render(issue), "the-description", "Hide bots (1)", "py-latest", "second-item", "first-item");
        InOrder(ConversationHtml.Render(issue, false), "the-description", "Hide bots (1)", "first-item", "second-item");
    }

    [Theory]
    [InlineData("coderabbitai", true)]
    [InlineData("CodeRabbitAI", true)]
    [InlineData("copilot", true)]
    [InlineData("copilot-pull-request-reviewer", true)]
    [InlineData("copilot-swe-agent", true)]
    [InlineData("github-actions", true)]
    [InlineData("dependabot", true)]
    [InlineData("renovate-bot", true)]
    [InlineData("codecov", true)]
    [InlineData("sonarcloud", true)]
    [InlineData("vercel", true)]
    [InlineData("netlify", true)]
    [InlineData("anything[BOT]", true)]
    [InlineData("robot", false)]
    [InlineData("my-bot", false)]
    [InlineData("", false)]
    [InlineData(null, false)]
    public void BotLogins(string? login, bool bot) => Assert.Equal(bot, ConversationBots.IsBot(login));

    [Fact]
    public void BotType()
    {
        Assert.True(ConversationBots.IsBot(new Actor { Login = "house-helper", Typename = "Bot" }));
        Assert.False(ConversationBots.IsBot(new Actor { Login = "sam", Typename = "User" }));
        Assert.False(ConversationBots.IsBot((Actor?)null));
        Assert.Contains("__typename", Q.Actor);
    }

    [Fact]
    public void NoButtonWithoutBots()
    {
        var html = ConversationHtml.Render(Pr(Comment("1", "sam", "x")));
        Assert.DoesNotContain("data-bots", html);
        Assert.DoesNotContain("data-bot", html);
    }

    [Fact]
    public void ThreadWithAPersonIsNotCollapsed()
    {
        TimelineItem Review(string id) => new() { Typename = "PullRequestReview", Id = id, State = "COMMENTED", Author = new Actor { Login = "coderabbitai" }, BodyHTML = "review-" + id };
        var pr = Pr(Review("r1"), Review("r2"));
        pr.ReviewThreads.Items = new() { Thread("a", "r1", "coderabbitai"), Thread("b", "r2", "coderabbitai", "sam"), Thread("c", null, "copilot"), Thread("d", null, "copilot", "sam") };
        var html = ConversationHtml.Render(pr);
        Assert.Contains("Hide bots (2)", html);
        Assert.Contains("Show bots (2)", html);
        Assert.Contains("data-bot data-key=\"r1\"", html);
        Assert.DoesNotContain("data-key=\"r2\"", html);
        Assert.Contains("data-bot data-key=\"c\"", html);
        Assert.DoesNotContain("data-key=\"d\"", html);
    }

    [Fact]
    public void NamesStayEscaped()
    {
        var html = ConversationHtml.Render(Pr(Comment("\"><i>", "<b>x</b>[bot]", "ok")));
        Assert.DoesNotContain("<i>", html);
        Assert.Contains("&lt;b&gt;x&lt;/b&gt;[bot]", html);
        Assert.Contains("data-key=\"&quot;&gt;&lt;i&gt;\"", html);
    }
}

using PullYard.Core.Api;

namespace PullYard.Core.Html;

public static class ConversationBots
{
    private static readonly HashSet<string> Known = new(StringComparer.OrdinalIgnoreCase)
    {
        "coderabbitai", "copilot", "copilot-pull-request-reviewer", "copilot-swe-agent", "github-actions", "dependabot", "renovate", "codecov", "sonarcloud", "vercel", "netlify"
    };

    public static bool IsBot(Actor? actor) => actor?.Typename == "Bot" || IsBot(actor?.Login);

    public static bool IsBot(string? login)
    {
        if (string.IsNullOrEmpty(login)) return false;
        if (login.EndsWith("[bot]", StringComparison.OrdinalIgnoreCase)) return true;
        return Known.Contains(login.EndsWith("-bot", StringComparison.OrdinalIgnoreCase) ? login[..^4] : login);
    }

    public static bool HasPerson(ReviewThread thread) => thread.Comments.Items.Any(c => !IsBot(c.Author));

    public static bool Collapses(ReviewThread thread) => thread.Comments.Items.Count > 0 && !HasPerson(thread);

    public static bool Collapses(TimelineItem item, IReadOnlyList<ReviewThread> threads) => item.Typename switch
    {
        "IssueComment" => IsBot(item.Author),
        "PullRequestReview" => IsBot(item.Author) && !threads.Any(HasPerson) && (threads.Count > 0 || !string.IsNullOrWhiteSpace(item.BodyHTML)),
        _ => false
    };
}

using PullYard.Core.Theming;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

public class FmtMiddleTests
{
    [Fact]
    public void MiddleKeepsTheEndsAndTheLimit()
    {
        const string one = @"C:\Users\alex\AppData\Local\Temp\web-app\.claude\worktrees\tidy-search-styles-a1b2c3";
        const string two = @"C:\Users\alex\AppData\Local\Temp\web-app\.claude\worktrees\cancel-stale-searches-d4e5f6";
        Assert.Equal(58, Fmt.Middle(one, 58).Length);
        Assert.StartsWith(@"C:\Users\", Fmt.Middle(one, 58));
        Assert.EndsWith("tidy-search-styles-a1b2c3", Fmt.Middle(one, 58));
        Assert.NotEqual(Fmt.Middle(one, 58), Fmt.Middle(two, 58));
        Assert.Equal("short", Fmt.Middle("short", 5));
        Assert.Equal("🚀…a🚀c", Fmt.Middle("🚀aaaaa🚀c", 7));
        Assert.Equal("…🚀c", Fmt.Middle("🚀aaaaa🚀c", 5));
    }

    [Fact]
    public void ChatCardsHaveAnEdgeOnlyInLight()
    {
        Assert.Contains("--cardline:transparent;", ThemeTokens.CssVars(false, true));
        Assert.DoesNotContain("--cardline:transparent;", ThemeTokens.CssVars(false, false));
    }
}

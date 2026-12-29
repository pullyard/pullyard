using PullYard.Core.Html;
using PullYard.Core.Theming;
using Xunit;

namespace PullYard.Core.Tests;

public class ThemeTokensTests
{
    private static readonly uint White = 0xFFFFFFFF;

    private static uint Backdrop(bool system, bool dark) => ThemeTokens.Resolve("window", system, dark);

    private static uint Surface(string key, bool system, bool dark) => ThemeTokens.Over(ThemeTokens.Resolve(key, system, dark), Backdrop(system, dark));

    [Fact]
    public void BrandAndSystemResolveDifferentSurfaces()
    {
        Assert.Equal(0xFFFFFFFFu, ThemeTokens.Resolve("panel", false, false));
        Assert.Equal(0xFF121419u, ThemeTokens.Resolve("panel", false, true));
        Assert.Equal(0xB3FFFFFFu, ThemeTokens.Resolve("panel", true, false));
        Assert.Equal(0x0DFFFFFFu, ThemeTokens.Resolve("panel", true, true));
        Assert.Equal(0x80FFFFFFu, ThemeTokens.Resolve("list", true, false));
        Assert.Equal(0x4C3A3A3Au, ThemeTokens.Resolve("list", true, true));
        Assert.Equal(0u, ThemeTokens.Resolve("sidebar", true, true) >> 24);
        Assert.Equal(0u, ThemeTokens.Resolve("bar", true, false) >> 24);
    }

    [Fact]
    public void LinesUseTheSpecifiedOpacity()
    {
        Assert.Equal(0x1714171Fu, ThemeTokens.Resolve("line", false, false));
        Assert.Equal(0x14E8EAF0u, ThemeTokens.Resolve("line", false, true));
        Assert.Equal(0x2914171Fu, ThemeTokens.Resolve("lineStrong", false, false));
        Assert.Equal(0x26E8EAF0u, ThemeTokens.Resolve("lineStrong", false, true));
        Assert.Equal(0x0F000000u, ThemeTokens.Resolve("line", true, false));
        Assert.Equal(0x28FFFFFFu, ThemeTokens.Resolve("lineStrong", true, true));
    }

    [Fact]
    public void SystemStyleTakesAccentFromTheSystem()
    {
        var accent = new SystemAccent(0xFF8E562E, 0xFF6B3F1F, 0xFFE0B48C, 0xFFF0D4BC);
        Assert.Equal(0xFF8E562Eu, ThemeTokens.Resolve("accent", true, false, accent));
        Assert.Equal(0xFFE0B48Cu, ThemeTokens.Resolve("accent", true, true, accent));
        Assert.Equal(0xFF6B3F1Fu, ThemeTokens.Resolve("link", true, false, accent));
        Assert.Equal(0xFFF0D4BCu, ThemeTokens.Resolve("sky", true, true, accent));
        Assert.Equal(0xFF8E562Eu, ThemeTokens.Resolve("accentFill", true, true, accent));
        Assert.Equal(0xFF1F6FA3u, ThemeTokens.Resolve("accent", false, false, accent));
        Assert.Equal(0xFF1D70A6u, ThemeTokens.Resolve("accentFill", false, true, accent));
    }

    [Fact]
    public void UnknownKeyFallsBackToMuted()
    {
        Assert.Equal(ThemeTokens.Resolve("muted", false, true), ThemeTokens.Resolve("nope", false, true));
        Assert.False(ThemeTokens.Has("nope"));
        Assert.True(ThemeTokens.Has("sky"));
    }

    [Theory]
    [InlineData("accentFill")]
    [InlineData("greenFill")]
    [InlineData("violetFill")]
    [InlineData("redFill")]
    [InlineData("slateFill")]
    [InlineData("coralFill")]
    public void FillsCarryWhiteTextInEveryMode(string key)
    {
        foreach (var system in new[] { false, true })
        foreach (var dark in new[] { false, true })
        {
            Assert.True(ThemeTokens.Contrast(White, ThemeTokens.Resolve(key, system, dark)) >= 4.5, $"{key} system={system} dark={dark}");
            Assert.Equal(White, ThemeTokens.Resolve("onFill", system, dark));
        }
    }

    [Theory]
    [InlineData("text", 7.0)]
    [InlineData("muted", 4.5)]
    [InlineData("dim", 4.0)]
    public void TextStaysLegibleOnEverySurface(string key, double minimum)
    {
        foreach (var system in new[] { false, true })
        foreach (var dark in new[] { false, true })
        foreach (var surface in new[] { "list", "panel", "raised" })
        {
            var background = Surface(surface, system, dark);
            var ratio = ThemeTokens.Contrast(ThemeTokens.Resolve(key, system, dark), background);
            Assert.True(ratio >= minimum, $"{key} on {surface} system={system} dark={dark}: {ratio:0.00}");
        }
    }

    [Theory]
    [InlineData("amber")]
    [InlineData("green")]
    [InlineData("coral")]
    [InlineData("sky")]
    public void SmallColouredTextUsesLegibleVariants(string key)
    {
        var text = ThemeTokens.TextKey(key);
        foreach (var system in new[] { false, true })
        foreach (var dark in new[] { false, true })
        {
            var ratio = ThemeTokens.Contrast(ThemeTokens.Resolve(text, system, dark), Surface("raised", system, dark));
            Assert.True(ratio >= 4.5, $"{text} system={system} dark={dark}: {ratio:0.00}");
        }
    }

    [Theory]
    [InlineData("text", "window sidebar list panel raised sunken bar button")]
    [InlineData("muted", "window sidebar list panel raised sunken bar button")]
    [InlineData("dim", "window sidebar list panel raised")]
    [InlineData("gutter", "panel code")]
    [InlineData("accent", "list panel raised")]
    [InlineData("link", "window list panel raised")]
    [InlineData("violet", "list panel raised")]
    [InlineData("slate", "list panel raised")]
    [InlineData("amberInk", "list panel raised")]
    [InlineData("greenText", "list panel raised")]
    [InlineData("coralInk", "list panel raised")]
    [InlineData("redInk", "list panel raised")]
    public void GraphiteTextIsReadableOnPlainHoveredAndSelectedSurfaces(string key, string surfaces)
    {
        foreach (var dark in new[] { false, true })
        foreach (var surface in surfaces.Split(' '))
        foreach (var state in new[] { "", "hover", "selected" })
        {
            if (key == "gutter" && state.Length > 0) continue;
            var background = Surface(surface, false, dark);
            if (state.Length > 0) background = ThemeTokens.Over(ThemeTokens.Resolve(state, false, dark), background);
            var ratio = ThemeTokens.Contrast(ThemeTokens.Resolve(key, false, dark), background);
            Assert.True(ratio >= 4.5, $"{key} on {surface} {state} dark={dark}: {ratio:0.00}");
        }
    }

    [Theory]
    [InlineData("todoInk", "muted", 0.14)]
    [InlineData("progressInk", "sky", 0.14)]
    [InlineData("doneInk", "green", 0.14)]
    [InlineData("greenText", "greenText", 0.12)]
    [InlineData("amberInk", "amberInk", 0.12)]
    [InlineData("coralInk", "coralInk", 0.12)]
    [InlineData("redInk", "redInk", 0.12)]
    [InlineData("violet", "violet", 0.12)]
    [InlineData("slate", "slate", 0.12)]
    [InlineData("link", "link", 0.12)]
    public void GraphiteStatusChipsAreReadable(string ink, string tint, double opacity)
    {
        foreach (var dark in new[] { false, true })
        foreach (var surface in new[] { "list", "panel", "raised" })
        {
            var background = ThemeTokens.Over(ThemeTokens.Fade(ThemeTokens.Resolve(tint, false, dark), opacity), Surface(surface, false, dark));
            var ratio = ThemeTokens.Contrast(ThemeTokens.Resolve(ink, false, dark), background);
            Assert.True(ratio >= 4.5, $"{ink} chip on {surface} dark={dark}: {ratio:0.00}");
        }
    }

    [Fact]
    public void GutterStaysReadableOnChangedLines()
    {
        foreach (var dark in new[] { false, true })
        foreach (var (key, opacity) in new[] { ("green", dark ? 0.14 : 0.12), ("red", dark ? 0.14 : 0.11), ("link", 0.08) })
        {
            var background = ThemeTokens.Over(ThemeTokens.Fade(ThemeTokens.Resolve(key, false, dark), opacity), Surface("panel", false, dark));
            Assert.True(ThemeTokens.Contrast(ThemeTokens.Resolve("gutter", false, dark), background) >= 4.5, $"{key} dark={dark}");
        }
    }

    [Fact]
    public void DecorationIsNeutralOnlyInGraphite()
    {
        foreach (var dark in new[] { false, true })
        {
            Assert.Equal(ThemeTokens.Resolve("muted", false, dark), ThemeTokens.Resolve(ThemeTokens.Decor("violet"), false, dark));
            Assert.Equal(ThemeTokens.Resolve("violet", true, dark), ThemeTokens.Resolve(ThemeTokens.Decor("violet"), true, dark));
            Assert.Equal(ThemeTokens.Resolve("sky", true, dark), ThemeTokens.Resolve(ThemeTokens.Decor("sky"), true, dark));
        }
        Assert.Equal(ThemeTokens.Decor("teal"), ThemeTokens.Decor(ThemeTokens.Decor("teal")));
        Assert.Equal("teal", ThemeTokens.Undecorated(ThemeTokens.Decor("teal")));
    }

    [Theory]
    [InlineData("Light", false)]
    [InlineData("Dark", true)]
    public void BrandXamlUsesTheSameColoursAsTheTokens(string dictionary, bool dark)
    {
        var folder = new DirectoryInfo(AppContext.BaseDirectory);
        while (folder is not null && !File.Exists(Path.Combine(folder.FullName, "src", "PullYard", "Themes", "Brand.xaml"))) folder = folder.Parent;
        Assert.NotNull(folder);
        var document = System.Xml.Linq.XDocument.Load(Path.Combine(folder.FullName, "src", "PullYard", "Themes", "Brand.xaml"));
        System.Xml.Linq.XNamespace x = "http://schemas.microsoft.com/winfx/2006/xaml";
        var brushes = document.Descendants().Single(e => (string?)e.Attribute(x + "Key") == dictionary).Elements()
            .Where(e => e.Name.LocalName == "SolidColorBrush")
            .ToDictionary(e => (string)e.Attribute(x + "Key")!, e => (string)e.Attribute("Color")!);
        foreach (var key in new[] { "window", "sidebar", "list", "panel", "raised", "sunken", "bar", "line", "lineStrong", "text", "muted", "dim", "accent", "sky", "violet", "coral", "green", "red", "amber", "teal", "indigo", "slate", "hover", "selected", "link" })
        {
            var name = $"Sy{char.ToUpperInvariant(key[0])}{key[1..]}Brush";
            Assert.True(brushes[name] == $"#{ThemeTokens.Resolve(key, false, dark):X8}", $"{dictionary} {name}: {brushes[name]}");
        }
        Assert.Equal($"#{ThemeTokens.Resolve("overlay", false, dark):X8}", brushes["SyDialogBrush"]);
    }

    [Fact]
    public void FillKeysMapStateColours()
    {
        Assert.Equal("accentFill", ThemeTokens.FillKey("accent"));
        Assert.Equal("greenFill", ThemeTokens.FillKey("green"));
        Assert.Equal("violetFill", ThemeTokens.FillKey("violet"));
        Assert.Equal("redFill", ThemeTokens.FillKey("red"));
        Assert.Equal("slateFill", ThemeTokens.FillKey("slate"));
        Assert.Equal("coralFill", ThemeTokens.FillKey("coral"));
        Assert.Equal("amber", ThemeTokens.FillKey("amber"));
    }

    [Fact]
    public void ContrastAndCompositingMatchKnownValues()
    {
        Assert.Equal(21.0, ThemeTokens.Contrast(0xFF000000, White), 2);
        Assert.Equal(1.0, ThemeTokens.Contrast(White, White), 2);
        Assert.Equal(0xFF7F7F7Fu, ThemeTokens.Over(0x80000000, White));
        Assert.Equal(0x0AFFFFFFu, ThemeTokens.Fade(0x14FFFFFF, 0.5));
    }

    [Fact]
    public void CssFormatsOpaqueAndTranslucentColours()
    {
        Assert.Equal("#1a2333", ThemeTokens.Css(0xFF1A2333));
        Assert.Equal("rgba(255,255,255,0.702)", ThemeTokens.Css(0xB3FFFFFF));
        Assert.Equal("rgba(0,0,0,0)", ThemeTokens.Css(0x00000000));
    }

    [Fact]
    public void CssVarsFollowTheActiveStyle()
    {
        var brand = ThemeTokens.CssVars(false, true);
        Assert.Contains("--fg:#eceef2;", brand);
        Assert.Contains("--page:#121419;", brand);
        Assert.Contains("--fill:#1d70a6;", brand);
        Assert.Contains("color-scheme:dark;", brand);
        var system = ThemeTokens.CssVars(true, false);
        Assert.Contains("--fg:rgba(0,0,0,0.894);", system);
        Assert.Contains("--page:transparent;", system);
        Assert.Contains("--green:#0f7b0f;", system);
        Assert.Contains("--raised:#f9f9f9;", system);
        Assert.Contains("--code:#f5f5f5;", system);
        Assert.Contains("--card:rgba(255,255,255,0.702);", system);
        Assert.Contains("color-scheme:light;", system);
        Assert.DoesNotContain("#0969da", system);
    }

    [Fact]
    public void ConversationCssUsesSuppliedVars()
    {
        var before = ConversationHtml.Vars;
        try
        {
            ConversationHtml.Vars = ":root{--fg:#123456;}";
            Assert.StartsWith(":root{--fg:#123456;}", ConversationHtml.Css);
            ConversationHtml.Vars = null;
            Assert.StartsWith(":root{--fg:", ConversationHtml.Css);
            Assert.DoesNotContain("#cf222e", ConversationHtml.Css);
        }
        finally
        {
            ConversationHtml.Vars = before;
        }
    }
}

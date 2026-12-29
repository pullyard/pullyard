using System.Net;
using System.Text;
using PullYard.Core.Update;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

public sealed class ChangelogFactAttribute : FactAttribute
{
    public ChangelogFactAttribute()
    {
        if (Find() is null) Skip = "docs/changelog.html is not part of this copy";
    }

    public static string? Find()
    {
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir is not null; dir = dir.Parent)
            if (Path.Combine(dir.FullName, "docs", "changelog.html") is var file && File.Exists(file)) return file;
        return null;
    }
}

public sealed class WhatsNewTests : IDisposable
{
    private readonly string dir = Directory.CreateTempSubdirectory("pullyard-whats-new").FullName;

    private string FilePath => Path.Combine(dir, "settings.json");

    public void Dispose() => Directory.Delete(dir, true);

    private static string Article(string version, string groups, string extra = "<time class=\"date\">May 1, 2026</time><h2>Big &amp; new</h2><p class=\"lede\">All\n  of it.</p>") =>
        $"<article class=\"release\" id=\"v{version}\">{extra}{groups}</article>";

    private static string Group(string kind, string title, params string[] items) => $"<div class=\"group {kind}\">\n<h3><i></i>{title}</h3><ul>{string.Join("\n", items)}</ul></div>";

    [Fact]
    public void ReadsEveryGroupInOrder()
    {
        var html = Article("1.2.0",
            Group("g-new", "New", "<li>a</li>") + Group("g-improved", "Improved", "<li>b</li>") + Group("g-fixed", "Fixed", "<li>c</li>") +
            Group("g-security", "Security", "<li>d</li>") + Group("g-note", "Note", "<li>e</li>") + Group("other", "Something", "<li>f</li><li>g</li>"));
        var release = WhatsNewPage.Exact(html, "1.2.0")!;
        Assert.Equal(new[] { WhatsNewKind.New, WhatsNewKind.Improved, WhatsNewKind.Fixed, WhatsNewKind.Security, WhatsNewKind.Note, WhatsNewKind.Note }, release.Groups.Select(g => g.Kind));
        Assert.Equal("Something", release.Groups[^1].Title);
        Assert.Equal(7, release.Count);
        Assert.Equal(("1.2.0", "May 1, 2026", "Big & new", "All of it."), (release.Version, release.Date, release.Title, release.Lede));
    }

    [Fact]
    public void KeepsOnlyItemsForThisPlatform()
    {
        var html = Article("1.0", Group("g-new", "New", "<li data-os=\"mac\">mac</li>", "<li data-os=\"mac windows linux\">three</li>", "<li data-os=\"windows\">win</li>", "<li data-os=\"all\">all</li>", "<li>none</li>") + Group("g-fixed", "Fixed", "<li data-os=\"mac\">x</li>"));
        Assert.Equal(new[] { "three", "win", "all", "none" }, Assert.Single(WhatsNewPage.Exact(html, "1.0")!.Groups).Items.Select(i => i.Text));
        Assert.Equal(3, WhatsNewPage.Exact(html, "1.0", "linux")!.Count);
        Assert.Null(WhatsNewPage.Exact(Article("1.0", Group("g-new", "New", "<li data-os=\"mac\">x</li>")), "1.0"));
    }

    [Theory]
    [InlineData("<b>Drafts are kept.</b> They come back.", "Drafts are kept", "They come back.")]
    [InlineData("<b>Really?</b> Yes.", "Really?", "Yes.")]
    [InlineData("<b>Now:</b> this", "Now:", "this")]
    [InlineData("<b>Search in chat</b> finds text.", null, "Search in chat finds text.")]
    [InlineData("<b>Only a headline.</b>", null, "Only a headline.")]
    [InlineData("Uses <code>a &lt;b&gt;</code> &#8984;K&hellip; and\n   <a href=\"x\">more</a>&nbsp;", null, "Uses a <b> ⌘K… and more")]
    public void SplitsTheHeadline(string html, string? headline, string text) => Assert.Equal(new WhatsNewItem(headline, text), WhatsNewPage.Item(html));

    [Theory]
    [InlineData("")]
    [InlineData("<html><body>Sign in to the hotel network</body></html>")]
    [InlineData("<article class=\"release\" id=\"v1.0\"><div class=\"group g-new\"><h3>New</h3><ul><li>a</li>")]
    [InlineData("<article class=\"release\" id=\"v1.0\"><h2>x</h2></article>")]
    [InlineData("<article class=\"release\" id=\"v1.0\"><div class=\"group g-new\"><h3>New</h3><ul><li>a</ul></div></article>")]
    public void BrokenPagesGiveNothing(string html)
    {
        Assert.Null(WhatsNewPage.Exact(html, "1.0"));
        Assert.Null(WhatsNewPage.Latest(html, "1.0"));
    }

    [Fact]
    public void AnUnclosedReleaseDoesNotSwallowTheNextOne()
    {
        var html = "<article class=\"release\" id=\"v2.0\"><h2>Broken</h2>" + Article("1.0", Group("g-new", "New", "<li>a</li>"));
        Assert.Null(WhatsNewPage.Exact(html, "2.0"));
        Assert.Equal("1.0", WhatsNewPage.Latest(html, "2.0")!.Version);
    }

    [Fact]
    public void PicksTheExactOrTheNewestVersionAtOrBelow()
    {
        string One(string v) => Article(v, Group("g-new", "New", $"<li>{v}</li>"), "");
        var html = One("2.9.0") + One("2.16.0") + One("2.15.0") + Article("2.15.1", Group("g-new", "New", "<li data-os=\"mac\">x</li>"));
        Assert.Null(WhatsNewPage.Exact(html, "2.15"));
        Assert.Equal("2.15.0", WhatsNewPage.Exact(html, "2.15.0")!.Version);
        Assert.Equal("2.15.0", WhatsNewPage.Latest(html, "2.15.2")!.Version);
        Assert.Equal("2.9.0", WhatsNewPage.Latest(html, "2.10.0")!.Version);
        Assert.Null(WhatsNewPage.Latest(html, "2.8.0"));
        Assert.Equal("PullYard 2.15.0", WhatsNewPage.Exact(html, "2.15.0")!.Title);
        Assert.Null(WhatsNewPage.Exact(html, "2.15.0")!.Date);
        Assert.True(Releases.Compare("2.9", "2.15") < 0);
    }

    [Theory]
    [InlineData(null, true, true, WhatsNewStep.Nothing)]
    [InlineData("2.0.0", true, true, WhatsNewStep.Nothing)]
    [InlineData(null, false, false, WhatsNewStep.Store)]
    [InlineData(null, false, true, WhatsNewStep.Load)]
    [InlineData("2.9.0", false, true, WhatsNewStep.Load)]
    [InlineData("2.15.0", false, true, WhatsNewStep.Store)]
    [InlineData("2.16.0", false, true, WhatsNewStep.Store)]
    public void DecidesAtStart(string? stored, bool development, bool hadSettings, WhatsNewStep expected) => Assert.Equal(expected, WhatsNewGate.Decide("2.15.0", stored, development, hadSettings));

    private static Func<string, Task<WhatsNewLoad>> Answer(WhatsNewRelease? release, bool loaded) => _ => Task.FromResult(new WhatsNewLoad(release, loaded));

    [Fact]
    public async Task AFreshInstallOnlyRemembersTheVersion()
    {
        var settings = new Settings(FilePath);
        var gate = new WhatsNewGate(settings, "2.15.0", false);
        Assert.Null(await gate.Check(_ => throw new InvalidOperationException("asked for the notes")));
        Assert.Equal("2.15.0", new Settings(FilePath).GetString(Keys.WhatsNewVersion));
    }

    [Fact]
    public async Task AnUpdateIsStoredWhenShownOrEmptyButNotWhenItCouldNotLoad()
    {
        File.WriteAllText(FilePath, "{\"pollInterval\": 30}");
        var settings = new Settings(FilePath);
        var gate = new WhatsNewGate(settings, "2.15.0", false);
        Assert.Null(await gate.Check(Answer(null, false)));
        Assert.Null(settings.GetString(Keys.WhatsNewVersion));
        var release = new WhatsNewRelease("2.15.0", null, "x", "", Array.Empty<WhatsNewGroup>());
        Assert.Same(release, await gate.Check(Answer(release, true)));
        Assert.Null(settings.GetString(Keys.WhatsNewVersion));
        gate.Store();
        Assert.Null(await gate.Check(_ => throw new InvalidOperationException("asked again")));
        settings.Set(Keys.WhatsNewVersion, "2.9.0");
        Assert.Null(await gate.Check(Answer(null, true)));
        Assert.Equal("2.15.0", settings.GetString(Keys.WhatsNewVersion));
        settings.Set(Keys.WhatsNewVersion, "3.0.0");
        Assert.Null(await gate.Check(_ => throw new InvalidOperationException("asked after a downgrade")));
        Assert.Equal("2.15.0", settings.GetString(Keys.WhatsNewVersion));
    }

    private sealed class Web : HttpMessageHandler
    {
        public Func<HttpResponseMessage> Reply = () => throw new HttpRequestException("offline");
        public int Calls;

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            Calls++;
            Assert.Equal(WhatsNewPage.Url, request.RequestUri!.ToString());
            return Task.FromResult(Reply());
        }

        public static HttpResponseMessage Ok(string body, HttpStatusCode status = HttpStatusCode.OK) => new(status) { Content = new StringContent(body, Encoding.UTF8, "text/html") };
    }

    [Fact]
    public async Task AsksTheSiteOnlyWhenTheBundledPageLacksTheVersion()
    {
        var web = new Web();
        var bundled = Article("1.0", Group("g-new", "New", "<li>a</li>")) + Article("1.1", Group("g-new", "New", "<li data-os=\"mac\">a</li>"));
        var loader = new WhatsNewLoader(() => bundled, web);
        Assert.Equal("1.0", (await loader.Exact("1.0")).Release!.Version);
        Assert.Equal(new WhatsNewLoad(null, true), await loader.Exact("1.1"));
        Assert.Equal("1.0", (await loader.Latest("1.1")).Release!.Version);
        Assert.Equal(0, web.Calls);
        Assert.Equal(new WhatsNewLoad(null, false), await loader.Exact("2.0"));
        web.Reply = () => Web.Ok(Article("2.0", Group("g-new", "New", "<li>b</li>")));
        Assert.Equal("2.0", (await loader.Exact("2.0")).Release!.Version);
        Assert.Equal(new WhatsNewLoad(null, true), await loader.Exact("2.1"));
        web.Reply = () => Web.Ok("moved", HttpStatusCode.NotFound);
        Assert.False((await loader.Exact("2.0")).Loaded);
        web.Reply = () => Web.Ok("<html>Sign in to the hotel network</html>");
        Assert.False((await loader.Exact("2.0")).Loaded);
        web.Reply = () => Web.Ok(Article("2.0", Group("g-new", "New", "<li>b</li>")) + new string(' ', WhatsNewPage.MaxBytes));
        Assert.False((await loader.Exact("2.0")).Loaded);
        Assert.False((await new WhatsNewLoader(() => throw new IOException("locked"), new Web()).Latest("2.0")).Loaded);
    }

    [ChangelogFact]
    public void TheRealChangelogHasItemsForBothPlatforms()
    {
        var html = File.ReadAllText(ChangelogFactAttribute.Find()!);
        var versions = WhatsNewPage.Versions(html);
        Assert.Equal(html.Split("<article class=\"release\"").Length - 1, versions.Count);
        foreach (var platform in new[] { "windows", "linux" })
        {
            var release = WhatsNewPage.Latest(html, versions[0], platform)!;
            Assert.True(release.Count > 0);
            Assert.NotNull(release.Date);
            Assert.All(versions.Select(v => WhatsNewPage.Exact(html, v, platform)).Where(r => r is not null).SelectMany(r => r!.Groups).SelectMany(g => g.Items), i => Assert.DoesNotContain("<", i.Text));
        }
        Assert.Equal(new[] { WhatsNewKind.New, WhatsNewKind.Improved, WhatsNewKind.Fixed }, WhatsNewPage.Exact(html, "2.15.0")!.Groups.Select(g => g.Kind));
        Assert.Contains(WhatsNewPage.Exact(html, "2.15.0")!.Groups[0].Items, i => i.Headline == "Drafts are kept");
        Assert.Null(WhatsNewPage.Exact(html, "2.11.0"));
        Assert.NotNull(WhatsNewPage.Exact(html, "2.11.0", "mac"));
    }

    [Fact]
    public void PlatformBadgeIsNotPartOfTheText()
    {
        Assert.Equal(new WhatsNewItem("Tray", "Closes to the tray."), WhatsNewPage.Item("<span class=\"os\">Windows</span><b>Tray.</b> Closes to the tray."));
        Assert.Equal(new WhatsNewItem(null, "Faster start"), WhatsNewPage.Item("<span class=\"os\">Windows</span>Faster start"));
    }
}

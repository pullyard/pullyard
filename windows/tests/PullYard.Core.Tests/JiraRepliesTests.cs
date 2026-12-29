using System.Diagnostics;
using System.Net;
using System.Text;
using PullYard.Core.Api;
using PullYard.Core.Jira;
using PullYard.Core.Theming;
using Xunit;

namespace PullYard.Core.Tests;

public class JiraRepliesTests : IDisposable
{
    private const string Move = "/rest/api/2/issue/WEB-42/transitions";
    private const string Item = "/rest/api/2/issue/WEB-42";
    private const string Page = "Jira sent a web page instead of data. Check the address: it should be just your site, like acme.atlassian.net.";

    private readonly string dir = Path.Combine(Path.GetTempPath(), "pullyard-jira-replies-" + Guid.NewGuid().ToString("N"));

    public void Dispose()
    {
        if (Directory.Exists(dir)) Directory.Delete(dir, true);
    }

    private static JiraClient Client(ForgeStub stub) => new(JiraSamples.Acme, "Bearer t", stub.Client());

    private static string Failure(int status, string body) => JiraClient.Failure(status, Encoding.UTF8.GetBytes(body)).Message;

    [Theory]
    [InlineData(HttpStatusCode.NoContent)]
    [InlineData(HttpStatusCode.OK)]
    public async Task EmptyReplyConfirmsTheMove(HttpStatusCode status)
    {
        var stub = new ForgeStub();
        stub.Routes[Move] = (status, "");
        await Client(stub).Transition("WEB-42", "31");
        Assert.Equal(HttpMethod.Post, stub.Requests.Single().Method);
    }

    [Theory]
    [InlineData("<html>Sign in</html>")]
    [InlineData("{}")]
    public async Task AnyOtherReplyIsNotAMove(string body)
    {
        var stub = new ForgeStub();
        stub.Routes[Move] = (HttpStatusCode.OK, body);
        var error = await Assert.ThrowsAsync<ApiException>(() => Client(stub).Transition("WEB-42", "31"));
        Assert.Equal(Page, JiraConnections.Explain(error, "acme.atlassian.net"));
    }

    [Fact]
    public void MissingFieldsAreNamed()
    {
        Assert.Equal("Resolution is required. Add a comment. Finish this change in Jira.", Failure(400, """{"errorMessages":[],"errors":{"resolution":"Resolution is required.","comment":"Add a comment."}}"""));
        Assert.Equal("Jira 400: Not allowed", Failure(400, """{"errorMessages":["Not allowed"],"errors":{"resolution":"Resolution is required."}}"""));
        Assert.Equal("Jira 400: error", Failure(400, """{"errorMessages":[],"errors":{}}"""));
        Assert.Equal("Jira 500: error", Failure(500, """{"errors":{"a":"b"}}"""));
    }

    [Theory]
    [InlineData("""{"fields":{"summary":"x"}}""")]
    [InlineData("""{"key":"","fields":{"summary":"x"}}""")]
    [InlineData("""{"key":"WEB-42"}""")]
    [InlineData("""{"key":"WEB-42","fields":[]}""")]
    public async Task IncompleteItemFailsAndIsNotCached(string body)
    {
        var stub = new ForgeStub();
        stub.Routes[Item] = (HttpStatusCode.OK, body);
        var store = JiraSamples.Store(dir, stub, ("c1", "acme.atlassian.net", "t"));
        var detail = await store.LoadDetail(JiraSamples.Item("WEB-42"), null);
        Assert.Equal(JiraDetailState.Failed, detail.State);
        Assert.StartsWith("Jira sent a response", detail.Message);
        await Assert.ThrowsAsync<ApiException>(() => store.FetchIssue("WEB-42", null));
        Assert.Null(store.CachedIssue("WEB-42", null));
    }

    [Theory]
    [InlineData("It&#8217;s caf&eacute;", "It’s café")]
    [InlineData("&lt;div&gt; stays", "<div> stays")]
    [InlineData("&amp;lt; and &amp;#39;", "&lt; and &#39;")]
    [InlineData("a&nbsp;&nbsp;b", "a b")]
    [InlineData("<a href=\"https://a.example\">&amp;lt;b&amp;gt; &hellip;</a>", "[&lt;b&gt; …](https://a.example)")]
    [InlineData("<a href=\"https://a.example\">x</a> &#2;y&#3;9&#4;", "[x](https://a.example) y9")]
    public void EntitiesAreDecodedOnce(string html, string expected)
    {
        Assert.Equal(expected, JiraText.RichText(html, JiraSamples.Acme));
    }

    [Theory]
    [InlineData("<a x ", "")]
    [InlineData("<a>", "")]
    [InlineData("<a href=\"", "")]
    [InlineData("<pre ", "")]
    [InlineData("<pre>", "")]
    [InlineData("<", "")]
    [InlineData("<li ", "")]
    [InlineData("x", "<a ")]
    [InlineData("[", "")]
    public void MalformedDescriptionIsReadQuickly(string piece, string start)
    {
        var html = "Before " + start + string.Concat(Enumerable.Repeat(piece, 100_000 / piece.Length)) + (start.Length > 0 ? ">y</a>" : "");
        var watch = Stopwatch.StartNew();
        var text = JiraText.RichText(html, JiraSamples.Acme);
        JiraText.Parts(text);
        Assert.StartsWith("Before", text);
        Assert.True(watch.Elapsed < TimeSpan.FromSeconds(5), $"{piece}: {watch.Elapsed}");
    }

    [Fact]
    public async Task SignatureFollowsKeysRulesAndCredentials()
    {
        var stub = new ForgeStub();
        stub.Routes["/rest/api/2/myself"] = (HttpStatusCode.OK, """{"name":"ann"}""");
        stub.Routes["/rest/api/3/project/search"] = (HttpStatusCode.OK, """{"values":[{"key":"WEB"}],"isLast":true}""");
        var store = JiraSamples.Store(dir, stub, ("c1", "acme.atlassian.net", "secret-one"));
        var repo = new RepoRef("Acme", "App");
        string Now(params string[] keys) => store.Signature(keys, repo);
        var first = Now("WEB-1");
        Assert.DoesNotContain("secret-one", first);
        Assert.NotEqual(first, Now("WEB-2"));
        await store.RefreshProjects("c1");
        Assert.Equal(first, Now("WEB-1"));
        await store.Update("c1", "Acme", "https://acme.atlassian.net", "", "secret-two");
        var second = Now("WEB-1");
        Assert.NotEqual(first.Split(' ')[^1], second.Split(' ')[^1]);
        store.SetRepoOverride("c1", repo);
        Assert.NotEqual(second, Now("WEB-1"));
        store.Remove("c1");
        Assert.DoesNotContain("c1", Now("WEB-1"));
    }

    [Theory]
    [InlineData("todoInk", "muted", "muted")]
    [InlineData("progressInk", "sky", "link")]
    [InlineData("doneInk", "green", "greenText")]
    public void StatusTextIsLegibleInLightThemes(string ink, string fill, string before)
    {
        foreach (var system in new[] { false, true })
        {
            uint Get(string key) => ThemeTokens.Resolve(key, system, false);
            uint Tint(string key, double opacity, uint under) => ThemeTokens.Over(ThemeTokens.Fade(Get(key), opacity), under);
            var panel = ThemeTokens.Over(Get("panel"), Get("window"));
            var bases = new List<uint> { ThemeTokens.Over(Get("raised"), panel), Get("overlay"), Get("window") };
            var surfaces = new List<uint>(bases);
            foreach (var sunken in bases.Select(b => ThemeTokens.Over(Get("sunken"), b))) surfaces.AddRange(new[] { 0, 0.06, 0.09 }.Select(o => Tint("text", o, sunken)));
            surfaces.AddRange(new[] { 0.03, 0.06, 0.09 }.Select(o => Tint("text", o, panel)));
            var lowest = surfaces.Min(s => ThemeTokens.Contrast(Get(ink), Tint(fill, 0.14, s)));
            Assert.True(lowest >= 4.5, $"{ink} system={system}: {lowest:0.00}");
            Assert.Equal(ThemeTokens.Resolve(before, system, true), ThemeTokens.Resolve(ink, system, true));
        }
    }
}

using System.Net;
using System.Text;
using PullYard.Core.Jira;
using Xunit;

namespace PullYard.Core.Tests;

public class JiraLinksTests : IDisposable
{
    private readonly string dir = Path.Combine(Path.GetTempPath(), "pullyard-jira-links-" + Guid.NewGuid().ToString("N"));

    public void Dispose()
    {
        if (Directory.Exists(dir)) Directory.Delete(dir, true);
    }

    private sealed class AccountStub : HttpMessageHandler
    {
        private readonly Dictionary<string, (HttpStatusCode Status, string Body)> replies;

        public List<string> Tokens { get; } = new();

        public List<string> Hosts { get; } = new();

        public AccountStub(Dictionary<string, (HttpStatusCode Status, string Body)> replies)
        {
            this.replies = replies;
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            var token = request.Headers.GetValues("Authorization").Single().Replace("Bearer ", "");
            Tokens.Add(token);
            Hosts.Add(request.RequestUri!.Host);
            var (status, body) = replies[token];
            return Task.FromResult(new HttpResponseMessage(status) { Content = new StringContent(body, Encoding.UTF8, "application/json") });
        }
    }

    private sealed class ThrowingStub : HttpMessageHandler
    {
        private readonly Exception error;

        public ThrowingStub(Exception error)
        {
            this.error = error;
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct) => Task.FromException<HttpResponseMessage>(error);
    }

    private const string Acme = "https://acme.atlassian.net";

    private static JiraConnection Connection(string id, string site) => new() { Id = id, Name = id.ToUpperInvariant(), Site = site };

    private static readonly List<JiraConnection> Accounts = new() { Connection("a", Acme), Connection("b", "https://beta.atlassian.net"), Connection("c", Acme) };

    private JiraConnections TwoAccounts(HttpMessageHandler handler, string? first = "ta") =>
        JiraSamples.Store(dir, handler, ("a", "acme.atlassian.net", first), ("c", "acme.atlassian.net", "tc"));

    private static AccountStub Replies(HttpStatusCode a, HttpStatusCode c, string body = "{}") => new(new() { ["ta"] = (a, body), ["tc"] = (c, body) });

    [Theory]
    [InlineData("https://acme.atlassian.net/browse/KRIS-792", Acme, "KRIS-792")]
    [InlineData("https://acme.atlassian.net/browse/KRIS-792?focusedCommentId=1", Acme, "KRIS-792")]
    [InlineData("https://acme.atlassian.net/jira/software/c/projects/KRIS/boards/1?selectedIssue=KRIS-7", Acme, "KRIS-7")]
    [InlineData("https://acme.atlassian.net/jira/software/projects/KRIS/issues/KRIS-8", Acme, "KRIS-8")]
    [InlineData("https://tools.example.com/jira/browse/OPS-1", "https://tools.example.com/jira", "OPS-1")]
    [InlineData("https://other.atlassian.net/browse/X1-2", "https://other.atlassian.net", "X1-2")]
    [InlineData("https://ACME.atlassian.net/browse/kris-792/", Acme, "KRIS-792")]
    [InlineData("http://acme.atlassian.net/browse/KRIS-1", Acme, "KRIS-1")]
    [InlineData("https://acme.atlassian.net:443/browse/KRIS-1", Acme, "KRIS-1")]
    [InlineData("https://acme.atlassian.net/browse/KRIS-1?selectedIssue=KRIS-7", Acme, "KRIS-7")]
    [InlineData("https://acme.atlassian.net/browse/KRIS-1?selectedIssue=x", Acme, "KRIS-1")]
    public void RecognizesWorkItemLinks(string link, string site, string key)
    {
        Assert.Equal(new JiraLinkTarget(site, key), JiraLinks.Target(link, Known));
    }

    [Theory]
    [InlineData("https://acme.atlassian.net/browse/KRIS")]
    [InlineData("https://acme.atlassian.net/wiki/spaces/A/pages/1")]
    [InlineData("https://tools.example.com/other/browse/OPS-1")]
    [InlineData("https://github.com/browse/OPS-1")]
    [InlineData("mailto:a@acme.atlassian.net")]
    [InlineData("https://acme.atlassian.net.evil.example/browse/KRIS-1")]
    [InlineData("https://acme.atlassian.net@evil.example/browse/KRIS-1")]
    [InlineData("https://atlassian.net/browse/KRIS-1")]
    [InlineData("https://other.atlassian.net:8443/browse/X1-2")]
    [InlineData("https://acme.atlassian.net/browse/KRIS-1%0A")]
    [InlineData("https://acme.atlassian.net/?selectedIssue=KRIS-4")]
    [InlineData("https://acme.atlassian.net/jira/servicedesk/projects/HELP/queues/custom/1/HELP-5")]
    [InlineData("javascript:alert(1)")]
    [InlineData("file:///c:/x")]
    [InlineData("not a url")]
    [InlineData("")]
    [InlineData(null)]
    public void RejectsOtherLinks(string? link)
    {
        Assert.Null(JiraLinks.Target(link, Known));
    }

    private static readonly List<JiraConnection> Known = new() { Connection("acme", Acme), Connection("tools", "https://tools.example.com/jira") };

    [Fact]
    public void LongestBasePathWins()
    {
        var both = new[] { Connection("root", "https://t.example"), Connection("jira", "https://t.example/jira") };
        Assert.Equal(new JiraLinkTarget("https://t.example/jira", "WEB-1"), JiraLinks.Target("https://t.example/jira/browse/WEB-1", both));
        Assert.Equal(new JiraLinkTarget("https://t.example", "WEB-1"), JiraLinks.Target("https://t.example/browse/WEB-1", both));
    }

    [Theory]
    [InlineData(Acme, null, "c", "c,a")]
    [InlineData(Acme, null, "b", "a,c")]
    [InlineData(Acme, "c", "a", "c,a")]
    [InlineData("https://other.atlassian.net", null, "a", "")]
    public void OrdersCandidates(string site, string? origin, string? preferred, string expected)
    {
        var issue = JiraSamples.Item("K-1", site: site) with { ConnectionId = origin };
        Assert.Equal(expected, string.Join(",", JiraLinks.Candidates(issue, preferred, Accounts).Select(c => c.Id)));
    }

    [Fact]
    public void ParentComesFromKeyWhenNotParsed()
    {
        var issue = JiraSamples.Item("WEB-2") with { ParentKey = "WEB-1", ParentSummary = "Epic", ConnectionId = "a" };
        var parent = JiraLinks.ParentOf(issue)!;
        Assert.Equal("WEB-1", parent.Key);
        Assert.Equal("Epic", parent.Summary);
        Assert.Equal(Acme + "/browse/WEB-1", parent.Url);
        Assert.Equal("a", parent.ConnectionId);
        Assert.Null(JiraLinks.ParentOf(JiraSamples.Item("WEB-1")));
    }

    [Fact]
    public async Task UnknownSiteMakesNoRequest()
    {
        var stub = new ForgeStub();
        var detail = await TwoAccounts(stub).LoadDetail(JiraSamples.Item("X1-2", site: "https://other.atlassian.net"), "a");
        Assert.Equal(new JiraDetail(JiraDetailState.NoAccess, null, null, false), detail);
        Assert.Empty(stub.Requests);
    }

    [Theory]
    [InlineData("a")]
    [InlineData("b")]
    public async Task TokenGoesOnlyToItsOwnSite(string preferred)
    {
        var stub = new AccountStub(new() { ["ta"] = (HttpStatusCode.NotFound, "{}"), ["tb"] = (HttpStatusCode.OK, "{}") });
        var store = JiraSamples.Store(dir, stub, ("a", "acme.atlassian.net", "ta"), ("b", "beta.atlassian.net", "tb"));
        var target = JiraLinks.Placeholder(new JiraLinkTarget(Acme, "WEB-42")).WithConnection("b");
        var detail = await store.LoadDetail(target, preferred);
        Assert.Equal(JiraDetailState.NoAccess, detail.State);
        Assert.Equal(new[] { "ta" }, stub.Tokens);
        Assert.Equal(new[] { "acme.atlassian.net" }, stub.Hosts);
    }

    [Fact]
    public async Task BadKeyMakesNoRequest()
    {
        var stub = new ForgeStub();
        var detail = await TwoAccounts(stub).LoadDetail(JiraSamples.Item("../myself"), null);
        Assert.Equal(JiraDetailState.NoAccess, detail.State);
        Assert.Empty(stub.Requests);
    }

    [Fact]
    public async Task NextAccountIsTried()
    {
        var stub = Replies(HttpStatusCode.NotFound, HttpStatusCode.OK, JiraSamples.Full);
        var detail = await TwoAccounts(stub).LoadDetail(JiraSamples.Item("WEB-42"), null);
        Assert.Equal(JiraDetailState.Loaded, detail.State);
        Assert.Equal("c", detail.Issue!.ConnectionId);
        Assert.Equal(new[] { "ta", "tc" }, stub.Tokens);
    }

    [Fact]
    public async Task NoAccessWhenEveryAccountIsRefused()
    {
        var detail = await TwoAccounts(Replies(HttpStatusCode.Forbidden, HttpStatusCode.NotFound)).LoadDetail(JiraSamples.Item("WEB-42"), null);
        Assert.Equal(new JiraDetail(JiraDetailState.NoAccess, null, null, true), detail);
    }

    [Theory]
    [InlineData(HttpStatusCode.Unauthorized, "Jira rejected the credentials (401). Check the email and API token.")]
    [InlineData(HttpStatusCode.TooManyRequests, "Jira rate limit reached. Try again in a minute.")]
    [InlineData(HttpStatusCode.InternalServerError, "Jira isn’t responding properly right now. Try again in a minute.")]
    [InlineData(HttpStatusCode.ServiceUnavailable, "Jira isn’t responding properly right now. Try again in a minute.")]
    public async Task OtherErrorsAreShown(HttpStatusCode status, string message)
    {
        var detail = await TwoAccounts(Replies(status, HttpStatusCode.NotFound)).LoadDetail(JiraSamples.Item("WEB-42"), null);
        Assert.Equal(new JiraDetail(JiraDetailState.Failed, null, message, true), detail);
    }

    [Fact]
    public async Task MissingTokenIsNamed()
    {
        var stub = Replies(HttpStatusCode.OK, HttpStatusCode.NotFound);
        var detail = await TwoAccounts(stub, null).LoadDetail(JiraSamples.Item("WEB-42"), null);
        Assert.Equal(JiraDetailState.Failed, detail.State);
        Assert.Equal("A has no token. Reconnect it in Settings → Jira.", detail.Message);
        Assert.Equal(new[] { "tc" }, stub.Tokens);
    }

    [Fact]
    public async Task OfflineAndTimeoutNameTheHost()
    {
        foreach (var error in new Exception[] { new HttpRequestException("refused"), new TaskCanceledException("timeout") })
        {
            var detail = await TwoAccounts(new ThrowingStub(error)).LoadDetail(JiraSamples.Item("WEB-42"), null);
            Assert.Equal(JiraDetailState.Failed, detail.State);
            Assert.Equal("Couldn’t reach acme.atlassian.net. Check your connection and try again.", detail.Message);
        }
    }

    [Fact]
    public async Task CancellationIsNotAnError()
    {
        var store = TwoAccounts(new ForgeStub());
        using var cancel = new CancellationTokenSource();
        cancel.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => store.LoadDetail(JiraSamples.Item("WEB-42"), null, cancel.Token));
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => store.LoadChildren(JiraSamples.Item("WEB-42").WithConnection("a"), cancel.Token));
    }

    [Fact]
    public async Task WebPageInsteadOfDataIsExplained()
    {
        var detail = await TwoAccounts(Replies(HttpStatusCode.OK, HttpStatusCode.OK, "<html>Sign in</html>")).LoadDetail(JiraSamples.Item("WEB-42"), null);
        Assert.Equal(JiraDetailState.Failed, detail.State);
        Assert.StartsWith("Jira sent a web page instead of data.", detail.Message);
    }

    [Fact]
    public async Task MovedItemUsesItsNewKey()
    {
        var stub = new ForgeStub();
        stub.Routes["/rest/api/2/issue/OLD-1"] = (HttpStatusCode.OK, """{"key":"NEW-9","fields":{"summary":"Moved"}}""");
        stub.Routes["/rest/api/3/search/jql"] = (HttpStatusCode.OK, """{"issues":[],"isLast":true}""");
        var store = TwoAccounts(stub);
        var detail = await store.LoadDetail(JiraSamples.Item("OLD-1"), null);
        Assert.Equal("NEW-9", detail.Issue!.Key);
        Assert.Equal(Acme + "/browse/NEW-9", detail.Issue.Url);
        await store.LoadChildren(detail.Issue);
        Assert.Contains("parent = \"NEW-9\"", stub.LastQuery);
    }

    [Fact]
    public void TrailGoesBackToTheFirstItem()
    {
        var a = JiraSamples.Item("A-1");
        var b = JiraSamples.Item("B-1");
        var trail = new JiraTrail(a);
        Assert.Null(trail.Previous);
        Assert.True(trail.Open(b));
        Assert.False(trail.Open(b with { Summary = "again" }));
        Assert.Equal(a, trail.Previous);
        Assert.True(trail.Back());
        Assert.False(trail.Back());
        Assert.Equal(a, trail.Current);
        Assert.False(trail.CanGoBack);
    }

    [Fact]
    public void SameKeyOnTwoSitesIsTwoItems()
    {
        var here = JiraSamples.Item("K-1");
        var there = JiraSamples.Item("K-1", site: "https://beta.atlassian.net");
        var trail = new JiraTrail(here);
        Assert.True(trail.Open(there));
        Assert.Equal(there.Url, trail.Current.Url);
        Assert.Equal(here.Url, trail.Previous!.Url);
        Assert.True(trail.Open(here));
    }

    [Theory]
    [InlineData("<a href=\"https://a.example/x?a=1&amp;b=2\">Docs</a>", "[Docs](https://a.example/x?a=1&b=2)")]
    [InlineData("<a href=\"/browse/A-1\">A-1</a>", "[A-1](https://acme.atlassian.net/browse/A-1)")]
    [InlineData("<a href=\"javascript:alert(1)\">x</a>", "x")]
    [InlineData("<a href=\"https://a.example/w_(x)\">[a]</a>", "[(a)](https://a.example/w_%28x%29)")]
    [InlineData("<a href=\"https://a.example\"><img src=\"i\"></a>", "[https://a.example](https://a.example)")]
    [InlineData("<a name=\"top\">Top</a> and <abbr>IT</abbr>", "Top and IT")]
    [InlineData("<a title=\"href=no\" class='c' href='https://a.example/a b'><b>B</b> &lt;c&gt;</a>", "[B <c>](https://a.example/a%20b)")]
    [InlineData("see<a href=\"mailto:a@b.example\"> mail </a>now", "see [mail](mailto:a@b.example) now")]
    public void DescriptionLinksAreKept(string html, string expected)
    {
        Assert.Equal(expected, JiraText.RichText(html, new Uri(Acme)));
    }

    [Fact]
    public void RelativeLinksUseTheOrigin()
    {
        Assert.Equal("[A-1](https://tools.example.com/jira/browse/A-1)", JiraText.RichText("<a href=\"/jira/browse/A-1\">A-1</a>", new Uri("https://tools.example.com/jira")));
    }

    [Fact]
    public void SplitsTextIntoParts()
    {
        Assert.Equal(new[]
        {
            new JiraTextPart("See ", null),
            new JiraTextPart("A", "https://a.example"),
            new JiraTextPart(" or ", null),
            new JiraTextPart("https://b.example", "https://b.example"),
            new JiraTextPart(".", null)
        }, JiraText.Parts("See [A](https://a.example) or https://b.example."));
        Assert.Equal(new[] { new JiraTextPart("[x](javascript:1) a <b> & snake_case", null) }, JiraText.Parts("[x](javascript:1) a <b> & snake_case"));
        Assert.Equal(new[]
        {
            new JiraTextPart("(", null),
            new JiraTextPart("https://x.example/a", "https://x.example/a"),
            new JiraTextPart(").", null)
        }, JiraText.Parts("(https://x.example/a)."));
        Assert.Equal("https://x.example/a_(b)", JiraText.Parts("https://x.example/a_(b)").Single().Url);
        Assert.Empty(JiraText.Parts(""));
    }

    [Theory]
    [InlineData("<p>PR 2 of 2 for</p><table><tbody><tr><td>\n  COM-1563\n</td><td>\n\n DONE \n</td></tr></tbody></table><p>&nbsp;</p><p>Next</p>", "PR 2 of 2 for\nCOM-1563 · DONE\n\nNext")]
    [InlineData("<p>Steps:</p><ul><li>Open &amp; tap</li><li>See &lt;error&gt;</li></ul><br/>Done", "Steps:\n\n• Open & tap\n• See <error>\nDone")]
    [InlineData("<p>Run:</p><pre>npm   ci\nnpm test</pre>", "Run:\nnpm ci\nnpm test")]
    public void TextWithoutLinksMatchesPlainText(string html, string expected)
    {
        Assert.Equal(expected, JiraText.PlainText(html));
        Assert.Equal(expected, JiraText.RichText(html, new Uri(Acme)));
    }
}

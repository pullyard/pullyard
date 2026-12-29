using System.Net;
using System.Text;
using PullYard.Core.Api;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

public class AllPrsTests : IDisposable
{
    private const string Account = "me@github.com";

    private readonly string path = Path.Combine(Path.GetTempPath(), $"pullyard-all-prs-{Guid.NewGuid():N}.json");
    private DateTimeOffset clock = new(2026, 12, 1, 9, 0, 0, TimeSpan.Zero);

    public void Dispose() => File.Delete(path);

    private AllPrsModel Model(string account = Account)
    {
        var model = new AllPrsModel(new AllPrsStore(new Settings(path)), () => clock);
        model.UseAccount(account);
        return model;
    }

    private static RepoSummary Summary(string name, int open = 0, bool archived = false) => new() { NameWithOwner = name, IsArchived = archived, PullRequests = new Count { TotalCount = open } };

    private static RepoConnection Page(string? next, params RepoSummary[] repos) => new() { Nodes = repos.ToList(), PageInfo = new PageInfo { HasNextPage = next is not null, EndCursor = next } };

    private sealed class FakeSource : IAllPrsSource
    {
        public Func<string?, Task<RepoConnection>> OnRepos = _ => Task.FromResult(Page(null));
        public Func<Task<List<RepoOwner>>> OnOrganizations = () => Task.FromResult(new List<RepoOwner>());
        public Func<string, string?, Task<RepoConnection?>> OnOwner = (_, _) => Task.FromResult<RepoConnection?>(Page(null));
        public Func<RepoRef, Task<RepoInfo?>> OnInfo = r => Task.FromResult<RepoInfo?>(new RepoInfo { NameWithOwner = r.Full });
        public Func<string, Task<List<PrAuthor>>> OnAuthors = _ => Task.FromResult(new List<PrAuthor>());
        public Func<IReadOnlyList<string>, Task<Dictionary<string, int>>> OnCounts = _ => Task.FromResult(new Dictionary<string, int>());

        public Task<RepoConnection> Repos(string? after) => OnRepos(after);
        public Task<List<RepoOwner>> Organizations() => OnOrganizations();
        public Task<RepoConnection?> OwnerRepos(string login, string? after) => OnOwner(login, after);
        public Task<RepoInfo?> Info(RepoRef repo) => OnInfo(repo);
        public Task<List<PrAuthor>> Authors(string repo) => OnAuthors(repo);
        public Task<Dictionary<string, int>> OpenCounts(IReadOnlyList<string> repos) => OnCounts(repos);
    }

    [Theory]
    [InlineData("owner/repo", "owner/repo")]
    [InlineData("  owner/repo ", "owner/repo")]
    [InlineData("https://github.com/owner/repo/pulls", "owner/repo")]
    [InlineData("https://github.com/owner/repo?tab=readme#top", "owner/repo")]
    [InlineData("https://www.github.com/owner/repo", "owner/repo")]
    [InlineData("git@github.com:x/y.git", "x/y")]
    [InlineData("ssh://git@github.com/x/y.git", "x/y")]
    [InlineData("github.com/x/y.git", "x/y")]
    [InlineData("me/my.github.io", "me/my.github.io")]
    [InlineData("me/my.github.io.git", "me/my.github.io")]
    [InlineData("client_app", null)]
    [InlineData("a/b c", null)]
    [InlineData("", null)]
    [InlineData(null, null)]
    [InlineData("owner/", null)]
    [InlineData("a/..", null)]
    [InlineData("a/b\"", null)]
    [InlineData("a/b(c", null)]
    [InlineData("https://gitlab.com/x/y", null)]
    [InlineData("gitlab.com/x/y", null)]
    public void ReadsARepositoryFromText(string? text, string? expected) => Assert.Equal(expected, AllPrs.ParseRepo(text)?.Full);

    [Fact]
    public void ReadsTheEnterpriseHostOfTheAccountOnly()
    {
        Assert.Equal("x/y", AllPrs.ParseRepo("https://git.acme.com/x/y/pulls", "git.acme.com")?.Full);
        Assert.Equal("x/y", AllPrs.ParseRepo("git@git.acme.com:x/y.git", "git.acme.com")?.Full);
        Assert.Null(AllPrs.ParseRepo("https://git.acme.com/x/y"));
        Assert.Null(AllPrs.ParseRepo("https://github.com/x/y", "git.acme.com"));
    }

    [Theory]
    [InlineData("acme/web", null, "repo:acme/web")]
    [InlineData("acme/web", "sam-lee", "repo:acme/web author:sam-lee")]
    [InlineData("acme/web", "dependabot[bot]", "repo:acme/web author:app/dependabot")]
    [InlineData("acme/web", "sam is:closed", "repo:acme/web")]
    [InlineData("acme/web", "sam\n", "repo:acme/web")]
    [InlineData("acme/web is:issue", null, "")]
    [InlineData("acme/web\n", null, "")]
    [InlineData(null, "sam", "")]
    public void BuildsTheQueryFromCheckedParts(string? repo, string? author, string expected) => Assert.Equal(expected, AllPrs.Query(repo, author));

    [Fact]
    public void ShortNamesGrowOnlyWhenTwoAreEqual()
    {
        var chosen = new[] { "acme/web", "other/Web", "acme/api" };
        Assert.Equal(new[] { "acme/web", "other/Web", "api" }, chosen.Select(r => AllPrs.ChipName(r, chosen)));
        Assert.Equal("web", AllPrs.ChipName("acme/web", new[] { "acme/web", "acme/api" }));
    }

    [Fact]
    public void AuthorsStartWithMeThenTheBusiest()
    {
        var found = new[] { "zoe", "bob", "amy", "bob", "me", "Zoe", "bad login" }.Select(l => new PrAuthor(l));
        var list = AllPrs.OrderAuthors(found, new PrAuthor("Me"));
        Assert.Equal(new[] { "Me", "bob", "zoe", "amy" }, list.Select(a => a.Login));
        Assert.Equal(new[] { true, false, false, false }, list.Select(a => a.IsMe));
        Assert.Equal(new[] { "amy", "bob" }, AllPrs.OrderAuthors(new[] { new PrAuthor("bob"), new PrAuthor("amy") }, null).Select(a => a.Login));
    }

    [Fact]
    public void OwnersAreMeOrganizationsAndSixOthers()
    {
        var repos = new[] { "me/a", "acme/b" }.Concat(Enumerable.Range(1, 9).Select(i => $"other{i}/x")).Append("other1/y");
        var owners = AllPrs.Owners(new RepoOwner("me"), new[] { new RepoOwner("Acme"), new RepoOwner("ME") }, repos);
        Assert.Equal(new[] { "me", "Acme", "other1", "other2", "other3", "other4", "other5", "other6" }, owners.Select(o => o.Login));
    }

    [Fact]
    public void KeepsOrderAndSelectionAcrossARestart()
    {
        var model = Model();
        foreach (var repo in new[] { "z/last", "a/first", "m/mid", "A/First", "not a repo" }) model.Add(repo);
        Assert.Equal("z/last", model.Repo);
        model.Select("m/mid");
        Assert.True(model.SetAuthor("sam"));
        Assert.False(model.SetAuthor("sam is:closed"));
        var again = Model();
        Assert.Equal(new[] { "z/last", "a/first", "m/mid" }, again.Projects);
        Assert.Equal("m/mid", again.Repo);
        Assert.Equal("sam", again.Author);
        Assert.Equal("repo:m/mid author:sam", again.Query);
        again.Select("a/first");
        Assert.Null(again.Author);
        again.Select("m/mid");
        Assert.Equal("sam", again.Author);
        again.SetAuthor(null);
        Assert.Null(Model().Author);
    }

    [Fact]
    public void RemovingTheSelectedProjectShowsTheFirstOneLeft()
    {
        var model = Model();
        foreach (var repo in new[] { "a/a", "b/b", "c/c" }) model.Add(repo);
        model.Select("c/c");
        model.Remove("b/b");
        Assert.Equal("c/c", model.Repo);
        model.Remove("c/c");
        Assert.Equal("a/a", model.Repo);
        model.Remove("a/a");
        Assert.Null(model.Repo);
        Assert.Equal("", model.Query);
        Assert.Empty(Model().Projects);
        Assert.Null(Model().Repo);
    }

    [Fact]
    public void ASelectedProjectThatIsGoneFallsBackToTheFirst()
    {
        var settings = new Settings(path);
        settings.Set("allPRs.projects." + Account, new[] { "a/a", "b/b" });
        settings.Set("allPRs.repo." + Account, "gone/repo");
        Assert.Equal("a/a", Model().Repo);
    }

    [Theory]
    [InlineData("\"text\"")]
    [InlineData("[1, 2]")]
    [InlineData("{\"a\": 1}")]
    [InlineData("[null, \"no slash\", \"a/b is:closed\"]")]
    public void BrokenDataIsEmpty(string stored)
    {
        File.WriteAllText(path, $"{{\"allPRs.projects.{Account}\": {stored}, \"allPRs.repo.{Account}\": 5}}");
        var model = Model();
        Assert.Empty(model.Projects);
        Assert.Null(model.Repo);
    }

    [Fact]
    public void AccountsDoNotShareTheirChoice()
    {
        var model = Model();
        model.Add("a/a");
        model.UseAccount("me@git.acme.com");
        Assert.Empty(model.Projects);
        model.Add("b/b");
        model.UseAccount(Account);
        Assert.Equal(new[] { "a/a" }, model.Projects);
        Assert.Equal("a/a", model.Repo);
    }

    [Fact]
    public async Task LoadsFourPagesAtMostAndLeavesArchivedOut()
    {
        var model = Model();
        model.Add("else/where");
        var asked = new List<string?>();
        var source = new FakeSource
        {
            OnRepos = after =>
            {
                asked.Add(after);
                return Task.FromResult(Page($"c{asked.Count}", Summary($"me/r{asked.Count}", asked.Count), Summary($"me/old{asked.Count}", 1, archived: true)));
            }
        };
        await model.LoadCatalog(source);
        await model.LoadCatalog(source);
        Assert.Equal(new[] { null, "c1", "c2", "c3" }, asked);
        Assert.Equal(new[] { "else/where", "me/r1", "me/r2", "me/r3", "me/r4" }, model.Rows(null).Select(r => r.Name));
        Assert.Equal(new[] { "me/r1", "me/r2", "me/r3", "me/r4" }, model.Rows("ME").Select(r => r.Name));
        await model.LoadCatalog(source, refresh: true);
        Assert.Equal(8, asked.Count);
    }

    [Fact]
    public async Task OwnerPagesAreKeptUntilRefreshAndAFailureIsAskedAgain()
    {
        var model = Model();
        var calls = 0;
        var source = new FakeSource
        {
            OnOwner = (login, _) =>
            {
                calls++;
                if (calls == 1) throw new ApiException("no access");
                return Task.FromResult<RepoConnection?>(login == "empty" ? Page(null) : Page(null, Summary("acme/web")));
            }
        };
        await model.LoadOwner(source, "acme");
        Assert.Equal("no access", model.OwnerError("acme"));
        await model.LoadOwner(source, "acme");
        await model.LoadOwner(source, "acme");
        Assert.Equal(2, calls);
        Assert.Null(model.OwnerError("acme"));
        Assert.Equal("acme/web", Assert.Single(model.Rows("acme")).Name);
        await model.LoadOwner(source, "empty");
        Assert.True(model.IsOwnerEmpty("empty"));
        await model.LoadCatalog(source, refresh: true);
        await model.LoadOwner(source, "acme");
        Assert.Equal(4, calls);
    }

    [Fact]
    public async Task ALateAnswerForAnotherProjectOrAccountIsDropped()
    {
        var model = Model();
        model.Add("a/a");
        model.Add("b/b");
        var slow = new TaskCompletionSource<List<PrAuthor>>();
        var repos = new TaskCompletionSource<RepoConnection>();
        var info = new TaskCompletionSource<RepoInfo?>();
        var counts = new TaskCompletionSource<Dictionary<string, int>>();
        var source = new FakeSource
        {
            OnAuthors = repo => repo == "a/a" ? slow.Task : Task.FromResult(new List<PrAuthor> { new("bea") }),
            OnRepos = _ => repos.Task,
            OnInfo = _ => info.Task,
            OnCounts = _ => counts.Task
        };
        var first = model.LoadAuthors(source, null);
        model.Select("b/b");
        await model.LoadAuthors(source, null);
        slow.SetResult(new List<PrAuthor> { new("al") });
        await first;
        Assert.Equal("bea", Assert.Single(model.Authors).Login);
        Assert.False(model.LoadingAuthors);

        var catalog = model.LoadCatalog(source);
        var adding = model.AddByName(source, new RepoRef("c", "c"));
        var counting = model.LoadCounts(source);
        model.UseAccount("other@github.com");
        repos.SetResult(Page(null, Summary("me/private")));
        info.SetResult(new RepoInfo { NameWithOwner = "c/c" });
        counts.SetResult(new Dictionary<string, int> { ["a/a"] = 9 });
        await catalog;
        await counting;
        Assert.Equal(AddRepoResult.Dropped, (await adding).Result);
        Assert.Empty(model.Repos);
        Assert.Empty(model.Projects);
        Assert.Null(model.Open("a/a"));
        Assert.False(model.LoadingRepos);
    }

    [Fact]
    public async Task AddingChecksTheRepositoryFirst()
    {
        var model = Model();
        var source = new FakeSource { OnInfo = r => r.Owner == "bad" ? throw new ApiException("offline") : Task.FromResult(r.Owner == "gone" ? null : new RepoInfo { NameWithOwner = "Acme/Web", PullRequests = new Count { TotalCount = 3 } }) };
        Assert.Equal(AddRepoResult.BadName, (await model.AddByName(source, null)).Result);
        Assert.Equal(AddRepoResult.NotSignedIn, (await model.AddByName(null, new RepoRef("a", "b"))).Result);
        Assert.Equal(AddRepoResult.NotFound, (await model.AddByName(source, new RepoRef("gone", "x"))).Result);
        Assert.Equal((AddRepoResult.Failed, "offline"), await model.AddByName(source, new RepoRef("bad", "x")));
        Assert.Empty(model.Projects);
        model.Add("first/one");
        Assert.Equal(AddRepoResult.Added, (await model.AddByName(source, new RepoRef("acme", "web"))).Result);
        Assert.Equal("Acme/Web", model.Repo);
        Assert.Equal(3, model.Open("acme/web"));
    }

    [Fact]
    public async Task OpenCountsAreAskedOnceAMinuteForAllChips()
    {
        var model = Model();
        var asked = new List<string>();
        var source = new FakeSource
        {
            OnCounts = repos =>
            {
                asked.Add(string.Join(" ", repos));
                return Task.FromResult(new Dictionary<string, int> { ["a/a"] = asked.Count });
            }
        };
        await model.LoadCounts(source);
        Assert.Empty(asked);
        model.Add("a/a");
        model.Add("b/b");
        await model.LoadCounts(source);
        clock += TimeSpan.FromSeconds(59);
        await model.LoadCounts(source);
        Assert.Equal(new[] { "a/a b/b" }, asked);
        clock += TimeSpan.FromSeconds(1);
        await model.LoadCounts(source);
        Assert.Equal(2, model.Open("a/a"));
        Assert.Null(model.Open("b/b"));
    }

    private sealed class Reply : HttpMessageHandler
    {
        public string Body = "{}";
        public string Seen = "";

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            Seen = await request.Content!.ReadAsStringAsync(ct);
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(Body, Encoding.UTF8, "application/json") };
        }
    }

    [Fact]
    public async Task OneRequestCountsEveryRepositoryAndSkipsTheMissing()
    {
        var reply = new Reply { Body = "{\"data\":{\"r0\":{\"pullRequests\":{\"totalCount\":4}},\"r1\":null},\"errors\":[{\"message\":\"gone\"}]}" };
        var api = new GitHubApi("t", new HttpClient(reply));
        var counts = await api.OpenPullRequestCounts(new[] { "a/a", "b/b", "bad name" });
        Assert.Equal(4, Assert.Single(counts).Value);
        Assert.Contains("\"n1\":\"b\"", reply.Seen.Replace(" ", ""));
        Assert.DoesNotContain("bad name", reply.Seen);
    }

    [Fact]
    public async Task BotAuthorsCarryTheirSuffix()
    {
        var reply = new Reply { Body = "{\"data\":{\"search\":{\"nodes\":[{\"author\":{\"__typename\":\"Bot\",\"login\":\"renovate\"}},{\"author\":null},{},{\"author\":{\"__typename\":\"User\",\"login\":\"sam\"}}]}}}" };
        var authors = await new GitHubApi("t", new HttpClient(reply)).PullRequestAuthors("a/a");
        Assert.Equal(new[] { "renovate[bot]", "sam" }, authors.Select(a => a.Login));
    }
}

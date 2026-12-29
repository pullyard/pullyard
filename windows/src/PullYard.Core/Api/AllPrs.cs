using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using PullYard.Core.Util;

namespace PullYard.Core.Api;

public sealed record PrAuthor(string Login, string? AvatarUrl = null, bool IsMe = false);

public sealed record AllPrsRepo(string Name, int? Open = null);

public sealed record RepoOwner(string Login, string? AvatarUrl = null);

public enum AddRepoResult { Added, BadName, NotSignedIn, NotFound, Failed, Dropped }

public static class AllPrs
{
    public const int PageLimit = 4;
    public const int OtherOwners = 6;
    public static readonly TimeSpan CountsMaxAge = TimeSpan.FromSeconds(60);

    private static readonly Regex OwnerRx = new(@"\A[A-Za-z0-9-]+\z", RegexOptions.Compiled);
    private static readonly Regex NameRx = new(@"\A[A-Za-z0-9._-]+\z", RegexOptions.Compiled);
    private static readonly Regex AuthorRx = new(@"\A[A-Za-z0-9-]+(\[bot\])?\z", RegexOptions.Compiled);
    private static readonly Regex HostRx = new(@"\A(?:[A-Za-z][A-Za-z0-9+.-]*://)?(?:[^@/\s]+@)?(?<host>[^/:\s]+)(?::\d+)?[:/](?<path>.*)\z", RegexOptions.Compiled);

    public static bool IsRepo(string? repo) => RepoRef.Parse(repo) is { } r && OwnerRx.IsMatch(r.Owner) && NameRx.IsMatch(r.Name) && r.Name is not ("." or "..");

    public static bool IsAuthor(string? author) => author is not null && AuthorRx.IsMatch(author);

    public static bool Same(string? a, string? b) => string.Equals(a, b, StringComparison.OrdinalIgnoreCase);

    public static RepoRef? ParseRepo(string? text, string host = "github.com")
    {
        var t = (text ?? "").Trim();
        if (t.Length == 0 || t.Any(char.IsWhiteSpace)) return null;
        var cut = t.IndexOfAny(new[] { '?', '#' });
        if (cut >= 0) t = t[..cut];
        if (HostRx.Match(t) is { Success: true } m && IsHost(m.Groups["host"].Value, host)) t = m.Groups["path"].Value;
        else if (t.Contains("://", StringComparison.Ordinal)) return null;
        var parts = t.Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length < 2) return null;
        var name = parts[1].EndsWith(".git", StringComparison.OrdinalIgnoreCase) ? parts[1][..^4] : parts[1];
        var repo = new RepoRef(parts[0], name);
        return IsRepo(repo.Full) ? repo : null;
    }

    private static bool IsHost(string found, string host) => Same(found, host) || Same(found, "www." + host);

    public static string Query(string? repo, string? author)
    {
        if (!IsRepo(repo)) return "";
        if (!IsAuthor(author)) return "repo:" + repo;
        const string bot = "[bot]";
        return author!.EndsWith(bot, StringComparison.Ordinal) ? $"repo:{repo} author:app/{author[..^bot.Length]}" : $"repo:{repo} author:{author}";
    }

    public static string ShortName(string repo) => RepoRef.Parse(repo)?.Name ?? repo;

    public static string ChipName(string repo, IEnumerable<string> chosen) => chosen.Count(r => Same(ShortName(r), ShortName(repo))) > 1 ? repo : ShortName(repo);

    public static List<PrAuthor> OrderAuthors(IEnumerable<PrAuthor> found, PrAuthor? me)
    {
        var known = found.Where(a => IsAuthor(a.Login)).GroupBy(a => a.Login, StringComparer.OrdinalIgnoreCase).ToList();
        var output = new List<PrAuthor>();
        if (me is not null) output.Add(me with { IsMe = true });
        output.AddRange(known.Where(g => !Same(g.Key, me?.Login)).OrderByDescending(g => g.Count()).ThenBy(g => g.Key, StringComparer.OrdinalIgnoreCase).Select(g => g.First() with { IsMe = false }));
        return output;
    }

    public static List<RepoOwner> Owners(RepoOwner? me, IEnumerable<RepoOwner> organizations, IEnumerable<string> repos)
    {
        var output = new List<RepoOwner>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (me is { Login.Length: > 0 } && seen.Add(me.Login)) output.Add(me);
        output.AddRange(organizations.Where(o => o.Login.Length > 0 && seen.Add(o.Login)));
        output.AddRange(repos.Select(r => RepoRef.Parse(r)?.Owner).Where(o => o is not null && seen.Add(o)).Take(OtherOwners).Select(o => new RepoOwner(o!)));
        return output;
    }
}

public interface IAllPrsSource
{
    Task<RepoConnection> Repos(string? after);
    Task<List<RepoOwner>> Organizations();
    Task<RepoConnection?> OwnerRepos(string login, string? after);
    Task<RepoInfo?> Info(RepoRef repo);
    Task<List<PrAuthor>> Authors(string repo);
    Task<Dictionary<string, int>> OpenCounts(IReadOnlyList<string> repos);
}

public sealed class AllPrsStore
{
    private const string ProjectsPrefix = "allPRs.projects.";
    private const string RepoPrefix = "allPRs.repo.";
    private const string AuthorPrefix = "allPRs.author.";

    private readonly Settings settings;

    public AllPrsStore(Settings settings) => this.settings = settings;

    public List<string> Projects(string account) =>
        (settings.GetObject<List<string?>>(ProjectsPrefix + account) ?? new()).Where(AllPrs.IsRepo).Select(r => r!).Distinct(StringComparer.OrdinalIgnoreCase).ToList();

    public void SetProjects(string account, IReadOnlyList<string> repos)
    {
        if (repos.Count == 0) settings.Remove(ProjectsPrefix + account);
        else settings.Set(ProjectsPrefix + account, repos.ToList());
    }

    public string? Repo(string account) => settings.GetString(RepoPrefix + account);

    public void SetRepo(string account, string? repo) => Put(RepoPrefix + account, repo);

    public string? Author(string account, string repo) => settings.GetString($"{AuthorPrefix}{account}.{repo}") is { } author && AllPrs.IsAuthor(author) ? author : null;

    public void SetAuthor(string account, string repo, string? author) => Put($"{AuthorPrefix}{account}.{repo}", author);

    private void Put(string key, string? value)
    {
        if (value is not null) settings.Set(key, value);
        else if (settings.Contains(key)) settings.Remove(key);
    }
}

public sealed class AllPrsModel
{
    private readonly AllPrsStore store;
    private readonly Func<DateTimeOffset> now;
    private List<string> projects = new();
    private readonly Dictionary<string, List<RepoSummary>> ownerRepos = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, string> ownerErrors = new(StringComparer.OrdinalIgnoreCase);
    private readonly HashSet<string> emptyOwners = new(StringComparer.OrdinalIgnoreCase);
    private readonly HashSet<string> loadingOwners = new(StringComparer.OrdinalIgnoreCase);
    private Dictionary<string, int> counts = new(StringComparer.OrdinalIgnoreCase);
    private DateTimeOffset? countsAt;
    private int accountGeneration;
    private int catalogGeneration;
    private int authorsGeneration;

    public event Action? Changed;

    public AllPrsModel(AllPrsStore store, Func<DateTimeOffset>? now = null)
    {
        this.store = store;
        this.now = now ?? (() => DateTimeOffset.Now);
    }

    public string Account { get; private set; } = "";
    public IReadOnlyList<string> Projects => projects;
    public string? Repo { get; private set; }
    public string? Author { get; private set; }
    public IReadOnlyList<RepoSummary> Repos { get; private set; } = Array.Empty<RepoSummary>();
    public IReadOnlyList<RepoOwner> Organizations { get; private set; } = Array.Empty<RepoOwner>();
    public IReadOnlyList<PrAuthor> Authors { get; private set; } = Array.Empty<PrAuthor>();
    public bool ReposLoaded { get; private set; }
    public bool LoadingRepos { get; private set; }
    public bool LoadingAuthors { get; private set; }
    public string? ReposError { get; private set; }

    public string Query => AllPrs.Query(Repo, Author);

    public bool IsLoadingOwner(string login) => loadingOwners.Contains(login);

    public string? OwnerError(string login) => ownerErrors.GetValueOrDefault(login);

    public bool IsOwnerEmpty(string login) => emptyOwners.Contains(login);

    public bool IsChosen(string repo) => projects.Any(p => AllPrs.Same(p, repo));

    public int? Open(string repo) => counts.TryGetValue(repo, out var n) ? n : Repos.FirstOrDefault(r => AllPrs.Same(r.NameWithOwner, repo))?.PullRequests.TotalCount;

    public void UseAccount(string account)
    {
        if (account == Account) return;
        Account = account;
        accountGeneration++;
        authorsGeneration++;
        Forget();
        Organizations = Array.Empty<RepoOwner>();
        counts = new(StringComparer.OrdinalIgnoreCase);
        countsAt = null;
        Authors = Array.Empty<PrAuthor>();
        LoadingAuthors = false;
        projects = store.Projects(account);
        var saved = store.Repo(account);
        Repo = projects.FirstOrDefault(p => AllPrs.Same(p, saved)) ?? projects.FirstOrDefault();
        Author = Repo is { } repo ? store.Author(account, repo) : null;
        Changed?.Invoke();
    }

    private void Forget()
    {
        catalogGeneration++;
        Repos = Array.Empty<RepoSummary>();
        ReposLoaded = false;
        LoadingRepos = false;
        ReposError = null;
        ownerRepos.Clear();
        ownerErrors.Clear();
        emptyOwners.Clear();
        loadingOwners.Clear();
    }

    public void Select(string repo)
    {
        if (projects.FirstOrDefault(p => AllPrs.Same(p, repo)) is not { } known || known == Repo) return;
        Show(known);
        Changed?.Invoke();
    }

    private void Show(string? repo)
    {
        Repo = repo;
        store.SetRepo(Account, repo);
        Author = repo is null ? null : store.Author(Account, repo);
        Authors = Array.Empty<PrAuthor>();
        LoadingAuthors = false;
        authorsGeneration++;
    }

    public void Add(string repo)
    {
        if (!AllPrs.IsRepo(repo) || IsChosen(repo)) return;
        projects.Add(repo);
        store.SetProjects(Account, projects);
        if (Repo is null) Show(repo);
        Changed?.Invoke();
    }

    public void Remove(string repo)
    {
        if (projects.RemoveAll(p => AllPrs.Same(p, repo)) == 0) return;
        store.SetProjects(Account, projects);
        if (AllPrs.Same(Repo, repo)) Show(projects.FirstOrDefault());
        Changed?.Invoke();
    }

    public void Toggle(string repo)
    {
        if (IsChosen(repo)) Remove(repo);
        else Add(repo);
    }

    public bool SetAuthor(string? author)
    {
        if (Repo is not { } repo || (author is not null && !AllPrs.IsAuthor(author))) return false;
        if (author == Author) return true;
        Author = author;
        store.SetAuthor(Account, repo, author);
        Changed?.Invoke();
        return true;
    }

    public async Task<(AddRepoResult Result, string? Error)> AddByName(IAllPrsSource? source, RepoRef? repo)
    {
        if (repo is null) return (AddRepoResult.BadName, null);
        if (source is null) return (AddRepoResult.NotSignedIn, null);
        var generation = accountGeneration;
        RepoInfo? info;
        try
        {
            info = await source.Info(repo);
        }
        catch (Exception e)
        {
            return generation == accountGeneration ? (AddRepoResult.Failed, e.Message) : (AddRepoResult.Dropped, null);
        }
        if (generation != accountGeneration) return (AddRepoResult.Dropped, null);
        if (info is null || !AllPrs.IsRepo(info.NameWithOwner)) return (AddRepoResult.NotFound, null);
        counts[info.NameWithOwner] = info.PullRequests.TotalCount;
        Add(info.NameWithOwner);
        Select(info.NameWithOwner);
        return (AddRepoResult.Added, null);
    }

    public async Task LoadCatalog(IAllPrsSource source, bool refresh = false)
    {
        if (!refresh && (LoadingRepos || ReposLoaded)) return;
        var kept = Repos;
        Forget();
        Repos = kept;
        var generation = catalogGeneration;
        LoadingRepos = true;
        Changed?.Invoke();
        var organizations = LoadOrganizations(source, generation);
        try
        {
            var all = await Pages(source.Repos);
            if (generation != catalogGeneration) return;
            Repos = all;
        }
        catch (Exception e)
        {
            if (generation != catalogGeneration) return;
            ReposError = e.Message;
        }
        LoadingRepos = false;
        ReposLoaded = ReposError is null;
        Changed?.Invoke();
        await organizations;
    }

    private async Task LoadOrganizations(IAllPrsSource source, int generation)
    {
        try
        {
            var found = await source.Organizations();
            if (generation != catalogGeneration) return;
            Organizations = found;
            Changed?.Invoke();
        }
        catch (Exception e)
        {
            ErrorLog.Write(e, "organizations failed");
        }
    }

    public async Task LoadOwner(IAllPrsSource source, string login)
    {
        if (ownerRepos.ContainsKey(login) || !loadingOwners.Add(login)) return;
        var generation = catalogGeneration;
        ownerErrors.Remove(login);
        emptyOwners.Remove(login);
        Changed?.Invoke();
        try
        {
            var all = await Pages(after => source.OwnerRepos(login, after), empty: () =>
            {
                if (generation == catalogGeneration) emptyOwners.Add(login);
            });
            if (generation != catalogGeneration) return;
            ownerRepos[login] = all;
        }
        catch (Exception e)
        {
            if (generation != catalogGeneration) return;
            ownerErrors[login] = e.Message;
        }
        loadingOwners.Remove(login);
        Changed?.Invoke();
    }

    private static async Task<List<RepoSummary>> Pages(Func<string?, Task<RepoConnection?>> fetch, Action? empty = null)
    {
        var all = new List<RepoSummary>();
        string? after = null;
        for (var i = 0; i < AllPrs.PageLimit; i++)
        {
            if (await fetch(after) is not { } page) break;
            all.AddRange(page.Nodes);
            if (!page.PageInfo.HasNextPage || page.PageInfo.EndCursor is not { } next) break;
            after = next;
        }
        if (all.Count == 0) empty?.Invoke();
        return all.Where(r => !r.IsArchived && AllPrs.IsRepo(r.NameWithOwner)).DistinctBy(r => r.NameWithOwner, StringComparer.OrdinalIgnoreCase).ToList();
    }

    public List<AllPrsRepo> Rows(string? owner)
    {
        if (owner is not null)
        {
            var mine = ownerRepos.TryGetValue(owner, out var loaded) ? loaded : Repos.Where(r => AllPrs.Same(r.Ref?.Owner, owner));
            return mine.Select(r => new AllPrsRepo(r.NameWithOwner, r.PullRequests.TotalCount)).ToList();
        }
        var extra = projects.Where(p => !Repos.Any(r => AllPrs.Same(r.NameWithOwner, p))).Select(p => new AllPrsRepo(p, Open(p)));
        return extra.Concat(Repos.Select(r => new AllPrsRepo(r.NameWithOwner, r.PullRequests.TotalCount))).ToList();
    }

    public async Task LoadAuthors(IAllPrsSource source, PrAuthor? me)
    {
        if (Repo is not { } repo) return;
        var generation = ++authorsGeneration;
        LoadingAuthors = true;
        Changed?.Invoke();
        try
        {
            var found = await source.Authors(repo);
            if (generation != authorsGeneration) return;
            Authors = AllPrs.OrderAuthors(found, me);
        }
        catch (Exception e)
        {
            if (generation != authorsGeneration) return;
            ErrorLog.Write(e, "pull request authors failed");
        }
        LoadingAuthors = false;
        Changed?.Invoke();
    }

    public async Task LoadCounts(IAllPrsSource source)
    {
        if (projects.Count == 0 || (countsAt is { } last && now() - last < AllPrs.CountsMaxAge)) return;
        countsAt = now();
        var generation = accountGeneration;
        try
        {
            var fresh = await source.OpenCounts(projects.ToList());
            if (generation != accountGeneration) return;
            foreach (var (repo, count) in fresh) counts[repo] = count;
            Changed?.Invoke();
        }
        catch (Exception e)
        {
            ErrorLog.Write(e, "pull request counts failed");
        }
    }
}

public sealed class GitHubAllPrsSource : IAllPrsSource
{
    private readonly GitHubApi api;

    public GitHubAllPrsSource(GitHubApi api) => this.api = api;

    public Task<RepoConnection> Repos(string? after) => api.Repos(after);

    public Task<List<RepoOwner>> Organizations() => api.Organizations();

    public Task<RepoConnection?> OwnerRepos(string login, string? after) => api.OwnerRepos(login, after);

    public Task<RepoInfo?> Info(RepoRef repo) => api.RepoInfo(repo);

    public Task<List<PrAuthor>> Authors(string repo) => api.PullRequestAuthors(repo);

    public Task<Dictionary<string, int>> OpenCounts(IReadOnlyList<string> repos) => api.OpenPullRequestCounts(repos);
}

internal sealed class OrganizationsResponse
{
    public sealed class V
    {
        public Nodes<Actor> Organizations { get; set; } = new();
    }

    public V Viewer { get; set; } = new();
}

internal sealed class OwnerReposResponse
{
    public sealed class O
    {
        public RepoConnection? Repositories { get; set; }
    }

    public O? RepositoryOwner { get; set; }
}

internal sealed class PrAuthorsResponse
{
    public sealed class Connection
    {
        public List<Item?> Nodes { get; set; } = new();
    }

    public sealed class Item
    {
        public Person? Author { get; set; }
    }

    public sealed class Person
    {
        [JsonPropertyName("__typename")]
        public string? Typename { get; set; }
        public string Login { get; set; } = "";
        public string? AvatarUrl { get; set; }
    }

    public Connection Search { get; set; } = new();
}

internal sealed class RepoCountResponse
{
    public Count PullRequests { get; set; } = new();
}

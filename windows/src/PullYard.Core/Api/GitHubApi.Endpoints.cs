using System.Text;
using System.Text.Json;
using PullYard.Core.Stacks;
using PullYard.Core.Util;

namespace PullYard.Core.Api;

public sealed partial class GitHubApi
{
    public async Task<(RestUser User, List<string> Scopes)> CurrentUser(CancellationToken ct = default)
    {
        var (data, response) = await RestRaw("GET", "/user", ct: ct).ConfigureAwait(false);
        using (response)
        {
            var user = JsonSerializer.Deserialize<RestUser>(data, Json.Rest) ?? new RestUser();
            var scopes = response.Headers.TryGetValues("X-OAuth-Scopes", out var values)
                ? string.Join(",", values).Split(',').Select(s => s.Trim()).Where(s => s.Length > 0).ToList()
                : new List<string>();
            return (user, scopes);
        }
    }

    public async Task<SearchConnection> Search(string query, string? after = null, CancellationToken ct = default)
    {
        var r = await GraphQL<SearchResponse>(Q.Search, V(("q", query), ("after", after)), ct: ct).ConfigureAwait(false);
        return r.Search;
    }

    private sealed class RepoPRsResponse
    {
        public sealed class Repo
        {
            public Nodes<SearchItem> PullRequests { get; set; } = new();
        }

        public Repo? Repository { get; set; }
    }

    public async Task<List<SearchItem>> RepoPullRequests(RepoRef repo, string? headRefName = null, string[]? states = null, int first = 30, CancellationToken ct = default)
    {
        var r = await GraphQL<RepoPRsResponse>(Q.RepoPullRequests, V(("o", repo.Owner), ("n", repo.Name), ("b", headRefName), ("states", states ?? new[] { "OPEN" }), ("first", first)), ct: ct).ConfigureAwait(false);
        return r.Repository?.PullRequests.Items ?? new();
    }

    private sealed class PRItemResponse
    {
        public sealed class Repo
        {
            public SearchItem? PullRequest { get; set; }
        }

        public Repo? Repository { get; set; }
    }

    public async Task<SearchItem?> PullRequestItem(ItemRef r, CancellationToken ct = default)
    {
        var res = await GraphQL<PRItemResponse>(Q.PrItem, V(("o", r.Repo.Owner), ("n", r.Repo.Name), ("num", r.Number)), ct: ct).ConfigureAwait(false);
        return res.Repository?.PullRequest;
    }

    private sealed class RepoStackResponse
    {
        public sealed class Commit
        {
            public string AbbreviatedOid { get; set; } = "";
            public string MessageHeadline { get; set; } = "";
            public RollupState? StatusCheckRollup { get; set; }
        }

        public sealed class CommitNode
        {
            public Commit Commit { get; set; } = new();
        }

        public sealed class PR
        {
            public int Number { get; set; }
            public string Title { get; set; } = "";
            public string State { get; set; } = "OPEN";
            public bool IsDraft { get; set; }
            public string HeadRefName { get; set; } = "";
            public string BaseRefName { get; set; } = "";
            public DateTimeOffset? UpdatedAt { get; set; }
            public string? ReviewDecision { get; set; }
            public UserLogin? Author { get; set; }
            public RepoName? HeadRepository { get; set; }
            public Nodes<CommitNode> Commits { get; set; } = new();
        }

        public sealed class Page
        {
            public PageInfo PageInfo { get; set; } = new();
            public List<PR> Nodes { get; set; } = new();
        }

        public sealed class Repo
        {
            public Page? PullRequests { get; set; }
        }

        public Repo? Repository { get; set; }
    }

    public async Task<List<StackNode>> OpenStackNodes(RepoRef repo, int pages = 3, CancellationToken ct = default)
    {
        var output = new List<StackNode>();
        string? after = null;
        for (var i = 0; i < pages; i++)
        {
            var r = await GraphQL<RepoStackResponse>(Q.RepoStack, V(("o", repo.Owner), ("n", repo.Name), ("after", after)), ct: ct).ConfigureAwait(false);
            if (r.Repository?.PullRequests is not { } page) break;
            foreach (var pr in page.Nodes)
            {
                var c = pr.Commits.Items.FirstOrDefault()?.Commit;
                output.Add(new StackNode(pr.Number, pr.Title, pr.State, pr.IsDraft, pr.HeadRefName, pr.BaseRefName, pr.HeadRepository?.NameWithOwner,
                    pr.Author?.Login, pr.UpdatedAt, pr.ReviewDecision, c?.StatusCheckRollup?.State, c?.AbbreviatedOid, c?.MessageHeadline));
            }
            if (!page.PageInfo.HasNextPage || page.PageInfo.EndCursor is not { } cursor) break;
            after = cursor;
        }
        return output;
    }

    public Task<BadgeResponse> Badges(CancellationToken ct = default) => GraphQL<BadgeResponse>(Q.Badges, ct: ct);

    public async Task<List<DepartedPullRequest?>> DepartedPullRequests(IReadOnlyList<string> ids, CancellationToken ct = default) =>
        (await GraphQL<DepartedResponse>(Q.Departed, V(("ids", ids)), ct: ct).ConfigureAwait(false)).Nodes ?? new();

    public async Task<PRDetailResponse> PullRequest(ItemRef r, CancellationToken ct = default)
    {
        var vars = V(("owner", r.Repo.Owner), ("name", r.Repo.Name), ("number", r.Number));
        try
        {
            return await GraphQL<PRDetailResponse>(Q.PullRequest, vars, ct: ct).ConfigureAwait(false);
        }
        catch (ApiException e) when (e.SchemaError)
        {
            return await GraphQL<PRDetailResponse>(Q.PullRequestLegacy, vars, ct: ct).ConfigureAwait(false);
        }
    }

    private sealed class FilesPageResponse
    {
        public sealed class PR { public FileViewedPage? Files { get; set; } }
        public sealed class Repo { public PR? PullRequest { get; set; } }
        public Repo? Repository { get; set; }
    }

    public async Task<FileViewedPage?> PullRequestFilesPage(ItemRef r, string after, CancellationToken ct = default)
    {
        var res = await GraphQL<FilesPageResponse>(Q.PullRequestFiles, V(("owner", r.Repo.Owner), ("name", r.Repo.Name), ("number", r.Number), ("after", after)), ct: ct).ConfigureAwait(false);
        return res.Repository?.PullRequest?.Files;
    }

    private sealed class CodeOwnersResponse
    {
        public sealed class Blob { public string? Text { get; set; } public bool? IsTruncated { get; set; } }
        public sealed class Repo { public Blob? A { get; set; } public Blob? B { get; set; } public Blob? C { get; set; } }
        public Repo? Repository { get; set; }
    }

    public async Task<CodeOwners?> CodeOwners(RepoRef repo, string @ref, CancellationToken ct = default)
    {
        var paths = Api.CodeOwners.Paths;
        var r = await GraphQL<CodeOwnersResponse>(Q.CodeOwners, V(("owner", repo.Owner), ("name", repo.Name), ("a", $"{@ref}:{paths[0]}"), ("b", $"{@ref}:{paths[1]}"), ("c", $"{@ref}:{paths[2]}")), ct: ct).ConfigureAwait(false);
        var blobs = new[] { r.Repository?.A, r.Repository?.B, r.Repository?.C };
        for (var i = 0; i < paths.Length; i++)
            if (blobs[i]?.Text is { } text) return new CodeOwners(text, paths[i]);
        return null;
    }

    public async Task<BranchRules> BranchRules(RepoRef repo, string branch, bool admin, CancellationToken ct = default)
    {
        var encoded = Uri.EscapeDataString(branch);
        var rules = await OptionalRest($"/repos/{repo.Full}/rules/branches/{encoded}", ct).ConfigureAwait(false);
        var info = await OptionalRest($"/repos/{repo.Full}/branches/{encoded}", ct).ConfigureAwait(false);
        byte[]? protection = null;
        if (admin && Api.BranchRules.IsClassicProtected(info))
            protection = await OptionalRest($"/repos/{repo.Full}/branches/{encoded}/protection", ct).ConfigureAwait(false);
        return Api.BranchRules.From(rules, info, protection);
    }

    private async Task<byte[]?> OptionalRest(string path, CancellationToken ct)
    {
        try
        {
            var (data, response) = await RestRaw("GET", path, ct: ct).ConfigureAwait(false);
            response.Dispose();
            return data;
        }
        catch (ApiException e) when (e.Status is 403 or 404)
        {
            return null;
        }
    }

    public async Task<PullRequestDetail?> PullRequestPulse(ItemRef r, CancellationToken ct = default)
    {
        var vars = V(("owner", r.Repo.Owner), ("name", r.Repo.Name), ("number", r.Number));
        PRDetailResponse res;
        try
        {
            res = await GraphQL<PRDetailResponse>(Q.PullRequestPulse, vars, ct: ct).ConfigureAwait(false);
        }
        catch (ApiException e) when (e.SchemaError)
        {
            res = await GraphQL<PRDetailResponse>(Q.PullRequestPulseLegacy, vars, ct: ct).ConfigureAwait(false);
        }
        return res.Repository?.PullRequest;
    }

    public Task<IssueDetailResponse> Issue(ItemRef r, CancellationToken ct = default) =>
        GraphQL<IssueDetailResponse>(Q.Issue, V(("owner", r.Repo.Owner), ("name", r.Repo.Name), ("number", r.Number)), ct: ct);

    public async Task<List<PRFile>> PullRequestFiles(ItemRef r, CancellationToken ct = default)
    {
        var all = new List<PRFile>();
        for (var page = 1; page <= 30; page++)
        {
            var batch = await Rest<List<PRFile>>("GET", $"/repos/{r.Repo.Full}/pulls/{r.Number}/files?per_page=100&page={page}", ct: ct).ConfigureAwait(false);
            all.AddRange(batch);
            if (batch.Count < 100) break;
        }
        return all;
    }

    public Task<CompareResult> Compare(RepoRef repo, string @base, string head, CancellationToken ct = default) =>
        Rest<CompareResult>("GET", $"/repos/{repo.Full}/compare/{@base}...{head}", ct: ct);

    public Task<CommitDetailRest> Commit(RepoRef repo, string sha, CancellationToken ct = default) =>
        Rest<CommitDetailRest>("GET", $"/repos/{repo.Full}/commits/{sha}", ct: ct);

    public async Task<RepoConnection> Repos(string? after, CancellationToken ct = default)
    {
        var r = await GraphQL<ReposResponse>(Q.Repos, V(("after", after)), ct: ct).ConfigureAwait(false);
        return r.Viewer.Repositories;
    }

    public async Task<RepoInfo?> RepoInfo(RepoRef repo, CancellationToken ct = default)
    {
        var r = await GraphQL<RepoInfoResponse>(Q.RepoInfo, V(("owner", repo.Owner), ("name", repo.Name)), ct: ct).ConfigureAwait(false);
        return r.Repository;
    }

    public async Task<List<RepoOwner>> Organizations(CancellationToken ct = default)
    {
        var r = await GraphQL<OrganizationsResponse>(Q.Organizations, ct: ct).ConfigureAwait(false);
        return r.Viewer.Organizations.Items.Select(o => new RepoOwner(o.Login, o.AvatarUrl)).ToList();
    }

    public async Task<RepoConnection?> OwnerRepos(string login, string? after, CancellationToken ct = default)
    {
        var r = await GraphQL<OwnerReposResponse>(Q.OwnerRepos, V(("login", login), ("after", after)), ct: ct).ConfigureAwait(false);
        return r.RepositoryOwner?.Repositories;
    }

    public async Task<List<PrAuthor>> PullRequestAuthors(string repo, CancellationToken ct = default)
    {
        if (!AllPrs.IsRepo(repo)) return new();
        var r = await GraphQL<PrAuthorsResponse>(Q.PullRequestAuthors, V(("q", $"repo:{repo} is:pr archived:false sort:updated-desc")), ct: ct).ConfigureAwait(false);
        return r.Search.Nodes.Select(n => n?.Author).Where(a => a is { Login.Length: > 0 })
            .Select(a => new PrAuthor(a!.Typename == "Bot" && !a.Login.EndsWith("[bot]", StringComparison.Ordinal) ? a.Login + "[bot]" : a.Login, a.AvatarUrl)).ToList();
    }

    public async Task<Dictionary<string, int>> OpenPullRequestCounts(IReadOnlyList<string> repos, CancellationToken ct = default)
    {
        var refs = repos.Where(AllPrs.IsRepo).Select(r => RepoRef.Parse(r)!).ToList();
        var output = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        if (refs.Count == 0) return output;
        var parameters = string.Join(", ", refs.Select((_, i) => $"$o{i}: String!, $n{i}: String!"));
        var fields = string.Join(" ", refs.Select((_, i) => $"r{i}: repository(owner: $o{i}, name: $n{i}) {{ pullRequests(states: OPEN) {{ totalCount }} }}"));
        var variables = V(refs.SelectMany((r, i) => new (string, object?)[] { ($"o{i}", r.Owner), ($"n{i}", r.Name) }).ToArray());
        var found = await GraphQL<Dictionary<string, RepoCountResponse?>>($"query OpenCounts({parameters}) {{ {fields} }}", variables, ct: ct).ConfigureAwait(false);
        for (var i = 0; i < refs.Count; i++)
            if (found.GetValueOrDefault($"r{i}") is { } count) output[refs[i].Full] = count.PullRequests.TotalCount;
        return output;
    }

    public async Task<List<ProjectSummary>> Projects(CancellationToken ct = default)
    {
        var r = await GraphQL<ProjectsResponse>(Q.Projects, ct: ct).ConfigureAwait(false);
        var seen = new HashSet<string>();
        return r.Viewer.ProjectsV2.Items.Concat(r.Viewer.Organizations.Items.SelectMany(o => o.ProjectsV2.Items)).Where(p => seen.Add(p.Id)).ToList();
    }

    public async Task<(ProjectDetail Detail, List<ProjectItem> Items)> Project(string id, CancellationToken ct = default)
    {
        string? after = null;
        var items = new List<ProjectItem>();
        ProjectDetail? detail = null;
        for (var i = 0; i < 10; i++)
        {
            var r = await GraphQL<ProjectDetailResponse>(Q.Project, V(("id", id), ("after", after)), ct: ct).ConfigureAwait(false);
            if (r.Node is not { } node) throw new ApiException("Project not found");
            detail ??= node;
            items.AddRange(node.Items.Nodes);
            if (!node.Items.PageInfo.HasNextPage) break;
            after = node.Items.PageInfo.EndCursor;
        }
        return (detail!, items);
    }

    public async Task MoveProjectItem(string project, string item, string field, string? option, CancellationToken ct = default)
    {
        if (option is not null)
            await GraphQL<EmptyData>(Q.MoveProjectItem, V(("p", project), ("i", item), ("f", field), ("o", option)), strict: true, ct: ct).ConfigureAwait(false);
        else
            await GraphQL<EmptyData>(Q.ClearProjectItem, V(("p", project), ("i", item), ("f", field)), strict: true, ct: ct).ConfigureAwait(false);
    }

    public const int NotificationPageSize = 100;

    public static string CountLabel(int count) => count >= NotificationPageSize ? $"{NotificationPageSize}+" : count.ToString();

    private static string NotificationsPath(bool all) => $"/notifications?all={(all ? "true" : "false")}&per_page={NotificationPageSize}";

    public async Task<List<NotificationThread>> Notifications(bool all, CancellationToken ct = default)
    {
        if (Demo.IsOn) return new();
        var (data, _) = await Conditional(NotificationsPath(all), false, ct).ConfigureAwait(false);
        return DecodeNotifications(data);
    }

    public async Task<List<NotificationThread>?> NotificationsIfChanged(bool all, bool live, bool needData = false, CancellationToken ct = default)
    {
        if (Demo.IsOn) return new();
        var (data, changed) = await Conditional(NotificationsPath(all), live, ct).ConfigureAwait(false);
        return changed || needData ? DecodeNotifications(data) : null;
    }

    public async Task<int?> UnreadNotificationCount(bool live = false, CancellationToken ct = default)
    {
        var (data, changed) = await Conditional($"/notifications?per_page={NotificationPageSize}", live, ct).ConfigureAwait(false);
        return changed ? DecodeNotifications(data).Count : null;
    }

    private static List<NotificationThread> DecodeNotifications(byte[] data)
    {
        try
        {
            return JsonSerializer.Deserialize<List<NotificationThread>>(data, Json.Rest) ?? new();
        }
        catch (JsonException e)
        {
            throw ApiException.Unreadable("GitHub", e);
        }
    }

    public Task MarkNotificationRead(string id) => ChangeNotifications(() => Send("PATCH", $"/notifications/threads/{id}"));

    public Task MarkNotificationDone(string id) => ChangeNotifications(() => Send("DELETE", $"/notifications/threads/{id}"));

    public Task MarkAllNotificationsRead() => ChangeNotifications(() => Send("PUT", "/notifications", new Dictionary<string, object> { ["read"] = true }));

    private async Task ChangeNotifications(Func<Task> change)
    {
        try
        {
            await change().ConfigureAwait(false);
        }
        finally
        {
            Invalidate("/notifications");
        }
    }

    public async Task Mutate(string query, IDictionary<string, object?> vars, CancellationToken ct = default)
    {
        await GraphQL<EmptyData>(query, vars, strict: true, ct: ct).ConfigureAwait(false);
    }

    public Task AddComment(string subject, string body) => Mutate(Q.AddComment, V(("id", subject), ("b", body)));

    public Task AddReview(string pr, string @event, string? body, IReadOnlyList<PendingComment> comments)
    {
        var threads = comments.Select(c => new Dictionary<string, object> { ["path"] = c.Path, ["line"] = c.Line, ["side"] = c.Side, ["body"] = c.Body }).ToList();
        return Mutate(Q.AddReview, V(("id", pr), ("e", @event), ("b", string.IsNullOrEmpty(body) ? null : body), ("th", threads.Count == 0 ? null : threads)));
    }

    public Task RequestReviewers(ItemRef r, IEnumerable<string> logins)
    {
        var list = logins.ToList();
        var teams = list.Where(l => l.Contains('/')).Select(l => l.Split('/').Last()).ToList();
        var users = list.Where(l => !l.Contains('/')).ToList();
        var body = new Dictionary<string, List<string>>();
        if (users.Count > 0) body["reviewers"] = users;
        if (teams.Count > 0) body["team_reviewers"] = teams;
        return Send("POST", $"/repos/{r.Repo.Full}/pulls/{r.Number}/requested_reviewers", body);
    }

    public Task DeleteBranch(string repo, string branch)
    {
        var encoded = string.Join("/", branch.Split('/').Select(Uri.EscapeDataString));
        return Send("DELETE", $"/repos/{repo}/git/refs/heads/{encoded}");
    }

    public Task RestoreBranch(string repo, string branch, string sha) =>
        Send("POST", $"/repos/{repo}/git/refs", new Dictionary<string, object> { ["ref"] = $"refs/heads/{branch}", ["sha"] = sha });

    public Task RerunFailedJobs(RepoRef repo, long runId) => Send("POST", $"/repos/{repo.Full}/actions/runs/{runId}/rerun-failed-jobs");

    public async Task<string> JobLog(RepoRef repo, long jobId, CancellationToken ct = default)
    {
        var target = await RedirectTarget($"/repos/{repo.Full}/actions/jobs/{jobId}/logs", ct).ConfigureAwait(false);
        return await Plain(target, ct).ConfigureAwait(false);
    }

    public async Task<(string Text, bool Truncated)> JobLogTail(RepoRef repo, long jobId, int maxBytes, CancellationToken ct = default)
    {
        var target = await RedirectTarget($"/repos/{repo.Full}/actions/jobs/{jobId}/logs", ct).ConfigureAwait(false);
        return await PlainTail(target, maxBytes, ct).ConfigureAwait(false);
    }

    public Task<List<CheckRunAnnotation>> CheckRunAnnotations(RepoRef repo, long checkRunId, CancellationToken ct = default) =>
        Rest<List<CheckRunAnnotation>>("GET", $"/repos/{repo.Full}/check-runs/{checkRunId}/annotations?per_page=50", ct: ct);

    public Task<CheckRunDetail> CheckRun(RepoRef repo, long checkRunId, CancellationToken ct = default) =>
        Rest<CheckRunDetail>("GET", $"/repos/{repo.Full}/check-runs/{checkRunId}", ct: ct);

    public static readonly string GitObjectQuery = @"query GitObject($owner: String!, $name: String!, $expr: String!) { repository(owner: $owner, name: $name) { object(expression: $expr) { __typename
  ... on Tree { entries { name path type object { ... on Blob { byteSize isBinary } } } }
  ... on Blob { byteSize isBinary isTruncated text }
} } }";

    public static string EncodePath(string path) => string.Join("/", path.Split('/').Select(Uri.EscapeDataString));

    public static string EncodeQuery(string s) => Uri.EscapeDataString(s);

    public async Task<GitObject?> GitObject(RepoRef repo, string @ref, string path, CancellationToken ct = default)
    {
        var r = await GraphQL<GitObjectResponse>(GitObjectQuery, V(("owner", repo.Owner), ("name", repo.Name), ("expr", $"{@ref}:{path}")), ct: ct).ConfigureAwait(false);
        return r.Repository?.Object;
    }

    public const string BlameQuery = @"query Blame($owner: String!, $name: String!, $ref: String!, $path: String!) { repository(owner: $owner, name: $name) { object(expression: $ref) { __typename
  ... on Commit { ...BlameRanges }
  ... on Tag { target { __typename ... on Commit { ...BlameRanges } } }
} } }
fragment BlameRanges on Commit { oid blame(path: $path) { ranges { startingLine endingLine age commit { oid abbreviatedOid messageHeadline committedDate url author { name user { login avatarUrl } } } } } }";

    public async Task<List<BlameRangeNode>?> BlameRanges(RepoRef repo, string @ref, string path, CancellationToken ct = default)
    {
        var r = await GraphQL<BlameResponse>(BlameQuery, V(("owner", repo.Owner), ("name", repo.Name), ("ref", @ref), ("path", path)), ct: ct).ConfigureAwait(false);
        return r.Repository?.Object?.Ranges;
    }

    public async Task<List<BranchInfo>> Branches(RepoRef repo, CancellationToken ct = default)
    {
        var all = new List<BranchInfo>();
        for (var page = 1; page <= 10; page++)
        {
            var batch = await Rest<List<BranchInfo>>("GET", $"/repos/{repo.Full}/branches?per_page=100&page={page}", ct: ct).ConfigureAwait(false);
            all.AddRange(batch);
            if (batch.Count < 100) break;
        }
        return all;
    }

    public async Task<(List<string> Paths, bool Truncated)> AllPaths(RepoRef repo, string sha, CancellationToken ct = default)
    {
        var r = await Rest<GitTreeRest>("GET", $"/repos/{repo.Full}/git/trees/{sha}?recursive=1", ct: ct).ConfigureAwait(false);
        return (r.Tree.Where(t => t.Type == "blob").Select(t => t.Path).ToList(), r.Truncated);
    }

    public async Task<string?> ReadmeHtml(RepoRef repo, string @ref, string dir, CancellationToken ct = default)
    {
        var suffix = dir.Length == 0 ? "" : "/" + EncodePath(dir);
        var data = await Fetch($"/repos/{repo.Full}/readme{suffix}?ref={EncodeQuery(@ref)}", "application/vnd.github.html+json", ct).ConfigureAwait(false);
        return data is null ? null : Encoding.UTF8.GetString(data);
    }

    public async Task<string?> RenderedFile(RepoRef repo, string @ref, string path, CancellationToken ct = default)
    {
        var data = await Fetch($"/repos/{repo.Full}/contents/{EncodePath(path)}?ref={EncodeQuery(@ref)}", "application/vnd.github.html+json", ct).ConfigureAwait(false);
        return data is null ? null : Encoding.UTF8.GetString(data);
    }

    public Task<byte[]?> RawFile(RepoRef repo, string @ref, string path, CancellationToken ct = default) =>
        Fetch($"/repos/{repo.Full}/contents/{EncodePath(path)}?ref={EncodeQuery(@ref)}", "application/vnd.github.raw", ct);
}

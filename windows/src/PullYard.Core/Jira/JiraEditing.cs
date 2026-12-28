using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using PullYard.Core.Api;
using PullYard.Core.Util;

namespace PullYard.Core.Jira;

public enum JiraSiteKind { Cloud, Server }

public sealed record JiraEditInfo(
    IReadOnlySet<string>? Fields,
    IReadOnlyList<JiraFieldOption> Priorities,
    string? PriorityId,
    JiraPerson? Assignee,
    JiraPerson? Reporter,
    string Description,
    DateTimeOffset? Updated,
    bool SprintKnown,
    JiraSprint? Sprint,
    long? SprintBoard,
    bool IsSubtask)
{
    public bool CanAssign => Has("assignee");
    public bool CanReport => Has("reporter");
    public bool CanPrioritize => Has("priority") && Priorities.Count > 0;
    public bool CanDescribe => Has("description");
    public bool CanPlan => SprintKnown && SprintBoard is not null && !IsSubtask;

    private bool Has(string field) => Fields?.Contains(field) == true;
}

public static class JiraEditRules
{
    private const int LongestAnswer = 32767;

    public static JiraSiteKind Kind(JiraPerson? me, JiraPerson? seen, Uri site)
    {
        if (me is not null) return me.AccountId is not null ? JiraSiteKind.Cloud : JiraSiteKind.Server;
        if (seen?.AccountId is not null) return JiraSiteKind.Cloud;
        if (seen?.Name is not null) return JiraSiteKind.Server;
        return IsCloudAddress(site) ? JiraSiteKind.Cloud : JiraSiteKind.Server;
    }

    public static bool IsCloudAddress(Uri site) => site.Host.EndsWith(".atlassian.net", StringComparison.OrdinalIgnoreCase);

    public static JsonObject Reference(JiraPerson person, JiraSiteKind kind)
    {
        var account = kind == JiraSiteKind.Cloud || person.Name is null ? person.AccountId : null;
        return account is not null ? new JsonObject { ["accountId"] = account } : new JsonObject { ["name"] = person.Name ?? person.DisplayName };
    }

    public static JsonObject Unassigned(JiraSiteKind kind) => new() { [kind == JiraSiteKind.Cloud ? "accountId" : "name"] = null };

    public static JiraEditInfo Parse(JsonObject? meta, JsonObject raw, JsonObject? agile, JiraIssue issue, JiraBoard? open)
    {
        var editable = meta.Obj("fields");
        var fields = raw.Obj("fields");
        var plan = agile.Obj("fields");
        var sprint = plan.Obj("sprint");
        var closed = plan.Arr("closedSprints").Objects().LastOrDefault();
        var project = JiraConnections.ProjectKey(issue.Key);
        var board = JiraClient.Number(sprint, "originBoardId") ?? JiraClient.Number(closed, "originBoardId")
            ?? (open is { UsesSprints: true } && open.ProjectKey == project ? open.Id : null);
        return new JiraEditInfo(
            editable?.Select(f => f.Key).ToHashSet(),
            editable.Obj("priority").Arr("allowedValues").Objects()
                .Select(v => JiraClient.Id(v, "id") is { } id && v.Str("name") is { } name ? new JiraFieldOption(id, name) : null)
                .OfType<JiraFieldOption>().ToList(),
            JiraClient.Id(fields.Obj("priority"), "id"),
            JiraClient.ParsePerson(fields.Obj("assignee")),
            JiraClient.ParsePerson(fields.Obj("reporter")),
            fields.Str("description") ?? "",
            JiraText.Date(fields.Str("updated")),
            plan is not null,
            sprint is null ? null : JiraClient.ParseSprint(sprint),
            board,
            issue.IsSubtask);
    }

    public static IReadOnlyList<JiraPerson> People(IReadOnlyList<JiraPerson> found, JiraPerson? me, JiraPerson? current, string query)
    {
        var list = found.Where(p => p.IsHuman).DistinctBy(p => p.Id).ToList();
        if (query.Trim().Length == 0 && current is not null && list.All(p => p.Id != current.Id)) list.Insert(0, current);
        return list.OrderBy(p => p.Id == me?.Id ? 0 : 1).ToList();
    }

    public static IReadOnlyList<JiraField> Required(JiraTransition transition) =>
        (transition.Fields ?? Array.Empty<JiraField>()).Where(f => f.Required && !f.HasDefault).ToList();

    public static string? Unsupported(IReadOnlyList<JiraField> fields)
    {
        var names = fields.Where(f => f.Kind == JiraFieldKind.Unsupported).Select(f => f.Name).ToList();
        return names.Count == 0 ? null : Needs(names);
    }

    public static string Needs(IEnumerable<string> names) => $"Jira needs {string.Join(", ", names)} for this step.";

    public static JsonNode? Answer(JiraField field, string? value)
    {
        var text = value?.Trim() ?? "";
        if (text.Length is 0 or > LongestAnswer) return null;
        return field.Kind switch
        {
            JiraFieldKind.Choice => field.Options.Any(o => o.Id == text) ? new JsonObject { ["id"] = text } : null,
            JiraFieldKind.Text => JsonValue.Create(text),
            JiraFieldKind.Number => decimal.TryParse(text, NumberStyles.AllowLeadingSign | NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var number) ? JsonValue.Create(number) : null,
            JiraFieldKind.Date => DateOnly.TryParseExact(text, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out _) ? JsonValue.Create(text) : null,
            _ => null
        };
    }

    public static JsonObject? Answers(IReadOnlyList<JiraField> fields, IReadOnlyDictionary<string, string> values)
    {
        var body = new JsonObject();
        foreach (var field in fields)
        {
            if (Answer(field, values.GetValueOrDefault(field.Id)) is not { } answer) return null;
            body[field.Id] = answer;
        }
        return body;
    }

    public static bool SameText(string a, string b) => Lines(a) == Lines(b);

    public static string Lines(string text) => text.Replace("\r\n", "\n").Replace('\r', '\n');
}

public sealed partial class JiraClient
{
    public async Task<JiraEditInfo> EditInfo(JiraIssue issue, JiraBoard? open, CancellationToken ct = default)
    {
        var path = KeyPath(issue.Key);
        var asking = Optional($"/rest/api/2/issue/{path}/editmeta", ct);
        JsonObject raw;
        try
        {
            raw = await RawFields(issue.Key, ct).ConfigureAwait(false);
        }
        finally
        {
            await asking.ConfigureAwait(false);
        }
        var agile = await Optional($"/rest/agile/1.0/issue/{path}?fields=sprint,closedSprints", ct).ConfigureAwait(false);
        ct.ThrowIfCancellationRequested();
        return JiraEditRules.Parse(asking.Result, raw, agile, issue, open);
    }

    public async Task<string> RawDescription(string key, CancellationToken ct = default) =>
        (await RawFields(key, ct).ConfigureAwait(false)).Obj("fields").Str("description") ?? "";

    private async Task<JsonObject> RawFields(string key, CancellationToken ct)
    {
        var o = Parse(await Request($"/rest/api/2/issue/{KeyPath(key)}?fields=priority,assignee,reporter,description,updated", ct).ConfigureAwait(false));
        return o.Obj("fields") is not null ? o : throw ApiException.Unreadable("Jira", new JsonException("The work item has no fields"));
    }

    private async Task<JsonObject?> Optional(string path, CancellationToken ct)
    {
        try
        {
            return Parse(await Request(path, ct).ConfigureAwait(false));
        }
        catch (Exception)
        {
            return null;
        }
    }

    public async Task<IReadOnlyList<JiraPerson>> SearchPeople(string key, string query, JiraSiteKind kind, bool everyone, CancellationToken ct = default)
    {
        var text = query.Trim();
        var search = (kind == JiraSiteKind.Cloud ? "query=" : "username=") + Uri.EscapeDataString(text);
        var path = everyone && text.Length > 0
            ? $"/rest/api/2/user/search?{search}&maxResults=40"
            : $"/rest/api/2/user/assignable/search?issueKey={KeyPath(key)}&{search}&maxResults=40";
        var data = await Request(path, ct).ConfigureAwait(false);
        try
        {
            if (JsonNode.Parse(data) is JsonArray list) return list.Objects().Select(ParsePerson).OfType<JiraPerson>().ToList();
        }
        catch (JsonException)
        {
        }
        throw new ApiException(WebPage);
    }

    public Task Edit(string key, JsonObject fields, CancellationToken ct = default) =>
        Write($"/rest/api/2/issue/{KeyPath(key)}", HttpMethod.Put, new JsonObject { ["fields"] = fields }, hint: false, ct: ct);

    public Task Assign(string key, JiraPerson? person, JiraSiteKind kind, CancellationToken ct = default) =>
        Write($"/rest/api/2/issue/{KeyPath(key)}/assignee", HttpMethod.Put, person is null ? JiraEditRules.Unassigned(kind) : JiraEditRules.Reference(person, kind), hint: false, ct: ct);
}

public sealed record JiraFieldQuestion(JiraIssue Issue, JiraTransition Transition, IReadOnlyList<JiraField> Fields, string? Error);

public delegate Task<IReadOnlyDictionary<string, string>?> JiraAskFields(JiraFieldQuestion question);

public static class JiraSteps
{
    public static async Task<bool> Take(JiraClient client, JiraIssue issue, JiraTransition transition, JiraAskFields? ask)
    {
        var fields = JiraEditRules.Required(transition);
        if (fields.Count == 0)
        {
            await client.Transition(issue.Key, transition.Id);
            return true;
        }
        if (JiraEditRules.Unsupported(fields) is { } unsupported) throw new ApiException(unsupported);
        if (ask is null) throw new ApiException(JiraEditRules.Needs(fields.Select(f => f.Name)));
        string? error = null;
        while (true)
        {
            if (await ask(new JiraFieldQuestion(issue, transition, fields, error)) is not { } values) return false;
            if (JiraEditRules.Answers(fields, values) is not { } answers)
            {
                error = JiraEditRules.Needs(fields.Where(f => JiraEditRules.Answer(f, values.GetValueOrDefault(f.Id)) is null).Select(f => f.Name));
                continue;
            }
            try
            {
                await client.Transition(issue.Key, transition.Id, answers);
                return true;
            }
            catch (ApiException e) when (e.Status == 400)
            {
                error = e.Message;
            }
        }
    }
}

public enum JiraEditOutcome { Nothing, Busy, Cancelled, Refused, Conflict, Saved }

public sealed record JiraEditResult(JiraEditOutcome Outcome, JiraIssue? Issue = null, string? Error = null, string? Theirs = null);

public sealed class JiraEditor
{
    private readonly JiraConnections connections;
    private readonly JiraWriteGate gate;
    private readonly Dictionary<string, JiraPerson> people = new();

    public JiraEditor(JiraConnections connections, JiraWriteGate gate)
    {
        this.connections = connections;
        this.gate = gate;
        connections.Forgotten += Forget;
    }

    private void Forget(string id)
    {
        lock (people) people.Remove(id);
    }

    public async Task<JiraPerson?> Me(JiraIssue issue)
    {
        if (issue.ConnectionId is not { } id || connections.ClientFor(issue) is not { } client) return null;
        lock (people)
        {
            if (people.TryGetValue(id, out var known)) return known;
        }
        try
        {
            if (await client.Me() is not { } me) return null;
            lock (people) return people[id] = me;
        }
        catch (Exception)
        {
            return null;
        }
    }

    private JiraClient Client(JiraIssue issue) =>
        connections.ClientFor(issue) ?? throw new ApiException($"{connections.Connection(issue.ConnectionId)?.Name ?? "Jira"} has no token. Reconnect it in Settings → Jira.");

    public Task<JiraEditInfo> Load(JiraIssue issue, JiraBoardPage? open, CancellationToken ct = default) =>
        Client(issue).EditInfo(issue, open?.ConnectionId == issue.ConnectionId ? open?.Board : null, ct);

    public async Task<IReadOnlyList<JiraPerson>> SearchPeople(JiraIssue issue, string query, JiraPerson? current, bool everyone, CancellationToken ct = default)
    {
        var client = Client(issue);
        var me = await Me(issue);
        ct.ThrowIfCancellationRequested();
        var found = await client.SearchPeople(issue.Key, query, JiraEditRules.Kind(me, current ?? issue.AssigneePerson, client.Base), everyone, ct);
        return JiraEditRules.People(found, me, current, query);
    }

    public async Task<IReadOnlyList<JiraSprint>> Sprints(JiraIssue issue, long board, CancellationToken ct = default) =>
        (await Client(issue).OpenSprints(board, ct)).Items;

    public Task<JiraEditResult> Assign(JiraIssue issue, JiraEditInfo info, JiraPerson? person)
    {
        if (!info.CanAssign || info.Assignee?.Id == person?.Id) return Nothing;
        var chosen = issue with { Assignee = person?.DisplayName, AssigneeAvatar = person?.Avatar, AssigneePerson = person };
        return Save(issue, chosen, async client => await client.Assign(issue.Key, person, await Kind(client, issue, info.Assignee ?? person)));
    }

    public Task<JiraEditResult> SetReporter(JiraIssue issue, JiraEditInfo info, JiraPerson person)
    {
        if (!info.CanReport || info.Reporter?.Id == person.Id) return Nothing;
        return Save(issue, issue with { Reporter = person.DisplayName }, async client =>
            await client.Edit(issue.Key, new JsonObject { ["reporter"] = JiraEditRules.Reference(person, await Kind(client, issue, info.Reporter ?? person)) }));
    }

    public Task<JiraEditResult> SetPriority(JiraIssue issue, JiraEditInfo info, string id)
    {
        if (!info.CanPrioritize || info.PriorityId == id || info.Priorities.FirstOrDefault(p => p.Id == id) is not { } chosen) return Nothing;
        return Save(issue, issue with { Priority = chosen.Name }, client => client.Edit(issue.Key, new JsonObject { ["priority"] = new JsonObject { ["id"] = id } }));
    }

    public async Task<JiraEditResult> SetSprint(JiraIssue issue, JiraEditInfo info, long? sprint)
    {
        if (!info.CanPlan || info.Sprint?.Id == sprint) return await Nothing;
        var result = await Save(issue, issue, client => client.MoveToSprint(issue.Key, sprint));
        if (result.Outcome == JiraEditOutcome.Saved) gate.PublishSprint(result.Issue ?? issue, sprint);
        return result;
    }

    public async Task<JiraEditResult> SetDescription(JiraIssue issue, JiraEditInfo info, string text, bool overwrite = false)
    {
        if (!info.CanDescribe || JiraEditRules.SameText(text, info.Description)) return await Nothing;
        return await Save(issue, issue with { Description = text }, async client =>
        {
            if (!overwrite && await client.RawDescription(issue.Key) is var now && !JiraEditRules.SameText(now, info.Description)) throw new ConflictException(now);
            await client.Edit(issue.Key, new JsonObject { ["description"] = JiraEditRules.Lines(text) });
        });
    }

    public Task<JiraEditResult> Move(JiraIssue issue, JiraTransition transition, JiraAskFields? ask) =>
        Save(issue, issue.After(transition), async client =>
        {
            if (!await JiraSteps.Take(client, issue, transition, ask)) throw new CancelledException();
        });

    private static Task<JiraEditResult> Nothing => Task.FromResult(new JiraEditResult(JiraEditOutcome.Nothing));

    private async Task<JiraSiteKind> Kind(JiraClient client, JiraIssue issue, JiraPerson? seen) =>
        JiraEditRules.Kind(await Me(issue), seen, client.Base);

    private async Task<JiraEditResult> Save(JiraIssue issue, JiraIssue chosen, Func<JiraClient, Task> write)
    {
        JiraClient client;
        try
        {
            client = Client(issue);
        }
        catch (ApiException e)
        {
            return new JiraEditResult(JiraEditOutcome.Refused, null, e.Message);
        }
        JiraIssue? updated;
        string? error = null;
        using (var hold = gate.TryBegin(issue.Url))
        {
            if (hold is null) return new JiraEditResult(JiraEditOutcome.Busy);
            try
            {
                await write(client);
                updated = await JiraBoardStore.Reread(client, issue) ?? chosen;
            }
            catch (CancelledException)
            {
                return new JiraEditResult(JiraEditOutcome.Cancelled);
            }
            catch (ConflictException e)
            {
                return new JiraEditResult(JiraEditOutcome.Conflict, Theirs: e.Message);
            }
            catch (Exception e)
            {
                error = JiraConnections.Explain(e, client.Base.Host);
                updated = e is JiraUnansweredException ? await JiraBoardStore.Reread(client, issue) : null;
            }
        }
        if (updated is not null) gate.Publish(updated);
        return new JiraEditResult(error is null ? JiraEditOutcome.Saved : JiraEditOutcome.Refused, updated, error);
    }

    private sealed class CancelledException : Exception
    {
    }

    private sealed class ConflictException : Exception
    {
        public ConflictException(string theirs) : base(theirs)
        {
        }
    }
}

public sealed class JiraPeopleSearch : IDisposable
{
    public static readonly TimeSpan Pause = TimeSpan.FromMilliseconds(250);

    private readonly Func<string, CancellationToken, Task<IReadOnlyList<JiraPerson>>> search;
    private readonly TimeSpan pause;
    private CancellationTokenSource? cancel;
    private int generation;

    public JiraPeopleSearch(Func<string, CancellationToken, Task<IReadOnlyList<JiraPerson>>> search, TimeSpan? pause = null)
    {
        this.search = search;
        this.pause = pause ?? Pause;
    }

    public async Task<IReadOnlyList<JiraPerson>?> Run(string query)
    {
        Stop();
        using var source = new CancellationTokenSource();
        cancel = source;
        var current = generation;
        try
        {
            if (query.Trim().Length > 0) await Task.Delay(pause, source.Token);
            var found = await search(query, source.Token);
            return current == generation ? found : null;
        }
        catch (Exception) when (current != generation)
        {
            return null;
        }
        finally
        {
            if (current == generation) cancel = null;
        }
    }

    public void Dispose() => Stop();

    private void Stop()
    {
        generation++;
        cancel?.Cancel();
        cancel = null;
    }
}

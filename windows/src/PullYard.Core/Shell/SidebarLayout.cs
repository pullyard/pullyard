using PullYard.Core.Util;

namespace PullYard.Core.Shell;

public static class SidebarIds
{
    public const string Overview = "overview";
    public const string Notifications = "notifications";
    public const string Claude = "claude";
    public const string Jira = "jira";
    public const string PullsByProject = "prs/byProject";
    public const string AllPulls = "prs/all";
    public const string Stacks = "stacks";
    public const string Repos = "repos";
    public const string Projects = "projects";

    public const string TopSection = "top";
    public const string PullsSection = "prs";
    public const string IssuesSection = "issues";
    public const string CodeSection = "code";

    public static string Pulls(string filter) => "prs/" + RawValue(filter);

    public static string Issues(string filter) => "issues/" + RawValue(filter);

    private static string RawValue(string name) => name.Length == 0 ? name : char.ToLowerInvariant(name[0]) + name[1..];
}

public sealed class SidebarLayout
{
    public static SidebarLayout Shared { get; } = new(Settings.Shared);

    private readonly Settings settings;
    private Dictionary<string, List<string>> order = new();
    private Dictionary<string, string> names = new();
    private Dictionary<string, bool> expanded = new();
    private List<string> sectionOrder = new();
    private HashSet<string> hidden = new();
    private HashSet<string> hiddenSections = new();
    private bool rail;
    private bool preview;

    public event Action? Changed;

    public SidebarLayout(Settings settings)
    {
        this.settings = settings;
        Load();
    }

    private void Load()
    {
        order = new Dictionary<string, List<string>>();
        foreach (var (section, ids) in settings.GetObject<Dictionary<string, List<string?>?>>(Keys.SidebarOrder) ?? new())
            if (Clean(ids) is { Count: > 0 } known) order[section] = known;
        names = new Dictionary<string, string>();
        foreach (var (id, name) in settings.GetObject<Dictionary<string, string?>>(Keys.SidebarNames) ?? new())
            if (!string.IsNullOrWhiteSpace(name)) names[id] = name.Trim();
        expanded = settings.GetObject<Dictionary<string, bool>>(Keys.SidebarExpanded) ?? new();
        sectionOrder = Clean(settings.GetObject<List<string?>>(Keys.SidebarSectionOrder));
        hidden = Clean(settings.GetObject<List<string?>>(Keys.SidebarHidden)).ToHashSet();
        hiddenSections = Clean(settings.GetObject<List<string?>>(Keys.SidebarHiddenSections)).ToHashSet();
        rail = settings.GetBool(Keys.SidebarRail, false);
    }

    private static List<string> Clean(IEnumerable<string?>? ids) => (ids ?? Array.Empty<string?>()).Where(id => !string.IsNullOrEmpty(id)).Select(id => id!).Distinct().ToList();

    private void Store(string key, object? value)
    {
        if (preview) return;
        if (value is null) settings.Remove(key);
        else settings.Set(key, value);
    }

    public void BeginPreview()
    {
        preview = true;
        Clear();
        expanded = new Dictionary<string, bool>();
        rail = false;
        Changed?.Invoke();
    }

    public void EndPreview()
    {
        preview = false;
        Load();
        Changed?.Invoke();
    }

    public bool Rail
    {
        get => rail;
        set
        {
            if (rail == value) return;
            rail = value;
            Store(Keys.SidebarRail, value);
            Changed?.Invoke();
        }
    }

    public bool IsExpanded(string section, bool fallback) => expanded.TryGetValue(section, out var on) ? on : fallback;

    public void SetExpanded(string section, bool on)
    {
        expanded[section] = on;
        Store(Keys.SidebarExpanded, expanded);
        Changed?.Invoke();
    }

    public bool IsHidden(string id) => hidden.Contains(id);

    public void SetHidden(string id, bool hide)
    {
        if (!(hide ? hidden.Add(id) : hidden.Remove(id))) return;
        Store(Keys.SidebarHidden, Sorted(hidden));
        Changed?.Invoke();
    }

    public bool IsSectionHidden(string section) => section != SidebarIds.TopSection && hiddenSections.Contains(section);

    public void SetSectionHidden(string section, bool hide)
    {
        if (section == SidebarIds.TopSection || !(hide ? hiddenSections.Add(section) : hiddenSections.Remove(section))) return;
        Store(Keys.SidebarHiddenSections, Sorted(hiddenSections));
        Changed?.Invoke();
    }

    private static List<string>? Sorted(HashSet<string> ids) => ids.Count == 0 ? null : ids.OrderBy(id => id, StringComparer.Ordinal).ToList();

    public bool HasHidden => hidden.Count > 0 || hiddenSections.Count > 0;

    public bool IsCustomised => order.Count > 0 || names.Count > 0 || sectionOrder.Count > 0 || HasHidden;

    public void ShowAll()
    {
        hidden.Clear();
        hiddenSections.Clear();
        Store(Keys.SidebarHidden, null);
        Store(Keys.SidebarHiddenSections, null);
        Changed?.Invoke();
    }

    public void Reset()
    {
        Clear();
        foreach (var key in new[] { Keys.SidebarOrder, Keys.SidebarNames, Keys.SidebarSectionOrder, Keys.SidebarHidden, Keys.SidebarHiddenSections }) Store(key, null);
        Changed?.Invoke();
    }

    private void Clear()
    {
        order.Clear();
        names.Clear();
        sectionOrder.Clear();
        hidden.Clear();
        hiddenSections.Clear();
    }

    public string Name(string id, string original) => names.GetValueOrDefault(id, original);

    public bool IsRenamed(string id) => names.ContainsKey(id);

    public void Rename(string id, string? name, string original)
    {
        var trimmed = (name ?? "").Trim();
        if (trimmed.Length == 0 || trimmed == original) names.Remove(id);
        else names[id] = trimmed;
        Store(Keys.SidebarNames, names.Count == 0 ? null : names);
        Changed?.Invoke();
    }

    public void ResetName(string id) => Rename(id, null, "");

    public IReadOnlyList<string> Rows(string section, IReadOnlyList<string> known) => Arrange(order.GetValueOrDefault(section), known);

    public IReadOnlyList<string> VisibleRows(string section, IReadOnlyList<string> known) => Rows(section, known).Where(id => !hidden.Contains(id)).ToList();

    public IReadOnlyList<string> Sections(IReadOnlyList<string> known) => Arrange(sectionOrder, known);

    public IReadOnlyList<string> VisibleSections(IReadOnlyList<string> known) => Sections(known).Where(s => !IsSectionHidden(s)).ToList();

    public static bool CanMove(IReadOnlyList<string> shown, string id, int delta)
    {
        var from = IndexOf(shown, id);
        return from >= 0 && from + delta >= 0 && from + delta < shown.Count;
    }

    public bool MoveRow(string section, IReadOnlyList<string> known, IReadOnlyList<string> shown, string id, int delta) =>
        CanMove(shown, id, delta) && DropRow(section, known, shown, id, shown[IndexOf(shown, id) + delta]);

    public bool DropRow(string section, IReadOnlyList<string> known, IReadOnlyList<string> shown, string id, string target)
    {
        if (Dropped(shown, id, target) is not { } next) return false;
        PlaceRows(section, known, next);
        return true;
    }

    public void PlaceRows(string section, IReadOnlyList<string> known, IReadOnlyList<string> shown)
    {
        order[section] = Merge(order.GetValueOrDefault(section), known, shown);
        Store(Keys.SidebarOrder, order);
        Changed?.Invoke();
    }

    public bool MoveSection(IReadOnlyList<string> known, IReadOnlyList<string> shown, string section, int delta) =>
        CanMove(shown, section, delta) && DropSection(known, shown, section, shown[IndexOf(shown, section) + delta]);

    public bool DropSection(IReadOnlyList<string> known, IReadOnlyList<string> shown, string section, string target)
    {
        if (section == SidebarIds.TopSection || target == SidebarIds.TopSection || Dropped(shown, section, target) is not { } next) return false;
        sectionOrder = Merge(sectionOrder, known, next);
        Store(Keys.SidebarSectionOrder, sectionOrder);
        Changed?.Invoke();
        return true;
    }

    private static List<string>? Dropped(IReadOnlyList<string> shown, string id, string target)
    {
        var from = IndexOf(shown, id);
        var to = IndexOf(shown, target);
        if (from < 0 || to < 0 || from == to) return null;
        var next = shown.ToList();
        next.RemoveAt(from);
        next.Insert(to, id);
        return next;
    }

    private static List<string> Arrange(IReadOnlyList<string>? saved, IReadOnlyList<string> known)
    {
        if (saved is null || saved.Count == 0) return known.ToList();
        return saved.Where(known.Contains).Concat(known.Where(id => !saved.Contains(id))).ToList();
    }

    private static List<string> Merge(IReadOnlyList<string>? saved, IReadOnlyList<string> known, IReadOnlyList<string> shown)
    {
        var all = (saved ?? Array.Empty<string>()).Concat(known).Concat(shown).Distinct().ToList();
        var next = new Queue<string>(shown);
        return all.Select(id => shown.Contains(id) ? next.Dequeue() : id).ToList();
    }

    private static int IndexOf(IReadOnlyList<string> ids, string id)
    {
        for (var i = 0; i < ids.Count; i++)
            if (ids[i] == id) return i;
        return -1;
    }
}

using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using PullYard.Core.Git;
using PullYard.Core.Util;

namespace PullYard.Core.Claude;

public enum ClaudeTabState { Working, Waiting, Active, Sleeping, Stopped }

public static class ClaudeTabStates
{
    public static string Title(this ClaudeTabState s) => s switch
    {
        ClaudeTabState.Working => "Working",
        ClaudeTabState.Waiting => "Needs you",
        ClaudeTabState.Active => "Active",
        ClaudeTabState.Sleeping => "Sleeping",
        _ => "Stopped"
    };

    public static string Help(this ClaudeTabState s) => s switch
    {
        ClaudeTabState.Sleeping => "Process stopped, memory freed. A new message resumes the session.",
        ClaudeTabState.Active => "Process is running and uses memory. Sleeps after idle time.",
        _ => s.Title()
    };

    public static string ColorKey(this ClaudeTabState s) => s switch
    {
        ClaudeTabState.Working => "sky",
        ClaudeTabState.Waiting => "amber",
        ClaudeTabState.Active => "green",
        ClaudeTabState.Sleeping => "indigo",
        _ => "dim"
    };
}

public sealed partial class ClaudeTab : ObservableObject
{
    public Guid Id { get; } = Guid.NewGuid();
    public string Folder { get; }
    public ClaudeTabKind Kind { get; }
    public GitWorkingCopy Git { get; }
    public ChatSession? Chat { get; }
    public string? ConfigDir { get; }

    [ObservableProperty] private string title;
    [ObservableProperty] private string sessionId;
    [ObservableProperty] private bool terminalRunning;
    [ObservableProperty] private bool terminalSleeping;
    [ObservableProperty] private long terminalMemory;
    [ObservableProperty] private int? exitCode;
    [ObservableProperty] private ClaudeTabState state = ClaudeTabState.Stopped;
    [ObservableProperty] private bool unread;

    public TerminalSession? Terminal { get; set; }
    public DateTimeOffset StartedAt { get; set; } = DateTimeOffset.Now;

    public ClaudeTab(string folder, ClaudeTabKind kind, string title, string sessionId, GitWorkingCopy git, string? configDir)
    {
        Folder = folder;
        Kind = kind;
        this.title = title;
        this.sessionId = sessionId;
        Git = git;
        ConfigDir = configDir;
        if (kind == ClaudeTabKind.Chat)
        {
            Chat = new ChatSession(folder, ConfigDir);
            Chat.PropertyChanged += (_, _) => UpdateState();
        }
    }

    public SessionIndicator Indicator => SessionIndicators.ForTab(State, Unread);

    public ClaudeProfile? Profile => ClaudeProfiles.Shared.ProfileFor(ConfigDir);

    partial void OnStateChanged(ClaudeTabState value) => OnPropertyChanged(nameof(Indicator));

    partial void OnUnreadChanged(bool value) => OnPropertyChanged(nameof(Indicator));

    public string? LastAssistantText => Chat?.Items.OfType<TextItem>().LastOrDefault(t => !t.Thinking && t.Text.Length > 0)?.Text;

    public string ProjectName => System.IO.Path.GetFileName(Folder.TrimEnd('\\', '/')) is { Length: > 0 } n ? n : Folder;

    public bool Running => Kind == ClaudeTabKind.Chat ? Chat?.Running ?? false : TerminalRunning;
    public bool Busy => Chat?.Busy ?? false;
    public bool NeedsAttention => (Chat?.PendingCount ?? 0) > 0;
    public long MemoryBytes => Chat?.MemoryBytes ?? TerminalMemory;

    public int Pid => Chat is not null ? Chat.Pid : TerminalRunning ? Terminal?.ProcessId ?? 0 : 0;

    partial void OnTerminalRunningChanged(bool value) => UpdateState();

    partial void OnTerminalSleepingChanged(bool value) => UpdateState();

    partial void OnTerminalMemoryChanged(long value) => OnPropertyChanged(nameof(MemoryBytes));

    public void UpdateState()
    {
        ClaudeTabState next;
        if (Chat is { } c)
        {
            if (c.PendingCount > 0) next = ClaudeTabState.Waiting;
            else if (c.Busy) next = ClaudeTabState.Working;
            else if (c.Running) next = ClaudeTabState.Active;
            else next = c.Sleeping ? ClaudeTabState.Sleeping : ClaudeTabState.Stopped;
        }
        else if (TerminalRunning)
        {
            next = Terminal is { } t && DateTimeOffset.Now - t.LastOutput < TimeSpan.FromSeconds(3) ? ClaudeTabState.Working : ClaudeTabState.Active;
        }
        else
        {
            next = TerminalSleeping ? ClaudeTabState.Sleeping : ClaudeTabState.Stopped;
        }
        State = next;
        OnPropertyChanged(nameof(Running));
        OnPropertyChanged(nameof(Busy));
        OnPropertyChanged(nameof(NeedsAttention));
        OnPropertyChanged(nameof(MemoryBytes));
    }

    public void SleepNow()
    {
        if (Chat is { } c)
        {
            c.Sleep();
        }
        else if (TerminalRunning)
        {
            TerminalSleeping = true;
            Terminal?.Terminate();
        }
    }
}

public enum AgentEvent { Finished, Question, Plan, Permission }

public sealed partial class ClaudeWorkspace : ObservableObject
{
    public ObservableCollection<ClaudeTab> Tabs { get; } = new();

    [ObservableProperty] private ClaudeTab? selectedTab;
    [ObservableProperty] private List<ClaudeProject> projects = new();
    [ObservableProperty] private bool loadingProjects;
    [ObservableProperty] private DateTimeOffset? projectsUpdated;
    [ObservableProperty] private bool showInspector = true;
    [ObservableProperty] private int attentionCount;
    [ObservableProperty] private int runningCount;
    [ObservableProperty] private long totalMemory;
    [ObservableProperty] private int badgeCount;

    private readonly Dictionary<string, GitWorkingCopy> gits = new(StringComparer.OrdinalIgnoreCase);
    private Timer? monitor;
    private readonly SynchronizationContext? uiContext;

    public event Action<ClaudeTab>? TabOpened;
    public event Action<ClaudeTab>? AttentionRequested;
    public event Action<ClaudeTab, AgentEvent, string?>? Notify;

    public Func<ClaudeTab, bool>? IsWatching { get; set; }

    public IReadOnlyDictionary<string, ClaudeSessionInfo> SessionsById { get; private set; } = new Dictionary<string, ClaudeSessionInfo>();

    private DateTimeOffset lastReload = DateTimeOffset.MinValue;
    private bool indexWarmed;

    public ClaudeWorkspace()
    {
        uiContext = SynchronizationContext.Current;
        Tabs.CollectionChanged += (_, _) => UpdateCounts();
    }

    private static Settings S => Settings.Shared;

    public ClaudeModelOption Model
    {
        get => ClaudeEnums.ParseModel(S.GetString(Keys.ClaudeModel));
        set
        {
            S.Set(Keys.ClaudeModel, value.Raw());
            OnPropertyChanged();
            OnPropertyChanged(nameof(ModelValue));
        }
    }

    public string ModelValue
    {
        get => S.GetString(Keys.ClaudeModel) is { Length: > 0 } v && v != "default" ? v : "";
        set
        {
            S.Set(Keys.ClaudeModel, value == "default" ? "" : value);
            OnPropertyChanged();
            OnPropertyChanged(nameof(Model));
        }
    }

    public bool RememberComposerChoice
    {
        get => S.GetBool(Keys.ClaudeRememberComposer, false);
        set
        {
            S.Set(Keys.ClaudeRememberComposer, value);
            OnPropertyChanged();
        }
    }

    public void ComposerChangedModel(string value)
    {
        if (RememberComposerChoice) ModelValue = value;
    }

    public void ComposerChangedEffort(string value)
    {
        if (RememberComposerChoice) Effort = ClaudeEnums.ParseEffort(value);
    }

    public void ComposerChangedMode(string value)
    {
        if (RememberComposerChoice) Mode = ClaudeEnums.ParseMode(value);
    }

    public void ResetDefaults()
    {
        ModelValue = "";
        Effort = ClaudeEffort.Standard;
        Mode = ClaudeMode.Standard;
        PreferredKind = ClaudeTabKind.Chat;
        IdleMinutes = 15;
        RememberComposerChoice = false;
    }

    public ClaudeEffort Effort
    {
        get => ClaudeEnums.ParseEffort(S.GetString(Keys.ClaudeEffort));
        set
        {
            S.Set(Keys.ClaudeEffort, value.Raw());
            OnPropertyChanged();
        }
    }

    public ClaudeMode Mode
    {
        get => ClaudeEnums.ParseMode(S.GetString(Keys.ClaudeMode));
        set
        {
            S.Set(Keys.ClaudeMode, value.Raw());
            OnPropertyChanged();
        }
    }

    public int IdleMinutes
    {
        get => S.GetInt(Keys.ClaudeIdleMinutes, 15);
        set
        {
            S.Set(Keys.ClaudeIdleMinutes, value);
            OnPropertyChanged();
        }
    }

    public ClaudeTabKind PreferredKind
    {
        get => S.GetString(Keys.ClaudeUi) == "terminal" ? ClaudeTabKind.Terminal : ClaudeTabKind.Chat;
        set
        {
            S.Set(Keys.ClaudeUi, value == ClaudeTabKind.Terminal ? "terminal" : "chat");
            OnPropertyChanged();
        }
    }

    public bool CliAvailable => ClaudeLauncher.Available;

    public void UpdateCounts()
    {
        AttentionCount = Tabs.Count(t => t.NeedsAttention);
        RunningCount = Tabs.Count(t => t.Running);
        TotalMemory = Tabs.Sum(t => t.MemoryBytes);
        BadgeCount = Tabs.Count(t => t.State == ClaudeTabState.Waiting || t.Unread);
    }

    partial void OnSelectedTabChanged(ClaudeTab? value) => MarkViewed(value);

    partial void OnProjectsChanged(List<ClaudeProject> value)
    {
        var map = new Dictionary<string, ClaudeSessionInfo>();
        foreach (var p in value)
            foreach (var s in p.Sessions) map.TryAdd(s.Id, s);
        SessionsById = map;
    }

    public void MarkViewed(ClaudeTab? tab)
    {
        if (tab is null) return;
        tab.Unread = false;
        SessionSeen.Shared.Mark(tab.SessionId);
    }

    public void CycleTab(int delta)
    {
        if (Tabs.Count == 0) return;
        var i = SelectedTab is { } t ? Tabs.IndexOf(t) : -1;
        if (i < 0) i = delta > 0 ? -1 : 0;
        SelectedTab = Tabs[((i + delta) % Tabs.Count + Tabs.Count) % Tabs.Count];
    }

    public SessionIndicator Indicator(ClaudeSessionInfo session) =>
        TabForSession(session.Id) is { } tab ? tab.Indicator : SessionIndicators.ForClosed(session, SessionSeen.Shared, DateTimeOffset.Now);

    private bool Watching(ClaudeTab tab) => IsWatching?.Invoke(tab) ?? SelectedTab == tab;

    private void OnTurnFinished(ClaudeTab tab)
    {
        if (!Tabs.Contains(tab)) return;
        if (Watching(tab))
        {
            SessionSeen.Shared.Mark(tab.SessionId);
            return;
        }
        tab.Unread = true;
        Notify?.Invoke(tab, AgentEvent.Finished, tab.LastAssistantText);
    }

    private void OnNeedsInput(ClaudeTab tab)
    {
        if (!Tabs.Contains(tab) || Watching(tab)) return;
        var tool = tab.Chat?.PendingPermissions.LastOrDefault(p => !p.Resolved)?.ToolName ?? "";
        var kind = tool switch
        {
            "AskUserQuestion" => AgentEvent.Question,
            "ExitPlanMode" => AgentEvent.Plan,
            _ => AgentEvent.Permission
        };
        Notify?.Invoke(tab, kind, tool);
    }

    public static string Snippet(string? text, int max = 140)
    {
        if (string.IsNullOrWhiteSpace(text)) return "";
        var flat = System.Text.RegularExpressions.Regex.Replace(text, @"\s+", " ").Trim();
        return flat.Length > max ? flat[..max] + "…" : flat;
    }

    private void Ui(Action a)
    {
        if (uiContext is null || SynchronizationContext.Current == uiContext) a();
        else uiContext.Post(_ => a(), null);
    }

    public void StartMonitoring()
    {
        monitor ??= new Timer(_ => Ui(() => Tick().Forget()), null, TimeSpan.FromSeconds(15), TimeSpan.FromSeconds(15));
    }

    public async Task Tick()
    {
        var live = Tabs.Where(t => t.Running).ToList();
        if (live.Count > 0)
        {
            var pids = live.Select(t => t.Pid).ToList();
            var bytes = await Task.Run(() =>
            {
                var map = ProcessMemory.ParentMap();
                return pids.Select(p => ProcessMemory.TreeBytes(p, map)).ToList();
            });
            for (var i = 0; i < live.Count; i++)
            {
                if (live[i].Chat is { } chat) chat.MemoryBytes = bytes[i];
                else live[i].TerminalMemory = bytes[i];
            }
        }
        foreach (var t in Tabs) t.UpdateState();
        UpdateCounts();
        var limit = IdleMinutes;
        if (limit <= 0) return;
        var threshold = TimeSpan.FromMinutes(limit);
        foreach (var tab in Tabs)
        {
            if (tab.Chat is { } chat)
            {
                if (chat.CanSleep && DateTimeOffset.Now - chat.LastActivity > threshold) chat.Sleep();
            }
            else if (tab.TerminalRunning && tab.Terminal is { } term && DateTimeOffset.Now - term.LastOutput > threshold)
            {
                tab.SleepNow();
            }
        }
    }

    public void CloseTabs(string? configDir)
    {
        var doomed = Tabs.Where(t => ClaudeProfiles.SameDir(t.ConfigDir, configDir)).ToList();
        if (doomed.Count == 0) return;
        foreach (var tab in doomed)
        {
            tab.Chat?.Stop();
            tab.Terminal?.Dispose();
            tab.Terminal = null;
            Tabs.Remove(tab);
        }
        if (SelectedTab is { } selected && !Tabs.Contains(selected)) SelectedTab = Tabs.FirstOrDefault();
    }

    public string? AccountFilter
    {
        get => S.GetString(Keys.AgentsAccountFilter) is { Length: > 0 } id && ClaudeProfiles.Shared.Visible.Any(p => p.Id == id) ? id : null;
        set
        {
            S.Set(Keys.AgentsAccountFilter, value ?? "");
            OnPropertyChanged();
        }
    }

    public static string OwnerId(ClaudeSessionInfo s) => s.ProfileId ?? ClaudeProfiles.DefaultId;

    public List<ClaudeSessionInfo> VisibleSessions(IEnumerable<ClaudeSessionInfo> sessions)
    {
        if (AccountFilter is not { } filter || !ClaudeProfiles.Shared.HasSeveral) return sessions.ToList();
        return sessions.Where(s => OwnerId(s) == filter).ToList();
    }

    public List<ClaudeProject> AccountScoped(IEnumerable<ClaudeProject> projects)
    {
        if (AccountFilter is null || !ClaudeProfiles.Shared.HasSeveral) return projects.ToList();
        return projects
            .Select(p => new ClaudeProject { Id = p.Id, Path = p.Path, Sessions = VisibleSessions(p.Sessions) })
            .Where(p => p.Sessions.Count > 0)
            .ToList();
    }

    public void CloseAllForProfileSwitch()
    {
        foreach (var tab in Tabs.ToList())
        {
            tab.Chat?.Stop();
            tab.Terminal?.Dispose();
        }
        Tabs.Clear();
        SelectedTab = null;
        Projects = new();
    }

    public void SleepAll()
    {
        foreach (var tab in Tabs.Where(t => t.Running && t.State != ClaudeTabState.Working && t.State != ClaudeTabState.Waiting).ToList()) tab.SleepNow();
    }

    public GitWorkingCopy GitFor(string folder)
    {
        if (gits.TryGetValue(folder, out var g)) return g;
        g = new GitWorkingCopy(folder);
        gits[folder] = g;
        g.StartWatching();
        g.Refresh().Forget();
        return g;
    }

    public bool WorksIn(string worktree) =>
        Tabs.Any(t => WorktreePaths.Inside(worktree, t.Folder) || (t.Chat is { } chat && AgentActivity.WorksIn(chat.Items, t.Folder, worktree)));

    public void ReleaseGit(string folder)
    {
        foreach (var (key, git) in gits.Where(g => WorktreePaths.Inside(folder, g.Key)).ToList())
        {
            git.Dispose();
            gits.Remove(key);
        }
    }

    public async Task ReloadProjects(bool force = true)
    {
        if (!force && (LoadingProjects || DateTimeOffset.Now - lastReload < TimeSpan.FromSeconds(10))) return;
        lastReload = DateTimeOffset.Now;
        LoadingProjects = true;
        try
        {
            var roots = Roots();
            var scope = string.Join(",", roots.Select(r => r.ProfileId));
            var loaded = await Task.Run(() => ClaudeSessionParser.LoadAccounts(roots, DesktopSessionIndex.Load()));
            if (scope != string.Join(",", Roots().Select(r => r.ProfileId))) return;
            if (Demo.Folder is { } f) loaded = loaded.Where(p => p.Path.StartsWith(f, StringComparison.OrdinalIgnoreCase)).ToList();
            Projects = loaded;
            ProjectsUpdated = DateTimeOffset.Now;
            WarmIndex();
        }
        finally
        {
            LoadingProjects = false;
        }
    }

    private static List<(string ProfileId, string Root)> Roots()
    {
        var profiles = ClaudeProfiles.Shared;
        var visible = profiles.Visible;
        if (visible.Count == 0) visible = new List<ClaudeProfile> { profiles.Active };
        var ordered = visible.Where(p => p.Id == profiles.ActiveId).Concat(visible.Where(p => p.Id != profiles.ActiveId));
        return ordered.Select(p => (p.Id, Path.Combine(profiles.ConfigDir(p), "projects"))).ToList();
    }

    public IEnumerable<ClaudeSessionInfo> AllSessions => Projects.SelectMany(p => p.Sessions);

    public List<string> SessionFiles() => Projects.SelectMany(p => p.Sessions).Select(s => s.File).ToList();

    private void WarmIndex()
    {
        if (indexWarmed) return;
        indexWarmed = true;
        var files = SessionFiles();
        Task.Run(async () =>
        {
            await Task.Delay(TimeSpan.FromSeconds(20));
            SessionIndex.Shared.Warm(files);
        }).Forget();
    }

    public ClaudeTab? TabForSession(string id) => Tabs.FirstOrDefault(t => t.SessionId == id);

    public static string? ConfigDirFor(string? profileId) =>
        profileId is null ? ClaudeProfiles.Shared.ActiveOverride : ClaudeProfiles.Shared.Profile(profileId) is { } p ? p.ConfigDir : ClaudeProfiles.Shared.ActiveOverride;

    public ClaudeTab NewSession(string folder, string? prompt = null, string? name = null, ClaudeMode? mode = null, ClaudeTabKind? kind = null, string? profileId = null, ChatSession? modeOf = null)
    {
        var k = kind ?? PreferredKind;
        var configDir = ConfigDirFor(profileId);
        var title = name ?? (prompt is { Length: > 0 } p ? (p.Length > 48 ? p[..48] : p) : "New session");
        if (k == ClaudeTabKind.Chat)
        {
            var tab = MakeTab(folder, ClaudeTabKind.Chat, title, "", configDir);
            if (modeOf is not null) tab.Chat?.KeepMode(modeOf);
            StartChat(tab, null, false, prompt, mode);
            return tab;
        }
        var sessionId = Guid.NewGuid().ToString().ToLowerInvariant();
        var args = new List<string> { "--session-id", sessionId };
        var viaShim = ClaudeLauncher.Command?.UsesCmdShell == true;
        if (!string.IsNullOrEmpty(name)) args.AddRange(new[] { "-n", viaShim ? ClaudeLauncher.SanitizeName(name) : name });
        if (!viaShim && !string.IsNullOrEmpty(prompt)) args.Add(PromptArgument(prompt));
        var t = MakeTab(folder, ClaudeTabKind.Terminal, title, sessionId, configDir);
        LaunchTerminal(t, args, mode);
        return t;
    }

    public ClaudeTab MoveToFolder(ClaudeTab from, string folder, string title, string text, IReadOnlyList<ChatImage> images, string draft = "", IReadOnlyList<ChatImage>? draftImages = null)
    {
        var selected = SelectedTab == from;
        var index = Tabs.IndexOf(from);
        var tab = MakeTab(folder, ClaudeTabKind.Chat, title, "", from.ConfigDir, select: false);
        if (index >= 0) Tabs.Move(Tabs.IndexOf(tab), index + 1);
        var old = from.Chat;
        if (old is { ModeChosen: true }) tab.Chat?.KeepMode(old);
        StartChat(tab, null, false, null, null, old);
        if (tab.Chat is { } chat && (draft.Trim().Length > 0 || draftImages is { Count: > 0 }))
        {
            chat.DraftImages = draftImages;
            chat.DraftRequest = draft;
        }
        if (selected) SelectedTab = tab;
        if (old?.HasUserMessages != true) Close(from);
        tab.Chat?.Send(text, images);
        ReloadProjects().Forget();
        return tab;
    }

    public ClaudeTab Resume(ClaudeSessionInfo s, bool fork = false, ClaudeTabKind? kind = null, bool withText = false, ChatSession? modeOf = null)
    {
        if (!fork && TabForSession(s.Id) is { } open)
        {
            SelectedTab = open;
            return open;
        }
        var k = kind ?? PreferredKind;
        var tab = MakeTab(s.Cwd, k, s.Title, fork ? "" : s.Id, ConfigDirFor(s.ProfileId));
        if (k == ClaudeTabKind.Chat)
        {
            tab.Chat?.LoadHistory(s.File);
            if ((modeOf ?? (fork ? TabForSession(s.Id)?.Chat : null)) is { ModeKnown: true } from) tab.Chat?.KeepMode(from);
            ResumeChat(tab, s.Id, fork, s.File, withText);
        }
        else
        {
            var args = new List<string> { "--resume", s.Id };
            if (fork) args.Add("--fork-session");
            LaunchTerminal(tab, args, null);
        }
        return tab;
    }

    internal static string PromptArgument(string prompt) => ClaudeLauncher.FitCommandLine(prompt.StartsWith('-') ? " " + prompt : prompt);

    public ClaudeTab OpenAsleep(ClaudeSessionInfo s, ClaudeTabKind? kind = null)
    {
        if (TabForSession(s.Id) is { } open)
        {
            SelectedTab = open;
            return open;
        }
        var tab = MakeTab(s.Cwd, kind ?? PreferredKind, s.Title, s.Id, ConfigDirFor(s.ProfileId));
        if (tab.Chat is { } chat)
        {
            chat.LoadHistory(s.File);
            Listen(tab, chat);
            if (ModelValue.Length > 0) chat.ModelValue = ModelValue;
            if (Effort != ClaudeEffort.Standard) chat.Effort = Effort.Raw();
            chat.SessionId = s.Id;
            chat.Sleeping = true;
        }
        else tab.TerminalSleeping = true;
        tab.UpdateState();
        return tab;
    }

    public void OpenInTerminal(ClaudeTab tab)
    {
        if (string.IsNullOrEmpty(tab.SessionId)) return;
        tab.Chat?.Stop();
        var t = MakeTab(tab.Folder, ClaudeTabKind.Terminal, tab.Title, tab.SessionId, tab.ConfigDir, select: false);
        LaunchTerminal(t, new List<string> { "--resume", tab.SessionId }, null);
        Replace(tab, t);
    }

    public void OpenInChat(ClaudeTab tab)
    {
        if (string.IsNullOrEmpty(tab.SessionId)) return;
        tab.Terminal?.Dispose();
        var c = MakeTab(tab.Folder, ClaudeTabKind.Chat, tab.Title, tab.SessionId, tab.ConfigDir, select: false);
        if (SessionsById.TryGetValue(tab.SessionId, out var info)) c.Chat?.LoadHistory(info.File);
        ResumeChat(c, tab.SessionId, false, info?.File);
        Replace(tab, c);
    }

    private void Replace(ClaudeTab old, ClaudeTab next)
    {
        var index = Tabs.IndexOf(old);
        Tabs.Remove(next);
        if (index >= 0)
        {
            Tabs.RemoveAt(index);
            Tabs.Insert(Math.Min(index, Tabs.Count), next);
        }
        else
        {
            Tabs.Add(next);
        }
        SelectedTab = next;
    }

    public void Restart(ClaudeTab tab)
    {
        if (tab.Running || tab.Chat is { Resuming: true }) return;
        if (tab.Kind == ClaudeTabKind.Chat)
        {
            if (tab.Chat is { } chat && !string.IsNullOrEmpty(chat.SessionId)) chat.Wake();
            else if (!string.IsNullOrEmpty(tab.SessionId)) ResumeChat(tab, tab.SessionId, false, null);
            else StartChat(tab, null, false, null, null);
        }
        else
        {
            tab.TerminalSleeping = false;
            LaunchTerminal(tab, new List<string> { "--resume", tab.SessionId }, null);
        }
    }

    public void Reconnect(ClaudeTab tab)
    {
        if (tab.Chat is not { } chat)
        {
            Restart(tab);
            return;
        }
        chat.LastError = null;
        if (!chat.Running)
        {
            Restart(tab);
            return;
        }
        chat.Stop();
        RestartWhenStopped(tab, chat).Forget();
    }

    private async Task RestartWhenStopped(ClaudeTab tab, ChatSession chat)
    {
        for (var i = 0; i < 40 && chat.Running; i++) await Task.Delay(100);
        Restart(tab);
    }

    public void Rewind(ClaudeTab tab, string itemId, string replacement)
    {
        if (tab.Chat is not { } chat || chat.Items.OfType<UserItem>().FirstOrDefault(u => u.Id == itemId) is not { } user) return;
        var sid = chat.SessionId;
        if (chat.Busy || string.IsNullOrEmpty(sid))
        {
            chat.DraftRequest = replacement;
            return;
        }
        var occurrence = SessionRewind.OccurrenceFromEnd(chat.Items, itemId);
        var known = AllSessions.FirstOrDefault(s => s.Id == sid)?.File;
        var dirs = new[] { chat.ConfigDir, ClaudeProfiles.Shared.ConfigDir(), ClaudeProfiles.DefaultConfigDir };
        RewindFork(tab, chat, sid, known, dirs, user.Text, occurrence, replacement).Forget();
    }

    private async Task RewindFork(ClaudeTab tab, ChatSession chat, string sid, string? known, string?[] dirs, string text, int occurrence, string replacement)
    {
        try
        {
            var (file, info) = await Task.Run(() =>
            {
                var source = known is not null && File.Exists(known) ? known : SessionRewind.SessionFile(sid, dirs);
                if (source is null) throw new InvalidOperationException("Couldn't find the session file");
                var forked = SessionRewind.Fork(source, text, occurrence);
                return (forked.File, ClaudeSessionParser.Parse(forked.File));
            });
            ClaudeTab next;
            if (info is not null)
            {
                next = Resume(info.With(title: tab.Title, profileId: tab.Profile?.Id), kind: ClaudeTabKind.Chat, modeOf: chat);
                if (next.Chat is { } c)
                {
                    c.Items.RemoveAll(i => i.Id == "nresumed");
                    c.MarkAllDirty();
                    c.Send(replacement);
                }
            }
            else
            {
                try
                {
                    File.Delete(file);
                }
                catch
                {
                }
                next = NewSession(tab.Folder, prompt: replacement, name: tab.Title, kind: ClaudeTabKind.Chat, profileId: tab.Profile?.Id, modeOf: chat);
            }
            tab.Chat?.Stop();
            tab.Terminal?.Dispose();
            tab.Terminal = null;
            Replace(tab, next);
        }
        catch (Exception e)
        {
            chat.DraftRequest = replacement;
            chat.LastError = e.Message;
        }
    }

    public void Close(ClaudeTab tab)
    {
        tab.Chat?.Stop();
        tab.Terminal?.Dispose();
        tab.Terminal = null;
        var wasSelected = SelectedTab == tab;
        Tabs.Remove(tab);
        if (wasSelected) SelectedTab = Tabs.LastOrDefault();
    }

    public void ApplyModelToCurrent()
    {
        if (SelectedTab is not { Running: true } tab || ModelValue.Length == 0) return;
        if (tab.Chat is { } chat) chat.SetModel(ModelValue);
        else tab.Terminal?.Write($"/model {ModelValue}\r");
    }

    public void Send(string text, ClaudeTab? target = null, bool submit = false)
    {
        if ((target ?? SelectedTab) is not { } tab) return;
        if (tab.Chat is { } chat)
        {
            if (!chat.Running) Restart(tab);
            chat.Send(text);
            return;
        }
        if (!tab.Running) return;
        tab.Terminal?.Write("\u001b[200~" + text + "\u001b[201~");
        if (submit) tab.Terminal?.Write("\r");
    }

    public async Task<ClaudeTab?> SendTo(SessionChoice choice, string text, Func<bool>? wanted = null)
    {
        var tab = choice.Tab is { } open && Tabs.Contains(open) ? open : null;
        if (choice.Past is { } past)
        {
            tab = TabForSession(past.Id);
            if (tab is null)
            {
                var account = ConfigDirFor(past.ProfileId);
                var exists = await Task.Run(() => Directory.Exists(past.Cwd));
                if (wanted?.Invoke() == false || ConfigDirFor(past.ProfileId) != account) return null;
                tab = TabForSession(past.Id) ?? (exists ? Resume(past, kind: ClaudeTabKind.Chat, withText: true) : null);
            }
        }
        if (tab?.Chat is null) return null;
        SelectedTab = tab;
        Send(text, tab);
        return tab;
    }

    private ClaudeTab MakeTab(string folder, ClaudeTabKind kind, string title, string sessionId, string? configDir, bool select = true)
    {
        var tab = new ClaudeTab(folder, kind, title, sessionId, GitFor(folder), configDir);
        tab.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName is nameof(ClaudeTab.State) or nameof(ClaudeTab.MemoryBytes) or nameof(ClaudeTab.Unread)) UpdateCounts();
        };
        if (tab.Chat is { } chat)
        {
            Prepare?.Invoke(chat);
            chat.AttentionRequested += () =>
            {
                AttentionRequested?.Invoke(tab);
                Ui(() => OnNeedsInput(tab));
            };
            chat.OnTurnFinished += () => Ui(() => OnTurnFinished(tab));
        }
        Tabs.Add(tab);
        if (select) SelectedTab = tab;
        StartMonitoring();
        TabOpened?.Invoke(tab);
        Task.Delay(4000).ContinueWith(_ => Ui(() => _ = ReloadProjects()), TaskScheduler.Default).Forget();
        return tab;
    }

    private static void Listen(ClaudeTab tab, ChatSession chat)
    {
        chat.OnSessionId += sid => tab.SessionId = sid;
        chat.OnTurnFinished += () => tab.Git.Refresh().Forget();
    }

    private void ResumeChat(ClaudeTab tab, string id, bool fork, string? file, bool withText = false)
    {
        if (tab.Chat is not { } chat) return;
        Listen(tab, chat);
        chat.Resume(id, fork, ModelValue.Length == 0 ? null : ModelValue, Effort == ClaudeEffort.Standard ? null : Effort.Raw(), file, withText).Forget();
        tab.UpdateState();
    }

    internal Action<ChatSession>? Prepare { get; set; }

    private void StartChat(ClaudeTab tab, string? resume, bool fork, string? prompt, ClaudeMode? modeOverride, ChatSession? like = null)
    {
        if (tab.Chat is not { } chat) return;
        Listen(tab, chat);
        if (like is not null)
        {
            chat.Start(resume, fork, like.ModelValue is "default" or "" ? null : like.ModelValue, like.Effort.Length == 0 ? null : like.Effort, like.PermissionMode, prompt);
            tab.UpdateState();
            return;
        }
        var m = modeOverride?.Raw() ?? (chat.ModeChosen ? chat.PermissionMode : Mode.Raw());
        if (modeOverride is { } picked) chat.SetPermissionMode(picked.Raw());
        chat.Start(resume, fork,
            ModelValue.Length == 0 ? null : ModelValue,
            Effort == ClaudeEffort.Standard ? null : Effort.Raw(),
            m,
            prompt);
        tab.UpdateState();
    }

    public List<string> TerminalArgs(IEnumerable<string> extra, ClaudeMode? modeOverride)
    {
        var mode = modeOverride ?? Mode;
        var args = new List<string>();
        if (ModelValue.Length > 0) args.AddRange(new[] { "--model", ModelValue });
        if (Effort != ClaudeEffort.Standard) args.AddRange(new[] { "--effort", Effort.Raw() });
        if (mode != ClaudeMode.Standard) args.AddRange(new[] { "--permission-mode", mode.Raw() });
        args.AddRange(extra);
        return args;
    }

    private void LaunchTerminal(ClaudeTab tab, List<string> extra, ClaudeMode? modeOverride)
    {
        if (ClaudeLauncher.Command is not { } cmd)
        {
            tab.ExitCode = -1;
            return;
        }
        var args = TerminalArgs(extra, modeOverride);
        var env = ClaudeLauncher.ProcessEnvironment(tab.ConfigDir);
        env["COLORTERM"] = "truecolor";
        env["TERM"] = "xterm-256color";
        tab.Terminal?.Dispose();
        var session = new TerminalSession();
        tab.Terminal = session;
        tab.ExitCode = null;
        tab.StartedAt = DateTimeOffset.Now;
        session.Exited += code => Ui(() =>
        {
            if (!ReferenceEquals(tab.Terminal, session)) return;
            tab.TerminalRunning = false;
            tab.ExitCode = code;
        });
        try
        {
            session.Start(cmd.CommandLine(args), tab.Folder, env, 120, 32);
            tab.TerminalRunning = true;
        }
        catch (Exception)
        {
            tab.TerminalRunning = false;
            tab.ExitCode = -1;
        }
    }
}

using System.Text.RegularExpressions;
using CommunityToolkit.Mvvm.ComponentModel;
using PullYard.Core;
using PullYard.Core.Api;
using PullYard.Core.Auth;
using PullYard.Core.Claude;
using PullYard.Core.Forges;
using PullYard.Core.Stacks;
using PullYard.Core.Util;
using PullYard.Services;

namespace PullYard.ViewModels;

public enum Phase { Checking, LoggedOut, Locked, LoggedIn }

public enum LockReset { Cancelled, Unlocked, NeedsSignIn }

public sealed partial class AppViewModel : ObservableObject
{
    public static AppViewModel Shared { get; } = new();

    static AppViewModel() => AgentEndpoints.Vault = new CredentialVault();

    [ObservableProperty] private Phase phase = Phase.Checking;
    [ObservableProperty] private GitHubApi? api;
    [ObservableProperty] private RestUser? user;
    [ObservableProperty] private string? account;
    [ObservableProperty] private List<string> scopes = new();
    [ObservableProperty] private Section section = StoredSection();
    [ObservableProperty] private bool badgesRefreshing;
    [ObservableProperty] private Route? detailRoot;
    [ObservableProperty] private List<SearchItem> reviewRequests = new();
    [ObservableProperty] private List<SearchItem> myPRs = new();
    [ObservableProperty] private int reviewRequestCount;
    [ObservableProperty] private int myPRCount;
    [ObservableProperty] private int unreadCount;
    [ObservableProperty] private DateTimeOffset? lastBadgeRefresh;
    [ObservableProperty] private Route? clipboardRoute;
    [ObservableProperty] private DateTimeOffset? rateLimitedUntil;
    [ObservableProperty] private GitAccount? gitAccount;
    [ObservableProperty] private IForgeClient? forge;
    [ObservableProperty] private SearchItem? forgeSelection;
    [ObservableProperty] private ForgeCapabilities forgeCaps = ForgeCapabilities.Initial;
    [ObservableProperty] private GitAccount? lockedAccount;

    public ClaudeWorkspace Claude { get; private set; } = null!;
    public UpdaterViewModel Updater { get; } = new();
    public GitAccounts Accounts { get; } = new(Settings.Shared, new CredentialVault());
    public AccountLock Lock { get; } = new(new VaultLockStore(new CredentialVault()));

    public event Action? RefreshRequested;
    public event Action? LiveTick;
    public event Action<Route, bool>? RouteRequested;
    public event Action? OpenLinkRequested;
    public event Action? SettingsRequested;
    public event Action? ActivateRequested;
    public event Action? AddAccountRequested;
    public event Action<string?, List<SearchItem>?, int, List<SearchItem>?, int>? BadgesObserved;
    public event Action? SessionReset;

    private DateTimeOffset lastLiveRefresh = DateTimeOffset.Now;
    private CancellationTokenSource? pollCts;
    private readonly Dictionary<ItemRef, PRDetailViewModel> prModels = new();
    private IPRBackend? forgeReview;
    private readonly List<ItemRef> prOrder = new();
    private string? lastClipboard;
    private bool viewsStale;
    private SynchronizationContext? context;
    private CancellationTokenSource? rateLimitCts;
    private Section? lastListSection;
    private Section? forgeSectionWanted;
    private bool navMemoryPaused;
    public bool IsActive { get; set; } = true;

    private static bool NavMemoryOff => Demo.IsOn || Program.SmokeTour || Program.SmokeUi;

    private static Section StoredSection()
    {
        var fallback = Section.Prs(PRFilter.ReviewRequested);
        if (NavMemoryOff) return fallback;
        if (Settings.Shared.GetString(Keys.NavSection) is null) return Section.Overview;
        var key = NavigationMemory.NormalizeSection(Settings.Shared.GetString(Keys.NavSection), Section.AllKeys, fallback.Key, Section.Issues(IssueFilter.Assigned).Key);
        return key is null ? fallback : Section.FromKey(key) ?? fallback;
    }

    partial void OnSectionChanged(Section? oldValue, Section newValue)
    {
        if (oldValue is null || oldValue == newValue) return;
        if (oldValue.Kind is not (SectionKind.Claude or SectionKind.Overview or SectionKind.Jira)) lastListSection = oldValue;
        if (newValue.Kind == SectionKind.Search) return;
        if (!NavMemoryOff && Phase == Phase.LoggedIn && Settings.Shared.GetString(Keys.NavSection) != newValue.Key) Settings.Shared.Set(Keys.NavSection, newValue.Key);
    }

    partial void OnDetailRootChanged(Route? value)
    {
        if (navMemoryPaused || NavMemoryOff || Phase != Phase.LoggedIn) return;
        var stored = value is null ? null : NavigationMemory.Encode(value, Account);
        if (Settings.Shared.GetString(Keys.NavRoute) == stored) return;
        if (stored is null) Settings.Shared.Remove(Keys.NavRoute);
        else Settings.Shared.Set(Keys.NavRoute, stored);
    }

    private void RestoreRoute()
    {
        if (NavMemoryOff || Api is null || DetailRoot is not null || Section.Kind is SectionKind.Claude or SectionKind.Jira) return;
        if (NavigationMemory.Decode(Settings.Shared.GetString(Keys.NavRoute), Account) is not { } route) return;
        Remember(route);
        DetailRoot = route;
    }

    public bool CanLock => Phase == Phase.LoggedIn && GitAccount is { } account && Lock.IsProtected(account.Id);

    public void LockNow()
    {
        if (Phase != Phase.LoggedIn || GitAccount is not { } account || !Lock.IsProtected(account.Id)) return;
        FlushDrafts();
        pollCts?.Cancel();
        LockedAccount = account;
        ClaudeProfiles.Shared.Scope = "";
        Phase = Phase.Locked;
    }

    public void FlushDrafts()
    {
        foreach (var model in prModels.Values) model.SaveDraftsNow();
    }
    public Func<bool> IsShown { get; set; } = () => true;

    public void Initialize()
    {
        Claude = new ClaudeWorkspace();
        context = SynchronizationContext.Current;
        ClaudeAccountStore.Shared.Attach(SynchronizationContext.Current!);
        StackNotesMcp.Command = Environment.ProcessPath;
        StackNotesMcp.Target = () => Api is { } api ? (Account, api.Host) : null;
        Task.Run(() => _ = StackNotes.Shared).Forget();
        Task.Run(ListSnapshotStore.Shared.Prune).Forget();
        WindowsHello.Refresh().Forget();
        Restore().Forget();
    }

    public bool HasProjectScope => Scopes.Count == 0 || Scopes.Contains("read:project") || Scopes.Contains("project");

    public string UserDisplayName => User?.Name ?? User?.Login ?? "";

    partial void OnUserChanged(RestUser? value) => OnPropertyChanged(nameof(UserDisplayName));

    partial void OnScopesChanged(List<string> value) => OnPropertyChanged(nameof(HasProjectScope));

    partial void OnGitAccountChanged(GitAccount? value) => OnPropertyChanged(nameof(Provider));

    public GitProvider Provider => GitAccount?.Provider ?? GitProvider.GitHub;

    public void RequestAddAccount() => AddAccountRequested?.Invoke();

    partial void OnApiChanged(GitHubApi? oldValue, GitHubApi? newValue)
    {
        if (oldValue is not null) oldValue.RateLimit.Paused -= OnRateLimited;
        if (newValue is not null) newValue.RateLimit.Paused += OnRateLimited;
        rateLimitCts?.Cancel();
        RateLimitedUntil = null;
        if (newValue is null) return;
        if (oldValue is not null && oldValue.Token == newValue.Token) newValue.RateLimit.CarryFrom(oldValue.RateLimit, DateTimeOffset.Now);
        if (newValue.RateLimit.Until is { } until && until > DateTimeOffset.Now) ApplyRateLimit(until);
    }

    private void OnRateLimited(DateTimeOffset until)
    {
        if (context is { } ctx) ctx.Post(_ => ApplyRateLimit(until), null);
        else ApplyRateLimit(until);
    }

    private void ApplyRateLimit(DateTimeOffset until)
    {
        if (RateLimitedUntil is { } current && current >= until) return;
        RateLimitedUntil = until;
        rateLimitCts?.Cancel();
        var cts = new CancellationTokenSource();
        rateLimitCts = cts;
        ResumeAfterRateLimit(until, cts.Token).Forget();
    }

    private async Task ResumeAfterRateLimit(DateTimeOffset until, CancellationToken ct)
    {
        var wait = until - DateTimeOffset.Now + TimeSpan.FromSeconds(1);
        try
        {
            await Task.Delay(wait > TimeSpan.Zero ? wait : TimeSpan.Zero, ct);
        }
        catch (OperationCanceledException)
        {
            return;
        }
        if (Api?.RateLimit.Until is { } next && next > until)
        {
            ApplyRateLimit(next);
            return;
        }
        RateLimitedUntil = null;
        if (Phase == Phase.LoggedIn) TickLive();
    }

    private bool LivePaused => Api?.RateLimit.IsPaused(DateTimeOffset.Now) ?? false;

    private async Task Restore()
    {
        var env = AppInfo.Env("TOKEN");
        if (env.Length > 0)
        {
            await ResumeGitHub(env, null);
            return;
        }
        if (Accounts.Active is not { } account || Accounts.Credential(account) is not { } credential)
        {
            Phase = Phase.LoggedOut;
            return;
        }
        if (Lock.IsProtected(account.Id))
        {
            LockedAccount = account;
            ClaudeProfiles.Shared.Scope = "";
            Phase = Phase.Locked;
            return;
        }
        await Resume(account, credential);
    }

    public async Task Unlocked(GitAccount account)
    {
        if (LockedAccount?.Id != account.Id)
        {
            await SwitchAccount(account.Id);
            return;
        }
        LockedAccount = null;
        Phase = Phase.Checking;
        if (Accounts.Credential(account) is { } credential) await Resume(account, credential);
        else Phase = Phase.LoggedOut;
    }

    public void UseAnotherAccount()
    {
        LockedAccount = null;
        Phase = Phase.LoggedOut;
    }

    public async Task<LockReset> ResetLock(GitAccount account)
    {
        var hello = false;
        if (WindowsHello.Available)
        {
            if (!await WindowsHello.Verify(L.F("Lock_HelloResetReason", "Reset the PIN for {0}", account.Subtitle))) return LockReset.Cancelled;
            hello = true;
        }
        Lock.RemoveLock(account.Id);
        if (ClaudeProfiles.Shared.Scope == account.Id) Claude.CloseAllForProfileSwitch();
        await ClaudeAccountStore.Shared.Logout(ClaudeProfiles.Shared.Owned(account.Id));
        if (hello) return LockReset.Unlocked;
        Accounts.ForgetCredential(account.Id);
        if (LockedAccount?.Id == account.Id) UseAnotherAccount();
        return LockReset.NeedsSignIn;
    }

    private async Task Resume(GitAccount account, GitCredential credential)
    {
        if (account.Provider.IsGitHub())
        {
            await ResumeGitHub(credential.Token, account);
            return;
        }
        if (MakeForge(account, credential) is not { } client)
        {
            Phase = Phase.LoggedOut;
            return;
        }
        EnterForge(account, client);
        await VerifyForge(client);
    }

    private async Task ResumeGitHub(string token, GitAccount? account)
    {
        var host = account?.Host ?? GitProviders.GitHubHost;
        var known = account is { Login.Length: > 0 } ? account : null;
        var cached = known?.CacheKey;
        if (cached is null && (account is null || account.Provider == GitProvider.GitHub)) cached = await Task.Run(() => ListSnapshotStore.Shared.RememberedAccount(token));
        GitHubApi? early = null;
        if (!Demo.IsOn && cached is not null)
        {
            early = new GitHubApi(token, host);
            GitAccount = account;
            Forge = null;
            Account = cached;
            if (known is not null) User = known.User;
            Api = early;
            Phase = Phase.LoggedIn;
            if (account is not null) BindClaude(account);
            StartPolling();
        }
        var api = early ?? new GitHubApi(token, host);
        try
        {
            var (user, scopes) = await api.CurrentUser();
            if (early is null) EnterGitHub(account?.With(user), api, user, scopes, token);
            else if (ReferenceEquals(Api, early)) ApplyVerified(account, user, scopes, token);
        }
        catch (ApiException e) when (e.Status == 401)
        {
            if (early is null || ReferenceEquals(Api, early)) Revoked();
        }
        catch
        {
            if (early is not null) return;
            GitAccount = account;
            Forge = null;
            Account = known?.CacheKey;
            if (known is not null) User = known.User;
            if (account is not null) BindClaude(account);
            Api = api;
            Phase = Phase.LoggedIn;
            StartPolling();
        }
    }

    private void ApplyVerified(GitAccount? account, RestUser user, List<string> scopes, string token)
    {
        User = Demo.IsOn ? Demo.User : user;
        Scopes = scopes;
        var updated = account?.With(user);
        if (updated is not null)
        {
            GitAccount = updated;
            Accounts.Update(updated);
        }
        var key = updated?.CacheKey ?? user.Login;
        if (!string.Equals(Account, key, StringComparison.OrdinalIgnoreCase))
        {
            var stale = Account;
            Task.Run(() => ListSnapshotStore.Shared.Clear(stale)).Forget();
            Account = key;
            ResetStacks();
            Refresh();
        }
        if (updated is null || updated.Provider == GitProvider.GitHub) Remember(token, user.Login);
    }

    private void EnterGitHub(GitAccount? account, GitHubApi api, RestUser user, List<string> scopes, string token)
    {
        var key = account?.CacheKey ?? user.Login;
        if (Account is { } previous && !string.Equals(previous, key, StringComparison.OrdinalIgnoreCase)) SearchListViewModel.ClearCache();
        if (account is not null)
        {
            Accounts.Update(account);
            BindClaude(account);
        }
        GitAccount = account;
        if (Forge is not null) DetailRoot = null;
        Forge = null;
        forgeReview = null;
        Account = key;
        Api = api;
        User = Demo.IsOn ? Demo.User : user;
        Scopes = scopes;
        ResetStacks();
        Phase = Phase.LoggedIn;
        StartPolling();
        if (account is null || account.Provider == GitProvider.GitHub) Remember(token, user.Login);
    }

    private void EnterForge(GitAccount account, IForgeClient client)
    {
        if (GitAccount?.Id != account.Id) ForgeListViewModel.ClearCache();
        ResetStacks();
        BindClaude(account);
        GitAccount = account;
        Forge = client;
        forgeReview = client.ReviewBackend();
        Api = null;
        Account = account.CacheKey;
        User = account.User;
        Scopes = new();
        navMemoryPaused = true;
        DetailRoot = null;
        navMemoryPaused = false;
        ForgeSelection = null;
        ForgeCaps = ForgeCapabilities.Initial;
        forgeSectionWanted = null;
        if (!ForgeSupports(Section))
        {
            forgeSectionWanted = Section;
            Section = Section.Prs(PRFilter.ReviewRequested);
        }
        Phase = Phase.LoggedIn;
        StartPolling();
        LoadCapabilities(client).Forget();
    }

    private async Task LoadCapabilities(IForgeClient client)
    {
        ForgeCapabilities caps;
        try
        {
            caps = await client.Capabilities();
        }
        catch
        {
            return;
        }
        if (!ReferenceEquals(Forge, client)) return;
        if (!caps.Same(ForgeCaps)) ForgeCaps = caps;
        var wanted = forgeSectionWanted;
        forgeSectionWanted = null;
        if (wanted is not null && Section == Section.Prs(PRFilter.ReviewRequested) && ForgeSupports(wanted)) Section = wanted;
        if (!ForgeSupports(Section)) Section = Section.Prs(caps.PullFilters.FirstOrDefault(ForgeFilter.Mine).Filter());
        await RefreshBadges();
    }

    public bool ForgeSupports(Section section) => section.Kind switch
    {
        SectionKind.Prs => ForgeCaps.PullFilters.Contains(section.Pr.Forge()),
        SectionKind.MyPrsByRepo => ForgeCaps.PullFilters.Contains(ForgeFilter.Mine),
        SectionKind.Issues => ForgeCaps.IssueFilters.Contains(section.Issue.Forge()),
        SectionKind.Notifications => ForgeCaps.HasInbox,
        SectionKind.Repos => ForgeCaps.Repositories,
        SectionKind.Claude => true,
        SectionKind.Overview => true,
        SectionKind.Jira => true,
        _ => false
    };

    private async Task VerifyForge(IForgeClient client)
    {
        try
        {
            var u = await client.CurrentUser();
            if (!ReferenceEquals(Forge, client) || GitAccount is not { } account) return;
            var updated = account.With(u.User, u.Id ?? account.UserId);
            GitAccount = updated;
            User = updated.User;
            Accounts.Update(updated);
        }
        catch (ApiException e) when (e.Status == 401)
        {
            if (ReferenceEquals(Forge, client)) Revoked();
        }
        catch
        {
        }
    }

    private IForgeClient? MakeForge(GitAccount account, GitCredential credential) =>
        ForgeClients.Create(account, credential, fresh =>
        {
            try
            {
                Accounts.Store(fresh, account);
            }
            catch (Exception e)
            {
                ErrorLog.Write(e, "storing refreshed credential failed");
            }
        });

    public async Task AddAccount(GitProvider provider, string rawHost, GitCredential credential, string? email = null)
    {
        var host = provider.EffectiveHost(rawHost);
        if (host.Length == 0) throw new ApiException(L.T("Login_EnterServer", "Enter the server address"));
        var draft = new GitAccount
        {
            Id = GitAccounts.NewId(),
            Provider = provider,
            Host = host,
            Email = string.IsNullOrWhiteSpace(email) ? null : email.Trim(),
            CredentialKey = "account-" + GitAccounts.NewId()
        };
        if (provider.IsGitHub())
        {
            var api = new GitHubApi(credential.Token, host);
            var (user, scopes) = await api.CurrentUser();
            var saved = Accounts.Upsert(draft.With(user), credential);
            LeaveCurrent(saved);
            EnterGitHub(saved, api, user, scopes, credential.Token);
            return;
        }
        if (MakeForge(draft, credential) is not { } probe) return;
        var u = await probe.CurrentUser();
        var stored = Accounts.Upsert(draft.With(u.User, u.Id), credential);
        LeaveCurrent(stored);
        if (MakeForge(stored, credential) is { } client) EnterForge(stored, client);
    }

    public async Task SwitchAccount(string id)
    {
        if (id == GitAccount?.Id && Phase == Phase.LoggedIn) return;
        if (Accounts.Find(id) is not { } target) return;
        if (Accounts.Credential(target) is not { } credential)
            throw new ApiException(L.F("Accounts_Expired", "Sign-in for {0} has expired. Sign in again to use this account.", target.Subtitle), 401);
        LeaveCurrent(target);
        await Resume(target, credential);
    }

    private void LeaveCurrent(GitAccount next)
    {
        if (Phase == Phase.LoggedIn && GitAccount?.Id != next.Id) ResetSession(forgetCache: false, Phase.Checking);
        Accounts.SetActive(next.Id);
    }

    private void BindClaude(GitAccount account)
    {
        var profiles = ClaudeProfiles.Shared;
        if (profiles.Owned(account.Id).Count == 0 && !profiles.ClaimUnowned(account.Id))
        {
            try
            {
                profiles.Add($"{account.Provider.ShortTitle()} @{account.Login}", false, account.Id);
            }
            catch (Exception e)
            {
                ErrorLog.Write(e, "creating Claude profile failed");
            }
        }
        profiles.Scope = account.Id;
        if (profiles.Preferred(account.Id) is { } target && target.Id != profiles.ActiveId) SwitchClaudeProfile(target.Id);
    }

    private async Task UnbindClaude(GitAccount account)
    {
        var profiles = ClaudeProfiles.Shared;
        var owned = profiles.Owned(account.Id);
        Claude.CloseAllForProfileSwitch();
        await ClaudeAccountStore.Shared.Logout(owned);
        foreach (var p in owned)
        {
            if (p.IsDefault) profiles.Release(p.Id);
            else profiles.Remove(p.Id);
        }
        profiles.Scope = null;
        await Claude.ReloadProjects();
    }

    public async Task SignOut()
    {
        var current = GitAccount;
        if (current is not null) await UnbindClaude(current);
        var next = current is null ? null : Accounts.All.FirstOrDefault(a => a.Id != current.Id);
        ResetSession(forgetCache: true, next is null ? Phase.LoggedOut : Phase.Checking);
        if (current is not null)
        {
            Lock.RemoveLock(current.Id);
            Accounts.Remove(current.Id);
        }
        else
        {
            CredentialStore.Delete();
        }
        if (next is null) return;
        if (Lock.IsProtected(next.Id))
        {
            Accounts.SetActive(next.Id);
            LockedAccount = next;
            ClaudeProfiles.Shared.Scope = "";
            Phase = Phase.Locked;
            return;
        }
        try
        {
            await SwitchAccount(next.Id);
        }
        catch (Exception e)
        {
            ErrorLog.Write(e, "switching account after sign-out failed");
        }
        if (Phase == Phase.Checking) Phase = Phase.LoggedOut;
    }

    private void Revoked()
    {
        if (GitAccount is { } account) Accounts.ForgetCredential(account.Id);
        else CredentialStore.Delete();
        ClaudeProfiles.Shared.Scope = null;
        ResetSession(forgetCache: false);
    }

    private static void Remember(string token, string login)
    {
        if (Demo.IsOn) return;
        var generation = ListSnapshotStore.Shared.AccountGeneration;
        Task.Run(() => ListSnapshotStore.Shared.RememberAccount(token, login, generation)).Forget();
    }

    private void ResetSession(bool forgetCache, Phase next = Phase.LoggedOut)
    {
        pollCts?.Cancel();
        if (forgetCache)
        {
            if (Provider == GitProvider.GitHub) ListSnapshotStore.Shared.ForgetAccount();
            ListSnapshotStore.Shared.Clear(Account);
            var stale = Account;
            Task.Run(() => StackStore.Shared.Clear(stale)).Forget();
        }
        SearchListViewModel.ClearCache();
        ForgeListViewModel.ClearCache();
        BlameCache.Shared.Clear();
        Account = null;
        Api = null;
        Forge = null;
        forgeReview = null;
        GitAccount = null;
        User = null;
        Scopes = new();
        navMemoryPaused = true;
        DetailRoot = null;
        navMemoryPaused = false;
        ForgeSelection = null;
        ResetStacks();
        ReviewRequests = new();
        MyPRs = new();
        ReviewRequestCount = 0;
        MyPRCount = 0;
        UnreadCount = 0;
        SessionReset?.Invoke();
        Phase = next;
    }

    private void ResetStacks()
    {
        FlushDrafts();
        prModels.Clear();
        prOrder.Clear();
        StackStore.Shared.Reset();
        StacksViewModel.Reset();
    }

    public bool QuietRoute { get; private set; }

    public bool TakeQuietRoute()
    {
        var quiet = QuietRoute;
        QuietRoute = false;
        return quiet;
    }

    public void OpenQuietly(Route route)
    {
        QuietRoute = true;
        Open(route);
        QuietRoute = false;
    }

    public void Refresh()
    {
        lastLiveRefresh = DateTimeOffset.Now;
        RefreshRequested?.Invoke();
        RefreshBadges().Forget();
    }

    private readonly List<Route> recentRoutes = new();

    public IReadOnlyList<Route> RecentRoutes => recentRoutes;

    private void Remember(Route route)
    {
        if (route.Kind == RouteKind.PullRequest && route.Item is { } seen) QueueStore.Shared.MarkSeen(seen, DateTimeOffset.Now);
        recentRoutes.Remove(route);
        recentRoutes.Insert(0, route);
        if (recentRoutes.Count > 20) recentRoutes.RemoveAt(recentRoutes.Count - 1);
    }

    partial void OnAccountChanged(string? value) => recentRoutes.Clear();

    public void Select(Route? route)
    {
        if (route is not null) Remember(route);
        DetailRoot = route;
        if (route is not null) RouteRequested?.Invoke(route, false);
    }

    public void Open(Route route, bool push = false)
    {
        Remember(route);
        if (Section.Kind is SectionKind.Claude or SectionKind.Overview or SectionKind.Jira)
        {
            var back = lastListSection is { } last && (Forge is null || ForgeSupports(last)) ? last : Section.Prs(PRFilter.Mine);
            Section = back;
            DetailRoot = route;
            RouteRequested?.Invoke(route, false);
            ActivateRequested?.Invoke();
            return;
        }
        if (push && DetailRoot is not null) RouteRequested?.Invoke(route, true);
        else Select(route);
        ActivateRequested?.Invoke();
    }

    public void RequestOpenLink() => OpenLinkRequested?.Invoke();

    public void RequestSettings() => SettingsRequested?.Invoke();

    private static readonly Regex SchemeRx = new(@"[a-zA-Z][a-zA-Z0-9+.-]*://\S+", RegexOptions.Compiled);

    public void HandleArguments(string? arguments)
    {
        if (string.IsNullOrWhiteSpace(arguments)) return;
        foreach (Match m in SchemeRx.Matches(arguments))
        {
            var url = m.Value.Trim('"', '\'');
            if (url.StartsWith(AppInfo.UrlScheme + "://", StringComparison.OrdinalIgnoreCase) || url.StartsWith(AppInfo.LegacyUrlScheme + "://", StringComparison.OrdinalIgnoreCase))
            {
                Handle(url);
                return;
            }
        }
    }

    private (ItemRef Ref, DateTimeOffset At)? wantedMerge;

    public event Action? MergeRequested;

    public void RequestMerge(ItemRef r)
    {
        wantedMerge = (r, DateTimeOffset.Now);
        MergeRequested?.Invoke();
    }

    public bool TakeMerge(ItemRef r)
    {
        if (wantedMerge is not { } wanted || wanted.Ref != r) return false;
        wantedMerge = null;
        return DateTimeOffset.Now - wanted.At < TimeSpan.FromMinutes(1);
    }

    private string? pendingUrl;
    private string? pendingActivity;

    public void QueueActivity(string action) => pendingActivity = action;

    partial void OnPhaseChanged(Phase value)
    {
        OnPropertyChanged(nameof(CanLock));
        if (value != Phase.LoggedIn) return;
        RestoreRoute();
        if (pendingUrl is null && pendingActivity is null) return;
        if (context is { } ctx) ctx.Post(_ => ReplayPending(), null);
        else ReplayPending();
    }

    private void ReplayPending()
    {
        if (Phase != Phase.LoggedIn) return;
        var url = pendingUrl;
        var activity = pendingActivity;
        pendingUrl = null;
        pendingActivity = null;
        if (url is not null) Handle(url);
        if (activity is not null) ActivityNotifier.Handle(activity);
    }

    public void Handle(string url)
    {
        if (Phase != Phase.LoggedIn)
        {
            pendingUrl = url;
            return;
        }
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri)) return;
        if (!uri.Scheme.StartsWith(AppInfo.UrlScheme, StringComparison.OrdinalIgnoreCase) && !uri.Scheme.StartsWith(AppInfo.LegacyUrlScheme, StringComparison.OrdinalIgnoreCase) && !uri.Scheme.StartsWith("ghlite", StringComparison.OrdinalIgnoreCase)) return;
        if (uri.Host == "section")
        {
            var parts = uri.AbsolutePath.Split('/', StringSplitOptions.RemoveEmptyEntries);
            var first = parts.ElementAtOrDefault(0);
            var second = parts.ElementAtOrDefault(1);
            switch (first)
            {
                case "notifications": Section = Section.Notifications; break;
                case "repos": Section = Section.Repos; break;
                case "projects": Section = Section.Projects; break;
                case "claude": Section = Section.Claude; break;
                case "jira": Section = Section.Jira; break;
                case "prs" when second == "byProject": Section = Section.MyPrsByRepo; break;
                case "prs" when second == "all" && Forge is null: Section = Section.AllPrs; break;
                case "prs": Section = Section.Prs(Enum.TryParse<PRFilter>(second, true, out var f) ? f : PRFilter.ReviewRequested); break;
                case "issues": Section = Section.Issues(Enum.TryParse<IssueFilter>(second, true, out var i) ? i : IssueFilter.Assigned); break;
            }
            ActivateRequested?.Invoke();
            return;
        }
        if (uri.Host == "claude")
        {
            Section = Section.Claude;
            var query = System.Web.HttpUtility.ParseQueryString(uri.Query);
            if (uri.AbsolutePath == "/new" && query["folder"] is { } folder && Directory.Exists(folder))
            {
                var mode = query["mode"] is { } m ? ClaudeEnums.ParseMode(m) : (ClaudeMode?)null;
                Claude.NewSession(folder, query["prompt"], query["name"], mode);
            }
            if (uri.AbsolutePath == "/resume" && query["id"] is { } id)
            {
                var kind = query["kind"] switch
                {
                    "chat" => ClaudeTabKind.Chat,
                    "terminal" => ClaudeTabKind.Terminal,
                    _ => (ClaudeTabKind?)null
                };
                ResumeById(id, kind).Forget();
            }
            ActivateRequested?.Invoke();
            return;
        }
        var q = System.Web.HttpUtility.ParseQueryString(uri.Query);
        var target = q["url"] ?? "https://" + url[(url.IndexOf("://", StringComparison.Ordinal) + 3)..];
        if (Api is not null && GitHubUrl.Parse(target) is { } route)
        {
            Open(route);
            if (route.Kind == RouteKind.PullRequest && GitHubUrl.IsFilesLink(target) && PrModel(route.Item!) is { } model) model.Tab = PRTab.Files;
        }
        else if (Api is null && GitHubUrl.Parse(target) is not null)
        {
            ActivateRequested?.Invoke();
            Views.ShellView.Toast(L.T("Link_GitHubOnForge", "This link opens a GitHub item. Switch to a GitHub account to view it."), true);
        }
    }

    private async Task ResumeById(string id, ClaudeTabKind? kind)
    {
        if (!Claude.AllSessions.Any(s => s.Id == id)) await Claude.ReloadProjects();
        if (Claude.AllSessions.FirstOrDefault(s => s.Id == id) is { } s) Claude.Resume(s, kind: kind);
    }

    public bool ForgeReviews => Api is null && forgeReview is not null;

    public PRDetailViewModel? PrModel(ItemRef r)
    {
        IPRBackend? backend = Api is { } api ? new GitHubPRBackend(api, GitAccount?.Provider ?? GitProvider.GitHub) : forgeReview;
        if (backend is null) return null;
        if (prModels.TryGetValue(r, out var m))
        {
            prOrder.Remove(r);
            prOrder.Add(r);
            return m;
        }
        m = new PRDetailViewModel(r, backend, Account);
        m.RestoreDrafts();
        prModels[r] = m;
        prOrder.Add(r);
        if (prOrder.Count > 15)
        {
            var old = prOrder[0];
            prOrder.RemoveAt(0);
            if (prModels.Remove(old, out var evicted)) evicted.SaveDraftsNow();
        }
        return m;
    }

    public async Task<CommitDetailRest?> CommitDetail(RepoRef repo, string sha)
    {
        if (Api is { } api) return await api.Commit(repo, sha);
        return forgeReview is { } backend ? await backend.Commit(repo, sha) : null;
    }

    public void CheckClipboard(string? text)
    {
        if (!Settings.Shared.GetBool(Keys.ClipboardWatch, true))
        {
            ClipboardRoute = null;
            return;
        }
        if (text is null || text == lastClipboard || Api is null || Provider != GitProvider.GitHub) return;
        lastClipboard = text;
        if (text.Length >= 300 || !text.Contains("github.com") || GitHubUrl.Parse(text, allowShort: false) is not { } route) return;
        if (route.Kind is RouteKind.PullRequest or RouteKind.Issue && route != DetailRoot) ClipboardRoute = route;
    }

    public static TimeSpan RefreshInterval => TimeSpan.FromSeconds(Math.Max(Settings.Shared.GetDouble(Keys.PollInterval, 30), 15));

    public void StartPolling()
    {
        pollCts?.Cancel();
        var cts = new CancellationTokenSource();
        pollCts = cts;
        lastLiveRefresh = DateTimeOffset.Now;
        if (!LivePaused) RefreshBadges().Forget();
        Poll(cts.Token).Forget();
    }

    private async Task Poll(CancellationToken ct)
    {
        var cycle = 0;
        while (!ct.IsCancellationRequested)
        {
            try
            {
                await Task.Delay(RefreshInterval, ct);
            }
            catch (OperationCanceledException)
            {
                return;
            }
            cycle++;
            var due = DateTimeOffset.Now - lastLiveRefresh >= RefreshInterval * 0.8;
            if (due && (IsActive || cycle % 4 == 0)) TickLive();
        }
    }

    public void DidBecomeActive()
    {
        if (Phase != Phase.LoggedIn) return;
        var due = DateTimeOffset.Now - lastLiveRefresh > TimeSpan.FromSeconds(10);
        if (due || viewsStale) TickLive(badges: due);
    }

    private void TickLive(bool badges = true)
    {
        if (LivePaused) return;
        if (badges) lastLiveRefresh = DateTimeOffset.Now;
        var tick = Diagnostics.BeginLiveTick();
        try
        {
            if (IsShown())
            {
                viewsStale = false;
                LiveTick?.Invoke();
            }
            else
            {
                viewsStale = true;
            }
            if (badges) RefreshBadges(live: true).Forget();
        }
        finally
        {
            if (tick is not null) Diagnostics.EndLiveTick(tick);
        }
    }

    public async Task RefreshBadges(bool live = false)
    {
        if (!Demo.IsOn) PullYard.Views.JiraService.Connections.RefreshAllProjects(PullYard.Core.Jira.JiraConnections.ProjectsMaxAge).Forget();
        BadgesRefreshing = true;
        try
        {
            await RefreshBadgesCore(live);
        }
        finally
        {
            BadgesRefreshing = false;
        }
    }

    private async Task RefreshBadgesCore(bool live)
    {
        if (Forge is { } forge)
        {
            await RefreshForgeBadges(forge);
            return;
        }
        if (Api is not { } api) return;
        if (Demo.IsOn)
        {
            ReviewRequestCount = 3;
            MyPRCount = 7;
            UnreadCount = 12;
            return;
        }
        BadgeResponse? badges = null;
        try
        {
            var b = await api.Badges();
            ReviewRequests = b.Rr.Nodes;
            ReviewRequestCount = b.Rr.IssueCount;
            MyPRs = b.Mine.Nodes.Take(10).ToList();
            MyPRCount = b.Mine.IssueCount;
            badges = b;
        }
        catch
        {
        }
        if (ReferenceEquals(Api, api)) BadgesObserved?.Invoke(Account, badges?.Rr.Nodes, badges?.Rr.IssueCount ?? 0, badges?.Mine.Nodes, badges?.Mine.IssueCount ?? 0);
        try
        {
            if (await api.UnreadNotificationCount(live) is { } unread) UnreadCount = unread;
        }
        catch
        {
        }
        LastBadgeRefresh = DateTimeOffset.Now;
    }

    public void SwitchClaudeProfile(string id)
    {
        if (id == ClaudeProfiles.Shared.ActiveId || ClaudeProfiles.Shared.Visible.All(p => p.Id != id)) return;
        ClaudeProfiles.Shared.SetActive(id);
        ClaudeAccountStore.Shared.Status = ClaudeAccountStatus.Checking;
        SwitchProfileRefresh().Forget();
    }

    private async Task SwitchProfileRefresh()
    {
        await ClaudeAccountStore.Shared.Refresh();
        await Claude.ReloadProjects();
    }

    public void RemoveClaudeProfile(string id)
    {
        var profiles = ClaudeProfiles.Shared;
        if (profiles.Visible.FirstOrDefault(p => p.Id == id) is not { IsDefault: false } profile) return;
        if (profiles.ActiveId == id)
        {
            if (profiles.Visible.FirstOrDefault(p => p.Id != id) is { } other) SwitchClaudeProfile(other.Id);
            else
            {
                try
                {
                    SwitchClaudeProfile(profiles.Add("Claude", false).Id);
                }
                catch (Exception e)
                {
                    ErrorLog.Write(e, "creating Claude profile failed");
                }
            }
        }
        RemoveProfile(profile).Forget();
    }

    private async Task RemoveProfile(ClaudeProfile profile)
    {
        Claude.CloseTabs(profile.ConfigDir);
        ClaudeUsageStore.Shared.Forget(profile.ConfigDir);
        await ClaudeAccountStore.Shared.Logout(profile.ConfigDir);
        ClaudeProfiles.Shared.Remove(profile.Id);
        Claude.AccountFilter = Claude.AccountFilter;
        await Claude.ReloadProjects();
    }

    private async Task RefreshForgeBadges(IForgeClient forge)
    {
        var caps = ForgeCaps;
        var supported = caps.PullFilters;
        List<SearchItem>? seenReviews = null;
        List<SearchItem>? seenMine = null;
        if (supported.Contains(ForgeFilter.ReviewRequested))
        {
            try
            {
                var rr = await forge.PullRequests(ForgeFilter.ReviewRequested, ForgeState.Open);
                if (!ReferenceEquals(Forge, forge)) return;
                ReviewRequests = rr.Take(10).ToList();
                ReviewRequestCount = rr.Count;
                seenReviews = rr;
            }
            catch
            {
            }
        }
        if (supported.Contains(ForgeFilter.Mine))
        {
            try
            {
                var mine = await forge.PullRequests(ForgeFilter.Mine, ForgeState.Open);
                if (!ReferenceEquals(Forge, forge)) return;
                MyPRs = mine.Take(10).ToList();
                MyPRCount = mine.Count;
                seenMine = mine;
            }
            catch
            {
            }
        }
        if (ReferenceEquals(Forge, forge)) BadgesObserved?.Invoke(Account, seenReviews, seenReviews?.Count ?? 0, seenMine, seenMine?.Count ?? 0);
        if (caps.HasInbox)
        {
            try
            {
                var inbox = await forge.Notifications();
                if (!ReferenceEquals(Forge, forge)) return;
                UnreadCount = inbox.Count(n => n.Unread);
            }
            catch
            {
            }
        }
        else
        {
            UnreadCount = 0;
        }
        LastBadgeRefresh = DateTimeOffset.Now;
    }

    public async Task<string?> RefreshTokenFromGh()
    {
        if (GitAccount is not { } account || !account.Provider.IsGitHub()) return null;
        try
        {
            await AddAccount(account.Provider, account.Host, GitCredential.Of(await GhCli.Token(account.Host)));
            return null;
        }
        catch (Exception e)
        {
            return e.Message;
        }
    }
}

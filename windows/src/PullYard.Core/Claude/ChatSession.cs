using System.Diagnostics;
using System.Text;
using System.Text.Json.Nodes;
using CommunityToolkit.Mvvm.ComponentModel;
using PullYard.Core.Util;

namespace PullYard.Core.Claude;

public sealed partial class ChatSession : ObservableObject
{
    public string Folder { get; }
    public string? ConfigDir { get; }

    [ObservableProperty] private string? sessionId;
    [ObservableProperty] private bool running;
    [ObservableProperty] private bool busy;
    [ObservableProperty] private string? status;
    [ObservableProperty] private string model = "";
    [ObservableProperty] private string modelValue = "default";
    [ObservableProperty] private string permissionMode = "default";
    [ObservableProperty] private string effort = "";
    [ObservableProperty] private List<ChatModelOption> models = new();
    [ObservableProperty] private List<ChatCommand> commands = new();
    [ObservableProperty] private double totalCost;
    [ObservableProperty] private int? contextPercent;
    [ObservableProperty] private ContextUsage? context;
    [ObservableProperty] private string? lastError;
    [ObservableProperty] private DateTimeOffset? turnStartedAt;
    [ObservableProperty] private bool sleeping;
    [ObservableProperty] private long memoryBytes;
    [ObservableProperty] private int pendingCount;
    [ObservableProperty] private string? createdPR;
    [ObservableProperty] private string? draftRequest;
    public IReadOnlyList<ChatImage>? DraftImages { get; set; }
    [ObservableProperty] private bool budgetPaused;

    public List<ChatItem> Items { get; } = new();
    public List<PermissionRequest> PendingPermissions { get; } = new();
    public DateTimeOffset LastActivity { get; private set; } = DateTimeOffset.Now;

    private readonly SynchronizationContext? uiContext;
    private Process? process;
    private readonly StringBuilder stderrTail = new();
    private readonly Dictionary<string, ToolItem> tools = new();
    private readonly Dictionary<string, TextItem> streamTexts = new();
    private readonly Dictionary<string, string> streamTools = new();
    private readonly Dictionary<string, List<TextItem>> messageTexts = new();
    private readonly HashSet<string> dirty = new();
    private bool resetPending = true;
    private readonly List<(string Id, string Text, IReadOnlyList<ChatImage> Images)> queuedPrompts = new();
    private int requestCounter;
    private readonly Dictionary<string, (string Label, Action Undo)> rollbacks = new();
    private readonly Dictionary<string, (string ToolId, string? Previous)> stopRequests = new();
    private bool intentionalStop;
    private readonly SessionCostTracker cost = new();
    private readonly List<(string Id, string Text, IReadOnlyList<ChatImage> Images)> heldPrompts = new();
    private int injected;
    private int settleTurn;
    private bool settling;
    private IDisposable? settleTimer;
    private int resumeTurn;
    private bool resuming;
    private bool modeChosen;
    private bool sendsText;
    internal Func<string> PresetMode { get; set; } = () => ClaudeEnums.ParseMode(Settings.Shared.GetString(Keys.ClaudeMode)).Raw();
    internal Func<string, string?> ReadMode { get; set; } = SessionDestinations.LastMode;
    internal Action<IReadOnlyList<string>>? Launcher { get; set; }
    internal Func<bool> AutoSendNow { get; set; } = () => Settings.Shared.GetBool(Keys.AgentsAutoSendNow, false);
    internal Func<TimeSpan, Action, IDisposable> Schedule { get; set; } = (delay, fire) => new Timer(_ => fire(), null, delay, Timeout.InfiniteTimeSpan);
    internal Func<double> BudgetSource { get; set; } = () => SessionCost.Budget;

    public event Action<string>? OnSessionId;
    public event Action? OnTurnFinished;
    public event Action? ItemsChanged;
    public event Action? AttentionRequested;

    public AgentUsageLedger? Ledger { get; set; } = AgentUsageLedger.Shared;
    internal Func<JsonObject, bool>? Transport { get; set; }

    public ChatSession(string folder, string? configDir)
    {
        Folder = folder;
        ConfigDir = configDir;
        uiContext = SynchronizationContext.Current;
    }

    public int Pid
    {
        get
        {
            try
            {
                return process is { HasExited: false } p ? p.Id : 0;
            }
            catch
            {
                return 0;
            }
        }
    }

    public bool CanSleep => Running && !Busy && PendingCount == 0;

    private void Ui(Action a)
    {
        if (uiContext is null || SynchronizationContext.Current == uiContext) a();
        else uiContext.Post(_ => a(), null);
    }

    private void Touch(ChatItem item)
    {
        dirty.Add(item.Id);
        ItemsChanged?.Invoke();
    }

    private void Append(ChatItem item)
    {
        Items.Add(item);
        Touch(item);
    }

    public (bool Reset, List<ChatItem> Changed) TakeChanges()
    {
        if (resetPending)
        {
            resetPending = false;
            dirty.Clear();
            return (true, Items.ToList());
        }
        var changed = Items.Where(i => dirty.Contains(i.Id)).ToList();
        dirty.Clear();
        return (false, changed);
    }

    public void MarkAllDirty()
    {
        resetPending = true;
        ItemsChanged?.Invoke();
    }

    private void UpdatePending()
    {
        PendingPermissions.RemoveAll(p => p.Resolved);
        PendingCount = PendingPermissions.Count(p => !p.Resolved);
    }

    public void Sleep()
    {
        if (!CanSleep || process is null) return;
        intentionalStop = true;
        Kill();
    }

    public void Wake()
    {
        if (Running || string.IsNullOrEmpty(SessionId)) return;
        Resume(SessionId, false, null, null).Forget();
    }

    public bool ModeKnown { get; private set; }

    internal bool ModeChosen => modeChosen;

    internal bool Resuming => resuming;

    public void KeepMode(ChatSession from)
    {
        PermissionMode = from.PermissionMode;
        modeChosen = true;
        ModeKnown = true;
    }

    public async Task Resume(string id, bool fork, string? model, string? effort, string? file = null, bool withText = false)
    {
        if (process is not null || Running || resuming) return;
        if (!string.IsNullOrEmpty(model)) ModelValue = model;
        if (!string.IsNullOrEmpty(effort)) Effort = effort;
        if (!fork) SessionId = id;
        sendsText |= withText;
        if (!modeChosen)
        {
            var turn = ++resumeTurn;
            resuming = true;
            var read = ReadMode;
            var dirs = new[] { ConfigDir, ClaudeProfiles.Shared.ConfigDir(), ClaudeProfiles.DefaultConfigDir };
            string? own = null;
            try
            {
                own = await Task.Run(() => (file is not null && File.Exists(file) ? file : SessionRewind.SessionFile(id, dirs)) is { } found ? read(found) : null);
            }
            catch (Exception e)
            {
                ErrorLog.Write(e, "last permission mode could not be read");
            }
            if (turn != resumeTurn) return;
            resuming = false;
            if (!modeChosen)
            {
                if (ModeKnown) own = own is null ? PermissionMode : ResumeMode.Stricter(own, PermissionMode);
                PermissionMode = ResumeMode.For(own, PresetMode(), sendsText);
            }
        }
        sendsText = false;
        Start(id, fork, ModelValue is "default" or "" ? null : ModelValue, Effort.Length == 0 ? null : Effort, PermissionMode);
    }

    internal static List<string> Arguments(string? resume, bool fork, string? model, string? effort, string? mode)
    {
        var args = new List<string>
        {
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages", "--permission-prompts", "host", "--permission-prompt-tool", "stdio"
        };
        if (!string.IsNullOrEmpty(model)) args.AddRange(new[] { "--model", model });
        if (!string.IsNullOrEmpty(effort)) args.AddRange(new[] { "--effort", effort });
        if (!string.IsNullOrEmpty(mode) && (resume is not null || mode != ResumeMode.Ask)) args.AddRange(new[] { "--permission-mode", mode });
        if (resume is not null)
        {
            args.AddRange(new[] { "--resume", resume });
            if (fork) args.Add("--fork-session");
        }
        return args;
    }

    public void Start(string? resume, bool fork, string? model, string? effort, string? mode, string? initialPrompt = null)
    {
        if (process is not null || Running || resuming) return;
        var args = Arguments(resume, fork, model, effort, mode);
        if (!string.IsNullOrEmpty(model)) ModelValue = model;
        if (!string.IsNullOrEmpty(effort)) Effort = effort;
        if (!string.IsNullOrEmpty(mode)) PermissionMode = mode;
        if (resume is not null && !fork) SessionId = resume;
        ModeKnown = true;
        if (Launcher is { } launcher)
        {
            launcher(args);
            Running = true;
            FlushQueue();
            return;
        }
        if (ClaudeLauncher.Command is not { } cmd)
        {
            LastError = "claude CLI not found";
            return;
        }
        cost.ProcessStarted();
        args.AddRange(Stacks.StackNotesMcp.LaunchArgs());
        var psi = new ProcessStartInfo(cmd.File)
        {
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
            WorkingDirectory = Folder,
            StandardOutputEncoding = new UTF8Encoding(false),
            StandardErrorEncoding = new UTF8Encoding(false),
            StandardInputEncoding = new UTF8Encoding(false)
        };
        foreach (var a in cmd.PrefixArgs.Concat(args)) psi.ArgumentList.Add(a);
        foreach (var (k, v) in ClaudeLauncher.ProcessEnvironment(ConfigDir))
        {
            if (v is null) psi.Environment.Remove(k);
            else psi.Environment[k] = v;
        }
        var p = new Process { StartInfo = psi, EnableRaisingEvents = true };
        p.OutputDataReceived += (_, e) =>
        {
            if (e.Data is null) return;
            var line = e.Data;
            Ui(() => Consume(line));
        };
        p.ErrorDataReceived += (_, e) =>
        {
            if (e.Data is null) return;
            var line = e.Data;
            Ui(() =>
            {
                stderrTail.AppendLine(line);
                if (stderrTail.Length > 2000) stderrTail.Remove(0, stderrTail.Length - 2000);
            });
        };
        p.Exited += (_, _) =>
        {
            int code;
            try
            {
                code = p.ExitCode;
            }
            catch
            {
                code = -1;
            }
            Ui(() => Terminated(p, code));
        };
        try
        {
            p.Start();
            p.BeginOutputReadLine();
            p.BeginErrorReadLine();
        }
        catch (Exception e)
        {
            LastError = e.Message;
            return;
        }
        process = p;
        Running = true;
        Sleeping = false;
        intentionalStop = false;
        LastActivity = DateTimeOffset.Now;
        LastError = null;
        Control("initialize", new JsonObject());
        FlushQueue();
        if (!string.IsNullOrEmpty(initialPrompt)) Send(initialPrompt);
    }

    public bool HasQueuedPrompts => queuedPrompts.Count > 0;

    public IReadOnlyList<string> QueuedIds => queuedPrompts.Select(q => q.Id).ToList();

    public bool IsQueued(ChatItem item) => item is UserItem && queuedPrompts.Any(q => "u" + q.Id == item.Id);

    public string? CancelQueued(string id)
    {
        var index = queuedPrompts.FindIndex(q => q.Id == id);
        if (index < 0) return null;
        var prompt = queuedPrompts[index];
        queuedPrompts.RemoveAt(index);
        Items.RemoveAll(i => i.Id == "u" + id);
        OnPropertyChanged(nameof(HasQueuedPrompts));
        MarkAllDirty();
        return prompt.Text;
    }

    private bool FlushQueue()
    {
        if (!Running || Busy || BudgetPaused || queuedPrompts.Count == 0) return false;
        var next = queuedPrompts[0];
        queuedPrompts.RemoveAt(0);
        OnPropertyChanged(nameof(HasQueuedPrompts));
        MoveToEnd(next.Id);
        if (Deliver(next.Text, next.Images)) return true;
        queuedPrompts.Insert(0, next);
        OnPropertyChanged(nameof(HasQueuedPrompts));
        return false;
    }

    private void MoveToEnd(string id)
    {
        var index = Items.FindIndex(i => i.Id == "u" + id);
        if (index >= 0 && index != Items.Count - 1)
        {
            var item = Items[index];
            Items.RemoveAt(index);
            Items.Add(item);
            MarkAllDirty();
        }
        else if (index >= 0)
        {
            Touch(Items[index]);
        }
    }

    public bool CanSendNow(string id) => queuedPrompts.Any(q => q.Id == id && !SendNow.IsCommand(q.Text));

    public void SendQueuedNow(string id)
    {
        var index = queuedPrompts.FindIndex(q => q.Id == id);
        if (index < 0) return;
        var prompt = queuedPrompts[index];
        if (Running && Busy && !settling)
        {
            if (!SendNow.IsCommand(prompt.Text)) Inject(index);
            return;
        }
        queuedPrompts.RemoveAt(index);
        queuedPrompts.Insert(0, prompt);
        OnPropertyChanged(nameof(HasQueuedPrompts));
        if (!Running) return;
        if (settling)
        {
            StopSettling();
            Busy = false;
        }
        if (BudgetPaused) ContinuePastBudget();
        else FlushQueue();
    }

    private void Inject(int index)
    {
        var prompt = queuedPrompts[index];
        queuedPrompts.RemoveAt(index);
        if (Write(UserMessage(SendNow.Wrap(prompt.Text), prompt.Images)))
        {
            injected++;
            LastActivity = DateTimeOffset.Now;
            MoveToEnd(prompt.Id);
        }
        else
        {
            queuedPrompts.Insert(index, prompt);
            Notice("Message wasn’t delivered — the Claude process isn’t responding. Reconnect and send it again.", true);
        }
        OnPropertyChanged(nameof(HasQueuedPrompts));
    }

    private void StopSettling()
    {
        injected = 0;
        settling = false;
        settleTurn++;
        settleTimer?.Dispose();
        settleTimer = null;
    }

    private void Settle(TimeSpan delay)
    {
        StopSettling();
        settling = true;
        var turn = settleTurn;
        settleTimer = Schedule(delay, () => Ui(() =>
        {
            if (settling && turn == settleTurn) FinishTurn();
        }));
    }

    private void TurnContinues(JsonObject o)
    {
        if (!settling || o.Str("parent_tool_use_id") is not null) return;
        StopSettling();
        TurnStartedAt = DateTimeOffset.Now;
    }

    private void FinishTurn()
    {
        StopSettling();
        Busy = false;
        if (!FlushQueue()) OnTurnFinished?.Invoke();
    }

    private static readonly string[] AuthMarkers = { "/login", "not logged in", "please log in", "invalid api key", "authentication_error", "oauth token", "token has expired", "token expired", "invalid x-api-key" };
    private static readonly string[] UnauthorizedMarkers = { "unauthorized", "authentication", "api error" };

    public static bool IsAuthError(string? text)
    {
        if (string.IsNullOrEmpty(text)) return false;
        var s = text.ToLowerInvariant();
        if (AuthMarkers.Any(s.Contains)) return true;
        return s.Contains("401") && UnauthorizedMarkers.Any(s.Contains);
    }

    public bool AuthExpired => IsAuthError(LastError);

    public void Stop()
    {
        intentionalStop = true;
        resumeTurn++;
        resuming = false;
        Kill();
    }

    private void Kill()
    {
        StopSettling();
        try
        {
            process?.Kill(true);
        }
        catch
        {
        }
    }

    private void Terminated(Process p, int code)
    {
        if (!ReferenceEquals(p, process)) return;
        var wasIntentional = intentionalStop;
        intentionalStop = false;
        StopSettling();
        Running = false;
        Busy = false;
        process = null;
        MemoryBytes = 0;
        rollbacks.Clear();
        p.Dispose();
        foreach (var t in tools.Values.Where(t => t.Status == ToolStatus.Running))
        {
            t.Status = wasIntentional ? ToolStatus.Done : ToolStatus.Error;
            if (t.ParentToolUseId is null) Touch(t);
        }
        if (wasIntentional)
        {
            Sleeping = SessionId is not null;
            PendingPermissions.Clear();
            UpdatePending();
            return;
        }
        foreach (var r in PendingPermissions) r.Resolved = true;
        PendingPermissions.Clear();
        UpdatePending();
        if (code != 0 && code != 15 && code != -1)
        {
            var tail = stderrTail.ToString().Trim();
            LastError = $"Claude exited with code {code}" + (tail.Length == 0 ? "" : "\n" + (tail.Length > 600 ? tail[^600..] : tail));
        }
    }

    private bool Write(JsonObject obj)
    {
        if (Transport is { } transport) return transport(obj);
        if (process is null) return false;
        try
        {
            process.StandardInput.Write(obj.ToJsonString() + "\n");
            process.StandardInput.Flush();
            return true;
        }
        catch
        {
            return false;
        }
    }

    private string Control(string subtype, JsonObject request, (string Label, Action Undo)? rollback = null)
    {
        requestCounter++;
        request["subtype"] = subtype;
        var id = $"gl-{requestCounter}-{subtype}";
        var sent = Write(new JsonObject
        {
            ["type"] = "control_request",
            ["request_id"] = id,
            ["request"] = request
        });
        if (sent && rollback is { } r) rollbacks[id] = r;
        return id;
    }

    public void Send(string text, IReadOnlyList<ChatImage>? images = null)
    {
        images ??= Array.Empty<ChatImage>();
        var trimmed = LineBreaks.Normalize(text).Trim();
        if (trimmed.Length == 0 && images.Count == 0) return;
        LastActivity = DateTimeOffset.Now;
        var id = Guid.NewGuid().ToString();
        Append(new UserItem(id, trimmed, images));
        if (BudgetPaused)
        {
            heldPrompts.Add((id, trimmed, images));
            return;
        }
        if (!Running || Busy)
        {
            queuedPrompts.Add((id, trimmed, images));
            OnPropertyChanged(nameof(HasQueuedPrompts));
            if (Running && AutoSendNow() && !SendNow.IsCommand(trimmed)) SendQueuedNow(id);
            return;
        }
        Deliver(trimmed, images);
    }

    public void Notice(string text, bool error) => Append(new NoticeItem(Guid.NewGuid().ToString(), text, error));

    public bool HasUserMessages => Items.Any(i => i is UserItem);

    public void ContinuePastBudget()
    {
        cost.Continue(BudgetSource());
        BudgetPaused = cost.Paused;
        var held = heldPrompts.ToList();
        heldPrompts.Clear();
        queuedPrompts.AddRange(held);
        if (held.Count > 0) OnPropertyChanged(nameof(HasQueuedPrompts));
        FlushQueue();
    }

    private static JsonObject UserMessage(string trimmed, IReadOnlyList<ChatImage> images)
    {
        var content = new JsonArray();
        foreach (var img in images)
            content.Add(new JsonObject
            {
                ["type"] = "image",
                ["source"] = new JsonObject { ["type"] = "base64", ["media_type"] = img.MediaType, ["data"] = Convert.ToBase64String(img.Data) }
            });
        if (trimmed.Length > 0) content.Add(new JsonObject { ["type"] = "text", ["text"] = trimmed });
        return new JsonObject { ["type"] = "user", ["message"] = new JsonObject { ["role"] = "user", ["content"] = content } };
    }

    private bool Deliver(string trimmed, IReadOnlyList<ChatImage> images)
    {
        StopSettling();
        if (!Write(UserMessage(trimmed, images)))
        {
            Append(new NoticeItem(Guid.NewGuid().ToString(), "Message wasn't delivered — the Claude process isn't responding. Reconnect and send it again.", true));
            Busy = false;
            return false;
        }
        Busy = true;
        Status = null;
        TurnStartedAt = DateTimeOffset.Now;
        return true;
    }

    public void Interrupt()
    {
        Control("interrupt", new JsonObject());
        if (settling) FinishTurn();
        else injected = 0;
    }

    public void StopTask(ToolItem tool)
    {
        if (!tool.Stoppable) return;
        if (tool.TaskId is { } taskId)
        {
            var previous = tool.TaskStatus;
            var id = Control("stop_task", new JsonObject { ["task_id"] = taskId });
            stopRequests[id] = (tool.ToolId, previous);
            tool.TaskStatus = "stopping";
            TouchTask(tool);
        }
        else if (tool.Status == ToolStatus.Running)
        {
            Interrupt();
        }
    }

    public void SetModel(string value)
    {
        var previous = ModelValue;
        ModelValue = value;
        if (!Running) return;
        Control("set_model", new JsonObject { ["model"] = value }, ("model", () => ModelValue = previous));
    }

    public void SetPermissionMode(string mode)
    {
        var previous = PermissionMode;
        var chosen = modeChosen;
        PermissionMode = mode;
        modeChosen = true;
        if (!Running) return;
        Control("set_permission_mode", new JsonObject { ["mode"] = mode }, ("permission mode", () =>
        {
            PermissionMode = previous;
            modeChosen = chosen;
        }));
    }

    public void SetEffort(string level)
    {
        var previous = Effort;
        Effort = level;
        if (!Running) return;
        Control("apply_flag_settings", new JsonObject { ["settings"] = new JsonObject { ["effortLevel"] = level.Length == 0 ? null : level } }, ("effort", () => Effort = previous));
    }

    public PermissionRequest? FindPermission(string id) => PendingPermissions.FirstOrDefault(p => p.Id == id) ?? tools.Values.Select(t => t.Permission).FirstOrDefault(p => p?.Id == id);

    public void Respond(PermissionRequest req, bool allow, PermissionSuggestion? always = null, string? message = null, JsonObject? updatedInput = null)
    {
        if (req.Resolved) return;
        req.Resolved = true;
        LastActivity = DateTimeOffset.Now;
        JsonObject response;
        if (allow)
        {
            response = new JsonObject { ["behavior"] = "allow", ["updatedInput"] = (updatedInput ?? req.Input).DeepClone() };
            if (always is not null) response["updatedPermissions"] = new JsonArray(always.Raw.DeepClone());
        }
        else
        {
            response = new JsonObject { ["behavior"] = "deny", ["message"] = string.IsNullOrEmpty(message) ? "The user declined this action" : message };
        }
        Write(new JsonObject
        {
            ["type"] = "control_response",
            ["response"] = new JsonObject { ["subtype"] = "success", ["request_id"] = req.Id, ["response"] = response }
        });
        UpdatePending();
        if (req.ToolUseId is { } id && tools.TryGetValue(id, out var tool))
        {
            if (!allow) tool.Status = ToolStatus.Denied;
            Touch(tool);
        }
        else
        {
            var owner = tools.Values.FirstOrDefault(t => ReferenceEquals(t.Permission, req));
            if (owner is not null) Touch(owner);
        }
    }

    internal void Consume(string line)
    {
        if (string.IsNullOrWhiteSpace(line)) return;
        JsonObject? obj;
        try
        {
            obj = JsonNode.Parse(line) as JsonObject;
        }
        catch
        {
            return;
        }
        if (obj is null) return;
        try
        {
            Handle(obj);
        }
        catch (Exception e)
        {
            ErrorLog.Write(e, $"chat message handling failed for line: {(line.Length > 2000 ? line[..2000] : line)}");
            Busy = false;
            LastError = e.Message;
        }
    }

    private void Handle(JsonObject o)
    {
        LastActivity = DateTimeOffset.Now;
        switch (o.Str("type"))
        {
            case "system": HandleSystem(o); break;
            case "stream_event":
                TurnContinues(o);
                HandleStream(o);
                break;
            case "assistant":
                TurnContinues(o);
                HandleAssistant(o);
                break;
            case "user": HandleUser(o); break;
            case "result": HandleResult(o); break;
            case "control_request": HandleControlRequest(o); break;
            case "rate_limit_event": HandleRateLimit(o); break;
            case "control_response": HandleControlResponse(o); break;
        }
    }

    private void HandleSystem(JsonObject o)
    {
        switch (o.Str("subtype"))
        {
            case "init":
                if (settling && o.Str("parent_tool_use_id") is null) Settle(SendNow.NewTurnDelay);
                if (o.Str("session_id") is { } sid && sid != SessionId)
                {
                    SessionId = sid;
                    OnSessionId?.Invoke(sid);
                }
                if (o.Str("model") is { } m) Model = m;
                if (o.Str("permissionMode") is { } pm) PermissionMode = pm;
                FlushQueue();
                break;
            case "status":
                var s = o.Str("status");
                Status = s == "compacting" ? "Compacting context…" : s == "requesting" ? null : s;
                break;
            case "compact_boundary":
                Append(new NoticeItem(Guid.NewGuid().ToString(), "Context compacted", false));
                break;
            case "permission_denied":
                if (o.Str("tool_use_id") is { } id && tools.TryGetValue(id, out var tool))
                {
                    tool.Status = ToolStatus.Denied;
                    tool.ResultText = o.Str("message");
                    Touch(tool);
                }
                break;
            case "task_started":
                if (TaskTool(o) is { } started)
                {
                    started.TaskId = o.Str("task_id") ?? started.TaskId;
                    if (o.Bool("is_backgrounded") == true) started.Backgrounded = true;
                    TouchTask(started);
                }
                break;
            case "task_progress":
                if (TaskTool(o) is { } progress && o.Obj("usage").Int("total_tokens") is { } tokens)
                {
                    progress.TaskTokens = tokens;
                    TouchTask(progress);
                }
                break;
            case "task_updated":
                if (TaskTool(o) is { } updated && o.Obj("patch") is { } patch)
                {
                    if (patch.Bool("is_backgrounded") == true) updated.Backgrounded = true;
                    if (patch.Str("status") is { } st)
                    {
                        updated.TaskStatus = st;
                        if (st is not "running" and not "pending") updated.FinishedAt ??= DateTime.Now;
                    }
                    TouchTask(updated);
                }
                break;
            case "task_notification":
                if (TaskTool(o) is { } done)
                {
                    done.TaskStatus = o.Str("status") ?? "completed";
                    if (o.Str("summary") is { Length: > 0 } summary) done.TaskSummary = summary;
                    if (done.Backgrounded || done.FinishedAt is null) done.FinishedAt = DateTime.Now;
                    TouchTask(done);
                }
                break;
        }
    }

    private ToolItem? TaskTool(JsonObject o)
    {
        if (o.Str("tool_use_id") is { } id && tools.TryGetValue(id, out var tool)) return tool;
        return o.Str("task_id") is { } taskId ? tools.Values.FirstOrDefault(t => t.TaskId == taskId) : null;
    }

    private void TouchTask(ToolItem tool)
    {
        if (tool.ParentToolUseId is null) Touch(tool);
    }

    private static string StreamKey(JsonObject o, int index) => $"{o.Str("api_message_id") ?? "m"}:{index}";

    private void HandleStream(JsonObject o)
    {
        if (o.Obj("event") is not { } ev || ev.Str("type") is not { } type) return;
        var parent = o.Str("parent_tool_use_id");
        switch (type)
        {
            case "content_block_start":
            {
                if (ev.Int("index") is not { } index || ev.Obj("content_block") is not { } block) return;
                var key = StreamKey(o, index);
                switch (block.Str("type"))
                {
                    case "text":
                    {
                        if (parent is not null) return;
                        var t = new TextItem(key, false);
                        streamTexts[key] = t;
                        var mid = o.Str("api_message_id") ?? "m";
                        if (!messageTexts.TryGetValue(mid, out var list)) messageTexts[mid] = list = new();
                        list.Add(t);
                        Append(t);
                        break;
                    }
                    case "thinking":
                    {
                        if (parent is not null) return;
                        var t = new TextItem(key, true);
                        streamTexts[key] = t;
                        Append(t);
                        break;
                    }
                    case "tool_use":
                    {
                        if (block.Str("id") is not { } id || block.Str("name") is not { } name || tools.ContainsKey(id)) return;
                        var call = new ToolItem(id, name) { ParentToolUseId = parent, StartedAt = DateTime.Now };
                        tools[id] = call;
                        streamTools[key] = id;
                        if (parent is null) Append(call);
                        break;
                    }
                }
                break;
            }
            case "content_block_delta":
            {
                if (ev.Int("index") is not { } index || ev.Obj("delta") is not { } delta) return;
                var key = StreamKey(o, index);
                switch (delta.Str("type"))
                {
                    case "text_delta":
                        if (streamTexts.TryGetValue(key, out var t))
                        {
                            t.Text += delta.Str("text") ?? "";
                            Touch(t);
                        }
                        break;
                    case "thinking_delta":
                        if (streamTexts.TryGetValue(key, out var k))
                        {
                            k.Text += delta.Str("thinking") ?? "";
                            Touch(k);
                        }
                        break;
                    case "input_json_delta":
                        if (streamTools.TryGetValue(key, out var toolId) && tools.TryGetValue(toolId, out var tool))
                        {
                            tool.PartialInput += delta.Str("partial_json") ?? "";
                            if (tool.ParentToolUseId is null) Touch(tool);
                        }
                        break;
                }
                break;
            }
        }
    }

    private void HandleAssistant(JsonObject o)
    {
        if (o.Obj("message") is not { } msg || msg.Arr("content") is not { } content) return;
        var parent = o.Str("parent_tool_use_id");
        var mid = msg.Str("id") ?? "m";
        if (msg.Str("model") is { } m && parent is null) Model = m;
        foreach (var block in content.Objects())
        {
            switch (block.Str("type"))
            {
                case "text":
                {
                    if (parent is not null) continue;
                    var full = block.Str("text") ?? "";
                    var existing = messageTexts.TryGetValue(mid, out var list) ? list.FirstOrDefault(t => !t.Finalized) : null;
                    if (existing is not null)
                    {
                        existing.Text = full;
                        existing.Finalized = true;
                        Touch(existing);
                    }
                    else if (full.Length > 0)
                    {
                        var t = new TextItem(mid + ":" + Guid.NewGuid(), false, full) { Finalized = true };
                        if (!messageTexts.TryGetValue(mid, out var l2)) messageTexts[mid] = l2 = new();
                        l2.Add(t);
                        Append(t);
                    }
                    break;
                }
                case "tool_use":
                {
                    if (block.Str("id") is not { } id || block.Str("name") is not { } name) continue;
                    if (!tools.TryGetValue(id, out var call))
                    {
                        call = new ToolItem(id, name) { ParentToolUseId = parent, StartedAt = DateTime.Now };
                        tools[id] = call;
                        if (parent is null) Append(call);
                    }
                    call.Input = block.Obj("input")?.DeepClone() as JsonObject ?? new JsonObject();
                    call.PartialInput = "";
                    if (call.ParentToolUseId is null) Touch(call);
                    break;
                }
            }
        }
    }

    private void HandleUser(JsonObject o)
    {
        if (o.Obj("message") is not { } msg || msg.Arr("content") is not { } content) return;
        foreach (var block in content.Objects().Where(b => b.Str("type") == "tool_result"))
        {
            if (block.Str("tool_use_id") is not { } id || !tools.TryGetValue(id, out var tool)) continue;
            if (tool.Status != ToolStatus.Denied) tool.Status = block.Bool("is_error") == true ? ToolStatus.Error : ToolStatus.Done;
            tool.ResultText = ResultText(block["content"]);
            tool.Structured = o.Obj("tool_use_result")?.DeepClone() as JsonObject;
            if (tool.Structured.Str("backgroundTaskId") is { } bg)
            {
                tool.TaskId = bg;
                tool.Backgrounded = true;
            }
            if (!tool.Backgrounded) tool.FinishedAt = DateTime.Now;
            if (tool.ParentToolUseId is null && AgentShip.CreatedPullRequest(tool) is { } url) CreatedPR = url;
            if (tool.ParentToolUseId is null) Touch(tool);
        }
    }

    public static string? ResultText(JsonNode? content)
    {
        if (content is JsonValue v && v.TryGetValue<string>(out var s)) return s;
        if (content is JsonArray arr) return string.Join("\n", arr.Objects().Where(b => b.Str("type") == "text").Select(b => b.Str("text")));
        return null;
    }

    private void HandleResult(JsonObject o)
    {
        var waits = injected > 0;
        if (!waits) Busy = false;
        Status = null;
        var before = TotalCost;
        if (o.Dbl("total_cost_usd") is { } c)
        {
            cost.Report(c, BudgetSource());
            TotalCost = cost.Total;
            BudgetPaused = cost.Paused;
        }
        Ledger?.Record(TotalCost - before);
        foreach (var t in tools.Values.Where(t => t.Status == ToolStatus.Running && t.ParentToolUseId is null))
        {
            t.Status = ToolStatus.Done;
            Touch(t);
        }
        if (o.Bool("is_error") == true)
        {
            var sub = o.Str("subtype") ?? "";
            var text = sub == "error_during_execution" ? "Stopped" : o.Str("result") ?? sub;
            if (sub != "error_during_execution" && IsAuthError(text))
            {
                LastError = text;
                waits = false;
            }
            else Append(new NoticeItem(Guid.NewGuid().ToString(), text, sub != "error_during_execution"));
        }
        Control("get_context_usage", new JsonObject());
        TrimItems();
        if (waits && !BudgetPaused) Settle(SendNow.SettleDelay);
        else FinishTurn();
    }

    public void TrimItems(int limit = 2000)
    {
        if (Items.Count <= limit) return;
        var drop = Items.Count - limit * 4 / 5;
        foreach (var c in Items.Take(drop).OfType<ToolItem>()) tools.Remove(c.ToolId);
        Items.RemoveRange(0, drop);
        Items.RemoveAll(i => i.Id == "nolder");
        Items.Insert(0, new NoticeItem("older", "Showing the latest messages", false));
        MarkAllDirty();
    }

    public IReadOnlyList<string> SentPrompts
    {
        get
        {
            var seen = new List<string>();
            foreach (var item in Items.OfType<UserItem>())
                if (item.Text.Length > 0 && (seen.Count == 0 || seen[^1] != item.Text)) seen.Add(item.Text);
            return seen;
        }
    }

    public string MarkdownTranscript(string title)
    {
        var lines = new List<string> { "# " + title, "" };
        foreach (var item in Items)
        {
            switch (item)
            {
                case UserItem u:
                    lines.Add("## You");
                    lines.Add("");
                    if (u.Text.Length > 0) lines.Add(u.Text);
                    if (u.Images.Count > 0) lines.Add($"_{u.Images.Count} image{(u.Images.Count == 1 ? "" : "s")} attached_");
                    lines.Add("");
                    break;
                case TextItem { Thinking: false, Text.Length: > 0 } t:
                    lines.Add("## Claude");
                    lines.Add("");
                    lines.Add(t.Text);
                    lines.Add("");
                    break;
                case ToolItem call:
                    var detail = (call.Str("command") ?? call.Str("file_path") ?? call.Str("pattern") ?? call.Str("description") ?? "").Replace("\r", "").Replace("\n", " ");
                    if (detail.Length > 160) detail = detail[..160];
                    lines.Add($"- `{call.Name}`" + (detail.Length == 0 ? "" : " " + detail));
                    break;
                case NoticeItem n:
                    lines.Add("");
                    lines.Add($"_{n.Text}_");
                    lines.Add("");
                    break;
            }
        }
        return string.Join("\n", lines);
    }

    private void HandleControlRequest(JsonObject o)
    {
        if (o.Str("request_id") is not { } id || o.Obj("request") is not { } req) return;
        if (req.Str("subtype") != "can_use_tool")
        {
            Write(new JsonObject
            {
                ["type"] = "control_response",
                ["response"] = new JsonObject { ["subtype"] = "error", ["request_id"] = id, ["error"] = "Unsupported" }
            });
            return;
        }
        var suggestions = new List<PermissionSuggestion>();
        foreach (var s in req.Arr("permission_suggestions").Objects())
        {
            switch (s.Str("type"))
            {
                case "addRules":
                    var rules = s.Arr("rules").Objects().Select(r =>
                    {
                        var tool = r.Str("toolName") ?? "";
                        return r.Str("ruleContent") is { } rc ? $"{tool}({rc})" : tool;
                    });
                    suggestions.Add(new PermissionSuggestion((JsonObject)s.DeepClone(), string.Join(", ", rules)));
                    break;
                case "addDirectories":
                    var dirs = s.Arr("directories").Strings().Select(d => Path.GetFileName(d.TrimEnd('\\', '/')));
                    suggestions.Add(new PermissionSuggestion((JsonObject)s.DeepClone(), "access to " + string.Join(", ", dirs)));
                    break;
                case "setMode":
                    suggestions.Add(new PermissionSuggestion((JsonObject)s.DeepClone(), "mode " + (s.Str("mode") ?? "")));
                    break;
            }
        }
        var p = new PermissionRequest
        {
            Id = id,
            ToolName = req.Str("tool_name") ?? "?",
            Input = req.Obj("input")?.DeepClone() as JsonObject ?? new JsonObject(),
            Description = req.Str("description"),
            BlockedPath = req.Str("blocked_path"),
            Suggestions = suggestions,
            ToolUseId = req.Str("tool_use_id")
        };
        if (p.ToolUseId is { } tid && tools.TryGetValue(tid, out var existing))
        {
            existing.Permission = p;
            if (existing.Input.Count == 0) existing.Input = (JsonObject)p.Input.DeepClone();
            Touch(existing);
        }
        else
        {
            var call = new ToolItem(p.ToolUseId ?? id, p.ToolName) { Input = (JsonObject)p.Input.DeepClone(), Permission = p };
            tools[call.ToolId] = call;
            Append(call);
        }
        PendingPermissions.Add(p);
        UpdatePending();
        AttentionRequested?.Invoke();
    }

    private void HandleRateLimit(JsonObject o)
    {
        if (o.Obj("rate_limit_info") is not { } info) return;
        List<RateWindow>? next = null;
        if (info.Obj("unifiedWindows") is { } windows)
        {
            var order = new Dictionary<string, int> { ["five_hour"] = 0, ["seven_day"] = 1 };
            next = windows
                .Where(kv => kv.Value is JsonObject)
                .Select(kv =>
                {
                    var w = (JsonObject)kv.Value!;
                    DateTimeOffset? resets = w.Dbl("resetsAt") is { } r ? DateTimeOffset.FromUnixTimeSeconds((long)r) : null;
                    return new RateWindow(kv.Key, w.Dbl("utilization") ?? 0, resets);
                })
                .OrderBy(w => order.TryGetValue(w.Key, out var i) ? i : 9)
                .ThenBy(w => w.Key)
                .ToList();
        }
        var st = info.Str("status");
        var note = st == "rejected" ? "Limit reached" : st == "allowed_warning" ? "Close to the limit" : null;
        ClaudeUsageStore.Shared.Record(ConfigDir, next, note, DateTimeOffset.Now);
    }

    public void RefreshContext()
    {
        if (Running) Control("get_context_usage", new JsonObject());
    }

    public void Compact() => Send("/compact");

    private void HandleControlResponse(JsonObject o)
    {
        if (o.Obj("response") is not { } r || r.Str("request_id") is not { } rid) return;
        if (stopRequests.Remove(rid, out var stop))
        {
            if (r.Str("subtype") == "error" && tools.TryGetValue(stop.ToolId, out var stopped) && stopped.TaskStatus == "stopping")
            {
                stopped.TaskStatus = stop.Previous;
                TouchTask(stopped);
            }
            return;
        }
        var hasRollback = rollbacks.Remove(rid, out var rollback);
        if (r.Str("subtype") == "error")
        {
            if (!hasRollback) return;
            rollback.Undo();
            var reason = r.Str("error") is { } error ? ": " + error : "";
            Append(new NoticeItem(Guid.NewGuid().ToString(), $"Couldn't change {rollback.Label}{reason}", true));
            return;
        }
        if (r.Obj("response") is not { } body) return;
        if (rid.EndsWith("-initialize"))
        {
            Models = body.Arr("models").Objects()
                .Where(m => m.Str("value") is not null)
                .Select(m => new ChatModelOption(m.Str("value")!, m.Str("displayName") ?? m.Str("value")!, m.Str("description") ?? "", m.Arr("supportedEffortLevels").Strings().ToList()))
                .ToList();
            if (body.Obj("account").Str("subscriptionType") is { } sub)
                ClaudeUsageStore.Shared.RecordPlan(ConfigDir, sub.Replace("Claude ", ""));
            Commands = body.Arr("commands").Objects()
                .Where(c => c.Str("name") is not null)
                .Select(c => new ChatCommand(c.Str("name")!, c.Str("description") ?? ""))
                .ToList();
        }
        else if (rid.EndsWith("-get_context_usage"))
        {
            var total = body.Int("totalTokens") ?? 0;
            var max = body.Int("maxTokens") ?? 0;
            var pct = body.Int("percentage") ?? (max > 0 ? total * 100 / max : 0);
            ContextPercent = pct;
            var cats = body.Arr("categories").Objects()
                .Where(c => c.Str("name") is not null)
                .Select(c => new ContextCategory(c.Str("name")!, c.Int("tokens") ?? 0, c.Str("color") ?? "", c.Str("kind") ?? "used"))
                .ToList();
            Context = new ContextUsage(total, max, pct, body.Int("autoCompactThreshold"), body.Bool("isAutoCompactEnabled") ?? true, cats);
        }
    }

    public void LoadHistory(string file, int limit = 600)
    {
        string[] lines;
        try
        {
            using var fs = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var reader = new StreamReader(fs, Encoding.UTF8);
            lines = reader.ReadToEnd().Split('\n');
        }
        catch
        {
            return;
        }
        var loaded = new List<ChatItem>();
        var map = new Dictionary<string, ToolItem>();
        foreach (var raw in lines)
        {
            if (string.IsNullOrWhiteSpace(raw)) continue;
            JsonObject? o;
            try
            {
                o = JsonNode.Parse(raw) as JsonObject;
            }
            catch
            {
                continue;
            }
            if (o is null || o.Bool("isSidechain") == true || o.Bool("isMeta") == true) continue;
            if (SendNow.Attached(o) is { } sentNow) o = sentNow;
            var type = o.Str("type");
            if (o.Obj("message") is not { } msg) continue;
            if (type == "user")
            {
                foreach (var b in msg.Arr("content").Objects())
                {
                    if (b.Str("type") == "tool_result" && b.Str("tool_use_id") is { } id && map.TryGetValue(id, out var tool))
                    {
                        tool.Status = b.Bool("is_error") == true ? ToolStatus.Error : ToolStatus.Done;
                        tool.ResultText = ResultText(b["content"]);
                        tool.Structured = o.Obj("toolUseResult")?.DeepClone() as JsonObject;
                    }
                }
                if (SessionRewind.RawPrompt(o) is { } prompt && HistoryPrompt.Item(o.Str("uuid") ?? Guid.NewGuid().ToString(), prompt) is { } item)
                    loaded.Add(item);
            }
            else if (type == "assistant" && msg.Arr("content") is { } blocks)
            {
                var uuid = o.Str("uuid") ?? Guid.NewGuid().ToString();
                var i = 0;
                foreach (var b in blocks.Objects())
                {
                    switch (b.Str("type"))
                    {
                        case "text":
                            if (b.Str("text") is { Length: > 0 } s)
                                loaded.Add(new TextItem($"h{uuid}:{i}", false, s) { Finalized = true });
                            break;
                        case "tool_use":
                            if (b.Str("id") is { } id && b.Str("name") is { } name)
                            {
                                var c = new ToolItem(id, name) { Input = b.Obj("input")?.DeepClone() as JsonObject ?? new JsonObject(), Status = ToolStatus.Done };
                                map[id] = c;
                                loaded.Add(c);
                            }
                            break;
                    }
                    i++;
                }
            }
        }
        var tail = loaded.Skip(Math.Max(0, loaded.Count - limit)).ToList();
        foreach (var c in tail.OfType<ToolItem>()) tools[c.ToolId] = c;
        Items.Clear();
        if (loaded.Count > limit) Items.Add(new NoticeItem("older", $"Showing the last {limit} messages", false));
        Items.AddRange(tail);
        if (Items.Count > 0) Items.Add(new NoticeItem("resumed", "Session resumed", false));
        MarkAllDirty();
    }
}

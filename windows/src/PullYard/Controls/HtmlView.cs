using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using PullYard.Core.Api;
using PullYard.Core.Html;
using PullYard.Core.Util;
using PullYard.Services;
using PullYard.ViewModels;

namespace PullYard.Controls;

public sealed class HtmlView : Grid
{
    private readonly WebView2 web = new();
    private bool ready;
    private bool initializing;
    private readonly List<string> queue = new();
    private JsonObject? lastRender;
    private string page;
    private bool conversation;

    private static event Action? BotsChanged;

    public event Action<string>? LinkClicked;
    public event Action<string, string>? ActionInvoked;
    public event Action<JsonObject>? MessageReceived;

    public HtmlView(string page = "shell.html")
    {
        this.page = page;
        ApplyBackground();
        Children.Add(web);
        Loaded += (_, _) => EnsureInitialized().Forget();
        ThemeService.Changed += OnTheme;
        TextZoom.Changed += ApplyZoom;
        Unloaded += (_, _) =>
        {
            ThemeService.Changed -= OnTheme;
            TextZoom.Changed -= ApplyZoom;
            BotsChanged -= ApplyBots;
        };
        Loaded += (_, _) =>
        {
            ThemeService.Changed -= OnTheme;
            ThemeService.Changed += OnTheme;
            TextZoom.Changed -= ApplyZoom;
            TextZoom.Changed += ApplyZoom;
            ApplyZoom();
            BotsChanged -= ApplyBots;
            BotsChanged += ApplyBots;
            ApplyBots();
            if (appliedVars != ConversationHtml.Vars) OnTheme();
        };
    }

    private double appliedZoom = 1;

    private void ApplyZoom()
    {
        if (!ready || web.CoreWebView2 is not { } core || Math.Abs(appliedZoom - TextZoom.Scale) < 0.001) return;
        appliedZoom = TextZoom.Scale;
        var value = TextZoom.Scale.ToString("0.##", System.Globalization.CultureInfo.InvariantCulture);
        try
        {
            if (page == "terminal.html") core.PostWebMessageAsJson(new JsonObject { ["op"] = "fontSize", ["size"] = 13 * TextZoom.Scale }.ToJsonString());
            else core.ExecuteScriptAsync($"document.documentElement.style.zoom = '{value}';").AsTask().Forget();
        }
        catch
        {
        }
    }

    public WebView2 WebView => web;

    private void ApplyBackground() =>
        web.DefaultBackgroundColor = ThemeService.IsBrand ? Palette.Get("panel") : Microsoft.UI.Colors.Transparent;

    private string? appliedVars = ConversationHtml.Vars;

    private void OnTheme()
    {
        appliedVars = ConversationHtml.Vars;
        ApplyBackground();
        WebViewEnvironment.ApplyScheme(web);
        if (lastRender is not null)
        {
            var again = (JsonObject)lastRender.DeepClone();
            again["css"] = CssFor(again["kind"]?.GetValue<string>() ?? "");
            again["scroll"] = null;
            Send(again.ToJsonString());
        }
    }

    public async Task EnsureInitialized()
    {
        if (ready || initializing) return;
        initializing = true;
        try
        {
            await WebViewEnvironment.Initialize(web);
            web.CoreWebView2.WebMessageReceived += OnMessage;
            web.Source = new Uri(WebViewEnvironment.Origin + page);
        }
        catch (Exception e)
        {
            initializing = false;
            Children.Clear();
            Children.Add(Ui.Error(L.F("Html_WebViewMissing", "Couldn't start the HTML view: {0}. Install the Microsoft Edge WebView2 Runtime.", e.Message)));
        }
    }

    private void OnMessage(CoreWebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        JsonObject? msg;
        try
        {
            msg = JsonNode.Parse(args.WebMessageAsJson) as JsonObject;
        }
        catch
        {
            return;
        }
        if (msg is null) return;
        var type = msg["type"]?.GetValue<string>() ?? "";
        var id = msg["id"] is JsonValue v && v.TryGetValue<string>(out var s) ? s : "";
        switch (type)
        {
            case "ready":
                ready = true;
                WebViewEnvironment.ApplyScheme(web);
                foreach (var q in queue) sender.PostWebMessageAsJson(q);
                queue.Clear();
                appliedZoom = 1;
                ApplyZoom();
                break;
            case "zoom":
                if (id == "in") TextZoom.ZoomIn();
                else if (id == "out") TextZoom.ZoomOut();
                else TextZoom.Reset();
                break;
            case "hideBots":
                HideBots = id == "1";
                break;
            case "link":
                LinkClicked?.Invoke(id);
                break;
            case "refresh":
                AppViewModel.Shared.Refresh();
                break;
            case "key":
                Shortcuts.Dispatch(this, id);
                break;
            case "app":
                MainWindow.AppShortcut?.Invoke(id);
                break;
            default:
                ActionInvoked?.Invoke(type, id);
                break;
        }
        MessageReceived?.Invoke(msg);
    }

    public void Send(string json)
    {
        if (ready && web.CoreWebView2 is { } core)
        {
            try
            {
                core.PostWebMessageAsJson(json);
            }
            catch
            {
            }
        }
        else
        {
            queue.Add(json);
            EnsureInitialized().Forget();
        }
    }

    public void Send(JsonObject msg) => Send(msg.ToJsonString());

    public static string CssFor(string kind) => (kind switch
    {
        "diff" => ConversationHtml.Css + DiffHtml.Css,
        "code" => ConversationHtml.Css + CodeHtml.Css,
        _ => ConversationHtml.Css
    });

    public void Render(string html, string kind = "conversation", string? scroll = null, string bodyClass = "")
    {
        conversation = false;
        var msg = new JsonObject
        {
            ["op"] = "render",
            ["kind"] = kind,
            ["html"] = html,
            ["css"] = CssFor(kind),
            ["scroll"] = scroll,
            ["bodyClass"] = bodyClass
        };
        lastRender = (JsonObject)msg.DeepClone();
        lastRender["scroll"] = null;
        if (!ready) queue.RemoveAll(q => q.Contains("\"op\":\"render\""));
        Send(msg);
    }

    public void Post(string op, string key, string value)
    {
        Send(new JsonObject { ["op"] = op, [key] = value });
    }

    public static bool HideBots
    {
        get => Settings.Shared.GetBool(Keys.ConversationHideBots, false);
        set
        {
            Settings.Shared.Set(Keys.ConversationHideBots, value);
            BotsChanged?.Invoke();
        }
    }

    private static string BotsClass => HideBots ? "hide-bots" : "";

    public void RenderConversation(string html, bool top)
    {
        Render(html, "conversation", top ? "top" : null, BotsClass);
        conversation = true;
    }

    private void ApplyBots()
    {
        if (!conversation || lastRender is null || lastRender["bodyClass"]?.GetValue<string>() == BotsClass) return;
        lastRender["bodyClass"] = BotsClass;
        Send(new JsonObject { ["op"] = "hideBots", ["on"] = HideBots });
    }

    public void ScrollToLatest() => Send(new JsonObject { ["op"] = "scrollLatest" });

    public static void OpenLink(string url, bool push = true)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri)) return;
        if (uri.Host == "github.com" && (uri.AbsolutePath == "/" || uri.AbsolutePath.Length == 0)) return;
        if (GitHubUrl.Parse(url, allowShort: false) is { } route) AppViewModel.Shared.Open(route, push);
        else LinkBrowser.Open(url);
    }
}

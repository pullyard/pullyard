using System.Text.Json.Nodes;
using PullYard.Core.Api;
using PullYard.Core.Util;

namespace PullYard.Core.Auth;

public static class CliTool
{
    public static string? Find(string name, params string[] installDirs)
    {
        var candidates = new List<string?> { Proc.FindOnPath(name) };
        foreach (var dir in installDirs)
        {
            candidates.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), dir, name + ".exe"));
            candidates.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86), dir, name + ".exe"));
            candidates.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", dir, name + ".exe"));
        }
        candidates.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "scoop", "shims", name + ".exe"));
        return candidates.FirstOrDefault(c => c is not null && File.Exists(c));
    }

    public static async Task<string> Output(string bin, string[] args, string emptyMessage)
    {
        var r = await Proc.Run(bin, args, timeout: TimeSpan.FromSeconds(20)).ConfigureAwait(false);
        var output = r.Out.Trim();
        if (!r.Ok || output.Length == 0) throw new ApiException(string.IsNullOrWhiteSpace(r.Err) ? emptyMessage : r.Err.Trim());
        return output;
    }
}

public static class GhCli
{
    public static string? Binary => CliTool.Find("gh", "GitHub CLI");

    public static async Task<string> Token(string host = GitProviders.GitHubHost)
    {
        if (Binary is not { } bin) throw new ApiException("GitHub CLI (gh) not found");
        return await CliTool.Output(bin, new[] { "auth", "token", "--hostname", host }, $"gh returned no token. Run gh auth login --hostname {host}").ConfigureAwait(false);
    }
}

public static class GLabCli
{
    public static string? Binary => CliTool.Find("glab", "glab", "GitLab CLI");

    public static async Task<string> Token(string host = "gitlab.com")
    {
        if (Binary is not { } bin) throw new ApiException("GitLab CLI (glab) not found");
        return await CliTool.Output(bin, new[] { "config", "get", "token", "--host", host }, $"glab returned no token. Run glab auth login --hostname {host}").ConfigureAwait(false);
    }
}

public sealed record DeviceCode(string Code, string UserCode, string VerificationUri, int ExpiresIn, int Interval);

public sealed record DeviceToken(string AccessToken, string? RefreshToken, int? ExpiresIn)
{
    public GitCredential Credential(string? clientId = null) => new()
    {
        Token = AccessToken,
        RefreshToken = RefreshToken,
        ExpiresAt = ExpiresIn is { } s ? DateTimeOffset.Now.AddSeconds(s) : null,
        ClientId = clientId
    };
}

public sealed record DeviceEndpoint(string CodeUrl, string TokenUrl, string Scopes, string Service);

public static class DeviceFlow
{
    public const string Scopes = "repo read:org read:project project notifications workflow";

    private const int MaxPollFailures = 5;

    private static readonly HttpClient SharedHttp = new() { Timeout = TimeSpan.FromSeconds(30) };

    public static DeviceEndpoint GitHub(string host = GitProviders.GitHubHost) =>
        new($"https://{host}/login/device/code", $"https://{host}/login/oauth/access_token", Scopes, host == GitProviders.GitHubHost ? "GitHub" : host);

    public static DeviceEndpoint GitLab(string host) =>
        new($"https://{host}/oauth/authorize_device", $"https://{host}/oauth/token", "api", host);

    private static async Task<JsonObject> Post(HttpClient http, string url, Dictionary<string, string> form, string service, CancellationToken ct)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var target)) throw new ApiException($"Invalid address: {url}");
        using var req = new HttpRequestMessage(HttpMethod.Post, target) { Content = new FormUrlEncodedContent(form) };
        req.Headers.Accept.ParseAdd("application/json");
        req.Headers.UserAgent.ParseAdd(AppInfo.UserAgent);
        try
        {
            using var response = await http.SendAsync(req, ct).ConfigureAwait(false);
            var text = await response.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            try
            {
                if (JsonNode.Parse(text) is JsonObject o) return o;
            }
            catch (System.Text.Json.JsonException)
            {
            }
            throw new ApiException($"Invalid response from {service}", (int)response.StatusCode);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            throw new ApiException($"{service} didn't answer in time. Check your connection and try again.");
        }
    }

    public static string Friendly(string code, string? description) => code switch
    {
        "access_denied" => "Sign-in was cancelled in the browser.",
        "expired_token" => "The sign-in code expired. Request a new code and try again.",
        "incorrect_client_credentials" or "invalid_client" or "unauthorized_client" => "The client ID was not accepted. Check it in Settings → Advanced.",
        "device_flow_disabled" => "Device sign-in is turned off for this OAuth app. Enable it in the app's settings or sign in with a token.",
        "incorrect_device_code" or "invalid_grant" => "The sign-in code is no longer valid. Request a new code and try again.",
        _ => string.IsNullOrWhiteSpace(description) ? Humanize(code) : description
    };

    private static string Humanize(string code)
    {
        var words = code.Replace('_', ' ').Trim();
        return words.Length == 0 ? code : char.ToUpperInvariant(words[0]) + words[1..];
    }

    public static async Task<DeviceCode> Start(string clientId, DeviceEndpoint? endpoint = null, CancellationToken ct = default)
    {
        var e = endpoint ?? GitHub();
        var o = await Post(SharedHttp, e.CodeUrl, new() { ["client_id"] = clientId, ["scope"] = e.Scopes }, e.Service, ct).ConfigureAwait(false);
        if (o.Str("error") is { } code) throw new ApiException(Friendly(code, o.Str("error_description")));
        if (o.Str("error_description") is { } error) throw new ApiException(error);
        if (o.Str("device_code") is not { } dc || o.Str("user_code") is not { } uc || o.Str("verification_uri") is not { } uri)
            throw new ApiException("Device flow is not available for this Client ID");
        return new DeviceCode(dc, uc, uri, o.Int("expires_in") ?? 900, o.Int("interval") ?? 5);
    }

    public static async Task<DeviceToken> Poll(string clientId, DeviceCode code, DeviceEndpoint? endpoint = null, CancellationToken ct = default, HttpClient? http = null, Func<TimeSpan, CancellationToken, Task>? wait = null)
    {
        var e = endpoint ?? GitHub();
        var interval = Math.Max(code.Interval, 5);
        var deadline = DateTimeOffset.Now.AddSeconds(code.ExpiresIn);
        var failures = 0;
        while (DateTimeOffset.Now < deadline)
        {
            await (wait ?? Task.Delay)(TimeSpan.FromSeconds(interval), ct).ConfigureAwait(false);
            JsonObject o;
            try
            {
                o = await Post(http ?? SharedHttp, e.TokenUrl, new()
                {
                    ["client_id"] = clientId,
                    ["device_code"] = code.Code,
                    ["grant_type"] = "urn:ietf:params:oauth:grant-type:device_code"
                }, e.Service, ct).ConfigureAwait(false);
                failures = 0;
            }
            catch (Exception error) when (error is ApiException or HttpRequestException or IOException && ++failures < MaxPollFailures)
            {
                continue;
            }
            if (o.Str("access_token") is { } token) return new DeviceToken(token, o.Str("refresh_token"), o.Int("expires_in"));
            switch (o.Str("error"))
            {
                case "authorization_pending":
                    continue;
                case "slow_down":
                    interval += 5;
                    continue;
                case { } error:
                    throw new ApiException(Friendly(error, o.Str("error_description")));
                default:
                    throw new ApiException($"Unexpected response from {e.Service}");
            }
        }
        throw new ApiException("The sign-in code expired before it was confirmed. Request a new code and try again.");
    }

    public static async Task<DeviceToken> Refresh(string clientId, string refreshToken, DeviceEndpoint endpoint, HttpClient? http = null, CancellationToken ct = default)
    {
        var o = await Post(http ?? SharedHttp, endpoint.TokenUrl, new()
        {
            ["client_id"] = clientId,
            ["refresh_token"] = refreshToken,
            ["grant_type"] = "refresh_token"
        }, endpoint.Service, ct).ConfigureAwait(false);
        if (o.Str("access_token") is not { } token) throw new ApiException(o.Str("error_description") ?? "Sign-in expired. Sign in again", 401);
        return new DeviceToken(token, o.Str("refresh_token") ?? refreshToken, o.Int("expires_in"));
    }
}

public static class OAuthApp
{
    public static string? Bundled => Normalize(AppInfo.GitHubOAuthClientId);

    public static string? Normalize(string? raw)
    {
        var id = (raw ?? "").Trim();
        return id.Length == 0 ? null : id;
    }

    public static bool OneClick(GitProvider provider, string? bundled) => provider == GitProvider.GitHub && Normalize(bundled) is not null;
}

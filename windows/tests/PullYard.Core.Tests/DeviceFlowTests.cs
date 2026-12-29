using System.Net;
using PullYard.Core.Api;
using PullYard.Core.Auth;
using Xunit;

namespace PullYard.Core.Tests;

public class DeviceFlowTests
{
    private static readonly DeviceCode Code = new("dc", "ABCD-1234", "https://github.com/login/device", 900, 5);

    private sealed class Script : HttpMessageHandler
    {
        private readonly Queue<Func<HttpResponseMessage>> steps;

        public Script(params Func<HttpResponseMessage>[] steps) => this.steps = new(steps);

        public int Left => steps.Count;

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            ct.ThrowIfCancellationRequested();
            return Task.FromResult(steps.Dequeue()());
        }
    }

    private static Func<HttpResponseMessage> Body(string text, HttpStatusCode status = HttpStatusCode.OK) =>
        () => new HttpResponseMessage(status) { Content = new StringContent(text) };

    private static readonly Func<HttpResponseMessage> Pending = Body("""{"error":"authorization_pending"}""");
    private static readonly Func<HttpResponseMessage> Token = Body("""{"access_token":"t"}""");
    private static readonly Func<HttpResponseMessage> Offline = () => throw new HttpRequestException("offline");
    private static readonly Func<HttpResponseMessage> TimedOut = () => throw new TaskCanceledException("timeout");
    private static readonly Func<HttpResponseMessage> BadGateway = Body("<html>", HttpStatusCode.BadGateway);

    private static Task<DeviceToken> Poll(Script script, CancellationToken ct = default) =>
        DeviceFlow.Poll("id", Code, null, ct, new HttpClient(script), (_, _) => Task.CompletedTask);

    [Fact]
    public async Task PollSurvivesShortNetworkTrouble()
    {
        var token = await Poll(new Script(Pending, Offline, TimedOut, BadGateway, Offline, Pending, Offline, Token));
        Assert.Equal("t", token.AccessToken);
    }

    [Fact]
    public async Task PollReportsTimeoutAfterFiveFailuresInARow()
    {
        var script = new Script(TimedOut, TimedOut, TimedOut, TimedOut, TimedOut, Token);
        var error = await Assert.ThrowsAsync<ApiException>(() => Poll(script));
        Assert.Contains("didn't answer in time", error.Message);
        Assert.Equal(1, script.Left);
    }

    [Fact]
    public async Task PollStopsAtOnceWhenRefused()
    {
        var script = new Script(Body("""{"error":"access_denied"}"""), Token);
        var error = await Assert.ThrowsAsync<ApiException>(() => Poll(script));
        Assert.Equal("Sign-in was cancelled in the browser.", error.Message);
        Assert.Equal(1, script.Left);
    }

    [Fact]
    public async Task PollStopsWhenCancelled()
    {
        using var cts = new CancellationTokenSource();
        var script = new Script(() => { cts.Cancel(); throw new TaskCanceledException(); }, Token);
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => Poll(script, cts.Token));
        Assert.Equal(1, script.Left);
    }
}

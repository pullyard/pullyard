using System.Net;
using System.Text.Json.Nodes;
using PullYard.Core.Api;
using PullYard.Core.Auth;
using PullYard.Core.Claude;
using PullYard.Core.Forges;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

public class LineBreaksTests
{
    [Theory]
    [InlineData("", "")]
    [InlineData("one", "one")]
    [InlineData("a\nb", "a\nb")]
    [InlineData("a\rb\r\rc", "a\nb\n\nc")]
    [InlineData("a\r\nb", "a\nb")]
    [InlineData("a\r\r\nb\r", "a\n\nb\n")]
    public void Normalizes(string text, string expected) => Assert.Equal(expected, LineBreaks.Normalize(text));

    [Fact]
    public void PayloadFixesEditorTextAndKeepsTextFromTheServer()
    {
        var body = new { Title = "t", Body = "a\rb", Kept = "x\r\ny", Count = 2, Comments = new[] { new { Body = "c\r\rd" } }, Names = new[] { "e\rf", "g" }, Missing = (string?)null };
        Assert.Equal("""{"title":"t","body":"a\nb","kept":"x\r\ny","count":2,"comments":[{"body":"c\n\nd"}],"names":["e\nf","g"]}""", LineBreaks.Payload(body));
        Assert.Equal("""{"fields":{"description":"a\nb"}}""", LineBreaks.Payload(new JsonObject { ["fields"] = new JsonObject { ["description"] = "a\rb" } }));
    }

    [Fact]
    public async Task GitHubAndGitLabGetPlainLineBreaks()
    {
        var stub = new ForgeStub();
        stub.Routes["/graphql"] = (HttpStatusCode.OK, """{"data":{"addComment":{"clientMutationId":null}}}""");
        await new GitHubApi("t", stub.Client()).AddComment("PR_1", "a\rb");
        Assert.Equal("a\nb", JsonNode.Parse(stub.Body(stub.Requests[^1])).Obj("variables").Str("b"));
        stub.Routes["/notes"] = (HttpStatusCode.OK, "{}");
        var gitlab = new GitLabPRBackend(new GitLabClient(new GitAccount { Id = "test", Provider = GitProvider.GitLab, Host = "gitlab.example.com", Login = "l", CredentialKey = "test" }, GitCredential.Of("t"), client: stub.Client()));
        await gitlab.Comment(new ItemRef(new RepoRef("o", "r"), 7), new PullRequestDetail { Id = "1", Number = 7 }, "a\rb");
        var note = stub.Requests[^1];
        Assert.Contains("a\nb", stub.Body(note).Length > 0 ? JsonNode.Parse(stub.Body(note)).Str("body") : stub.LastQuery);
    }

    [Fact]
    public void AgentPromptsLeaveWithPlainLineBreaks()
    {
        Assert.Equal("a\nb", ClaudeLauncher.FitCommandLine("a\rb"));
        var copied = "";
        ClaudeLauncher.Launch("a\rb", "", ClaudeTarget.Copy, ClaudePermissionMode.Standard, "n", null, null, t => copied = t);
        Assert.Equal("a\nb", copied);
        var sent = new List<JsonObject>();
        var chat = new ChatSession("/code/repo", null) { Ledger = null, Running = true };
        chat.Transport = o =>
        {
            if (o.Str("type") == "user") sent.Add(o);
            return true;
        };
        chat.Send("a\rb\r");
        Assert.Equal("a\nb", Assert.Single(sent).Obj("message").Arr("content").Objects().Single().Str("text"));
        Assert.Equal("a\nb", Assert.IsType<UserItem>(chat.Items[0]).Text);
    }
}

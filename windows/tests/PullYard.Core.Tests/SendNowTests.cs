using System.Text;
using System.Text.Json.Nodes;
using PullYard.Core.Claude;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

public sealed class SendNowTests
{
    private sealed class Pending(Action fire) : IDisposable
    {
        public bool Cancelled { get; private set; }
        public void Fire() => fire();
        public void Dispose() => Cancelled = true;
    }

    private readonly List<JsonObject> sent = new();
    private readonly List<Pending> timers = new();
    private readonly List<double> delays = new();
    private bool delivers = true;
    private bool auto;
    private int finished;

    private const string Result = """{"type":"result","total_cost_usd":0.01}""";
    private const string Stream = """{"type":"stream_event","event":{"type":"message_start"}}""";

    private ChatSession Make()
    {
        var chat = new ChatSession("C:\\code\\proj", null) { Ledger = null, Running = true, BudgetSource = () => 0, AutoSendNow = () => auto };
        chat.Transport = o =>
        {
            if (o.Str("type") == "user") sent.Add(o);
            return delivers;
        };
        chat.Schedule = (delay, fire) =>
        {
            Assert.Equal(delays.Count == 0 ? 1.5 : delay.TotalSeconds, delay.TotalSeconds);
            delays.Add(delay.TotalSeconds);
            timers.Add(new Pending(fire));
            return timers[^1];
        };
        chat.OnTurnFinished += () => finished++;
        return chat;
    }

    private static List<JsonObject> Content(JsonObject o) => o.Obj("message").Arr("content").Objects().ToList();
    private string Text(int i) => Content(sent[i])[^1].Str("text")!;

    private ChatSession Busy(params string[] queued)
    {
        var chat = Make();
        chat.Send("first");
        foreach (var q in queued) chat.Send(q);
        return chat;
    }

    [Fact]
    public void SendsTheChosenMessageOnceWithTheNote()
    {
        var chat = Busy("a", "b");
        var id = chat.QueuedIds[1];
        chat.SendQueuedNow(id);
        chat.SendQueuedNow(id);
        Assert.Equal(2, sent.Count);
        Assert.Equal(SendNow.Note + "\n\nb", Text(1));
        Assert.Single(chat.QueuedIds);
        Assert.Equal("b", Assert.IsType<UserItem>(chat.Items[^1]).Text);
        Assert.False(chat.IsQueued(chat.Items[^1]));
        Assert.True(chat.Busy);
    }

    [Fact]
    public void ResultWithoutInjectionFinishesAtOnce()
    {
        var chat = Busy();
        chat.Consume(Result);
        Assert.Empty(timers);
        Assert.False(chat.Busy);
        Assert.Equal(1, finished);
    }

    [Fact]
    public void ResultAfterInjectionSettlesThenFlushes()
    {
        var chat = Busy("a", "b");
        chat.SendQueuedNow(chat.QueuedIds[0]);
        chat.Consume(Result);
        Assert.True(chat.Busy);
        Assert.Equal(0, finished);
        timers[0].Fire();
        Assert.Equal("b", Text(2));
        Assert.True(chat.Busy);
        chat.Consume(Result);
        Assert.Single(timers);
        Assert.Equal(1, finished);
        timers[0].Fire();
        Assert.Equal(1, finished);
    }

    [Fact]
    public void AnswerInANewTurnKeepsTheSessionBusy()
    {
        var chat = Busy("a");
        chat.SendQueuedNow(chat.QueuedIds[0]);
        chat.Consume(Result);
        chat.Consume("""{"type":"assistant","parent_tool_use_id":"t","message":{"id":"x","content":[]}}""");
        Assert.False(timers[0].Cancelled);
        chat.Consume(Stream);
        Assert.True(timers[0].Cancelled);
        timers[0].Fire();
        Assert.True(chat.Busy);
        Assert.Equal(0, finished);
        chat.Consume(Result);
        Assert.False(chat.Busy);
        Assert.Equal(1, finished);
    }

    [Fact]
    public void ANewTurnThatStartsSlowlyKeepsTheSessionBusy()
    {
        const string init = """{"type":"system","subtype":"init","session_id":"s"}""";
        var chat = Busy("a", "b");
        chat.SendQueuedNow(chat.QueuedIds[0]);
        chat.Consume(Result);
        chat.Consume(init);
        Assert.Equal(new[] { 1.5, 20 }, delays);
        Assert.True(timers[0].Cancelled);
        timers[0].Fire();
        Assert.True(chat.Busy);
        Assert.Equal((0, 2), (finished, sent.Count));
        chat.Consume(Stream);
        Assert.True(timers[1].Cancelled);
        timers[1].Fire();
        Assert.True(chat.Busy);
        Assert.Equal((0, 2), (finished, sent.Count));
        chat.Consume(Result);
        Assert.Equal("b", Text(2));
        chat.Consume(Result);
        Assert.False(chat.Busy);
        Assert.Equal((1, 2), (finished, timers.Count));
    }

    [Fact]
    public void ANewTurnThatNeverAnswersStillFinishes()
    {
        var chat = Busy("a");
        chat.Consume("""{"type":"system","subtype":"init","session_id":"s"}""");
        Assert.Empty(timers);
        chat.SendQueuedNow(chat.QueuedIds[0]);
        chat.Consume(Result);
        chat.Consume("""{"type":"system","subtype":"init","session_id":"s"}""");
        timers[1].Fire();
        Assert.False(chat.Busy);
        Assert.Equal(1, finished);
    }

    [Fact]
    public void SendNowWhileSettlingIsANormalMessage()
    {
        var chat = Busy("a", "b", "c");
        chat.SendQueuedNow(chat.QueuedIds[0]);
        chat.Consume(Result);
        chat.SendQueuedNow(chat.QueuedIds[1]);
        Assert.Equal("c", Text(2));
        Assert.True(chat.Busy);
        Assert.True(timers[0].Cancelled);
        Assert.Single(chat.QueuedIds);
    }

    [Fact]
    public void StopWhileSettlingFinishes()
    {
        var chat = Busy("a");
        chat.SendQueuedNow(chat.QueuedIds[0]);
        chat.Consume(Result);
        chat.Interrupt();
        Assert.False(chat.Busy);
        Assert.Equal(1, finished);
        timers[0].Fire();
        Assert.Equal(1, finished);
        Assert.Equal(2, sent.Count);
    }

    [Fact]
    public void StopBeforeTheResultDoesNotSettle()
    {
        var chat = Busy("a");
        chat.SendQueuedNow(chat.QueuedIds[0]);
        chat.Interrupt();
        chat.Consume("""{"type":"result","subtype":"error_during_execution","is_error":true}""");
        Assert.Empty(timers);
        Assert.False(chat.Busy);
    }

    [Fact]
    public void ClosingWhileSettlingCancelsTheTimer()
    {
        var chat = Busy("a");
        chat.SendQueuedNow(chat.QueuedIds[0]);
        chat.Consume(Result);
        chat.Stop();
        Assert.True(timers[0].Cancelled);
        timers[0].Fire();
        Assert.Equal(0, finished);
    }

    [Fact]
    public void FailedWriteKeepsTheMessageQueued()
    {
        var chat = Busy("a", "b");
        delivers = false;
        chat.SendQueuedNow(chat.QueuedIds[1]);
        Assert.Equal(2, chat.QueuedIds.Count);
        var notice = Assert.IsType<NoticeItem>(chat.Items[^1]);
        Assert.Equal("Message wasn’t delivered — the Claude process isn’t responding. Reconnect and send it again.", notice.Text);
        chat.Consume(Result);
        Assert.Empty(timers);
        Assert.Equal(2, chat.QueuedIds.Count);
        Assert.False(chat.Busy);
        delivers = true;
        chat.SendQueuedNow(chat.QueuedIds[1]);
        Assert.Equal("b", Text(sent.Count - 1));
    }

    [Fact]
    public void BudgetPauseIsClearedAndTheChosenMessageGoesFirst()
    {
        var budget = 0.005;
        var chat = Busy("a", "b");
        chat.BudgetSource = () => budget;
        chat.Consume(Result);
        Assert.True(chat.BudgetPaused);
        Assert.Equal(2, chat.QueuedIds.Count);
        chat.SendQueuedNow(chat.QueuedIds[1]);
        Assert.False(chat.BudgetPaused);
        Assert.Equal("b", Text(1));
        Assert.Single(chat.QueuedIds);
    }

    [Fact]
    public void LimitAndSignInErrorsFinishAtOnce()
    {
        var chat = Busy("a");
        chat.BudgetSource = () => 0.005;
        chat.SendQueuedNow(chat.QueuedIds[0]);
        chat.Consume(Result);
        Assert.Empty(timers);
        Assert.Equal(1, finished);
        var other = Busy("a");
        other.SendQueuedNow(other.QueuedIds[0]);
        other.Consume("""{"type":"result","is_error":true,"subtype":"x","result":"Please run /login"}""");
        Assert.Empty(timers);
        Assert.False(other.Busy);
    }

    [Fact]
    public void NotConnectedYetKeepsItFirstInTheQueue()
    {
        var chat = Make();
        chat.Running = false;
        chat.Send("a");
        chat.Send("b");
        chat.SendQueuedNow(chat.QueuedIds[1]);
        Assert.Empty(sent);
        chat.Running = true;
        chat.Consume("""{"type":"system","subtype":"init","session_id":"s"}""");
        Assert.Equal("b", Text(0));
    }

    [Fact]
    public void ImagesStayAndCommandsWait()
    {
        var chat = Busy();
        chat.Send("", new[] { new ChatImage { Data = new byte[] { 1 } } });
        chat.Send("/compact");
        chat.SendQueuedNow(chat.QueuedIds[0]);
        Assert.Equal(new[] { "image", "text" }, Content(sent[1]).Select(c => c.Str("type")));
        Assert.Equal(SendNow.Note, Text(1));
        var command = chat.QueuedIds[0];
        Assert.False(chat.CanSendNow(command));
        chat.SendQueuedNow(command);
        Assert.Equal(2, sent.Count);
        Assert.Equal(command, Assert.Single(chat.QueuedIds));
    }

    [Fact]
    public void AutoSendNow()
    {
        auto = true;
        var chat = Busy("a", "/compact");
        Assert.Equal(SendNow.Note + "\n\na", Text(1));
        Assert.Single(chat.QueuedIds);
        auto = false;
        chat.Send("b");
        Assert.Equal(2, sent.Count);
        Assert.Equal(2, chat.QueuedIds.Count);
    }

    [Fact]
    public void NoteIsHiddenInHistoryTitlesAndSearch()
    {
        var wrapped = SendNow.Wrap("do it");
        Assert.Equal("do it", SendNow.Strip(wrapped));
        Assert.Equal("", SendNow.Strip(SendNow.Note));
        Assert.Equal("", SendNow.Strip(SendNow.Note[..90] + "…"));
        Assert.Equal("see " + wrapped, SendNow.Strip("see " + wrapped));
        Assert.Equal("[The user", SendNow.Strip("[The user"));
        Assert.Equal("do it", ClaudeSessionParser.CleanPrompt(wrapped));
        Assert.Null(ClaudeSessionParser.CleanPrompt(SendNow.Note));

        JsonNode Blocks(string text) => new JsonArray(new JsonObject { ["type"] = "text", ["text"] = text });
        JsonObject User(JsonNode content) => new() { ["type"] = "user", ["uuid"] = "1", ["message"] = new JsonObject { ["role"] = "user", ["content"] = content } };
        JsonObject Attached(JsonNode prompt, string mode = "prompt", JsonNode? origin = null) => new()
        {
            ["type"] = "attachment", ["uuid"] = "2",
            ["attachment"] = new JsonObject { ["type"] = "queued_command", ["commandMode"] = mode, ["prompt"] = prompt, ["origin"] = origin }
        };
        var lines = new[]
        {
            User(JsonValue.Create(SendNow.Wrap("one"))!), User(Blocks(SendNow.Wrap("two"))), Attached(Blocks(SendNow.Wrap("three"))), Attached(JsonValue.Create("four")!),
            Attached(JsonValue.Create("hidden task")!, "task-notification"), Attached(JsonValue.Create("hidden peer")!, "prompt", new JsonObject { ["kind"] = "peer" })
        };
        var text = string.Join('\n', lines.Select(l => l.ToJsonString(new System.Text.Json.JsonSerializerOptions { Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping })));
        var file = Path.Combine(Path.GetTempPath(), Guid.NewGuid() + ".jsonl");
        File.WriteAllText(file, text);
        try
        {
            var chat = new ChatSession("C:\\x", null);
            chat.LoadHistory(file);
            Assert.Equal(new[] { "one", "two", "three", "four" }, chat.Items.OfType<UserItem>().Select(u => u.Text));
        }
        finally
        {
            File.Delete(file);
        }
        Assert.Equal("one\ntwo\nthree\nfour", SessionIndex.ExtractText(Encoding.UTF8.GetBytes(text)));
        Assert.Equal("two", SessionRewind.PromptText(User(Blocks(SendNow.Wrap("two")))));
    }
}

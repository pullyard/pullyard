using System.Text.Json;
using System.Text.Json.Nodes;

namespace PullYard.Core.Util;

public static class LineBreaks
{
    public static string Normalize(string text) => text.Contains('\r') ? text.Replace("\r\n", "\n").Replace('\r', '\n') : text;

    public static string FromEditor(string text) => HasLoneReturn(text) ? Normalize(text) : text;

    public static string Payload(object body) =>
        Payload(JsonSerializer.SerializeToNode(body, body.GetType(), Json.Plain)!);

    public static string Payload(JsonNode body) => (Fixed(body) ?? body).ToJsonString();

    private static bool HasLoneReturn(string text)
    {
        for (var i = text.IndexOf('\r'); i >= 0; i = text.IndexOf('\r', i + 1))
            if (i + 1 == text.Length || text[i + 1] != '\n') return true;
        return false;
    }

    private static JsonNode? Fixed(JsonNode? node)
    {
        switch (node)
        {
            case JsonObject o:
                foreach (var (key, value) in o.ToList())
                    if (Fixed(value) is { } changed) o[key] = changed;
                return null;
            case JsonArray a:
                for (var i = 0; i < a.Count; i++)
                    if (Fixed(a[i]) is { } changed) a[i] = changed;
                return null;
            case JsonValue v when v.TryGetValue<string>(out var text) && HasLoneReturn(text):
                return JsonValue.Create(Normalize(text));
            default:
                return null;
        }
    }
}

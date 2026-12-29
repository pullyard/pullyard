namespace PullYard.Core.Util;

public static class ListSync
{
    public static void Apply<T>(IList<T> shown, IReadOnlyList<T> wanted) where T : class
    {
        var keep = new HashSet<T>(wanted, ReferenceEqualityComparer.Instance);
        for (var i = shown.Count - 1; i >= 0; i--)
            if (!keep.Contains(shown[i])) shown.RemoveAt(i);
        for (var i = 0; i < wanted.Count; i++)
        {
            if (Is(shown, i, wanted[i])) continue;
            if (Is(shown, i + 1, wanted[i]))
            {
                shown.RemoveAt(i);
                continue;
            }
            for (var j = i + 2; j < shown.Count; j++)
            {
                if (!ReferenceEquals(shown[j], wanted[i])) continue;
                shown.RemoveAt(j);
                break;
            }
            shown.Insert(i, wanted[i]);
        }
        while (shown.Count > wanted.Count) shown.RemoveAt(shown.Count - 1);
    }

    private static bool Is<T>(IList<T> shown, int index, T item) where T : class => index < shown.Count && ReferenceEquals(shown[index], item);
}

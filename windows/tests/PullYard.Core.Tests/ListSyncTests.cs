using System.Collections.ObjectModel;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

public class ListSyncTests
{
    private static int Changes(string from, string to)
    {
        var known = (from + to).Distinct().ToDictionary(c => c, c => c.ToString());
        var shown = new ObservableCollection<string>(from.Select(c => known[c]));
        var changes = 0;
        shown.CollectionChanged += (_, _) => changes++;
        ListSync.Apply(shown, to.Select(c => known[c]).ToList());
        Assert.Equal(to, string.Concat(shown));
        return changes;
    }

    [Theory]
    [InlineData("abcde", "abcde", 0)]
    [InlineData("abcde", "bcdea", 2)]
    [InlineData("abcde", "eabcd", 2)]
    [InlineData("abcde", "abde", 1)]
    [InlineData("abde", "abcde", 1)]
    [InlineData("", "abc", 3)]
    [InlineData("abc", "", 3)]
    public void OnlyTheMovedRowsChange(string from, string to, int most) => Assert.True(Changes(from, to) <= most);

    [Fact]
    public void AnyOrderCanBeReached()
    {
        var random = new Random(7);
        for (var i = 0; i < 300; i++)
        {
            string Some() => string.Concat("abcdefghij".Where(_ => random.Next(3) > 0).OrderBy(_ => random.Next()));
            Changes(Some(), Some());
        }
    }
}

using PullYard.Core.Shell;
using PullYard.Core.Util;
using Xunit;

namespace PullYard.Core.Tests;

public sealed class SidebarLayoutTests : IDisposable
{
    private static readonly string[] GitHub = { "prs/reviewRequested", "prs/mine", "prs/assigned", "prs/mentioned", "prs/reviewed", "prs/byProject", "stacks" };
    private static readonly string[] GitLab = { "prs/reviewRequested", "prs/mine", "prs/byProject" };
    private static readonly string[] Sections = { "prs", "issues", "code" };

    private readonly string dir = Directory.CreateTempSubdirectory("pullyard-sidebar").FullName;

    private string FilePath => Path.Combine(dir, "settings.json");

    private SidebarLayout Open() => new(new Settings(FilePath));

    public void Dispose() => Directory.Delete(dir, true);

    [Fact]
    public void IdsMatchTheSharedStorageKeys()
    {
        Assert.Equal("prs/reviewRequested", SidebarIds.Pulls("ReviewRequested"));
        Assert.Equal("prs/mine", SidebarIds.Pulls("Mine"));
        Assert.Equal("issues/assigned", SidebarIds.Issues("Assigned"));
        Assert.Equal("prs/all", SidebarIds.AllPulls);
        Assert.Equal("jira", SidebarIds.Jira);
    }

    [Fact]
    public void ANewRowJoinsASavedOrderWithoutLosingIt()
    {
        var layout = Open();
        layout.DropRow("prs", GitHub, GitHub, "stacks", "prs/mine");
        var known = GitHub.Take(6).Append(SidebarIds.AllPulls).Append("stacks").ToArray();
        var rows = Open().Rows("prs", known);
        Assert.Equal("stacks", rows[1]);
        Assert.Equal(SidebarIds.AllPulls, rows[^1]);
        Assert.Equal(known.Length, rows.Count);
    }

    [Fact]
    public void DefaultsKeepTheGivenOrder()
    {
        var layout = Open();
        Assert.Equal(GitHub, layout.Rows("prs", GitHub));
        Assert.Equal(Sections, layout.Sections(Sections));
        Assert.False(layout.IsCustomised);
        Assert.False(layout.HasHidden);
        Assert.False(layout.Rail);
        Assert.False(File.Exists(FilePath));
    }

    [Fact]
    public void DroppingDownLandsAfterTheTargetAndUpBeforeIt()
    {
        var layout = Open();
        var known = new[] { "a", "b", "c", "d" };
        Assert.True(layout.DropRow("prs", known, known, "a", "c"));
        Assert.Equal(new[] { "b", "c", "a", "d" }, layout.Rows("prs", known));
        Assert.True(layout.DropRow("prs", known, layout.Rows("prs", known), "d", "c"));
        Assert.Equal(new[] { "b", "d", "c", "a" }, layout.Rows("prs", known));
        Assert.False(layout.DropRow("prs", known, known, "a", "a"));
        Assert.False(layout.DropRow("prs", known, known, "a", "zzz"));
        Assert.False(layout.DropRow("prs", known, known, "zzz", "a"));
        Assert.Equal(new[] { "b", "d", "c", "a" }, Open().Rows("prs", known));
    }

    [Fact]
    public void MovingStopsAtTheEdges()
    {
        var layout = Open();
        var known = new[] { "a", "b", "c" };
        Assert.False(SidebarLayout.CanMove(known, "a", -1));
        Assert.False(SidebarLayout.CanMove(known, "c", 1));
        Assert.False(SidebarLayout.CanMove(known, "x", 1));
        Assert.False(layout.MoveRow("prs", known, known, "a", -1));
        Assert.False(layout.MoveRow("prs", known, known, "c", 1));
        Assert.False(layout.IsCustomised);
        Assert.True(layout.MoveRow("prs", known, known, "c", -1));
        Assert.Equal(new[] { "a", "c", "b" }, layout.Rows("prs", known));
    }

    [Fact]
    public void HiddenRowsKeepTheirPlaceWhenVisibleOnesMove()
    {
        var layout = Open();
        var known = new[] { "a", "b", "c", "d" };
        layout.SetHidden("b", true);
        Assert.True(layout.MoveRow("prs", known, layout.VisibleRows("prs", known), "a", 1));
        Assert.Equal(new[] { "c", "a", "d" }, layout.VisibleRows("prs", known));
        Assert.Equal(new[] { "c", "b", "a", "d" }, layout.Rows("prs", known));
    }

    [Fact]
    public void SectionsMoveButTheTopOneStays()
    {
        var layout = Open();
        Assert.True(layout.DropSection(Sections, Sections, "code", "prs"));
        Assert.Equal(new[] { "code", "prs", "issues" }, layout.Sections(Sections));
        Assert.True(layout.MoveSection(Sections, layout.Sections(Sections), "code", 1));
        Assert.Equal(new[] { "prs", "code", "issues" }, layout.Sections(Sections));
        Assert.False(layout.MoveSection(Sections, layout.Sections(Sections), "issues", 1));
        var withTop = new[] { "top", "prs", "issues", "code" };
        Assert.False(layout.DropSection(withTop, withTop, "top", "code"));
        Assert.False(layout.DropSection(withTop, withTop, "code", "top"));
        layout.SetSectionHidden("top", true);
        Assert.False(layout.IsSectionHidden("top"));
        Assert.False(layout.HasHidden);
    }

    [Fact]
    public void RenamingToEmptyOrTheOriginalNameClearsIt()
    {
        var layout = Open();
        layout.Rename("prs/mine", "  My work ", "Created by me");
        Assert.Equal("My work", layout.Name("prs/mine", "Created by me"));
        Assert.True(layout.IsRenamed("prs/mine"));
        Assert.Equal("My work", Open().Name("prs/mine", "Created by me"));
        layout.Rename("prs/mine", "   ", "Created by me");
        Assert.False(layout.IsRenamed("prs/mine"));
        layout.Rename("prs/mine", "Other", "Created by me");
        layout.Rename("prs/mine", "Created by me", "Created by me");
        Assert.False(layout.IsRenamed("prs/mine"));
        layout.Rename("prs/mine", "Other", "Created by me");
        layout.ResetName("prs/mine");
        Assert.Equal("Created by me", layout.Name("prs/mine", "Created by me"));
        Assert.False(layout.IsCustomised);
        Assert.False(Open().IsCustomised);
    }

    [Fact]
    public void EverythingCanBeHiddenAndShownAgain()
    {
        var layout = Open();
        foreach (var id in GitHub) layout.SetHidden(id, true);
        foreach (var section in Sections) layout.SetSectionHidden(section, true);
        Assert.Empty(layout.VisibleRows("prs", GitHub));
        Assert.Empty(layout.VisibleSections(Sections));
        var reopened = Open();
        Assert.True(reopened.HasHidden);
        Assert.Empty(reopened.VisibleRows("prs", GitHub));
        reopened.ShowAll();
        Assert.False(reopened.HasHidden);
        Assert.Equal(GitHub, Open().VisibleRows("prs", GitHub));
        Assert.Equal(Sections, Open().VisibleSections(Sections));
    }

    [Fact]
    public void ResetClearsCustomisationButKeepsCollapsedSectionsAndTheRail()
    {
        var layout = Open();
        layout.DropRow("prs", GitHub, GitHub, "stacks", "prs/mine");
        layout.DropSection(Sections, Sections, "code", "prs");
        layout.Rename("stacks", "Piles", "Stacks");
        layout.SetHidden("prs/mentioned", true);
        layout.SetSectionHidden("issues", true);
        layout.SetExpanded("prs", false);
        layout.Rail = true;
        Assert.True(layout.IsCustomised);
        layout.Reset();
        foreach (var current in new[] { layout, Open() })
        {
            Assert.False(current.IsCustomised);
            Assert.Equal(GitHub, current.VisibleRows("prs", GitHub));
            Assert.Equal(Sections, current.VisibleSections(Sections));
            Assert.Equal("Stacks", current.Name("stacks", "Stacks"));
            Assert.False(current.IsExpanded("prs", true));
            Assert.True(current.Rail);
        }
    }

    [Fact]
    public void CollapsedSectionsFallBackUntilStored()
    {
        var layout = Open();
        Assert.True(layout.IsExpanded("prs", true));
        Assert.False(layout.IsExpanded("issues", false));
        layout.SetExpanded("issues", true);
        Assert.True(Open().IsExpanded("issues", false));
        Assert.False(layout.IsCustomised);
    }

    [Theory]
    [InlineData("{\"sidebar.order\":\"nope\",\"sidebar.names\":[1,2],\"sidebar.groupOrder\":{\"a\":1},\"sidebar.hidden\":7,\"sidebar.hiddenGroups\":\"prs\",\"sidebar.expanded\":[true],\"sidebar.rail\":\"yes\"}")]
    [InlineData("{\"sidebar.order\":{\"prs\":[1,2]},\"sidebar.names\":{\"stacks\":5},\"sidebar.groupOrder\":[1],\"sidebar.hidden\":[{}],\"sidebar.hiddenGroups\":[[]],\"sidebar.expanded\":{\"prs\":\"no\"},\"sidebar.rail\":1}")]
    [InlineData("{\"sidebar.order\":{\"prs\":null,\"code\":[null,\"\"]},\"sidebar.names\":{\"stacks\":null,\"prs/mine\":\" \"},\"sidebar.groupOrder\":[null],\"sidebar.hidden\":null,\"sidebar.hiddenGroups\":[\"\"],\"sidebar.expanded\":null,\"sidebar.rail\":null}")]
    [InlineData("not json")]
    public void BrokenStorageGivesTheDefaultSidebar(string stored)
    {
        File.WriteAllText(FilePath, stored);
        var layout = Open();
        Assert.False(layout.IsCustomised);
        Assert.Equal(GitHub, layout.VisibleRows("prs", GitHub));
        Assert.Equal(Sections, layout.VisibleSections(Sections));
        Assert.Equal("Stacks", layout.Name("stacks", "Stacks"));
        Assert.True(layout.IsExpanded("prs", true));
        Assert.False(layout.Rail);
        layout.SetHidden("stacks", true);
        Assert.True(Open().IsHidden("stacks"));
    }

    [Fact]
    public void RepeatedIdsInStorageAreReadOnce()
    {
        File.WriteAllText(FilePath, "{\"sidebar.order\":{\"prs\":[\"stacks\",\"prs/mine\",\"stacks\"]}}");
        var rows = Open().Rows("prs", GitHub);
        Assert.Equal(GitHub.Length, rows.Count);
        Assert.Equal(new[] { "stacks", "prs/mine", "prs/reviewRequested" }, rows.Take(3));
    }

    [Fact]
    public void SwitchingProviderKeepsTheOtherProvidersRows()
    {
        var layout = Open();
        layout.DropRow("prs", GitHub, GitHub, "stacks", "prs/reviewRequested");
        layout.SetHidden("prs/mentioned", true);
        layout.Rename("stacks", "Piles", "Stacks");
        Assert.Equal(GitLab, layout.VisibleRows("prs", GitLab));
        layout.DropRow("prs", GitLab, layout.VisibleRows("prs", GitLab), "prs/byProject", "prs/reviewRequested");
        Assert.Equal(new[] { "prs/byProject", "prs/reviewRequested", "prs/mine" }, layout.Rows("prs", GitLab));
        var back = Open();
        Assert.Equal("stacks", back.Rows("prs", GitHub)[0]);
        Assert.Equal(GitHub.Length, back.Rows("prs", GitHub).Count);
        Assert.True(back.IsHidden("prs/mentioned"));
        Assert.Equal("Piles", back.Name("stacks", "Stacks"));
    }

    [Fact]
    public void UnknownIdsKeepTheirOrderInStorage()
    {
        File.WriteAllText(FilePath, "{\"sidebar.order\":{\"prs\":[\"prs/all\",\"b\",\"pipelines\",\"a\"]},\"sidebar.groupOrder\":[\"jira\",\"code\",\"prs\"],\"sidebar.hidden\":[\"focus\"]}");
        var layout = Open();
        var known = new[] { "a", "b" };
        Assert.Equal(new[] { "b", "a" }, layout.Rows("prs", known));
        layout.DropRow("prs", known, layout.Rows("prs", known), "a", "b");
        layout.DropSection(Sections, layout.Sections(Sections), "issues", "code");
        layout.SetHidden("a", true);
        layout.SetHidden("a", false);
        var later = Open();
        Assert.Equal(new[] { "prs/all", "a", "pipelines", "b" }, later.Rows("prs", new[] { "a", "b", "pipelines", "prs/all" }));
        Assert.Equal(new[] { "jira", "issues", "code", "prs" }, later.Sections(new[] { "prs", "issues", "code", "jira" }));
        Assert.True(later.IsHidden("focus"));
    }

    [Fact]
    public void ARowAddedInALaterVersionFollowsThePlacedOnes()
    {
        var layout = Open();
        var old = new[] { "a", "b", "c" };
        layout.DropRow("prs", old, old, "c", "a");
        var newer = new[] { "a", "new", "b", "c" };
        Assert.Equal(new[] { "c", "a", "b", "new" }, Open().Rows("prs", newer));
        Assert.Equal(newer, Open().Rows("code", newer));
    }

    [Fact]
    public void PreviewIsNeverStored()
    {
        var layout = Open();
        layout.Rename("stacks", "Piles", "Stacks");
        var before = File.ReadAllText(FilePath);
        layout.BeginPreview();
        Assert.False(layout.IsCustomised);
        layout.SetHidden("stacks", true);
        layout.DropSection(Sections, Sections, "code", "prs");
        layout.SetExpanded("issues", true);
        layout.Rail = true;
        layout.Reset();
        Assert.Equal(before, File.ReadAllText(FilePath));
        layout.EndPreview();
        Assert.False(layout.Rail);
        Assert.False(layout.IsExpanded("issues", false));
        Assert.Equal("Piles", layout.Name("stacks", "Stacks"));
    }

    [Fact]
    public void ChangesAreAnnounced()
    {
        var layout = Open();
        var count = 0;
        layout.Changed += () => count++;
        layout.SetHidden("stacks", true);
        layout.SetHidden("stacks", true);
        layout.Rail = true;
        layout.Rail = true;
        Assert.Equal(2, count);
    }
}

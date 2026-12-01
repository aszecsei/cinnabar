using Cinnabar.Editor.Content;

namespace Cinnabar.Editor.Tests;

/// <summary>New Fume's frames setting from the OpenVDB files that the author picks (see docs/content/kinds/fumes.md#new-fume).</summary>
public sealed class FumeFramesTests
{
    static readonly string Folder = Path.Combine(Path.GetTempPath(), "fumes");

    static string[] Files(params string[] names) => [.. names.Select(n => Path.Combine(Folder, n))];

    [Fact]
    public void ASequenceBecomesItsPatternAndItsFirstAndLastNumbers()
    {
        var frames = FumeFrames.Find(Files("smoke/smoke_0003.vdb", "smoke/smoke_0001.vdb", "smoke/smoke_0002.vdb"), Folder);
        Assert.Null(frames.Error);
        Assert.Equal("smoke/smoke_####.vdb 1 3", frames.Frames);
        Assert.Equal("smoke", frames.Name);
    }

    [Fact]
    public void TheNumberIsTheLastRunOfDigits()
    {
        var frames = FumeFrames.Find(Files("fire2.v1.0099.vdb", "fire2.v1.0100.vdb"), Folder);
        Assert.Null(frames.Error);
        Assert.Equal("fire2.v1.####.vdb 99 100", frames.Frames);
        Assert.Equal("fire2.v1", frames.Name);
    }

    [Fact]
    public void OneFileIsAStill()
    {
        var frames = FumeFrames.Find(Files("dust_shaft.vdb"), Folder);
        Assert.Null(frames.Error);
        Assert.Equal("dust_shaft.vdb", frames.Frames);
        Assert.Equal("dust_shaft", frames.Name);
    }

    [Theory]
    [InlineData("a_0001.vdb", "a_0003.vdb")]
    [InlineData("a_1.vdb", "a_02.vdb")]
    [InlineData("a_0001.vdb", "b_0002.vdb")]
    [InlineData("x/a_0001.vdb", "y/a_0002.vdb")]
    [InlineData("a_0001.vdb", "a_0002.exr")]
    public void FilesThatAreNotOneSequenceAreAnError(string first, string second)
    {
        var frames = FumeFrames.Find(Files(first, second), Folder);
        Assert.NotNull(frames.Error);
    }

    [Fact]
    public void FilesOutsideTheFolderAreAnError()
    {
        var outside = Path.Combine(Path.GetTempPath(), "elsewhere", "a_0001.vdb");
        Assert.NotNull(FumeFrames.Find([outside], Folder).Error);
    }
}

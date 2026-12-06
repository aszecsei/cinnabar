using Cinnabar.Editor.Link.Protocol;
using Cinnabar.Editor.Panels;

namespace Cinnabar.Editor.Tests;

/// <summary>The Resource Monitor's rows from a host's stats, without a host.</summary>
public sealed class ResourceMonitorTests
{
    [Fact]
    public void ARareHeapUserKeepsItsOperationsAFrame()
    {
        // 3 operations in an interval of 15 frames are 0.2 a frame, not 0.
        var h = ProfilerTests.Host() with { Heap = [new HeapUse(HeapUser.Physics, 3, 96)] };
        Assert.Equal([("Heap a frame", "0.2 ops, 6 B"), ("    Physics", "0.2 ops, 6 B")], ResourceMonitorView.HeapRows(h));
    }

    [Fact]
    public void OneOfAThingIsSingular()
    {
        var h = ProfilerTests.Host() with
        {
            SceneMemories = [new SceneMemoryBytes(0, 1800)],
            HeapMemory = 2048,
            ResourceMemory = 1024,
            BufferHeapFreeRanges = 1,
            BufferHeapLargestFree = 1024,
            TextureHeapFreeRanges = 0,
        };
        Assert.Equal([("Scene memory", "1.8 KB in 1 scene"), ("    Slot 0", "1.8 KB")], ResourceMonitorView.SceneMemoryRows(h));
        Assert.Equal(
            [("Resource heaps", "1 KB / 2 KB"), ("Buffer heaps free", "1 range, largest 1 KB"), ("Texture heaps free", "none")],
            ResourceMonitorView.HeapMemoryRows(h));
    }
}

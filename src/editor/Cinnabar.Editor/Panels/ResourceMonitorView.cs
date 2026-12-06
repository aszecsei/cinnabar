using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Cinnabar.Editor.Model;

namespace Cinnabar.Editor.Panels;

/// <summary>
/// The resource monitor (see docs/editor/shell-and-panels.md#resource-monitor): the frame times of the last minute as a graph, the
/// host's memory and GPU resources, and the world's entities and the scripts' memory by module. The host and the game
/// send their stats four times a second while the link is up. A click on the graph captures that interval's worst frame
/// in the profiler.
/// </summary>
public sealed class ResourceMonitorView : Grid
{
    readonly ResourceStats _stats;
    readonly FrameGraph _graph;
    readonly TextBlock _frames = new() { Classes = { "dim" } };
    readonly Grid _host = Table();
    readonly Grid _game = Table();
    readonly Grid _modules = Table();
    readonly Grid _contexts = Table();
    readonly TextBlock _empty = new()
    {
        Text = "Frame times, memory and GPU resources appear here while the host is linked.",
        Classes = { "empty" },
        HorizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment = VerticalAlignment.Center,
    };

    public ResourceMonitorView(ResourceStats stats, Action<ulong>? capture = null)
    {
        _stats = stats;
        _graph = new FrameGraph(stats, capture) { Height = 110, MinWidth = 240 };
        // The tables take what their rows need, and the graph the rest.
        ColumnDefinitions = new ColumnDefinitions("*,Auto,Auto,Auto,Auto");
        Margin = new Thickness(8);
        var frames = new StackPanel { Spacing = 4, Children = { Heading("Frame times"), _graph, _frames } };
        AddColumn(frames, 0);
        AddColumn(new ScrollViewer { Content = new StackPanel { Spacing = 4, Children = { Heading("Host"), _host } } }, 1);
        AddColumn(new ScrollViewer { Content = new StackPanel { Spacing = 4, Children = { Heading("World"), _game } } }, 2);
        AddColumn(new ScrollViewer { Content = new StackPanel { Spacing = 4, Children = { Heading("Script memory by module"), _modules } } }, 3);
        AddColumn(new ScrollViewer { Content = new StackPanel { Spacing = 4, Children = { Heading("Input contexts"), _contexts } } }, 4);
        Children.Add(_empty);
        SetColumnSpan(_empty, 5);
        new ViewSubscriptions(this, attached: Show)
            .Add(() => _stats.Changed += Show, () => _stats.Changed -= Show);
    }

    void AddColumn(Control control, int column)
    {
        control.Margin = new Thickness(0, 0, 16, 0);
        SetColumn(control, column);
        Children.Add(control);
    }

    static TextBlock Heading(string text) => new() { Text = text, FontWeight = FontWeight.SemiBold };

    static Grid Table() => new() { ColumnDefinitions = new ColumnDefinitions("Auto,Auto") };

    void Show()
    {
        _empty.IsVisible = _stats.Host == null && _stats.Game == null;
        _graph.InvalidateVisual();
        // Without a host or a game, the last one's numbers go: they would show under the message as if they were now.
        if (_stats.Host == null)
        {
            _frames.Text = "";
            Rows(_host, []);
        }
        if (_stats.Game == null)
        {
            Rows(_game, []);
            Rows(_modules, []);
            Rows(_contexts, []);
        }
        if (_stats.Host is { } h)
        {
            var fps = h.Interval > 0 ? h.Frames / h.Interval : 0;
            var last = _stats.History.LastOrDefault();
            _frames.Text = last.Profiled
                ? $"{fps:0} fps   ·   frame {h.FrameMsAverage:0.0} ms, longest {h.FrameMsMax:0.0} ms   ·   CPU {last.CpuMs:0.0} ms   ·   GPU {last.GpuMs:0.0} ms   ·   wait {last.WaitMs:0.0} ms"
                : $"{fps:0} fps   ·   frame {h.FrameMsAverage:0.0} ms, longest {h.FrameMsMax:0.0} ms   ·   work {h.WorkMsAverage:0.0} ms";
            Rows(_host,
            [
                // The process's: a leak of any memory, the heap's included, shows here.
                ("Private memory", ResourceStats.Bytes(h.PrivateBytes)),
                // What no row below counts: the heap, the threads' temporary memory, the driver and the stacks
                // (see docs/core/jobs-and-memory.md#measuring-memory).
                ("Uncounted memory", ResourceStats.Bytes(h.UncountedBytes)),
                ("Permanent memory", ResourceStats.Bytes(h.PermanentBytes)),
                ("Level memory", ResourceStats.Bytes(h.LevelBytes)),
                .. SceneMemoryRows(h),
                ("Frame memory, most", ResourceStats.Bytes(h.FrameBytesMax)),
                .. FrameSiteRows(h),
                ("Temp memory, most", ResourceStats.Bytes(h.TempBytesMax)),
                ("Fiber scratch", $"{ResourceStats.Bytes(h.ScratchBytes)}, most {ResourceStats.Bytes(h.ScratchBytesMax)}"),
                ("Game reservations", $"{ResourceStats.Bytes(h.ReservedCommittedBytes)} of {ResourceStats.Bytes(h.ReservedBytes)}"),
                .. HeapRows(h),
                ("Upload ring, most", ResourceStats.Bytes(h.UploadBytesMax)),
                ("Video memory", h.VideoMemoryBudget > 0 ? $"{ResourceStats.Bytes(h.VideoMemoryUsed)} / {ResourceStats.Bytes(h.VideoMemoryBudget)}" : "unknown"),
                ("Buffers", $"{h.Buffers:N0}"),
                ("Textures", $"{h.Textures:N0}"),
                ("Pipelines", $"{h.Pipelines:N0}"),
                ("Samplers", $"{h.Samplers:N0}"),
                ("Acceleration structures", $"{h.Accels:N0}"),
                // The bottom-level structures' memory, and before their compaction.
                .. AccelMemoryRows(h),
                // The resources' part of the heaps that the backend places them in.
                .. HeapMemoryRows(h),
            ]);
        }
        if (_stats.Game is { } g)
        {
            var modules = g.Modules.Aggregate(0UL, (sum, m) => sum + m.Bytes);
            Rows(_game,
            [
                ("Entities", $"{g.Entities:N0}"),
                ("Archetypes", $"{g.Archetypes:N0}"),
                ("Camera draws", $"{g.EarlyItems + g.LateItems:N0} ({g.LateItems:N0} late)"),
                ("Draws hidden", $"{g.HiddenItems:N0}"),
                ("Instances drawn", $"{g.EarlyInstances + g.LateInstances:N0} ({g.LateInstances:N0} late)"),
                ("Instances hidden", $"{g.HiddenInstances:N0}"),
                // The walk of the meshlets' hierarchy: the meshlets that the amplification shaders test, of every level's.
                ("Meshlets tested", $"{g.SelectedMeshlets:N0} / {g.HierarchyMeshlets:N0}"),
                // With the viewport's shading stats: the forward pass's 2x2 quads, and the share of their lanes that cover a pixel.
                .. ShadingRows(g),
                // The virtual shadow map's pages, while a frame draws one: those it asked for, those it got and those it had no room for, those the pool held, those it drew and those that left for them, and the pool's fill.
                .. VirtualShadowRows(g),
                // The shadow atlas's cache, while it holds a light: its lights, and the slots that the frame copied from it and drew into it, with those that a dynamic caster's report drew.
                .. AtlasCacheRows(g),
                // The pool of mesh pages, while a paged mesh is resident: the pages in it of its slots, those that views wait for, and what the frames copy in a second.
                .. MeshPageRows(g),
                // The pool of virtual texture pages, while a virtual texture is resident, and the video memory against the budget that the OS gives the game.
                .. TexturePageRows(g),
                // The assets that are resident, the memory that they take, and what the policy unloaded and streamed finer or coarser.
                .. ResidencyRows(g),
                // The scenes that stream in, while one loads: how many, and the entities that the last frame made and gave their components.
                .. SceneLoadRows(g),
                // The split cascades' tables: the probes that rays reached of each cascade's slots, and the keys that found no room.
                .. g.GiCascades.Select((c, k) => ($"GI cascade {k} probes", c.Dropped > 0 ? $"{c.Active:N0} / {c.Slots:N0}, {c.Dropped:N0} dropped" : $"{c.Active:N0} / {c.Slots:N0}")),
                // The reflections: while the quality has the probes, the probes, the slots whose probe has a cube and the faces captured, and their memory.
                .. ReflectionProbeRows(g),
                // The pool of fume frames, once a fume renderer asks for a sequence: the frames in it, and the bytes that they take of it;
                // and the lights' shadow views of the fumes, while there are some.
                .. FumeRows(g),
                ("Behaviours", $"{g.Behaviours:N0}"),
                ("Script memory", ResourceStats.Bytes(g.ScriptBytes)),
                ("Engine's part", ResourceStats.Bytes(g.ScriptBytes - Math.Min(modules, g.ScriptBytes))),
            ]);
            Rows(_modules, [.. g.Modules.OrderByDescending(m => m.Bytes).Select(m => (m.Name, ResourceStats.Bytes(m.Bytes)))]);
            Rows(_contexts, [.. InputContextRows(g)]);
        }
    }

    // The input contexts' pushes, the top first, and the default under them (see docs/core/input.md#contexts).
    internal static IEnumerable<(string Name, string Value)> InputContextRows(Link.Protocol.GameStats g)
    {
        foreach (var c in g.InputContexts)
        {
            yield return (c.Name, $"{c.Pusher}, {Pads(c.Players)}");
        }
        yield return ("default", "every action");
    }

    // The pads whose stacks a push is on, from a bit each from pad 1's.
    internal static string Pads(byte players) => players == 0b1111
        ? "every pad"
        : (players & (players - 1)) == 0
            ? $"pad {System.Numerics.BitOperations.TrailingZeroCount(players) + 1}"
            : "pads " + string.Join(", ", Enumerable.Range(0, 4).Where(i => (players & (1 << i)) != 0).Select(i => i + 1));

    // The virtual shadow map's rows, none without one (see docs/rendering/lighting-and-shadows.md#virtual-shadow-maps).
    internal static IEnumerable<(string Name, string Value)> VirtualShadowRows(Link.Protocol.GameStats g)
    {
        if (g.VirtualPagesCapacity > 0)
        {
            yield return ("Shadow pages requested", $"{g.VirtualPagesRequested:N0}");
            yield return ("Shadow pages allocated", $"{g.VirtualPagesAllocated:N0}");
            yield return ("Shadow pages missed", $"{g.VirtualPagesMissed:N0}");
            yield return ("Shadow pages cached", $"{g.VirtualPagesCached:N0}");
            yield return ("Shadow pages drawn", $"{g.VirtualPagesDrawn:N0}");
            yield return ("Shadow pages evicted", $"{g.VirtualPagesEvicted:N0}");
            // The pages that streaming drew again, and those that wait for their turn (see docs/rendering/lighting-and-shadows.md#streaming).
            yield return ("Shadow pages streamed", g.VirtualPagesWaiting > 0 ? $"{g.VirtualPagesStreamed:N0}, {g.VirtualPagesWaiting:N0} waiting" : $"{g.VirtualPagesStreamed:N0}");
            // The pages that the casters that changed drew again or let go, and the levels that drew whole past the limit (see docs/rendering/lighting-and-shadows.md#caching).
            yield return ("Shadow pages invalidated", g.VirtualLevelsInvalidated > 0 ? $"{g.VirtualPagesInvalidated:N0}, {g.VirtualLevelsInvalidated:N0} whole levels" : $"{g.VirtualPagesInvalidated:N0}");
            yield return ("Shadow page pool", $"{g.VirtualPagesResident:N0} / {g.VirtualPagesCapacity:N0} ({g.VirtualPagesResident * 100.0 / g.VirtualPagesCapacity:0}% full)");
        }
    }

    // The shadow atlas's cache's rows, none while it holds no light (see docs/rendering/lighting-and-shadows.md#cached-shadow-maps).
    internal static IEnumerable<(string Name, string Value)> AtlasCacheRows(Link.Protocol.GameStats g)
    {
        if (g.AtlasCacheLights > 0)
        {
            yield return ("Cached shadow lights", $"{g.AtlasCacheLights:N0}");
            yield return ("Shadow slots copied", $"{g.AtlasCacheCopied:N0}");
            yield return ("Shadow slots drawn", g.AtlasCacheRefreshed > 0 ? $"{g.AtlasCacheDrawn:N0}, {g.AtlasCacheRefreshed:N0} refreshed" : $"{g.AtlasCacheDrawn:N0}");
        }
    }

    // The pool of mesh pages' rows, none without a paged mesh (see docs/rendering/assets.md#mesh-pages). A page is 128 KiB.
    internal static IEnumerable<(string Name, string Value)> MeshPageRows(Link.Protocol.GameStats g)
    {
        if (g.MeshPagesCapacity > 0)
        {
            const ulong PageBytes = 128 * 1024;
            yield return ("Mesh pages resident", $"{g.MeshPagesResident:N0} / {g.MeshPagesCapacity:N0} ({g.MeshPagesResident * 100.0 / g.MeshPagesCapacity:0}% full)");
            yield return ("Mesh page pool", $"{ResourceStats.Bytes(g.MeshPagesResident * PageBytes)} / {ResourceStats.Bytes(g.MeshPagesCapacity * PageBytes)}");
            yield return ("Mesh pages pending", $"{g.MeshPagesPending:N0}");
            yield return ("Mesh pages streamed", $"{ResourceStats.Bytes(g.MeshPagesStreamedBytes)} / s");
        }
    }

    // The pool of virtual texture pages' rows, none without a virtual texture (see docs/rendering/assets.md#virtual-textures), and the video memory that the game uses of its budget, when the device says.
    internal static IEnumerable<(string Name, string Value)> TexturePageRows(Link.Protocol.GameStats g)
    {
        if (g.TexturePagesCapacity > 0)
        {
            yield return ("Texture pages resident", $"{g.TexturePagesResident:N0} / {g.TexturePagesCapacity:N0} ({g.TexturePagesResident * 100.0 / g.TexturePagesCapacity:0}% full)");
            yield return ("Texture page pool", ResourceStats.Bytes(g.TexturePoolBytes));
            yield return ("Texture pages pending", $"{g.TexturePagesPending:N0}");
            yield return ("Texture pages streamed", $"{ResourceStats.Bytes(g.TextureStreamedBytes)} / s");
        }
        if (g.VideoMemoryBudget > 0)
        {
            yield return ("Video memory", $"{ResourceStats.Bytes(g.VideoMemoryUsed)} / {ResourceStats.Bytes(g.VideoMemoryBudget)}");
        }
    }

    // The resident assets' rows, none while nothing is resident (see docs/rendering/assets.md#gpu-residency).
    internal static IEnumerable<(string Name, string Value)> ResidencyRows(Link.Protocol.GameStats g)
    {
        if (g.AssetsResident > 0 || g.AssetsUnloaded > 0)
        {
            yield return ("Resident assets", $"{g.AssetsResident:N0}");
            yield return ("Resident asset memory", ResourceStats.Bytes(g.ResidentBytes));
            yield return ("Assets unloaded", $"{g.AssetsUnloaded:N0}");
            yield return ("Texture mips streamed", $"{g.TextureMipsStreamed:N0}");
        }
    }

    // The scene streaming's rows, none while no scene loads (see docs/world/streaming.md#budgets).
    internal static IEnumerable<(string Name, string Value)> SceneLoadRows(Link.Protocol.GameStats g)
    {
        if (g.ScenesLoading > 0 || g.SceneEntitiesSpawned > 0 || g.SceneEntitiesFilled > 0)
        {
            yield return ("Scenes loading", $"{g.ScenesLoading:N0}");
            yield return ("Scene entities spawned", $"{g.SceneEntitiesSpawned:N0}");
            yield return ("Scene entities filled", $"{g.SceneEntitiesFilled:N0}");
        }
    }

    // The shading's row, none while the viewport's shading stats are off: the forward pass's quads with the share of their
    // lanes that cover a pixel (see docs/rendering/lighting-and-shadows.md#quad-overdraw).
    internal static IEnumerable<(string Name, string Value)> ShadingRows(Link.Protocol.GameStats g)
    {
        if (g.ForwardQuads > 0)
        {
            yield return ("Forward quads", $"{g.ForwardQuads:N0} ({g.ForwardPixels * 100.0 / (4.0 * g.ForwardQuads):0}% covered)");
        }
    }

    // The reflections' rows, none without them (see docs/rendering/lighting-and-shadows.md#reflection-probes): the probes in
    // the frame, the slots whose probe has a cube of the level's, and the faces that the frame captured, while the
    // quality has the probes, and the memory that the reflections keep between frames.
    internal static IEnumerable<(string Name, string Value)> ReflectionProbeRows(Link.Protocol.GameStats g)
    {
        if (g.ReflectionProbeCapacity > 0)
        {
            yield return ("Reflection probes", $"{g.ReflectionProbes:N0}");
            yield return ("Reflection probe slots", $"{g.ReflectionProbeSlots:N0} / {g.ReflectionProbeCapacity:N0}");
            yield return ("Reflection probe faces", $"{g.ReflectionProbeFaces:N0}");
        }
        if (g.ReflectionMemory > 0)
        {
            yield return ("Reflection memory", ResourceStats.Bytes(g.ReflectionMemory));
        }
    }

    // The pool of fume frames' rows, none before a frame takes a range of it (see docs/rendering/fumes.md#the-pool-and-the-stream):
    // the frames that are resident, the bytes that they take of the pool, the frames that the renderers asked for and that
    // are not resident, the renderers that drew an earlier frame or none, the bytes a second that streamed into it, and the
    // views whose march ran in the last frame.
    internal static IEnumerable<(string Name, string Value)> FumeRows(Link.Protocol.GameStats g)
    {
        if (g.FumePoolCapacity > 0)
        {
            yield return ("Fume frames resident", $"{g.FumeFrames:N0}");
            yield return ("Fume pool", $"{ResourceStats.Bytes(g.FumePoolBytes)} / {ResourceStats.Bytes(g.FumePoolCapacity)} ({g.FumePoolBytes * 100.0 / g.FumePoolCapacity:0}% full)");
            yield return ("Fume frames wanted", $"{g.FumeFramesWanted:N0}");
            yield return ("Fume renderers late", $"{g.FumeLate:N0}");
            yield return ("Fume frames streamed", $"{ResourceStats.Bytes(g.FumeStreamedBytes)} / s");
            yield return ("Fume views marched", $"{g.FumeViews:N0} in the last frame");
        }
        // The shadow views (see docs/rendering/fumes.md#shadows): those whose light reads them and those that wait for their first
        // march, those that marched in the last frame, and how many frames old the oldest's texels are.
        if (g.FumeShadowViews > 0)
        {
            yield return ("Fume shadow views", $"{g.FumeShadowViews:N0} ({g.FumeShadowReady:N0} ready, {g.FumeShadowPending:N0} pending)");
            yield return ("Fume shadow marches", $"{g.FumeShadowMarched:N0} a frame, the oldest {g.FumeShadowWait:N0} frames old");
        }
    }

    // The open scene memories' bytes in use, and the largest of them by slot, none without a scene (see
    // docs/core/jobs-and-memory.md#scene-memory).
    internal static IEnumerable<(string Name, string Value)> SceneMemoryRows(Link.Protocol.HostStats h)
    {
        const int shown = 8;
        if (h.SceneMemories.Length == 0)
        {
            yield break;
        }
        var total = h.SceneMemories.Aggregate(0UL, (sum, m) => sum + m.Bytes);
        var scenes = h.SceneMemories.Length == 1 ? "scene" : "scenes";
        yield return ("Scene memory", $"{ResourceStats.Bytes(total)} in {h.SceneMemories.Length:N0} {scenes}");
        var largest = h.SceneMemories.OrderByDescending(m => m.Bytes).ToArray();
        foreach (var m in largest.Take(shown))
        {
            yield return ($"    Slot {m.Slot}", ResourceStats.Bytes(m.Bytes));
        }
        if (largest.Length > shown)
        {
            var rest = largest.Skip(shown).Aggregate(0UL, (sum, m) => sum + m.Bytes);
            yield return ($"    {largest.Length - shown:N0} more", ResourceStats.Bytes(rest));
        }
    }

    // The call sites that took the most of the frame that used the most, each with its allocations, none in a build
    // without the counts (see docs/core/jobs-and-memory.md#measuring-memory).
    internal static IEnumerable<(string Name, string Value)> FrameSiteRows(Link.Protocol.HostStats h) =>
        h.FrameSites.Select(s => (
            s.File.Length == 0 ? "    Other sites" : $"    {s.Procedure}, {System.IO.Path.GetFileName(s.File)}:{s.Line}",
            $"{ResourceStats.Bytes(s.Bytes)} in {s.Count:N0}"));

    // The operations on the host's heap and the bytes that they asked for, each for a frame of the interval, then each
    // user's, the most operations first, none in a build without the counts (see docs/core/jobs-and-memory.md#measuring-memory).
    internal static IEnumerable<(string Name, string Value)> HeapRows(Link.Protocol.HostStats h)
    {
        if (h.Heap.Length == 0)
        {
            yield break;
        }
        var frames = Math.Max(h.Frames, 1u);
        string PerFrame(ulong ops, ulong bytes) => $"{Rate(ops / (double)frames)} ops, {ResourceStats.Bytes(bytes / frames)}";
        yield return ("Heap a frame", PerFrame(h.Heap.Aggregate(0UL, (sum, u) => sum + u.Ops), h.Heap.Aggregate(0UL, (sum, u) => sum + u.Bytes)));
        foreach (var u in h.Heap.OrderByDescending(u => u.Ops))
        {
            yield return ($"    {u.User}", PerFrame(u.Ops, u.Bytes));
        }
    }

    // The bottom-level acceleration structures' memory, and in parentheses what it was before their compaction, none
    // without a structure (see docs/rendering/ray-scene.md#acceleration-structure).
    internal static IEnumerable<(string Name, string Value)> AccelMemoryRows(Link.Protocol.HostStats h)
    {
        if (h.BottomAccelMemory > 0)
        {
            var before = h.BottomAccelMemoryUncompacted > h.BottomAccelMemory ? $" ({ResourceStats.Bytes(h.BottomAccelMemoryUncompacted)} before compaction)" : "";
            yield return ("Bottom-level structures", ResourceStats.Bytes(h.BottomAccelMemory) + before);
        }
    }

    // The part of the GPU backend's resource heaps that the resources placed in them take, out of the heaps' memory, and
    // each kind's free ranges with the largest of them, none without a heap (see docs/gpu/resources-and-pipelines.md#memory).
    internal static IEnumerable<(string Name, string Value)> HeapMemoryRows(Link.Protocol.HostStats h)
    {
        if (h.HeapMemory > 0)
        {
            yield return ("Resource heaps", $"{ResourceStats.Bytes(h.ResourceMemory)} / {ResourceStats.Bytes(h.HeapMemory)}");
            yield return ("Buffer heaps free", FreeRanges(h.BufferHeapFreeRanges, h.BufferHeapLargestFree));
            yield return ("Texture heaps free", FreeRanges(h.TextureHeapFreeRanges, h.TextureHeapLargestFree));
        }
    }

    static string FreeRanges(uint ranges, ulong largest) =>
        ranges == 0 ? "none" : $"{ranges:N0} {(ranges == 1 ? "range" : "ranges")}, largest {ResourceStats.Bytes(largest)}";

    // A count for each frame. Under 10 it keeps two significant digits, so a user with a few operations in an interval
    // does not show 0.
    static string Rate(double perFrame) => perFrame >= 10 ? $"{perFrame:N0}" : $"{perFrame:G2}";

    // A table's rows are rebuilt only when their number changes, so the text updates in place four times a second.
    static void Rows(Grid table, IReadOnlyList<(string Name, string Value)> rows)
    {
        if (table.RowDefinitions.Count != rows.Count)
        {
            table.Children.Clear();
            table.RowDefinitions.Clear();
            for (var i = 0; i < rows.Count; i++)
            {
                table.RowDefinitions.Add(new RowDefinition(GridLength.Auto));
                var name = new TextBlock { Classes = { "dim" } };
                var value = new TextBlock { HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(12, 0, 0, 0) };
                SetRow(name, i);
                SetRow(value, i);
                SetColumn(value, 1);
                table.Children.Add(name);
                table.Children.Add(value);
            }
        }
        for (var i = 0; i < rows.Count; i++)
        {
            ((TextBlock)table.Children[2 * i]).Text = rows[i].Name;
            ((TextBlock)table.Children[2 * i + 1]).Text = rows[i].Value;
        }
    }
}

/// <summary>
/// The frame times of the last minute: each interval's longest frame, faint, and with the profiler its average CPU
/// time, GPU time and wait, or its average frame without. The pointer shows an interval's times, and a click asks the
/// profiler for its longest CPU frame, or its longest GPU frame when the GPU line is nearer.
/// </summary>
sealed class FrameGraph : Control
{
    static readonly IBrush Background = new SolidColorBrush(Color.FromArgb(0x60, 0x10, 0x10, 0x12));
    static readonly IBrush CpuBrush = new SolidColorBrush(Palette.Accent);
    static readonly IBrush GpuBrush = new SolidColorBrush(Color.Parse("#3FB8AF"));
    static readonly IBrush WaitBrush = new SolidColorBrush(Palette.Wait);
    static readonly IPen Cpu = new Pen(CpuBrush, 1.5);
    static readonly IPen Gpu = new Pen(GpuBrush, 1.5);
    static readonly IPen Wait = new Pen(WaitBrush, 1);
    static readonly IPen Longest = new Pen(new SolidColorBrush(Color.FromArgb(0x70, 0xE3, 0x42, 0x34)), 1);
    static readonly IPen Budget = new Pen(new SolidColorBrush(Color.FromArgb(0x50, 0xFF, 0xFF, 0xFF)), 1, new DashStyle([4, 4], 0));
    static readonly IPen Marker = new Pen(new SolidColorBrush(Color.FromArgb(0x60, 0xFF, 0xFF, 0xFF)), 1);
    static readonly Typeface Face = new("Inter");

    readonly ResourceStats _stats;
    readonly Action<ulong>? _capture;
    // The sample under the pointer, or -1.
    int _hover = -1;

    public FrameGraph(ResourceStats stats, Action<ulong>? capture)
    {
        _stats = stats;
        _capture = capture;
        if (capture != null)
        {
            Cursor = new Cursor(StandardCursorType.Hand);
        }
    }

    static FormattedText Text(string text, IBrush brush) =>
        new(text, System.Globalization.CultureInfo.InvariantCulture, FlowDirection.LeftToRight, Face, 10, brush);

    // The scale reaches the longest frame, and at least two 60 Hz frames, so a steady 16.7 ms sits in the middle.
    static double Top(FrameSample[] samples) => Math.Max(samples.Length == 0 ? 0 : samples.Max(s => s.MaxMs), 1000.0 / 30) * 1.1;

    double Step => Bounds.Width / (ResourceStats.HistoryLength - 1);

    double StartX(int count) => Bounds.Width - (count - 1) * Step;

    int SampleAt(double x, int count)
    {
        if (count == 0)
        {
            return -1;
        }
        var i = (int)Math.Round((x - StartX(count)) / Step);
        return i >= 0 && i < count ? i : -1;
    }

    protected override void OnPointerMoved(PointerEventArgs e)
    {
        base.OnPointerMoved(e);
        var hover = SampleAt(e.GetPosition(this).X, _stats.History.Count);
        if (hover != _hover)
        {
            _hover = hover;
            InvalidateVisual();
        }
    }

    protected override void OnPointerExited(PointerEventArgs e)
    {
        base.OnPointerExited(e);
        _hover = -1;
        InvalidateVisual();
    }

    protected override void OnPointerPressed(PointerPressedEventArgs e)
    {
        base.OnPointerPressed(e);
        var samples = _stats.History.ToArray();
        var position = e.GetPosition(this);
        var i = SampleAt(position.X, samples.Length);
        if (_capture == null || i < 0 || !samples[i].Profiled)
        {
            return;
        }
        var s = samples[i];
        var ms = (Bounds.Height - position.Y) / Bounds.Height * Top(samples);
        var gpuNearer = Math.Abs(ms - s.GpuMs) < Math.Abs(ms - s.CpuMs);
        var frame = gpuNearer && s.GpuWorstFrame != 0 ? s.GpuWorstFrame : s.CpuWorstFrame;
        if (frame != 0)
        {
            _capture(frame);
            e.Handled = true;
        }
    }

    public override void Render(DrawingContext context)
    {
        var size = Bounds.Size;
        context.FillRectangle(Background, new Rect(size));
        var samples = _stats.History.ToArray();
        var top = Top(samples);
        double Y(double ms) => size.Height - ms / top * size.Height;
        foreach (var (ms, label) in new[] { (1000.0 / 60, "16.7 ms"), (1000.0 / 30, "33.3 ms") })
        {
            var y = Y(ms);
            context.DrawLine(Budget, new Point(0, y), new Point(size.Width, y));
            context.DrawText(Text(label, Brushes.Gray), new Point(4, y - 13));
        }
        if (samples.Length < 2)
        {
            return;
        }
        var step = Step;
        var start = StartX(samples.Length);
        // A line has a gap where value has none, such as the GPU line before the profiler's first summary.
        void Line(IPen pen, Func<FrameSample, double?> value)
        {
            var geometry = new StreamGeometry();
            using (var g = geometry.Open())
            {
                var open = false;
                for (var i = 0; i < samples.Length; i++)
                {
                    if (value(samples[i]) is not { } v)
                    {
                        if (open)
                        {
                            g.EndFigure(false);
                        }
                        open = false;
                        continue;
                    }
                    var p = new Point(start + i * step, Y(v));
                    if (open)
                    {
                        g.LineTo(p);
                    }
                    else
                    {
                        g.BeginFigure(p, false);
                        open = true;
                    }
                }
                if (open)
                {
                    g.EndFigure(false);
                }
            }
            context.DrawGeometry(null, pen, geometry);
        }
        Line(Longest, s => s.MaxMs);
        Line(Wait, s => s.Profiled ? s.WaitMs : null);
        Line(Gpu, s => s.Profiled && s.GpuMs > 0 ? s.GpuMs : null);
        Line(Cpu, s => s.Profiled ? s.CpuMs : s.AverageMs);

        if (_hover >= 0 && _hover < samples.Length)
        {
            var s = samples[_hover];
            var x = start + _hover * step;
            context.DrawLine(Marker, new Point(x, 0), new Point(x, size.Height));
            (string, IBrush)[] lines = s.Profiled
                ? [($"longest {s.MaxMs:0.0} ms", Brushes.Gray), ($"CPU {s.CpuMs:0.0} ms", CpuBrush), ($"GPU {s.GpuMs:0.0} ms", GpuBrush), ($"wait {s.WaitMs:0.0} ms", WaitBrush)]
                : [($"longest {s.MaxMs:0.0} ms", Brushes.Gray), ($"frame {s.AverageMs:0.0} ms", CpuBrush)];
            var texts = lines.Select(l => Text(l.Item1, l.Item2)).ToArray();
            var width = texts.Max(t => t.Width) + 8;
            var left = x + 6 + width < size.Width ? x + 6 : x - 6 - width;
            context.FillRectangle(Background, new Rect(left, 4, width, texts.Length * 13 + 4));
            for (var i = 0; i < texts.Length; i++)
            {
                context.DrawText(texts[i], new Point(left + 4, 6 + i * 13));
            }
        }
    }
}

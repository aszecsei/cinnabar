using Cinnabar.Editor.Document;
using Cinnabar.Editor.Link.Cook;
using Cinnabar.Editor.Link.Protocol;
using Asset = Cinnabar.Editor.Link.Cook.Asset;
using Root = Cinnabar.Editor.Link.Cook.Root;
using Welcome = Cinnabar.Editor.Link.Cook.Welcome;
using Cinnabar.Editor.Maths;
using Cinnabar.Editor.Shell;
using Cinnabar.Editor.Tools;

namespace Cinnabar.Editor.Tests;

/// <summary>The animation graph editor, driven without a window.</summary>
public sealed class AnimationGraphEditorTests : IDisposable
{
    const string Guid = "0123456789abcdef0123456789abcdef";
    const string Survey = "00112233445566778899aabbccddeeff";
    const string Walk = "ffeeddccbbaa99887766554433221100";

    static string Graph => $"""
        animation_graph 1
        entry = idle

        param speed float 0
        param grounded bool true # set by the character
        param look trigger

        clip survey = ${Survey}
        clip walk = ${Walk}
        	event 0.5 footstep "left"

        node 1 state
        	position = [0, 0]
        	name = idle
        	motion = survey
        node 2 state
        	position = [320, 0]
        	name = move
        	motion = @10.pose
        node 3 state
        	position = [320, 200]
        	name = look
        	motion = survey

        node 10 blend_1d
        	position = [80, 120]
        	parameter = speed
        	input.0 = survey
        	at.0 = 1
        	input.1 = walk
        	at.1 = 3

        node 20 transition
        	from = idle
        	to = move
        	when = speed > 0.1 and !grounded
        node 21 transition
        	from = move
        	to = idle
        	when = speed < 0.05
        node 22 transition
        	from = move
        	to = look
        	when = look
        node 23 transition
        	from = any
        	to = look
        	when = grounded

        """.ReplaceLineEndings("\n");

    readonly TempDirectory _temp = new("animation-graph-editor");

    public void Dispose() => _temp.Dispose();

    (EditorShell Shell, AnimationGraphEditor Editor) Open(string? text = null)
    {
        var shell = TestShell.Open(_temp, null, null);
        var path = _temp.Combine("fox.animation_graph");
        File.WriteAllText(path, text ?? Graph);
        return (shell, new AnimationGraphEditor(shell, AnimationGraphDocument.Open(path, Guid).Document!));
    }

    // A shell whose index has the sample's graph, in the test's directory.
    (EditorShell Shell, Asset Asset, string Text) Fox()
    {
        var text = File.ReadAllText(Path.Combine(EditorOptions.RepositoryRoot(), "samples", "mygame", "content", "models", "fox", "fox.animation_graph"));
        var shell = TestShell.Open(_temp, null, null);
        File.WriteAllText(_temp.Combine("fox.animation_graph"), text);
        var asset = TestAssets.Make(Guid, AssetKind.AnimationGraph, "fox.animation_graph");
        shell.Assets.Apply(new Welcome(1, "dev", [new Root("game", _temp.Path)], [], [], []));
        shell.Assets.Apply(new AssetSnapshot([asset], []));
        return (shell, asset, text);
    }

    [Fact]
    public void SaveIsRefusedDuringADrag()
    {
        var (shell, asset, text) = Fox();
        using var _ = shell;
        var editor = shell.OpenAnimationGraph(asset)!;
        var save = shell.Commands.Get(EditorCommands.Save);
        var path = _temp.Combine("fox.animation_graph");
        var invalidated = 0;
        save.Changed += () => invalidated++;
        Assert.Same(editor, shell.ActiveGraphEditor);

        editor.Select([1]);
        var starts = editor.MoveStarts();
        editor.BeginMove();
        // The ribbon learns at the drag's start, before any step, on the dispatcher's next turn.
        shell.Commands.Flush();
        Assert.True(invalidated > 0);
        Assert.False(save.CanExecute);
        editor.MoveSelected(starts, new Vec2(40, 80));
        Assert.False(save.Execute());
        Assert.False(shell.SaveGraph(editor, overwrite: true));
        Assert.Equal(text, File.ReadAllText(path));

        editor.EndMove(cancel: true);
        Assert.True(save.CanExecute);
        Assert.False(editor.Document.IsDirty);
        Assert.Equal(text, File.ReadAllText(path));
        Assert.Equal(text, editor.Document.Text);

        // A drag that moves nothing ends without an entry, and Save can run again.
        editor.BeginMove();
        Assert.False(save.CanExecute);
        invalidated = 0;
        editor.EndMove();
        shell.Commands.Flush();
        Assert.True(invalidated > 0);
        Assert.True(save.CanExecute);
        Assert.False(editor.Document.IsDirty);
    }

    [Fact]
    public void ASaveDoesNotReplaceWhatAnotherProgramWroteWithoutAsking()
    {
        var (shell, asset, _) = Fox();
        using var __ = shell;
        var editor = shell.OpenAnimationGraph(asset)!;
        IGraphEditor? asked = null;
        shell.GraphOverwriteRequested += e => asked = e;
        editor.AddState(0, 0);
        File.AppendAllText(_temp.Combine("fox.animation_graph"), "# Someone's note.\n");

        Assert.False(shell.SaveGraph(editor));
        Assert.Same(editor, asked);
        Assert.True(editor.Document.IsDirty);
        Assert.Contains("Someone's note", File.ReadAllText(_temp.Combine("fox.animation_graph")));

        Assert.True(shell.SaveGraph(editor, overwrite: true));
        Assert.DoesNotContain("Someone's note", File.ReadAllText(_temp.Combine("fox.animation_graph")));
        // Now the file is the one that the document wrote.
        Assert.False(editor.Document.ChangedOnDisk);
        editor.AddState(0, 0);
        asked = null;
        Assert.True(shell.SaveGraph(editor));
        Assert.Null(asked);
    }

    [Fact]
    public void AnOpenGraphFollowsItsFile()
    {
        var (shell, asset, _) = Fox();
        using var __ = shell;
        var editor = shell.OpenAnimationGraph(asset)!;
        File.Move(_temp.Combine("fox.animation_graph"), _temp.Combine("vixen.animation_graph"));
        shell.Assets.Apply(new AssetDelta([asset with { Path = "vixen.animation_graph" }], [], [], []));
        Assert.Equal("vixen.animation_graph", editor.Document.Title);
        // The move is no change to the file.
        Assert.False(editor.Document.ChangedOnDisk);
    }

    [Fact]
    public void TheCanvasFindsStatesPinsAndTransitions()
    {
        var (shell, editor) = Open();
        using var _ = shell;
        var geometry = editor.Geometry();

        Assert.Equal([1, 2, 3, 10], geometry.Nodes.Select(n => n.Node.Id));
        Assert.Equal([20, 21, 22, 23], geometry.Transitions.Select(t => t.Node.Id));
        var move = geometry.Find(2)!;
        Assert.Equal(320, move.Bounds.X);
        Assert.Equal(new AnimationGraphHit(AnimationGraphHitKind.Node, 2), geometry.HitTest(new Vec2(400, 6)));
        // A state's whole rim starts a transition, on every side, and more of it when the view is far out, for the same reach on screen.
        var edge = move.Bounds;
        foreach (var onRim in new[] { new Vec2(edge.X - 3, edge.Y + 30), new Vec2(edge.X + edge.Width + 3, edge.Y + 30), new Vec2(edge.X + 90, edge.Y - 3), new Vec2(edge.X + 90, edge.Y + edge.Height + 3) })
        {
            Assert.Equal(new AnimationGraphHit(AnimationGraphHitKind.StateRim, 2), geometry.HitTest(onRim));
        }
        var justOutside = new Vec2(edge.X + 90, edge.Y - AnimationGraphGeometry.RimWidth - 10);
        Assert.Equal(AnimationGraphHitKind.None, geometry.HitTest(justOutside).Kind);
        Assert.Equal(new AnimationGraphHit(AnimationGraphHitKind.StateRim, 2), geometry.HitTest(justOutside, zoom: 0.25));
        Assert.Equal(new AnimationGraphHit(AnimationGraphHitKind.MotionChip, 2), geometry.HitTest(new Vec2(move.Chip.X + 5, move.Chip.Y + 5)));
        // A blend has no rim: only its foot links it.
        var blend = geometry.Find(10)!;
        Assert.Equal(new AnimationGraphHit(AnimationGraphHitKind.BlendFeed, 10), geometry.HitTest(new Vec2(blend.Feed.X + 5, blend.Feed.Y + 5)));
        Assert.Equal(new AnimationGraphHit(AnimationGraphHitKind.Node, 10), geometry.HitTest(new Vec2(blend.Bounds.X + 5, blend.Bounds.Y + 5)));
        Assert.Equal(blend.Bounds, blend.Outer);
        Assert.Equal(AnimationGraphHitKind.None, geometry.HitTest(new Vec2(-2000, 0)).Kind);

        // A tether joins the outsides of a blend and a state that plays it.
        var link = Assert.Single(geometry.Links);
        Assert.Equal((10, 2), (link.Blend, link.State));
        Assert.True(Touches(blend.Outer, link.Start));
        Assert.True(Touches(move.Outer, link.End));

        // A transition's glyph and its arrow both find it.
        var there = geometry.FindTransition(20)!;
        Assert.Equal(new AnimationGraphHit(AnimationGraphHitKind.Transition, 20), geometry.HitTest(there.Middle));
        var onArrow = there.Start!.Value + (there.Middle - there.Start.Value) * 0.1;
        Assert.Equal(new AnimationGraphHit(AnimationGraphHitKind.Transition, 20), geometry.HitTest(onArrow));

        // An arrow and the one back are apart, and each starts at its from state and ends at its to state.
        var back = geometry.FindTransition(21)!;
        Assert.True((there.Middle - back.Middle).Length > 10);
        Assert.True(there.Start!.Value.X < there.End!.Value.X);
        Assert.True(back.Start!.Value.X > back.End!.Value.X);

        // From any state, there is an arrow only to its state.
        var any = geometry.FindTransition(23)!;
        Assert.Null(any.Start);
        Assert.NotNull(any.End);

        Assert.Contains(20, geometry.InBox(there.Middle - new Vec2(1, 1), there.Middle + new Vec2(1, 1)));
        Assert.Contains(1, geometry.InBox(new Vec2(10, 10), new Vec2(20, 20)));
        Assert.NotNull(geometry.Extent());
    }

    [Theory]
    [InlineData(320, 0)]
    [InlineData(0, 200)]
    [InlineData(320, 200)]
    [InlineData(300, 90)]
    public void TheGlyphsOfArrowsBetweenTwoStatesDoNotTouchHoweverTheStatesLie(int x, int y)
    {
        var text = $"animation_graph 1\nentry = a\nnode 1 state\n\tposition = [0, 0]\n\tname = a\nnode 2 state\n\tposition = [{x}, {y}]\n\tname = b\n"
            + "node 3 transition\n\tfrom = a\n\tto = b\n\twhen = go\nnode 4 transition\n\tfrom = b\n\tto = a\n\twhen = go\nnode 5 transition\n\tfrom = a\n\tto = b\n\twhen = stop\n";
        var (shell, editor) = Open(text);
        using var _ = shell;
        var glyphs = editor.Geometry().Transitions.Select(t => t.Glyph).ToList();
        for (var i = 0; i < glyphs.Count; i++)
        {
            for (var j = i + 1; j < glyphs.Count; j++)
            {
                Assert.False(glyphs[i].Intersects(glyphs[j]), $"glyphs {i} and {j} touch: {glyphs[i]} and {glyphs[j]}");
            }
        }
    }

    // Whether a point is on a rectangle's outline.
    static bool Touches(GraphRect r, Vec2 p) =>
        r.Inflate(0.01).Contains(p) && !r.Inflate(-0.01).Contains(p);

    [Fact]
    public void NodesWithoutAPositionGetAPlaceThatIsNotWritten()
    {
        var text = "animation_graph 1\nentry = a\nnode 1 state\n\tname = a\nnode 2 state\n\tname = b\nnode 3 transition\n\tfrom = a\n\tto = nowhere\nnode 4 transition\n";
        var (shell, editor) = Open(text);
        using var _ = shell;
        var geometry = editor.Geometry();
        Assert.NotEqual(geometry.Find(1)!.Bounds.X, geometry.Find(2)!.Bounds.X);
        // A transition that names no state still has a glyph to select it by.
        Assert.Null(geometry.FindTransition(3)!.End);
        Assert.NotNull(geometry.FindTransition(3)!.Start);
        var lost = geometry.FindTransition(4)!;
        Assert.Null(lost.Start);
        Assert.Equal(new AnimationGraphHit(AnimationGraphHitKind.Transition, 4), geometry.HitTest(lost.Middle));
        Assert.False(editor.Document.IsDirty);
        Assert.Equal(text, editor.Document.Text);
    }

    [Fact]
    public void DraggingATransitionGivesItAPositionInOneUndoEntry()
    {
        var (shell, editor) = Open();
        using var _ = shell;
        editor.Select([1, 20]);
        var starts = editor.MoveStarts();
        var middle = editor.Geometry().FindTransition(20)!.Middle;
        editor.BeginMove();
        editor.MoveSelected(starts, new Vec2(10, 20));
        editor.MoveSelected(starts, new Vec2(40, 60));
        editor.EndMove();

        Assert.Equal(["Move 2 Nodes"], editor.Document.History);
        Assert.Equal((40, 60), editor.Document.Graph.Find(1)!.Position);
        var moved = editor.Geometry().FindTransition(20)!;
        Assert.Equal(Math.Round(middle.X + 40), moved.Middle.X);
        Assert.Contains("node 20 transition\n\tposition = [", editor.Document.Text);

        editor.Document.Undo();
        Assert.Equal(Graph, editor.Document.Text);

        // Escape's cancel leaves nothing.
        editor.BeginMove();
        editor.MoveSelected(starts, new Vec2(5, 5));
        editor.EndMove(cancel: true);
        Assert.Equal(Graph, editor.Document.Text);
        Assert.Equal(0, editor.Document.Position);
        Assert.Single(editor.Document.History);
    }

    [Fact]
    public void NewNodesAreSelectedAndUndoOneEntryEach()
    {
        var (shell, editor) = Open();
        using var _ = shell;
        var state = editor.AddState(40, 50);
        Assert.Equal([state], editor.Selection);
        Assert.Equal("state1", editor.Document.Graph.Find(state)!.Get("name"));
        Assert.Equal("survey", editor.Document.Graph.Find(state)!.Get("motion"));
        Assert.Equal((40, 50), editor.Document.Graph.Find(state)!.Position);
        Assert.Equal("state2", editor.Document.Graph.Find(editor.AddState(0, 0))!.Get("name"));

        var blend = editor.AddBlend(0, 0);
        Assert.Equal("speed", editor.Document.Graph.Find(blend)!.Get("parameter"));

        var transition = editor.AddTransition(1, state)!.Value;
        var added = editor.Document.Graph.Find(transition)!;
        Assert.Equal(("idle", "state1", "1", "0.25"), (added.Get("from"), added.Get("to"), added.Get("exit_time"), added.Get("duration")));
        Assert.Null(editor.AddTransition(1, 1));

        editor.LinkBlend(blend, state);
        Assert.Equal($"@{blend}.pose", editor.Document.Graph.Find(state)!.Get("motion"));
        Assert.Equal(5, editor.Document.History.Count);

        // A link dragged from one state to another moves in one entry, and one dropped on nothing is gone.
        editor.MoveBlendLink(blend, state, 1);
        Assert.Null(editor.Document.Graph.Find(state)!.Get("motion"));
        Assert.Equal($"@{blend}.pose", editor.Document.Graph.Find(1)!.Get("motion"));
        editor.MoveBlendLink(blend, 1, null);
        Assert.Null(editor.Document.Graph.Find(1)!.Get("motion"));
        // A drag that ends where it began, or that began on no state and ended on none, changes nothing.
        editor.MoveBlendLink(blend, null, null);
        Assert.Equal(7, editor.Document.History.Count);
        for (var i = 0; i < 7; i++)
        {
            editor.Document.Undo();
        }
        Assert.Equal(Graph, editor.Document.Text);
    }

    [Fact]
    public void DeletingAStateTakesItsTransitionsAndABlendLeavesItsStatesWithoutAMotion()
    {
        var (shell, editor) = Open();
        using var _ = shell;
        editor.Select([3]);
        editor.DeleteSelected();
        var graph = editor.Document.Graph;
        Assert.Null(graph.Find(3));
        // Those to it go, from any state too, and the others stay.
        Assert.Equal([20, 21], graph.Nodes.Where(n => n.Kind == AnimationGraphNodeKind.Transition).Select(n => n.Id));
        Assert.Empty(editor.Selection);
        Assert.Single(editor.Document.History);

        editor.Select([10]);
        editor.DeleteSelected();
        Assert.Null(editor.Document.Graph.Find(2)!.Get("motion"));

        editor.Document.Undo();
        editor.Document.Undo();
        Assert.Equal(Graph, editor.Document.Text);
    }

    [Fact]
    public void TheEntryAndATransitionsEndsOfferTheStatesOfTheirLayer()
    {
        var (shell, editor) = Open(Graph + """

            node 30 state
            	name = gaze
            	layer = head
            	motion = walk
            node 31 state
            	name = glance
            	layer = head
            	motion = walk
            layer head
            	entry = gaze

            """.ReplaceLineEndings("\n"));
        using var _ = shell;

        Assert.DoesNotContain("gaze", editor.BaseStateNames);
        Assert.Contains("idle", editor.BaseStateNames);
        Assert.Equal(["gaze", "glance"], editor.StatesBeside("glance"));
        Assert.Equal(editor.BaseStateNames, editor.StatesBeside("idle"));
        // From any state, or from one that is no state's, every state is offered.
        Assert.Equal(editor.StateNames, editor.StatesBeside("any"));
        Assert.Equal(editor.StateNames, editor.StatesBeside(null));
    }

    [Fact]
    public void RenamesReachWhatReadsTheName()
    {
        var (shell, editor) = Open();
        using var _ = shell;

        Assert.True(editor.RenameState(1, "stand"));
        var graph = editor.Document.Graph;
        Assert.Equal("stand", graph.Entry);
        Assert.Equal("stand", graph.Find(20)!.Get("from"));
        Assert.Equal("stand", graph.Find(21)!.Get("to"));
        Assert.Single(editor.Document.History);
        Assert.False(editor.RenameState(1, "any"));
        Assert.False(editor.RenameState(1, "move"));
        Assert.False(editor.RenameState(1, "not a name"));
        Assert.Single(editor.Document.History);

        // A parameter's name is the first word of a term, with a ! or not, and another word is not it.
        Assert.True(editor.SetParam("grounded", "landed", "bool", "true"));
        Assert.Equal("speed > 0.1 and !landed", editor.Document.Graph.Find(20)!.Get("when"));
        Assert.Equal("landed", editor.Document.Graph.Find(23)!.Get("when"));
        Assert.Equal("a > 1 and speed", AnimationGraphEditor.RenameInCondition("a > 1 and b", "b", "speed"));
        Assert.Equal("1 > b  and  c", AnimationGraphEditor.RenameInCondition("1 > b  and  c", "b", "speed"));
        Assert.True(editor.SetParam("speed", "pace", "float", "1"));
        Assert.Equal("pace", editor.Document.Graph.Find(10)!.Get("parameter"));
        Assert.False(editor.SetParam("pace", "look", "float", "1"));
        Assert.Contains("param landed bool true # set by the character\n", editor.Document.Text);

        // A clip's name is in the states and the blends that play it.
        Assert.True(editor.SetClip("survey", "scan", Survey));
        Assert.Equal("scan", editor.Document.Graph.Find(3)!.Get("motion"));
        Assert.Equal("scan", editor.Document.Graph.Find(10)!.Get("input.0"));
        Assert.False(editor.SetClip("scan", "walk", Survey));
        Assert.Contains("\tevent 0.5 footstep \"left\"\n", editor.Document.Text);
    }

    [Fact]
    public void AClipsNewNameReachesTheReferencesThatNameIt()
    {
        var (shell, editor) = Open(Graph
            .Replace($"clip survey = ${Survey}\n", $"clip survey = ${Survey}\n\treference = survey\n")
            .Replace("\tevent 0.5 footstep \"left\"\n", "\tevent 0.5 footstep \"left\"\n\treference = survey # the pose it adds to\n"));
        using var _ = shell;

        Assert.True(editor.SetClip("survey", "scan", Survey));
        var clips = editor.Document.Graph.Clips;
        // Another clip's reference and the clip's own both follow it, and a line keeps its comment.
        Assert.Equal(["scan", "scan"], clips.Select(c => c.Reference));
        Assert.Contains("\treference = scan # the pose it adds to\n", editor.Document.Text);
        Assert.Single(editor.Document.History);
    }

    [Fact]
    public void AStatesNewNameReachesTheLayersWhoseEntryItIs()
    {
        var text = Graph + """

            node 30 state
            	name = gaze
            	layer = head
            	motion = walk
            layer head
            	entry = gaze # where the head starts
            	weight = 0.5

            """.ReplaceLineEndings("\n");
        var (shell, editor) = Open(text);
        using var _ = shell;

        Assert.True(editor.RenameState(30, "glance"));
        // The layer's line keeps its indent and its comment.
        Assert.Contains("\n\tentry = glance # where the head starts\n", editor.Document.Text);
        Assert.Single(editor.Document.History);
        // One undo gives back the state's name and the layer's line.
        editor.Document.Undo();
        Assert.Equal(text, editor.Document.Text);
    }

    [Fact]
    public void ATransitionStaysInItsLayerAndIsTriedAmongItsLayersTransitions()
    {
        var (shell, editor) = Open(Graph + """

            node 30 state
            	name = gaze
            	layer = head
            	motion = walk
            node 31 state
            	name = glance
            	layer = head
            	motion = walk
            node 32 transition
            	from = any
            	to = glance
            	when = look
            node 33 transition
            	from = any
            	to = nowhere
            	when = look
            node 34 transition
            	from = any
            	to = idle
            	when = look
            layer head
            	entry = gaze

            """.ReplaceLineEndings("\n"));
        using var _ = shell;

        // A drag between two layers' states adds nothing, and one within a layer adds a transition.
        Assert.False(editor.InOneLayer(1, 30));
        Assert.Null(editor.AddTransition(1, 30));
        Assert.True(editor.InOneLayer(30, 31));
        Assert.NotNull(editor.AddTransition(30, 31));
        // From any state, the graph tries a transition among those to its layer's states, so Earlier and Later keep to
        // them. One to a name that no state has is tried among none.
        Assert.Equal([23, 34], editor.Siblings(34).Select(n => n.Id));
        Assert.Equal([32], editor.Siblings(32).Select(n => n.Id));
        Assert.Equal([33], editor.Siblings(33).Select(n => n.Id));
        var before = editor.Document.History.Count;
        editor.MoveTransition(32, -1);
        Assert.Equal(before, editor.Document.History.Count);
        editor.MoveTransition(34, -1);
        Assert.Equal([34, 23], editor.Siblings(34).Select(n => n.Id));
    }

    [Fact]
    public void ATransitionsOrderIsAmongThoseWithItsFrom()
    {
        var (shell, editor) = Open();
        using var _ = shell;
        Assert.Equal([21, 22], editor.Siblings(22).Select(n => n.Id));
        editor.MoveTransition(22, -1);
        Assert.Equal([22, 21], editor.Siblings(22).Select(n => n.Id));
        // The first cannot go earlier.
        editor.MoveTransition(22, -1);
        Assert.Single(editor.Document.History);
        editor.Document.Undo();
        Assert.Equal(Graph, editor.Document.Text);

        // From any state, a transition has no exit time.
        editor.SetField(21, "exit_time", "0.5");
        editor.SetTransitionFrom(21, "any");
        Assert.Null(editor.Document.Graph.Find(21)!.Get("exit_time"));
        Assert.Equal("any", editor.Document.Graph.Find(21)!.Get("from"));
    }

    [Fact]
    public void ABlendsInputsStayNumberedWithoutAGap()
    {
        var (shell, editor) = Open();
        using var _ = shell;
        editor.AddBlendInput(10);
        var blend = editor.Document.Graph.Find(10)!;
        Assert.Equal([(0, "survey", "1"), (1, "walk", "3"), (2, "survey", "4")], AnimationGraphEditor.InputsOf(blend));

        editor.RemoveBlendInput(10, 0);
        blend = editor.Document.Graph.Find(10)!;
        Assert.Equal([(0, "walk", "3"), (1, "survey", "4")], AnimationGraphEditor.InputsOf(blend));
        Assert.Contains("\tinput.0 = walk\n\tat.0 = 3\n\tinput.1 = survey\n\tat.1 = 4\n", editor.Document.Text);
    }

    static byte[] Bytes(string guid) => Convert.FromHexString(guid);

    static AnimatorView View(ulong entity, string graph = Guid, uint state = 2, uint source = 1, uint transition = 20, float fade = 0.1f, float duration = 0.4f) =>
        new(entity, Bytes(graph), state, source, transition, fade, duration, 1.25f,
            [new AnimatorParameter("speed", AnimatorParameterKind.Float, 2), new AnimatorParameter("look", AnimatorParameterKind.Trigger, 0)]);

    [Fact]
    public void WhileTheGamePlaysTheSelectedEntitysAnimatorIsLive()
    {
        var (shell, editor) = Open();
        using var _ = shell;
        var changes = 0;
        editor.LiveChanged += () => changes++;
        shell.OnGameMessage(new EntitySnapshot([new EntityInfo(1, "Fox", 1, 1, 0, true, []), new EntityInfo(2, "Other", 2, 1, 0, true, [])]));
        shell.OnGameMessage(View(1));

        // In Edit, there is nothing to show or to wait for.
        Assert.Null(editor.Live);
        Assert.Null(editor.LiveWaiting);

        shell.Play();
        Assert.Null(editor.Live);
        Assert.Contains("Select an entity", editor.LiveWaiting);

        shell.Selection.Select(2);
        Assert.Contains("Other has no Animator", editor.LiveWaiting);

        changes = 0;
        shell.Selection.Select(1);
        Assert.Equal(1, changes);
        var live = editor.Live;
        Assert.NotNull(live);
        Assert.Equal((2u, 1u, 20u), (live.State, live.Source, live.Transition));
        Assert.Null(editor.LiveWaiting);
        Assert.Equal(0.25, AnimationGraphEditor.FadeOf(live), 3);
        Assert.Equal(1, AnimationGraphEditor.FadeOf(View(1, fade: 0.4f)));
        Assert.Equal(1, AnimationGraphEditor.FadeOf(View(1, fade: 0, duration: 0)));

        // Only the selected entity's view changes it.
        changes = 0;
        shell.OnGameMessage(View(2));
        Assert.Equal(0, changes);
        shell.OnGameMessage(View(1, state: 3, source: 2, transition: 22));
        Assert.Equal(1, changes);
        Assert.Equal(3u, editor.Live!.State);

        // Another graph's Animator is not this graph's to show, and the panel says what it plays.
        shell.OnGameMessage(View(1, graph: Survey));
        Assert.Null(editor.Live);
        Assert.Contains($"Fox plays {Survey}", editor.LiveWaiting);

        // An empty view says that the Animator has gone.
        shell.OnGameMessage(new AnimatorView(1, new byte[16], 0, 0, 0, 0, 0, 0, []));
        Assert.Null(shell.World.Animator(1));
        Assert.Contains("Fox has no Animator", editor.LiveWaiting);

        // A view of an entity that has gone stays gone, and so does one that it had.
        shell.OnGameMessage(View(1));
        Assert.NotNull(shell.World.Animator(1));
        shell.OnGameMessage(new EntityDelta([], [1]));
        Assert.Null(shell.World.Animator(1));
        shell.OnGameMessage(View(1));
        Assert.Null(shell.World.Animator(1));

        shell.Stop();
        Assert.Null(editor.LiveWaiting);
    }

    [Fact]
    public void TheCanvasShowsThePreviewUnlessTheGamePlaysTheGraphOnTheSelectedEntity()
    {
        var (shell, asset, _) = Fox();
        using var _ = shell;
        var editor = shell.OpenAnimationGraph(asset)!;
        Assert.NotNull(editor.PreviewId);
        Assert.Contains(editor, shell.GraphEditors);
        var changes = 0;
        editor.LiveChanged += () => changes++;

        // An entity of 0 is the preview's, which plays this graph whatever the mode.
        Assert.Null(editor.ShownView);
        shell.OnGameMessage(View(0, state: 1, source: 0, transition: 0));
        Assert.Equal(1, changes);
        Assert.Equal(1u, editor.PreviewView!.State);
        Assert.Same(editor.PreviewView, editor.ShownView);
        // It is not a view of an entity, and another graph's preview is not this one's.
        Assert.Null(shell.World.Animator(0));
        shell.OnGameMessage(View(0, graph: Survey, state: 3));
        Assert.Equal(1u, editor.PreviewView!.State);

        // While the game plays this graph on the selected entity, the canvas shows that, and the preview goes on.
        shell.OnGameMessage(new EntitySnapshot([new EntityInfo(1, "Fox", 1, 1, 0, true, [])]));
        shell.OnGameMessage(View(1, state: 2));
        shell.Selection.Select(1);
        Assert.Same(editor.PreviewView, editor.ShownView);
        shell.Play();
        Assert.Equal(2u, editor.ShownView!.State);
        Assert.Equal(1u, editor.PreviewView!.State);
        shell.Stop();
        Assert.Same(editor.PreviewView, editor.ShownView);

        shell.CloseGraph(editor, discard: true);
        // Its slot is free again, for a preview of anything.
        Assert.NotNull(shell.OpenAnimationGraph(asset)!.PreviewId);
    }

    [Fact]
    public void ThePreviewShowsTheModelOfTheGraphsClipsUntilAnotherMeshIsPicked()
    {
        var (shell, asset, _) = Fox();
        using var _ = shell;
        var editor = shell.OpenAnimationGraph(asset)!;
        Assert.Null(editor.MeshGuid);

        const string Model = "1903ce0e197a04d3b1a50741ebd93647";
        const string FoxMesh = "e049cf90c64cbdc7eec588c7120cbabb";
        const string Other = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
        var survey = editor.Document.Graph.Clips.First().Guid;
        Asset Sub(string guid, AssetKind kind, string name, string parent, string path) =>
            asset with { Guid = guid, Kind = kind, Path = path, Parent = parent, Subasset = name };
        shell.Assets.Apply(new AssetDelta(
        [
            asset,
            Sub(survey, AssetKind.Animation, "Survey", Model, "models/fox/Fox.gltf"),
            Sub(FoxMesh, AssetKind.Mesh, "fox1", Model, "models/fox/Fox.gltf"),
            Sub(Other, AssetKind.Mesh, "Cube", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "models/shapes.gltf"),
        ], [], [], []));

        Assert.Equal(FoxMesh, editor.MeshGuid);
        editor.SetPreviewMesh(Other);
        Assert.Equal(Other, editor.MeshGuid);
        // A preview's controls need no host to be called, and they change no document.
        editor.SetPreviewParameter("speed", 1);
        editor.RestartPreview();
        Assert.False(editor.Document.IsDirty);
    }

    static PreviewResult Answer(string file, params (uint Line, string Text)[] problems) =>
        new(problems.Length == 0 ? "" : problems[0].Text, [.. problems.Select(p => new Problem(file, p.Line, 0, true, p.Text))], []);

    [Fact]
    public void TheCheckersProblemsGoOnTheirNodes()
    {
        var (shell, editor) = Open();
        using var _ = shell;
        var path = editor.Document.Path.Replace('\\', '/');
        var lines = Graph.Split('\n').ToList();
        var move = lines.IndexOf("node 21 transition") + 1;
        var param = lines.IndexOf("param look trigger") + 1;
        var raised = 0;
        editor.ProblemsChanged += () => raised++;

        editor.Checks.Show(editor.Document.Text, Answer(path, ((uint)move + 2, "there is no state named x"), ((uint)param, "another parameter is named look"), (1, "an animation graph has a state at least")));
        Assert.Equal(1, raised);
        Assert.Equal(21, editor.Problems[0].Node);
        // A line of a parameter is on no node, and keeps its line for the panel's row.
        Assert.Null(editor.Problems[1].Node);
        Assert.Same(editor.Document.Graph.Params.Last(), editor.Document.Graph.BlockAt(editor.Problems[1].Line));
        Assert.Null(editor.Problems[2].Node);
        Assert.Equal(new CheckState.Failed("there is no state named x"), editor.Checks.State);
    }

    [Fact]
    public void AClipThatNamesNoAnimationIsAWarningOnItsLine()
    {
        var (shell, editor) = Open();
        using var _ = shell;
        // Before the index comes, no clip can be looked up.
        Assert.Empty(editor.Problems);

        shell.Assets.Apply(new Welcome(1, "dev", [new Root("game", _temp.Path)], [], [], []));
        shell.Assets.Apply(new AssetSnapshot(
        [
            TestAssets.Make(Survey, AssetKind.Animation, "fox.gltf"),
            TestAssets.Make(Walk, AssetKind.Texture, "walk.png"),
        ], []));
        // The cook session links once the index comes.
        shell.Assets.SetLinked(true);
        var problem = Assert.Single(editor.Problems);
        Assert.False(problem.Error);
        Assert.Contains("walk", problem.Text);
        Assert.Same(editor.Document.Graph.Clips.Last(), editor.Document.Graph.BlockAt(problem.Line));

        var added = editor.AddClip();
        Assert.Contains(editor.Problems, p => p.Text == $"the clip {added} has no animation");
        Assert.Contains($"clip {added} = $00000000000000000000000000000000\n", editor.Document.Text);
    }
}

using Cinnabar.Editor.Link;
using Cinnabar.Editor.Link.Protocol;
using Cinnabar.Editor.Viewport;

namespace Cinnabar.Editor.Tests;

/// <summary>The Game view's mouse lock for the game in shared mode, with a fake hold on the mouse (see docs/core/input.md#mouse-lock).</summary>
public sealed class GameMouseLockTests : IDisposable
{
    readonly TempDirectory _temp = new("mouse-lock");
    readonly List<InputEvent> _sent = [];
    readonly FakeSource _source = new();
    bool _canLock = true;

    GameMouseLock NewLock(bool armed = true)
    {
        var mouseLock = new GameMouseLock(() => _canLock, events => _sent.AddRange(events));
        mouseLock.Attach(_source);
        if (armed)
        {
            mouseLock.Arm();
        }
        return mouseLock;
    }

    InputEventKind[] Kinds() => [.. _sent.Select(e => e.Kind)];

    [Fact]
    public void ARequestHoldsTheMouseOnceAndTheGamesOwnUnlockLeavesItArmed()
    {
        var mouseLock = NewLock();

        mouseLock.Request(true);
        mouseLock.Request(true);
        Assert.True(mouseLock.IsHeld);
        Assert.Equal(1, _source.Begun);

        // Motion goes to the game while the lock holds, and what the capture had not given yet comes before the unlock.
        _source.Moved!(3, -2);
        _source.Capture!.Pending = (1, 1);
        mouseLock.Request(false);
        Assert.Equal([InputEventKind.MouseLocked, InputEventKind.MouseDelta, InputEventKind.MouseDelta, InputEventKind.MouseUnlocked], Kinds());
        Assert.Equal([3f, -2f], _sent[1].Position);
        Assert.Equal(1, _source.Capture.Disposed);

        mouseLock.Request(true);
        Assert.True(mouseLock.IsHeld);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void TheEditorsReleaseEndsTheHoldOnceAndDisarmsItUntilAClick(bool detach)
    {
        var mouseLock = NewLock();
        mouseLock.Request(true);
        var capture = _source.Capture!;
        _sent.Clear();

        if (detach)
        {
            mouseLock.Detach(_source);
        }
        else
        {
            mouseLock.Release();
        }
        mouseLock.Release();
        Assert.False(mouseLock.IsHeld);
        Assert.Equal(1, capture.Disposed);
        Assert.Equal([InputEventKind.MouseUnlocked], Kinds());

        // A game that asks on every frame does not get the mouse back until a click arms the lock again.
        mouseLock.Request(true);
        Assert.False(mouseLock.IsHeld);
        mouseLock.Arm();
        mouseLock.Request(true);
        Assert.Equal(!detach, mouseLock.IsHeld);
    }

    [Theory]
    [InlineData("disarmed")]
    [InlineData("no keys")]
    [InlineData("refused")]
    [InlineData("no view")]
    public void ARequestThatCannotHoldTheMouseSendsNothing(string refusal)
    {
        var mouseLock = NewLock(armed: refusal != "disarmed");
        _canLock = refusal != "no keys";
        _source.Refuse = refusal == "refused";
        if (refusal == "no view")
        {
            mouseLock.Detach(_source);
        }

        mouseLock.Request(true);

        Assert.False(mouseLock.IsHeld);
        Assert.Empty(_sent);
    }

    [Theory]
    [InlineData("pause")]
    [InlineData("stop")]
    [InlineData("link")]
    public void LeavingPlayOrLosingTheLinkEndsTheHold(string end)
    {
        using var shell = TestShell.Open(_temp, null, null);
        var sent = new List<ILinkMessage>();
        shell.Host.LinkForTests(sent.Add);
        shell.MouseLock.Attach(_source);
        shell.GameViewHasFocus = true;
        shell.Play();

        shell.Host.Receive(new MouseLockRequest(true));
        Assert.True(shell.MouseLock.IsHeld);
        Assert.Equal([InputEventKind.MouseLocked], sent.OfType<EditorInput>().SelectMany(i => i.Events).Select(e => e.Kind));
        sent.Clear();

        switch (end)
        {
            case "pause":
                shell.TogglePause();
                break;
            case "stop":
                shell.Stop();
                break;
            default:
                shell.Host.Stop();
                break;
        }

        Assert.False(shell.MouseLock.IsHeld);
        Assert.Equal(1, _source.Capture!.Disposed);
        // The unlock goes to the game though the mode is no longer Play. A lost link has no game to tell: the host tells it.
        InputEventKind[] unlock = end == "link" ? [] : [InputEventKind.MouseUnlocked];
        Assert.Equal(unlock, sent.OfType<EditorInput>().SelectMany(i => i.Events).Select(e => e.Kind));
    }

    public void Dispose() => _temp.Dispose();

    sealed class FakeSource : IMouseCaptureSource
    {
        public bool Refuse;
        public int Begun;
        public Action<int, int>? Moved;
        public FakeCapture? Capture;

        public IMouseCapture? Begin(Action<int, int> moved)
        {
            if (Refuse)
            {
                return null;
            }
            Begun++;
            Moved = moved;
            return Capture = new FakeCapture(this);
        }
    }

    sealed class FakeCapture(FakeSource source) : IMouseCapture
    {
        public (int X, int Y) Pending;
        public int Disposed;

        public void Reclip()
        {
        }

        public void Dispose()
        {
            Disposed++;
            if (Pending != default)
            {
                source.Moved!(Pending.X, Pending.Y);
                Pending = default;
            }
        }
    }
}

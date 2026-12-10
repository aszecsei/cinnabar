using InputEvent = Cinnabar.Editor.Link.Protocol.InputEvent;

namespace Cinnabar.Editor.Viewport;

/// <summary>A hold on the mouse: the cursor hidden and kept at a point, and the mouse's raw motion read. Disposing it ends the hold, and gives the motion that it had not yet given first.</summary>
public interface IMouseCapture : IDisposable
{
    /// <summary>Keeps the cursor at the view's centre again, after its window moved.</summary>
    void Reclip();
}

/// <summary>What can hold the mouse: the Game view, while its window is the active one.</summary>
public interface IMouseCaptureSource
{
    /// <summary>Holds the mouse and gives its raw motion to <paramref name="moved"/>, or returns null when it cannot.</summary>
    IMouseCapture? Begin(Action<int, int> moved);
}

/// <summary>
/// The Game view's mouse lock for the game in shared mode, where the host's window is hidden (see
/// docs/core/input.md#mouse-lock). The game asks with Mouse_Lock_Request; this holds the mouse while the Game view has the
/// game's input, and tells the game with Mouse_Locked and Mouse_Unlocked, which go to the host even outside Play, as an
/// unlock on Pause or Stop must. It is the one writer of the lock's state. The editor ends a lock on Esc, on a focus or a
/// window that goes, on leaving Play and on a lost link, and then is disarmed: a request does nothing until a click in the
/// Game view or Play arms it again, so Esc frees the mouse from a game that asks on every frame. The game's own unlock
/// leaves it armed.
/// </summary>
public sealed class GameMouseLock
{
    abstract record State
    {
        // Not held. Armed, a request takes the mouse.
        public sealed record Free(bool Armed) : State;

        public sealed record Held(IMouseCapture Capture) : State;
    }

    readonly Func<bool> _canLock;
    readonly Action<InputEvent[]> _send;
    IMouseCaptureSource? _source;
    State _state = new State.Free(Armed: false);

    /// <param name="canLock">Whether the Game view has the game's input: in Play, with the keyboard.</param>
    /// <param name="send">Sends input to the game, whatever the mode.</param>
    public GameMouseLock(Func<bool> canLock, Action<InputEvent[]> send)
    {
        _canLock = canLock;
        _send = send;
    }

    /// <summary>Whether the editor holds the mouse for the game.</summary>
    public bool IsHeld => _state is State.Held;

    /// <summary>The Game view joined a window, and can hold the mouse.</summary>
    public void Attach(IMouseCaptureSource source) => _source = source;

    /// <summary>The Game view left its window, which ends a lock that it held.</summary>
    public void Detach(IMouseCaptureSource source)
    {
        if (_source != source)
        {
            return;
        }
        Release();
        _source = null;
    }

    /// <summary>The game asked for the lock, or to end it.</summary>
    public void Request(bool locked)
    {
        if (!locked)
        {
            End(armed: true);
            return;
        }
        if (_state is not State.Free { Armed: true } || !_canLock() || _source?.Begin(Moved) is not { } capture)
        {
            return;
        }
        _state = new State.Held(capture);
        _send([GameInput.MouseLocked()]);
    }

    /// <summary>A click in the Game view, or Play: the game may lock the mouse.</summary>
    public void Arm()
    {
        if (_state is State.Free)
        {
            _state = new State.Free(Armed: true);
        }
    }

    /// <summary>The editor ends the lock, as on Esc, and disarms it.</summary>
    public void Release() => End(armed: false);

    /// <summary>Keeps the cursor at the view's centre, after its window moved.</summary>
    public void Reclip()
    {
        if (_state is State.Held held)
        {
            held.Capture.Reclip();
        }
    }

    void End(bool armed)
    {
        if (_state is State.Held held)
        {
            // Disposing gives the motion that the capture had not given yet, which is the game's while the lock holds.
            held.Capture.Dispose();
            _state = new State.Free(armed);
            _send([GameInput.MouseUnlocked()]);
            return;
        }
        if (!armed)
        {
            _state = new State.Free(Armed: false);
        }
    }

    void Moved(int dx, int dy)
    {
        if (_state is State.Held && (dx != 0 || dy != 0))
        {
            _send([GameInput.MouseDelta(dx, dy)]);
        }
    }
}

using System.Diagnostics.CodeAnalysis;
using Cinnabar.Editor.Model;
using Cinnabar.Editor.Panels;
using Cinnabar.Editor.Viewport;
using EditorInput = Cinnabar.Editor.Link.Protocol.EditorInput;
using EditorMode = Cinnabar.Editor.Link.Protocol.EditorMode;
using InputEvent = Cinnabar.Editor.Link.Protocol.InputEvent;
using SetMode = Cinnabar.Editor.Link.Protocol.SetMode;
using StepFrame = Cinnabar.Editor.Link.Protocol.StepFrame;

namespace Cinnabar.Editor.Shell;

/// <summary>
/// Play, pause, step and stop (see docs/editor/document-and-scenes.md#modes). In Edit, the game's world stands still and mirrors the
/// document. Play runs the world that the game has; nothing of it reaches the document, which no edit changes until
/// Stop, which sends the document again. A new link starts in Edit, as the game does.
/// </summary>
public sealed partial class EditorShell
{
    public EditorMode Mode { get; private set; } = EditorMode.Edit;

    /// <summary>Edits change the document only in Edit.</summary>
    public bool IsEditing => Mode == EditorMode.Edit;

    /// <summary>Whether a scene is open and edits to it are allowed: not while the game plays.</summary>
    [MemberNotNullWhen(true, nameof(Scene))]
    public bool CanEditScene => IsEditing && Scene != null;

    /// <summary>The mode changed.</summary>
    public event Action? ModeChanged;

    /// <summary>The Game view's hold on the mouse for the game (see docs/core/input.md#mouse-lock), which Play arms and leaving Play ends.</summary>
    public GameMouseLock MouseLock { get; }

    /// <summary>Starts playing the world that the game has, or goes on after a pause.</summary>
    public void Play()
    {
        // The Play command needs a linked host. Without one, the mode only changes here. A render out plays on its own.
        if (Mode == EditorMode.Play || RenderOuts.InGame)
        {
            return;
        }
        if (Mode == EditorMode.Edit)
        {
            Mesh.LeaveMeshMode();
            // The open edit ends through its owner: a scrub as it is, while a gizmo drag, a distance tool, or a material
            // or an instance that a drag only shows, is put back.
            InterruptEdit();
            // The game plays the document's world, so it ends the overrides of it.
            Overrides.EndAll(OverrideEnd.Mode);
            CutscenePreview.OnPlay();
            // The game starts with the project's active set of sublevels, as a cooked game does (see
            // docs/editor/document-and-scenes.md#parts).
            LoadActiveSet();
            Console.Add(LogLevel.Info, "editor: playing. Edits wait until Stop.");
        }
        SetModeTo(EditorMode.Play);
        // The game plays in the Game view: it comes to the front, opened beside the Scene if it was closed, and takes
        // the keys, so the game has them at once.
        Layout.ShowViewport(Docking.ViewportDocument.GameId);
        GameViewport.RequestFocus();
    }

    /// <summary>Pauses play, or goes on after a pause.</summary>
    public void TogglePause()
    {
        if (Mode != EditorMode.Edit && !RenderOuts.InGame)
        {
            SetModeTo(Mode == EditorMode.Play ? EditorMode.Paused : EditorMode.Play);
        }
    }

    /// <summary>While paused, runs one frame of one fixed tick.</summary>
    public void Step()
    {
        if (Mode == EditorMode.Paused)
        {
            Host.Send(new StepFrame());
        }
    }

    /// <summary>Ends play: the game goes back to Edit, and its world becomes the document again.</summary>
    public void Stop()
    {
        if (Mode == EditorMode.Edit)
        {
            return;
        }
        // Stop cancels a render out, whose end gives the world back.
        if (RenderOuts.InGame)
        {
            RenderOuts.Cancel();
            return;
        }
        // The world goes back to the editor's scenes, so what the game had streamed in is not news to the world view.
        SetStreamed(null);
        SetModeTo(EditorMode.Edit);
        SendScene();
        Console.Add(LogLevel.Info, "editor: stopped, so the game has the scene again.");
    }

    // The one writer of the editor's mode. A render out's game changes its own mode, so the editor sends none then.
    void SetModeTo(EditorMode mode, bool send = true)
    {
        Mode = mode;
        if (send)
        {
            SendMode();
        }
        OnModeChanged();
    }

    void SendMode() => Host.Send(new SetMode(Mode));

    void OnModeChanged()
    {
        if (Mode == EditorMode.Play)
        {
            MouseLock.Arm();
        }
        else
        {
            MouseLock.Release();
        }
        Context.Set("mode.play", Mode != EditorMode.Edit);
        Landscape.CancelStroke();
        Landscape.Sync();
        SendGizmo();
        ModeChanged?.Invoke();
        // Which sublevels the world has follows the mode: the editor's choice in Edit, and the active set outside it.
        SublevelsChanged?.Invoke();
    }

    // A new link, a restart or a soft restart has a game in Edit.
    void ResetMode()
    {
        if (Mode != EditorMode.Edit)
        {
            Mode = EditorMode.Edit;
            OnModeChanged();
        }
    }

    /// <summary>Sends the Game view's input to the game, while it plays.</summary>
    public void SendInput(params InputEvent[] events)
    {
        if (Mode == EditorMode.Play && events.Length > 0)
        {
            Host.Send(new EditorInput(events));
        }
    }

    /// <summary>Whether the Game view's input goes to the game: in Play, and not in Edit or Paused.</summary>
    public bool InputGoesToGame => Mode == EditorMode.Play;

    /// <summary>Whether the Game view has the keyboard focus.</summary>
    public bool GameViewHasFocus { get; set; }

    /// <summary>Whether the keys are the game's, so that the editor's shortcuts leave them alone.</summary>
    public bool GameHasKeys => InputGoesToGame && GameViewHasFocus;
}

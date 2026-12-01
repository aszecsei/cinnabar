using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.Shapes;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using Avalonia.Threading;
using Cinnabar.Editor.Content;
using Cinnabar.Editor.Host;
using Cinnabar.Editor.Model;
using Cinnabar.Editor.Panels;
using Cinnabar.Editor.Ribbon;
using Cinnabar.Editor.Shell;
using Dock.Avalonia.Controls;
using DockSide = Avalonia.Controls.Dock;
using CookAsset = Cinnabar.Editor.Link.Cook.Asset;
using OperationResult = Cinnabar.Editor.Link.Cook.OperationResult;

namespace Cinnabar.Editor;

/// <summary>The shell's window: the ribbon, the docked panels, the status bar and the command palette.</summary>
public sealed class MainWindow : Window
{
    readonly EditorShell _shell;
    readonly TextBlock _hostStatus = new();
    readonly TextBlock _cookStatus = new();
    readonly TextBlock _worldStatus = new();
    readonly TextBlock _sceneStatus = new();
    readonly TextBlock _modeStatus = new() { Text = "Edit" };
    Border? _status;
    readonly Ellipse _hostDot = new() { Width = 8, Height = 8, VerticalAlignment = VerticalAlignment.Center };
    readonly Ellipse _cookDot = new() { Width = 8, Height = 8, VerticalAlignment = VerticalAlignment.Center };
    static readonly IBrush LinkedBrush = Brush.Parse("#4caf50");
    // The autosave is due at most every 30 s, so a check every few seconds is close enough.
    readonly DispatcherTimer _autosave = new() { Interval = TimeSpan.FromSeconds(5) };
    // Set once the user has answered about unsaved changes, so the second Close goes through.
    bool _closing;
    bool _askingDraft;

    public MainWindow(EditorShell shell)
    {
        _shell = shell;
        Title = "cinnabar editor";
        Width = 1600;
        Height = 900;

        var views = new CommandViews(shell.Commands, shell.KeyBindings);
        var ribbon = new RibbonView(shell, views);
        void AttachKeys(Window window) => AttachShortcuts(window, shell, views);
        var dock = new DockControl
        {
            Factory = shell.Layout.Factory,
            Layout = shell.Layout.Root,
            InitializeFactory = true,
            InitializeLayout = false,
            HostWindowFactory = () => new Docking.EditorHostWindow(AttachKeys),
        };
        shell.Layout.RootChanged += () => dock.Layout = shell.Layout.Root;

        var main = new DockPanel();
        DockPanel.SetDock(ribbon, DockSide.Top);
        main.Children.Add(ribbon);
        var status = StatusBar();
        DockPanel.SetDock(status, DockSide.Bottom);
        main.Children.Add(status);
        main.Children.Add(dock);

        var palette = new CommandPalette(views);
        shell.PaletteRequested += palette.Open;
        shell.OpenSceneRequested += () => _ = PickScene();
        shell.AddSceneRequested += () => _ = PickAddScene();
        shell.CloseSceneRequested += scene => _ = AskCloseScene(scene);
        shell.OpenProjectRequested += () => _ = PickProject();
        shell.OpenSceneFileRequested += path => _ = OpenSceneFile(path);
        shell.SaveAsRequested += () => _ = PickSaveAs();
        shell.RestoreOffered += () => _ = OfferRestore();
        shell.Content.NewAssetRequested += template => _ = AskNewAsset(template);
        shell.Content.NewFumeRequested += () => _ = PickNewFume();
        shell.MakePrefabRequested += name => _ = AskMakePrefab(name);
        shell.MakeVariantRequested += name => _ = AskMakeVariant(name);
        shell.Content.RenameRequested += item => _ = AskRename(item);
        shell.Content.DeleteRequested += items => _ = ConfirmDelete(items);
        shell.Content.AskRewriteRequires = AskRewriteRequires;
        shell.Keying.AskPossess = AskPossess;
        shell.AskDeleteBinding = AskDeleteBinding;
        shell.Content.RequiresRewritten += result => _ = ShowRewrittenRequires(result);
        shell.Content.OperationFailed += error => _ = Dialogs.Ask(this, "The content did not change", error, "OK");
        shell.Content.DraftLeft += () => _ = AskDraft();
        shell.Content.TagRenameRequested += tag => _ = AskRenameTag(tag);
        shell.Content.TagDeleteRequested += tag => _ = ConfirmDeleteTag(tag);
        Activated += (_, _) => shell.Content.Tags.Reload();
        shell.GraphCloseRequested += editor => _ = AskCloseGraph(editor);
        shell.GraphOverwriteRequested += editor => _ = AskOverwriteGraph(editor);
        shell.SceneChanged += UpdateSceneStatus;
        UpdateSceneStatus();
        Content = new Grid { Children = { main, palette } };

        AttachKeys(this);

        shell.Host.StateChanged += _ => UpdateHostStatus();
        UpdateHostStatus();
        shell.Cook.StateChanged += UpdateCookStatus;
        UpdateCookStatus();
        shell.World.EntitiesChanged += UpdateWorldStatus;
        shell.Selection.Changed += (_, _) => UpdateWorldStatus();
        shell.ModeChanged += UpdateModeStatus;
        shell.Mesh.MeshModeChanged += UpdateModeStatus;
        // An edit or an undo changes whether the primary mesh is solid.
        shell.Mesh.MeshesChanged += UpdateModeStatus;
        _autosave.Tick += (_, _) => shell.Tick(DateTime.UtcNow);
        _autosave.Start();
        // The command line's scene opened before the window could ask about its autosave.
        Opened += (_, _) =>
        {
            shell.StartCook();
            shell.StartAutomation();
            shell.Layout.RestoreWindows([.. (Screens?.All ?? []).Select(s => (s.Bounds.X / s.Scaling, s.Bounds.Y / s.Scaling, s.Bounds.Width / s.Scaling, s.Bounds.Height / s.Scaling))]);
            if (shell.PendingRestore != null)
            {
                _ = OfferRestore();
            }
        };
        shell.UiCapture = CaptureUi;
        Closing += OnClosing;
        Closed += (_, _) =>
        {
            _autosave.Stop();
            shell.Dispose();
        };
    }

    // The shell's shortcuts on a window, as each window's key bindings are its own.
    static void AttachShortcuts(Window window, EditorShell shell, CommandViews views)
    {
        foreach (var (id, shortcut) in shell.KeyBindings.All)
        {
            if (views.Gesture(id) is { } gesture)
            {
                window.KeyBindings.Add(new KeyBinding { Gesture = gesture, Command = new ShortcutCommand(views.Adapter(id), gesture, () => shell.GameHasKeys, () => window.FocusManager?.GetFocusedElement() is TextBox) });
            }
            else if (window is MainWindow)
            {
                shell.Console.Add(LogLevel.Warning, $"key bindings: {shortcut} for {id} is not a key gesture");
            }
        }
        // A scope's controls attach its keys themselves (see ScopeShortcuts), and skip one that is not a gesture: say so once.
        if (window is MainWindow)
        {
            foreach (var scope in Commands.ShortcutScopes.All)
            {
                foreach (var (id, shortcut) in shell.KeyBindings.InScope(scope).Where(b => CommandViews.ParseGesture(b.Shortcut) == null))
                {
                    shell.Console.Add(LogLevel.Warning, $"key bindings: {shortcut} for {id} {Commands.ShortcutScopes.Label(scope)} is not a key gesture");
                }
            }
        }
    }

    // Draws the controls of a panel's window, or of this window, into a PNG (see docs/editor/capture.md#automation). The
    // viewport's frames are on a composition surface of their own, so they do not show.
    string? CaptureUi(string? panel, string path)
    {
        TopLevel window = this;
        if (panel != null)
        {
            if (!_shell.Layout.Panels.Any(p => p.Id == panel))
            {
                return $"unknown window {panel}; the windows are named by their panels: {string.Join(", ", _shell.Layout.Panels.Select(p => p.Id))}";
            }
            window = _shell.Layout.FloatingWindowOf(panel) as TopLevel ?? this;
        }
        var scale = window.RenderScaling;
        using var image = new Avalonia.Media.Imaging.RenderTargetBitmap(PixelSize.FromSize(window.ClientSize, scale), new Vector(96 * scale, 96 * scale));
        image.Render(window);
        Directory.CreateDirectory(System.IO.Path.GetDirectoryName(path)!);
        image.Save(path, Avalonia.Media.Imaging.PngBitmapEncoderOptions.Default);
        return null;
    }

    async Task AskRenameTag(string tag)
    {
        var name = await Dialogs.AskName(this, "Rename Tag", $"A new name for {tag} and the tags under it. A / nests it under another tag.", tag, "Rename");
        if (name == null)
        {
            return;
        }
        if (ProjectTags.Normalize(name) is { } renamed)
        {
            _shell.Content.Tags.Rename(tag, renamed);
        }
        else
        {
            await Dialogs.Ask(this, "The tag did not change", $"{name} is not a tag: it can have letters, digits, _ and -, with / between its parts.", "OK");
        }
    }

    async Task ConfirmDeleteTag(string tag)
    {
        var tags = _shell.Content.Tags;
        var count = tags.Assets.Count(g => tags.Has(g, tag));
        var answer = await Dialogs.Ask(this, "Delete Tag", $"Take {tag} and the tags under it from {(count == 1 ? "the 1 asset that has them" : $"the {count} assets that have them")}? The assets stay.", "Delete", "Cancel");
        if (answer == "Delete")
        {
            tags.Remove([.. tags.Assets], tag);
        }
    }

    // The selection moved off files with changes to their import settings that are not applied. Keep Editing goes back to them.
    async Task AskDraft()
    {
        if (_askingDraft)
        {
            return;
        }
        _askingDraft = true;
        var content = _shell.Content;
        var left = content.Draft.Assets;
        var answer = await Dialogs.Ask(this, "Import settings not applied",
            $"{(left.Count == 1 ? "A file" : $"{left.Count} files")} that you were editing {(left.Count == 1 ? "has" : "have")} import settings that are not applied.",
            "Apply", "Discard", "Keep Editing");
        _askingDraft = false;
        if (answer == "Apply" && await content.ApplyDraft() || answer == "Discard")
        {
            content.FinishDraft();
        }
        else
        {
            content.Model.Select(left);
        }
    }

    async void OnClosing(object? sender, WindowClosingEventArgs e)
    {
        if (_closing)
        {
            return;
        }
        e.Cancel = true;
        if (await ConfirmDiscardGraphs() && await ConfirmDiscard("closing"))
        {
            _closing = true;
            _shell.SaveLayout();
            _shell.Layout.Closing = true;
            Close();
        }
    }

    /// <summary>Asks about a graph editor's unsaved changes when its document closes.</summary>
    async Task AskCloseGraph(Shell.IGraphEditor editor)
    {
        var answer = await Dialogs.Ask(this, "Unsaved changes", $"{editor.Document.Title} has changes that are not saved. Save them before closing it?",
            "Save", "Don't Save", "Cancel");
        if (answer is "Save" or "Don't Save")
        {
            _shell.CloseGraph(editor, discard: answer == "Don't Save");
        }
    }

    /// <summary>Asks whether a save may replace what another program wrote to the graph's file.</summary>
    async Task AskOverwriteGraph(Shell.IGraphEditor editor)
    {
        var answer = await Dialogs.Ask(this, "The file changed", $"Another program changed {editor.Document.Title} since the editor read it. Saving replaces what it wrote.",
            "Save", "Cancel");
        if (answer == "Save")
        {
            _shell.SaveGraph(editor, overwrite: true);
        }
    }

    // Asks about each graph editor's unsaved changes before the editor closes, and returns whether to go on.
    async Task<bool> ConfirmDiscardGraphs()
    {
        foreach (var editor in _shell.GraphEditors.Where(g => g.IsDirty).ToList())
        {
            // Two tabs can share a document, which the first one's Save wrote.
            if (!editor.IsDirty)
            {
                continue;
            }
            var answer = await Dialogs.Ask(this, "Unsaved changes", $"{editor.Document.Title} has changes that are not saved. Save them before closing?",
                "Save", "Don't Save", "Cancel");
            if (answer == "Cancel" || answer == null || (answer == "Save" && !_shell.SaveGraph(editor)))
            {
                return false;
            }
        }
        return true;
    }

    /// <summary>
    /// Asks about unsaved changes, every open scene's and their meshes', before they would be lost, and returns whether to
    /// go on.
    /// </summary>
    async Task<bool> ConfirmDiscard(string doing)
    {
        var dirty = _shell.Scenes.Where(s => s.IsDirty).ToList();
        if (_shell.Scene == null || (dirty.Count == 0 && !_shell.Mesh.Meshes.AnyDirty && !_shell.Landscape.AnyDirty))
        {
            return true;
        }
        var scenes = dirty.Count switch
        {
            0 => "",
            1 => dirty[0].Title,
            _ => $"{string.Join(", ", dirty.Take(dirty.Count - 1).Select(s => s.Title))} and {dirty[^1].Title}",
        };
        var what = dirty.Count > 0
            ? _shell.Mesh.Meshes.AnyDirty ? $"{scenes} and the meshes have" : dirty.Count == 1 ? $"{scenes} has" : $"{scenes} have"
            : $"The meshes of {_shell.Scene.Title} have";
        var answer = await Dialogs.Ask(this, "Unsaved changes", $"{what} changes that are not saved. Save them before {doing}?",
            "Save", "Don't Save", "Cancel");
        switch (answer)
        {
            case "Save":
                return _shell.SaveAllScenes();
            case "Don't Save":
                _shell.DiscardChanges();
                return true;
            default:
                return false;
        }
    }

    // Closes one of several open scenes, asking about its changes first. The others, and their changes, stay.
    async Task AskCloseScene(Document.SceneDocument scene)
    {
        if (scene.IsDirty)
        {
            var answer = await Dialogs.Ask(this, "Unsaved changes", $"{scene.Title} has changes that are not saved. Save them before closing it?",
                "Save", "Don't Save", "Cancel");
            switch (answer)
            {
                case "Save" when !_shell.SaveScene(scene):
                case "Cancel" or null:
                    return;
                case "Don't Save":
                    _shell.DiscardChanges(scene);
                    break;
            }
        }
        _shell.CloseScene(scene);
    }

    // Picks a scene file to open beside the open scenes, which needs no question: nothing that is open closes.
    async Task PickAddScene()
    {
        var files = await StorageProvider.OpenFilePickerAsync(new FilePickerOpenOptions
        {
            Title = "Add Scene",
            AllowMultiple = true,
            FileTypeFilter = [new FilePickerFileType("Scenes") { Patterns = [$"*{Document.SceneFile.Extension}"] }],
            SuggestedStartLocation = _shell.Scene is { } open
                ? await StorageProvider.TryGetFolderFromPathAsync(System.IO.Path.GetDirectoryName(open.Path)!)
                : null,
        });
        foreach (var file in files)
        {
            if (file.TryGetLocalPath() is { } path)
            {
                _shell.AddScene(path);
            }
        }
    }

    async Task OfferRestore()
    {
        if (_shell.PendingRestoreScene is not { } scene || _shell.PendingRestore is not { } autosave)
        {
            return;
        }
        var when = File.GetLastWriteTime(autosave).ToString("g", System.Globalization.CultureInfo.CurrentCulture);
        var answer = await Dialogs.Ask(this, "Restore unsaved changes",
            $"The editor autosaved changes to {scene.Title} at {when} that the file does not have. It may have closed without saving them. Restore them?",
            "Restore", "Discard");
        if (answer == "Restore")
        {
            _shell.RestoreAutosave();
        }
        else
        {
            _shell.DiscardAutosave();
        }
    }

    async Task AskMakePrefab(string suggested)
    {
        var place = _shell.Content.Folder is { } folder ? folder.Display : "the content browser's folder";
        var name = await Dialogs.AskName(this, "Make Prefab", $"Name the prefab, which the next save writes in {place}.", suggested, "Make");
        if (name != null)
        {
            _shell.MakePrefab(name);
        }
    }

    async Task AskMakeVariant(string suggested)
    {
        var place = _shell.Content.Folder is { } folder ? folder.Display : "the content browser's folder";
        var name = await Dialogs.AskName(this, "Make Variant", $"Name the variant, which the next save writes in {place}.", suggested, "Make");
        if (name != null)
        {
            _shell.MakeVariant(name);
        }
    }

    async Task AskNewAsset(Link.Cook.AssetTemplate? template)
    {
        if (_shell.Content.Folder is not { } folder)
        {
            return;
        }
        var (title, what) = template switch
        {
            Link.Cook.AssetTemplate.Script => ("New Script", "script"),
            Link.Cook.AssetTemplate.Behaviour => ("New Behaviour", "behaviour, whose class is named for its file,"),
            Link.Cook.AssetTemplate.Scene => ("New Scene", "scene"),
            Link.Cook.AssetTemplate.Material => ("New Material", "material"),
            Link.Cook.AssetTemplate.MaterialFunction => ("New Material Function", "material function"),
            Link.Cook.AssetTemplate.Mesh => ("New Mesh", "mesh, a 1 m box,"),
            Link.Cook.AssetTemplate.Prefab => ("New Prefab", "prefab"),
            Link.Cook.AssetTemplate.Effect => ("New Effect", "effect"),
            Link.Cook.AssetTemplate.AnimationGraph => ("New Animation Graph", "animation graph"),
            Link.Cook.AssetTemplate.Ui => ("New UI Document", "UI document"),
            Link.Cook.AssetTemplate.SpriteSheet => ("New Sprite Sheet", "sprite sheet"),
            Link.Cook.AssetTemplate.Blackboard => ("New Blackboard", "blackboard"),
            Link.Cook.AssetTemplate.Cutscene => ("New Cutscene", "cutscene"),
            Link.Cook.AssetTemplate.DecisionBehaviorTree => ("New Decision", "behavior tree decision"),
            Link.Cook.AssetTemplate.DecisionUtility => ("New Decision", "utility decision"),
            Link.Cook.AssetTemplate.DecisionGoap => ("New Decision", "GOAP decision"),
            Link.Cook.AssetTemplate.DecisionHtn => ("New Decision", "HTN decision"),
            _ => ("New Folder", "folder"),
        };
        var place = folder.Display;
        var name = await Dialogs.AskName(this, title, $"Name the new {what} in {place}.", _shell.Content.NewName(template), "Create");
        if (name != null)
        {
            await _shell.Content.Create(template, name);
        }
    }

    // New Fume: the OpenVDB files are not assets, so the content browser does not show them, and the author picks them
    // here instead. Their names give the frames setting and the fume's name (see docs/content/kinds/fumes.md#new-fume).
    async Task PickNewFume()
    {
        if (_shell.Content.Folder is not { } folder || folder.Directory(_shell.Assets) is not { } dir)
        {
            return;
        }
        var files = await StorageProvider.OpenFilePickerAsync(new FilePickerOpenOptions
        {
            Title = "New Fume: pick its OpenVDB frames",
            AllowMultiple = true,
            FileTypeFilter = [new FilePickerFileType("OpenVDB files") { Patterns = ["*.vdb"] }],
            SuggestedStartLocation = await StorageProvider.TryGetFolderFromPathAsync(dir),
        });
        var paths = files.Select(f => f.TryGetLocalPath()).OfType<string>().ToList();
        if (paths.Count == 0)
        {
            return;
        }
        var frames = FumeFrames.Find(paths, dir);
        if (frames.Error is { } error)
        {
            await Dialogs.Ask(this, "New Fume", error, "OK");
            return;
        }
        var extension = _shell.Assets.ExtensionOf(Link.Cook.AssetKind.Fume);
        var name = await Dialogs.AskName(this, "New Fume", $"Name the new fume of {frames.Frames} in {folder.Display}.", ContentBrowser.FreeName(dir, frames.Name, extension), "Create");
        if (name != null)
        {
            await _shell.Content.Create(Link.Cook.AssetTemplate.Fume, name, frames.Frames);
        }
    }

    async Task AskRename(ContentItem item)
    {
        string current;
        if (item.Guid is { } guid && _shell.Assets.Find(guid) is { } asset)
        {
            current = System.IO.Path.GetFileNameWithoutExtension(asset.Path);
        }
        else if (item.Folder is { Path: not "" } folder)
        {
            current = folder.Name;
        }
        else
        {
            return;
        }
        var name = await Dialogs.AskName(this, "Rename", $"Rename {current}. Its .meta file goes with it, so it keeps its GUID.", current, "Rename");
        if (name != null && name != current)
        {
            await _shell.Content.Rename(item, name);
        }
    }

    // Shows a list of lines, at most Shown of them.
    static string ListOf(IReadOnlyList<string> lines)
    {
        const int Shown = 8;
        var list = string.Join("\n", lines.Take(Shown).Select(l => $"    {l}"));
        return lines.Count > Shown ? $"{list}\n    and {lines.Count - Shown} more" : list;
    }

    // A key of an entity that no binding possesses (see docs/editor/cutscene-editor.md#possessing).
    async Task<bool> AskPossess(IReadOnlyList<string> names, string cutscene)
    {
        var what = names.Count == 1 ? $"\"{names[0]}\"" : $"these {names.Count} entities";
        var message = $"No binding of {cutscene} possesses {what}.\n\n" + (names.Count == 1 ? "" : ListOf(names) + "\n\n")
            + "Possess adds a binding for each, which the cutscene takes over while it plays, as one undo entry with the keys.";
        return await Dialogs.Ask(this, "Possess", message, "Possess", "Cancel") == "Possess";
    }

    // A delete of a cutscene's binding that has tracks (see docs/editor/cutscene-editor.md#bindings).
    async Task<bool> AskDeleteBinding(string binding, string cutscene, int tracks)
    {
        var message = $"\"{binding}\" has {tracks} {(tracks == 1 ? "track" : "tracks")} in {cutscene}, which go with it.\n\n"
            +"Delete removes the binding and its tracks as one undo entry.";
        return await Dialogs.Ask(this, "Delete Binding", message, "Delete", "Cancel") == "Delete";
    }

    async Task<bool?> AskRewriteRequires(IReadOnlyList<CookAsset> scripts)
    {
        var message = "This move breaks requires that name a moved script by its path, in these scripts:\n"
            + ListOf([.. scripts.Select(s => $"{s.Root}/{s.Path}")])
            + "\n\nThe cook daemon can rewrite each require's string, in the form that it has. Nothing else in the files changes.";
        return await Dialogs.Ask(this, "Update Requires", message, "Update Requires", "Move Only", "Cancel") switch
        {
            "Update Requires" => true,
            "Move Only" => false,
            _ => null,
        };
    }

    async Task ShowRewrittenRequires(OperationResult result)
    {
        var message = "";
        if (result.Rewritten.Length > 0)
        {
            message = "The move rewrote these requires:\n"
                + ListOf([.. result.Rewritten.Select(r => $"{r.Path}:{r.Line}: \"{r.Old}\" to \"{r.New}\"")]);
        }
        if (result.NotRewritten.Length > 0)
        {
            message += (message == "" ? "" : "\n\n") + "These scripts do not parse, so their requires did not change:\n"
                + ListOf(result.NotRewritten);
        }
        message += "\n\nThe console lists every one.";
        await Dialogs.Ask(this, "Requires Rewritten", message, "OK");
    }

    async Task ConfirmDelete(IReadOnlyList<ContentItem> items)
    {
        var (deleted, users) = _shell.Content.DeleteEffects(items);
        var names = items.Select(i => i.Guid is { } g ? _shell.Assets.Find(g)?.Path is { } p ? System.IO.Path.GetFileName(p) : null : i.Folder?.Name)
            .OfType<string>().ToList();
        if (names.Count == 0)
        {
            return;
        }
        var what = names.Count == 1 ? names[0] : $"{names.Count} items";
        var message = $"Send {what} to the Recycle Bin";
        message += deleted.Count > 0 && items.Any(i => i.Folder != null) ? $", with the {deleted.Count} {(deleted.Count == 1 ? "asset" : "assets")} in it?" : "?";
        if (users.Count > 0)
        {
            message += $"\n\nThese use it, and will fail to cook until they no longer do:\n{ListOf([.. users.Select(u => $"{u.Root}/{u.Path}")])}";
        }
        if (await Dialogs.Ask(this, "Delete", message, "Delete", "Cancel") == "Delete")
        {
            await _shell.Content.Delete(items);
        }
    }

    async Task PickSaveAs()
    {
        if (_shell.Scene is not { } scene)
        {
            return;
        }
        var file = await StorageProvider.SaveFilePickerAsync(new FilePickerSaveOptions
        {
            Title = "Save Scene As",
            SuggestedFileName = scene.Title,
            DefaultExtension = Document.SceneFile.Extension,
            FileTypeChoices = [new FilePickerFileType("Scenes") { Patterns = [$"*{Document.SceneFile.Extension}"] }],
            SuggestedStartLocation = await StorageProvider.TryGetFolderFromPathAsync(System.IO.Path.GetDirectoryName(scene.Path)!),
        });
        if (file?.TryGetLocalPath() is { } path)
        {
            _shell.SaveScene(path);
        }
    }

    Control StatusBar()
    {
        var right = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 16, Children = { _sceneStatus, _worldStatus, _modeStatus } };
        var left = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            Children = { _hostDot, _hostStatus, new Border { Width = 10 }, _cookDot, _cookStatus },
        };
        var bar = new DockPanel { Children = { right, left } };
        DockPanel.SetDock(right, DockSide.Right);
        _status = new Border { Classes = { "status" }, Child = bar };
        return _status;
    }

    async Task PickScene()
    {
        if (!await ConfirmDiscard("opening another scene in their place"))
        {
            return;
        }
        var files = await StorageProvider.OpenFilePickerAsync(new FilePickerOpenOptions
        {
            Title = "Open Scene",
            AllowMultiple = false,
            FileTypeFilter = [new FilePickerFileType("Scenes and prefabs") { Patterns = [$"*{Document.SceneFile.Extension}", $"*{Document.SceneFile.PrefabExtension}"] }],
            SuggestedStartLocation = _shell.Scene is { } open
                ? await StorageProvider.TryGetFolderFromPathAsync(System.IO.Path.GetDirectoryName(open.Path)!)
                : null,
        });
        if (files.Count == 1 && files[0].TryGetLocalPath() is { } path)
        {
            _shell.OpenScene(path);
        }
    }

    // Another project opens in a new editor, which builds it first (see docs/editor/processes-and-projects.md#projects).
    // This one closes as the user closes it, asking about unsaved changes.
    async Task PickProject()
    {
        var folders = await StorageProvider.OpenFolderPickerAsync(new FolderPickerOpenOptions { Title = "Open Project", AllowMultiple = false });
        if (folders.Count != 1 || folders[0].TryGetLocalPath() is not { } path)
        {
            return;
        }
        if (ProjectLayout.ProjectDirectory(path) is not { } project)
        {
            await Dialogs.Ask(this, "Open Project", $"{path} is not a project: it has no {ProjectLayout.SettingsFileName}. Make one with New Project in the welcome window, or cinnabar new.", "OK");
            return;
        }
        if (Environment.ProcessPath is { } editor)
        {
            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(editor, [project]) { UseShellExecute = false });
            Close();
        }
    }

    async Task OpenSceneFile(string path)
    {
        if (await ConfirmDiscard("opening another scene"))
        {
            _shell.OpenScene(path);
        }
    }

    void UpdateSceneStatus()
    {
        var scene = _shell.Scene;
        var dirty = scene is { IsDirty: true } ? " •" : "";
        // With several scenes open, the title names the active one and how many others there are, and marks any that is dirty.
        var others = _shell.Scenes.Count - 1;
        var more = others > 0 ? $" + {others} {(others == 1 ? "scene" : "scenes")}{(_shell.Scenes.Any(s => s != scene && s.IsDirty) ? " •" : "")}" : "";
        Title = scene == null ? "cinnabar editor" : $"{scene.Title}{dirty}{more} - cinnabar editor";
        // A prefab open as the document says so, since its rules differ from a scene's.
        _sceneStatus.Text = scene == null ? "No scene" : scene.IsPrefab ? $"Prefab  ·  {scene.Title}{dirty}" : scene.Title + dirty + more;
        ToolTip.SetTip(_sceneStatus, scene?.Path);
    }

    void UpdateWorldStatus()
    {
        var count = _shell.World.Entities.Count;
        var selected = _shell.Selection.Count switch
        {
            0 => "",
            1 => $"  ·  {_shell.World.Find(_shell.Selection.Entity)?.Label ?? Model.EntityNode.Format(_shell.Selection.Entity)} selected",
            var n => $"  ·  {n} selected",
        };
        _worldStatus.Text = _shell.World.HasWorld ? $"{count} {(count == 1 ? "entity" : "entities")}{selected}" : "";
    }

    // Play mode tints the status bar, as the viewport's frame, so nobody edits by mistake while the game runs.
    void UpdateModeStatus()
    {
        _modeStatus.Text = _shell.Mode switch
        {
            Link.Protocol.EditorMode.Play => "Play",
            Link.Protocol.EditorMode.Paused => "Paused",
            _ => _shell.Mesh.InMeshMode ? $"Mesh  ·  {_shell.Mesh.MeshStatus}" : "Edit",
        };
        _status?.Classes.Set("playing", _shell.Mode == Link.Protocol.EditorMode.Play);
        _status?.Classes.Set("paused", _shell.Mode == Link.Protocol.EditorMode.Paused);
    }

    void UpdateCookStatus()
    {
        var state = _shell.Cook.State;
        _cookStatus.Text = $"Cook: {state.Describe()}";
        // A reason can be longer than the status bar.
        ToolTip.SetTip(_cookStatus, _cookStatus.Text);
        _cookDot.Fill = state switch
        {
            CookState.Linked => LinkedBrush,
            CookState.Running => Palette.WarningBrush,
            CookState.Stopped => Brushes.Gray,
            _ => Palette.ErrorBrush,
        };
    }

    void UpdateHostStatus()
    {
        var state = _shell.Host.State;
        _hostStatus.Text = $"Host: {state.Describe()}";
        ToolTip.SetTip(_hostStatus, _hostStatus.Text);
        _hostDot.Fill = state switch
        {
            HostState.Linked => LinkedBrush,
            HostState.Running => Palette.WarningBrush,
            HostState.Waiting or HostState.Stopped => Brushes.Gray,
            _ => Palette.ErrorBrush,
        };
    }
}

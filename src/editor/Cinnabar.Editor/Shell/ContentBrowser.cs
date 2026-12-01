using Cinnabar.Editor.Content;
using Cinnabar.Editor.Link;
using Cinnabar.Editor.Link.Cook;
using Cinnabar.Editor.Model;
using LogLevel = Cinnabar.Editor.Model.LogLevel;
using ConsoleLog = Cinnabar.Editor.Model.ConsoleLog;
using CookFolder = Cinnabar.Editor.Link.Cook.Folder;

namespace Cinnabar.Editor.Shell;

/// <summary>
/// The asset operations (see docs/editor/shell-and-panels.md#content-browser): each asks the cook daemon, which is the only program
/// that writes .meta files, and awaits its answer. They change the project, not the scene, so they are not on the undo
/// stack. The commands act on the content browser's folder and selection.
/// </summary>
public sealed class ContentBrowser
{
    readonly AssetIndex assets;
    readonly CookSession cook;
    readonly ConsoleLog console;
    readonly Func<Func<Task<OperationResult?>>, Task<bool>> movingScene;

    public ContentBrowser(
        AssetIndex assets,
        CookSession cook,
        ConsoleLog console,
        Func<Func<Task<OperationResult?>>, Task<bool>> movingScene,
        string tagsPath)
    {
        this.assets = assets;
        this.cook = cook;
        this.console = console;
        this.movingScene = movingScene;
        Tags = new ProjectTags(tagsPath);
        Model = new ContentBrowserModel(assets, Tags);
        Draft = new ImportSettingsDraft(assets);
        // The draft follows the selection first, so what else hears of the selection sees it.
        Model.ContextChanged += FollowSelection;
    }

    /// <summary>The project's tags for its assets.</summary>
    public ProjectTags Tags { get; }

    /// <summary>The user asked to rename a tag. The window asks for the new name.</summary>
    public event Action<string>? TagRenameRequested;

    /// <summary>The user asked to delete a tag. The window says how many assets have it, and confirms.</summary>
    public event Action<string>? TagDeleteRequested;

    public void RequestRenameTag(string tag) => TagRenameRequested?.Invoke(tag);

    public void RequestDeleteTag(string tag) => TagDeleteRequested?.Invoke(tag);

    /// <summary>The import settings of the selected files, until they are applied.</summary>
    public ImportSettingsDraft Draft { get; }

    /// <summary>The selection moved off files whose settings have changes that are not applied. The window asks what to do.</summary>
    public event Action? DraftLeft;

    void FollowSelection()
    {
        if (Draft.Dirty && !Draft.Holds(Model.Selection))
        {
            DraftLeft?.Invoke();
        }
        else
        {
            Draft.Load(Model.Selection);
        }
    }

    /// <summary>
    /// Sends the draft's changes to the daemon, which writes the .meta files and cooks the assets in one pass. A setting at
    /// its default leaves the .meta file, and the others stay as they are. When the daemon refuses, the draft keeps them.
    /// </summary>
    public async Task<bool> ApplyDraft()
    {
        if (Draft.Request() is { Length: > 0 } request && await Operate(new SetImportSettings(request)) == null)
        {
            return false;
        }
        Draft.Revert();
        return true;
    }

    /// <summary>Ends a draft that the selection left: the draft follows the selection again.</summary>
    public void FinishDraft()
    {
        Draft.Revert();
        Draft.Load(Model.Selection);
    }

    /// <summary>What the content browser shows, which outlives its view.</summary>
    public ContentBrowserModel Model { get; }

    /// <summary>The content browser's folder, where new assets go.</summary>
    public ContentFolder? Folder => Model.Folder;

    /// <summary>The GUIDs of the content browser's selected assets.</summary>
    public IReadOnlyList<string> SelectedAssets => Model.SelectedAssets;

    /// <summary>
    /// Whether the selection holds a sub-asset. A sub-asset changes only with its file, so the file operations do not
    /// take it (see docs/content/daemon-and-operations.md#asset-operations).
    /// </summary>
    public bool SelectionHasSubassets => SelectedAssets.Any(g => assets.Find(g) is { } a && AssetIndex.IsSubasset(a));

    /// <summary>The cook daemon is linked, so the content can change.</summary>
    public bool CanChangeContent => cook.Linked;

    /// <summary>The user asked for a new asset from a template, or a folder for null. The window asks for its name.</summary>
    public event Action<AssetTemplate?>? NewAssetRequested;

    /// <summary>The user asked to rename an asset or a folder. The window asks for the new name.</summary>
    public event Action<ContentItem>? RenameRequested;

    /// <summary>The user asked to delete assets and folders. The window shows what uses them, and confirms.</summary>
    public event Action<IReadOnlyList<ContentItem>>? DeleteRequested;

    /// <summary>The content browser shows an asset or a folder, so its panel should show.</summary>
    public event Action? ContentRevealed;

    /// <summary>The cook daemon made an asset from a template, by its GUID.</summary>
    public event Action<string, AssetTemplate>? AssetCreated;

    /// <summary>The cook daemon refused an operation, with its reason. The window shows it.</summary>
    public event Action<string>? OperationFailed;

    /// <summary>A move rewrote requires, or could not read some scripts' requires. The window shows which.</summary>
    public event Action<OperationResult>? RequiresRewritten;

    /// <summary>
    /// Asks whether a move also rewrites the requires that it breaks, given the scripts that it may change: true to
    /// rewrite them, false to only move, or null to cancel the move. Without it, a move rewrites nothing (see
    /// docs/content/daemon-and-operations.md#moved-modules).
    /// </summary>
    public Func<IReadOnlyList<Asset>, Task<bool?>>? AskRewriteRequires { get; set; }

    /// <summary>Shows an asset in the content browser, selected in its folder.</summary>
    public void RevealAsset(string guid) => Reveal(new ContentItem(guid, null));

    void Reveal(ContentItem item)
    {
        Model.Reveal(item);
        ContentRevealed?.Invoke();
    }

    /// <summary>Sets the content browser's folder and selection, as they are given.</summary>
    public void SelectContent(ContentFolder? folder, IReadOnlyList<string> selected) => Model.SetContext(folder, selected);

    public void RequestNewAsset(AssetTemplate? template) => NewAssetRequested?.Invoke(template);

    /// <summary>Asks for the OpenVDB files of a new fume, which the window picks (see docs/content/kinds/fumes.md#new-fume).</summary>
    public event Action? NewFumeRequested;

    public void RequestNewFume() => NewFumeRequested?.Invoke();

    public void RequestRename(ContentItem item) => RenameRequested?.Invoke(item);

    /// <summary>Renames the one selected asset.</summary>
    public void RequestRenameSelected()
    {
        if (SelectedAssets is [var guid])
        {
            RequestRename(new ContentItem(guid, null));
        }
    }

    public void RequestDelete(IReadOnlyList<ContentItem> items)
    {
        if (items.Count > 0)
        {
            DeleteRequested?.Invoke(items);
        }
    }

    public void RequestDeleteSelected() => RequestDelete([.. SelectedAssets.Select(g => new ContentItem(g, null))]);

    /// <summary>The name that a new asset or folder starts with in the content browser's folder, which no file has yet.</summary>
    public string NewName(AssetTemplate? template)
    {
        var stem = template switch
        {
            AssetTemplate.Script => "new_script",
            AssetTemplate.Behaviour => "new_behaviour",
            AssetTemplate.Scene => "new_scene",
            AssetTemplate.Material => "new_material",
            AssetTemplate.MaterialFunction => "new_function",
            AssetTemplate.Mesh => "new_mesh",
            AssetTemplate.Prefab => "new_prefab",
            AssetTemplate.Effect => "new_effect",
            AssetTemplate.AnimationGraph => "new_animation_graph",
            AssetTemplate.Ui => "new_ui",
            AssetTemplate.SpriteSheet => "new_sprite_sheet",
            AssetTemplate.Blackboard => "new_blackboard",
            AssetTemplate.Cutscene => "new_cutscene",
            AssetTemplate.Fume => "new_fume",
            AssetTemplate.DecisionBehaviorTree or AssetTemplate.DecisionUtility or AssetTemplate.DecisionGoap or AssetTemplate.DecisionHtn => "new_decision",
            _ => "new_folder",
        };
        if (Folder?.Directory(assets) is not { } dir)
        {
            return stem;
        }
        var extension = template switch
        {
            AssetTemplate.Scene => assets.ExtensionOf(AssetKind.Scene),
            AssetTemplate.Material => assets.ExtensionOf(AssetKind.Material),
            AssetTemplate.MaterialFunction => assets.ExtensionOf(AssetKind.MaterialFunction),
            AssetTemplate.Mesh => assets.ExtensionOf(AssetKind.Mesh),
            AssetTemplate.Prefab => assets.ExtensionOf(AssetKind.Prefab),
            AssetTemplate.Effect => assets.ExtensionOf(AssetKind.Effect),
            AssetTemplate.AnimationGraph => assets.ExtensionOf(AssetKind.AnimationGraph),
            AssetTemplate.Ui => assets.ExtensionOf(AssetKind.Ui),
            AssetTemplate.SpriteSheet => assets.ExtensionOf(AssetKind.SpriteSheet),
            AssetTemplate.Blackboard => assets.ExtensionOf(AssetKind.Blackboard),
            AssetTemplate.Cutscene => assets.ExtensionOf(AssetKind.Cutscene),
            AssetTemplate.Fume => assets.ExtensionOf(AssetKind.Fume),
            AssetTemplate.DecisionBehaviorTree or AssetTemplate.DecisionUtility or AssetTemplate.DecisionGoap or AssetTemplate.DecisionHtn => assets.ExtensionOf(AssetKind.Decision),
            null => "",
            _ => assets.ExtensionOf(AssetKind.Script),
        };
        return FreeName(dir, stem, extension);
    }

    /// <summary>A name in a directory that no file or folder has with an extension: the stem, or the stem with _2, _3 and on.</summary>
    public static string FreeName(string dir, string stem, string extension)
    {
        for (var n = 1; ; n++)
        {
            var name = n == 1 ? stem : $"{stem}_{n}";
            var path = Path.Combine(dir, name + extension);
            if (!File.Exists(path) && !Directory.Exists(path))
            {
                return name;
            }
        }
    }

    /// <summary>
    /// Makes an asset from a template, or a folder for null, in the content browser's folder. A fume's template takes the
    /// value of its frames setting.
    /// </summary>
    public async Task<bool> Create(AssetTemplate? template, string name, string frames = "")
    {
        if (Folder is not { } folder)
        {
            return false;
        }
        if (template is { } t)
        {
            var result = await Operate(new CreateAsset(t, folder.Root, folder.Path, name, frames));
            if (result is { Guids: [var guid, ..] })
            {
                Reveal(new ContentItem(guid, null));
                AssetCreated?.Invoke(guid, t);
            }
            return result != null;
        }
        var created = folder.Child(name);
        if (await Operate(new CreateFolder(created.Root, created.Path)) == null)
        {
            return false;
        }
        Reveal(ContentItem.Of(created));
        return true;
    }

    /// <summary>
    /// Makes an asset from a template in a folder, as an editor asks for one that it fills: the content browser neither
    /// shows nor opens it. Returns its GUID, or null when the daemon refuses, with the reason in <see cref="OperationFailed"/>.
    /// </summary>
    public async Task<string?> CreateIn(AssetTemplate template, ContentFolder folder, string name) =>
        await Operate(new CreateAsset(template, folder.Root, folder.Path, name, "")) is { Guids: [var guid, ..] } ? guid : null;

    public async Task<bool> Rename(ContentItem item, string name)
    {
        if (item.Guid is { } guid)
        {
            if (await RewriteRequires([guid]) is not { } rewriteAsset)
            {
                return false;
            }
            var moved = await Move(new RenameAsset(guid, name, rewriteAsset));
            if (moved)
            {
                Reveal(item);
            }
            return moved;
        }
        if (item.Folder is not { } folder)
        {
            return false;
        }
        if (await RewriteRequires([.. assets.AssetsUnder(folder.Root, folder.Path).Select(a => a.Guid)]) is not { } rewrite
            || !await Move(new RenameFolder(folder.Root, folder.Path, name, rewrite)))
        {
            return false;
        }
        Reveal(ContentItem.Of(new ContentFolder(folder.Root, AssetIndex.Parent(folder.Path)).Child(name)));
        return true;
    }

    /// <summary>Moves assets, each with its .meta file, into a folder.</summary>
    public async Task<bool> MoveAssets(IReadOnlyList<string> guids, ContentFolder to)
    {
        if (guids.Count == 0 || await RewriteRequires(guids) is not { } rewrite
            || !await Move(new MoveAssets([.. guids], to.Root, to.Path, rewrite)))
        {
            return false;
        }
        Reveal(new ContentItem(guids[0], null));
        return true;
    }

    /// <summary>
    /// The scripts whose requires a move of assets may break: those that stay and require a moved script, and the moved
    /// scripts that require one that stays. Each comes once, by root and path.
    /// </summary>
    public IReadOnlyList<Asset> RequireEffects(IReadOnlyCollection<string> moved)
    {
        var movedSet = moved.ToHashSet();
        var scripts = moved.Select(assets.Find).OfType<Asset>().Where(a => a.Kind == AssetKind.Script).ToList();
        if (scripts.Count == 0)
        {
            return [];
        }
        return [.. assets.DependentsOutside([.. scripts.Select(s => s.Guid)])
            .Where(a => a.Kind == AssetKind.Script && !movedSet.Contains(a.Guid))
            .Concat(scripts.Where(s => s.Dependencies.Any(d => !movedSet.Contains(d))))
            .DistinctBy(a => a.Guid)
            .OrderBy(a => a.Root, StringComparer.Ordinal).ThenBy(a => a.Path, StringComparer.OrdinalIgnoreCase)];
    }

    // Whether a move rewrites requires: false when it breaks none or nothing asks, and null when the user cancelled.
    async Task<bool?> RewriteRequires(IReadOnlyCollection<string> moved)
    {
        var scripts = RequireEffects(moved);
        return scripts.Count == 0 || AskRewriteRequires is not { } ask ? false : await ask(scripts);
    }

    // A move, rename or folder rename, which may move the open scene, and reports the requires that it rewrote.
    async Task<bool> Move(ILinkMessage operation)
    {
        OperationResult? answer = null;
        if (!await movingScene(async () => answer = await Operate(operation)) || answer == null)
        {
            return false;
        }
        foreach (var r in answer.Rewritten)
        {
            console.Add(LogLevel.Info, $"content: rewrote the require \"{r.Old}\" at {r.Path}:{r.Line} as \"{r.New}\"");
        }
        foreach (var path in answer.NotRewritten)
        {
            console.Add(LogLevel.Warning, $"content: {path} does not parse, so its requires were not rewritten");
        }
        if (answer.Rewritten.Length > 0 || answer.NotRewritten.Length > 0)
        {
            RequiresRewritten?.Invoke(answer);
        }
        return true;
    }

    /// <summary>Whether assets can move into a folder: some of them are elsewhere.</summary>
    public bool CanMoveAssets(IReadOnlyList<string> guids, ContentFolder to) =>
        CanChangeContent && guids.Select(assets.Find).OfType<Asset>().Any(a => a.Root != to.Root || AssetIndex.Parent(a.Path) != to.Path);

    public async Task<bool> DuplicateSelectedAssets()
    {
        var sources = SelectedAssets.ToList();
        if (sources.Count == 0 || await Operate(new DuplicateAssets([.. sources])) is not { } result)
        {
            return false;
        }
        // The daemon answers with the copies in the order that it was given the assets.
        foreach (var (from, to) in sources.Zip(result.Guids))
        {
            Tags.Copy(from, to);
        }
        if (result.Guids is [var first, ..])
        {
            Reveal(new ContentItem(first, null));
        }
        return true;
    }

    /// <summary>Sends assets and folders to the Recycle Bin. The window has confirmed.</summary>
    public async Task<bool> Delete(IReadOnlyList<ContentItem> items)
    {
        var guids = items.Select(i => i.Guid).OfType<string>().ToArray();
        var folders = items.Select(i => i.Folder).OfType<ContentFolder>().Select(f => new CookFolder(f.Root, f.Path)).ToArray();
        return await Operate(new DeleteAssets(guids, folders)) != null;
    }

    /// <summary>
    /// The assets that a delete takes, the folders' included, and the assets that use them and stay, whose cooks it
    /// breaks.
    /// </summary>
    public (IReadOnlyList<Asset> Deleted, IReadOnlyList<Asset> Users) DeleteEffects(IReadOnlyList<ContentItem> items)
    {
        var deleted = items.Select(i => i.Guid).OfType<string>().Select(assets.Find).OfType<Asset>()
            .Concat(items.Select(i => i.Folder).OfType<ContentFolder>().SelectMany(f => assets.AssetsUnder(f.Root, f.Path)))
            .DistinctBy(a => a.Guid).ToList();
        return (deleted, assets.DependentsOutside([.. deleted.Select(a => a.Guid)]));
    }

    public async Task<bool> ReimportSelectedAssets() =>
        SelectedAssets.Count > 0 && await Operate(new Reimport([.. SelectedAssets])) != null;

    /// <summary>Asks the daemon for an operation, and returns its answer, or null when it failed, which it reports.</summary>
    async Task<OperationResult?> Operate(ILinkMessage operation)
    {
        var result = await cook.Request(operation);
        if (result.Error != "")
        {
            console.Add(LogLevel.Warning, $"content: {result.Error}");
            OperationFailed?.Invoke(result.Error);
            return null;
        }
        return result;
    }
}

using Cinnabar.Editor.Commands;

namespace Cinnabar.Editor.Shell;

static partial class EditorCommands
{
    static void RegisterContent(EditorShell shell)
    {
        var commands = shell.Commands;
        // The asset commands act on the content browser's folder and selection. Their keys, F2, Ctrl+D and Delete, work
        // while the content browser has focus, as the same keys act on entities elsewhere.
        NewAssetCommand(shell, NewScript, Link.Cook.AssetTemplate.Script, "New Script", "script", "Add a Luau module to the content browser's folder.");
        NewAssetCommand(shell, NewBehaviour, Link.Cook.AssetTemplate.Behaviour, "New Behaviour", "script", "Add a script that defines a behaviour, named for its file, to the content browser's folder.");
        NewAssetCommand(shell, NewSceneAsset, Link.Cook.AssetTemplate.Scene, "New Scene", "scene", "Add an empty scene to the content browser's folder.");
        NewAssetCommand(shell, NewMaterial, Link.Cook.AssetTemplate.Material, "New Material", "material", "Add a material graph, lit, to the content browser's folder.");
        NewAssetCommand(shell, NewMaterialFunction, Link.Cook.AssetTemplate.MaterialFunction, "New Material Function", "material-function", "Add a material function, a graph that materials call as a node, to the content browser's folder.");
        NewAssetCommand(shell, NewMesh, Link.Cook.AssetTemplate.Mesh, "New Mesh", "mesh", "Add a mesh file, a 1 m box to build level geometry from, to the content browser's folder.");
        NewAssetCommand(shell, NewPrefab, Link.Cook.AssetTemplate.Prefab, "New Prefab", "prefab", "Add a prefab, an entity that scenes place as instances, to the content browser's folder.");
        NewAssetCommand(shell, NewEffect, Link.Cook.AssetTemplate.Effect, "New Effect", "effect", "Add an effect, emitters of particles that a Particle_System places, to the content browser's folder.");
        NewAssetCommand(shell, NewAnimationGraph, Link.Cook.AssetTemplate.AnimationGraph, "New Animation Graph", "animation-graph", "Add an animation graph, the states and blends of clips that an Animator plays, to the content browser's folder.");
        NewAssetCommand(shell, NewUiDocument, Link.Cook.AssetTemplate.Ui, "New UI Document", "ui-document", "Add a UI document, a panel of boxes, text and images that a Ui_Document puts on the screen, to the content browser's folder.");
        NewAssetCommand(shell, NewSpriteSheet, Link.Cook.AssetTemplate.SpriteSheet, "New Sprite Sheet", "sprite-sheet", "Add a sprite sheet, the frames of a texture and the animations that a Sprite_Renderer plays, to the content browser's folder.");
        NewAssetCommand(shell, NewBlackboard, Link.Cook.AssetTemplate.Blackboard, "New Blackboard", "blackboard", "Add a blackboard, the typed keys that an agent's decision reads and its actions and scripts write, to the content browser's folder.");
        NewAssetCommand(shell, NewCutscene, Link.Cook.AssetTemplate.Cutscene, "New Cutscene", "cutscene", "Add a cutscene, the entities that a cinematic takes and its tracks on one time axis, to the content browser's folder.");
        NewAssetCommand(shell, NewDecision, Link.Cook.AssetTemplate.DecisionBehaviorTree, "New Decision", "decision", "Add a decision, a behavior tree that picks an agent's actions, to the content browser's folder.");
        NewAssetCommand(shell, NewUtilityDecision, Link.Cook.AssetTemplate.DecisionUtility, "New Utility Decision", "decision", "Add a decision that scores its options and runs the best, to the content browser's folder.");
        NewAssetCommand(shell, NewGoapDecision, Link.Cook.AssetTemplate.DecisionGoap, "New GOAP Decision", "decision", "Add a decision that plans actions toward its goals, to the content browser's folder.");
        NewAssetCommand(shell, NewHtnDecision, Link.Cook.AssetTemplate.DecisionHtn, "New HTN Decision", "decision", "Add a decision that breaks its tasks down into actions, to the content browser's folder.");
        commands.Register(new Command(NewFume, "New Fume", shell.Content.RequestNewFume)
        {
            Icon = "fume",
            Description = "Add a fume, a sequence of OpenVDB frames that a Fume_Renderer plays, from the files that you pick, to the content browser's folder.",
            CanExecuteWhen = () => shell.Content.CanChangeContent && shell.Content.Folder != null,
        });
        NewAssetCommand(shell, NewFolder, null, "New Folder", "folder", "Add a folder to the content browser's folder.");
        commands.Register(new Command(RenameAsset, "Rename Asset", shell.Content.RequestRenameSelected)
        {
            Description = "Rename the asset selected in the content browser, with its .meta file.",
            Shortcut = "F2",
            ShortcutScopes = [ShortcutScopes.ContentBrowser],
            CanExecuteWhen = () => shell.Content.CanChangeContent && shell.Content.SelectedAssets.Count == 1 && !shell.Content.SelectionHasSubassets,
        });
        commands.Register(new Command(DuplicateAsset, "Duplicate Asset", () => _ = shell.Content.DuplicateSelectedAssets())
        {
            Description = "Copy the assets selected in the content browser, each with a new GUID. Ctrl+D in the content browser.",
            Icon = "copy",
            CanExecuteWhen = () => shell.Content.CanChangeContent && shell.Content.SelectedAssets.Count > 0 && !shell.Content.SelectionHasSubassets,
        });
        commands.Register(new Command(DeleteAsset, "Delete Asset", shell.Content.RequestDeleteSelected)
        {
            Description = "Send the assets selected in the content browser to the Recycle Bin, after showing what uses them. Delete in the content browser.",
            Icon = "delete",
            CanExecuteWhen = () => shell.Content.CanChangeContent && shell.Content.SelectedAssets.Count > 0 && !shell.Content.SelectionHasSubassets,
        });
        commands.Register(new Command(PopOutContentBrowser, "Pop Out Content Browser", () =>
            {
                if (shell.Layout.IsFloating("contentBrowser"))
                {
                    shell.Layout.DockBack("contentBrowser");
                }
                else
                {
                    shell.Layout.PopOut("contentBrowser");
                }
            })
        {
            Description = "Put the content browser in a window of its own, or back in its dock. Its folder, filter and selection stay.",
        });
        commands.Register(new Command(Reimport, "Re-import", () => _ = shell.Content.ReimportSelectedAssets())
        {
            Description = "Cook the assets selected in the content browser again, also when they are up to date.",
            Icon = "restart",
            CanExecuteWhen = () => shell.Content.CanChangeContent && shell.Content.SelectedAssets.Count > 0 && !shell.Content.SelectionHasSubassets,
        });
    }

    static void NewAssetCommand(EditorShell shell, string id, Link.Cook.AssetTemplate? template, string label, string icon, string description) =>
        shell.Commands.Register(new Command(id, label, () => shell.Content.RequestNewAsset(template))
        {
            Description = description,
            Icon = icon,
            CanExecuteWhen = () => shell.Content.CanChangeContent && shell.Content.Folder != null,
        });
}

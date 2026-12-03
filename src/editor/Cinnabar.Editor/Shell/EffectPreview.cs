using PreviewMesh = Cinnabar.Editor.Link.Protocol.PreviewMesh;

namespace Cinnabar.Editor.Shell;

/// <summary>
/// An open effect preview (see docs/rendering/particles.md#previews): the game's frames of an effect, which plays at
/// the preview's origin over a ground. It shows the cooked effect, which the daemon cooks again when the script editor
/// saves it, so the preview starts it again. A fume opens in the same preview, its volume standing on the ground (see
/// docs/rendering/fumes.md#previews).
/// </summary>
public sealed class EffectPreview : PreviewOwner
{
    // The preview's camera starts here, looking down a little at the effect. A fume's camera is farther by its box's
    // size, from render.FUME_PREVIEW_RADIUS, the radius that this distance frames.
    const float StartYaw = 0.6f;
    const float StartPitch = 0.3f;
    const float StartDistance = 4f;
    const float MaxDistance = 40f;

    internal EffectPreview(EditorShell shell, Link.Cook.Asset asset, string path, int? previewId)
        : base(shell, previewId, StartYaw, StartPitch, StartDistance, MaxDistance)
    {
        Guid = asset.Guid;
        Path = path;
        Title = System.IO.Path.GetFileNameWithoutExtension(path);
        Kind = KindName(asset.Kind);
    }

    /// <summary>What the preview shows, as its messages name it: "effect" or "fume".</summary>
    public string Kind { get; }

    internal static string KindName(Link.Cook.AssetKind kind) => kind == Link.Cook.AssetKind.Fume ? "fume" : "effect";

    public override string Guid { get; }

    public string Path { get; }

    public string Title { get; }

    public override bool PicksMesh => false;

    public override PreviewMesh Mesh => PreviewMesh.Plane;

    public override string Waiting => $"The preview draws once the {Kind} cooks.";

    public override void SetMesh(PreviewMesh mesh)
    {
    }
}

using System.Text.Json;
using Cinnabar.Editor.Model;
using Cinnabar.Editor.Panels;
using Cinnabar.Editor.Link.Protocol;
using LogLevel = Cinnabar.Editor.Model.LogLevel;

namespace Cinnabar.Editor.Shell;

/// <summary>
/// How a viewport draws (see docs/editor/viewport.md#viewport): the debug view, the features that it turns off, the exposure
/// offset, the icons and shapes of lights, volumes and cameras, and its quality in place of the game's. The game draws
/// them while the editor is linked. Each viewport has its own, which its toolbar shows and changes; the commands change the settings viewport's. The
/// settings are the user's, in <c>viewport.json</c>, so they stay across sessions.
/// </summary>
public sealed partial class EditorShell
{
    /// <summary>The settings of a viewport that shows the lit scene, with every feature, the icons and the selection's shapes.</summary>
    public static readonly ViewportSettings DefaultViewportSettings =
        new(DebugView.Lit, false, false, false, false, false, false, false, false, false, false, false, false, false, 0, true, HelperMode.Selected, ViewportPreset.Game, ViewportAa.Game, ViewportGi.Game, 0, ViewportReflections.Game, ViewportLevel.Game, ViewportDenoiser.Game, 0);

    /// <summary>The viewport's choice that keeps the game's quality.</summary>
    public const string GameQualityLabel = "Game's";

    /// <summary>The viewport's quality presets, as a viewport's Quality menu shows them, in <see cref="ViewportPreset"/>'s order.</summary>
    public static IReadOnlyList<string> ViewportPresetNames { get; } = [GameQualityLabel, "Low", "Medium", "High", "Ultra"];

    /// <summary>The viewport's anti-aliasing, as the menu shows it, in <see cref="ViewportAa"/>'s order.</summary>
    public static IReadOnlyList<string> ViewportAaNames { get; } = [GameQualityLabel, "Off", "TAA", "FXAA", "SMAA", "FSR"];

    /// <summary>The viewport's global illumination, as the menu shows it, in <see cref="ViewportGi"/>'s order.</summary>
    public static IReadOnlyList<string> ViewportGiNames { get; } = [GameQualityLabel, "Off", "Screen Cascades", "Split Cascades", "Voxel Cones", "ReSTIR GI"];

    /// <summary>The viewport's reflections, as the menu shows them, in <see cref="ViewportReflections"/>'s order.</summary>
    public static IReadOnlyList<string> ViewportReflectionsNames { get; } = [GameQualityLabel, "Off", "Probes", "Screen Space", "Ray Traced"];

    /// <summary>The viewport's denoiser, as the menu shows it, in <see cref="ViewportDenoiser"/>'s order.</summary>
    public static IReadOnlyList<string> ViewportDenoiserNames { get; } = [GameQualityLabel, "Engine", "ReLAX"];

    /// <summary>A level of the viewport's quality, as the menu shows it, in <see cref="ViewportLevel"/>'s order.</summary>
    public static IReadOnlyList<string> ViewportLevelNames { get; } = [GameQualityLabel, "Low", "Medium", "High", "Ultra"];

    /// <summary>The viewport's render scales, as the menu shows them, and their values; 0 keeps the game's.</summary>
    public static IReadOnlyList<(string Label, float Scale)> ViewportRenderScales { get; } =
        [(GameQualityLabel, 0), ("100%", 1), ("75%", 0.75f), ("67%", 2f / 3), ("50%", 0.5f)];

    public string ViewportRenderScale => ViewportOptions.RenderScale.Get(ViewportSettings);

    public void SetViewportRenderScale(string label) => ViewportSettings = ViewportOptions.RenderScale.Set(ViewportSettings, label);

    /// <summary>How far one press of Brighter or Darker moves a viewport's exposure, in stops.</summary>
    public const float ExposureStep = 0.5f;

    /// <summary>How the viewport that the viewport commands act on draws (see <see cref="SettingsViewport"/>).</summary>
    public ViewportSettings ViewportSettings
    {
        get => SettingsViewport.Settings;
        set => ApplyViewportSettings(SettingsViewport, value);
    }

    /// <summary>Changes how a viewport draws, tells the game, and keeps it for the next session.</summary>
    public void ApplyViewportSettings(EditorViewport viewport, ViewportSettings settings)
    {
        if (settings == viewport.Settings)
        {
            return;
        }
        viewport.Settings = settings;
        SendViewportSettings(viewport);
        SaveViewportFile();
        ViewportSettingsChanged?.Invoke();
    }

    /// <summary>A viewport's settings changed, or another viewport is the active one.</summary>
    public event Action? ViewportSettingsChanged;

    /// <summary>The debug views, by their names as a viewport's Shading menu shows them.</summary>
    public static IReadOnlyList<string> DebugViewNames { get; } = [.. Enum.GetValues<DebugView>().Select(v => FieldValues.Humanize(SnakeCase(v.ToString())))];

    public static string DebugViewName(DebugView view) => DebugViewNames[(int)view];

    public void ChangeExposure(float stops) => ViewportSettings = ViewportSettings with { ExposureOffset = stops == 0 ? 0 : ViewportSettings.ExposureOffset + stops * ExposureStep };

    void SendViewportSettings(EditorViewport viewport)
    {
        if (viewport.Opened != null)
        {
            Host.Send(new SetViewportSettings((uint)viewport.Index, viewport.Settings));
        }
    }

    // LightingOnly is Lighting_Only, as the game names it, which Humanize shows as "Lighting Only".
    static string SnakeCase(string pascal) =>
        string.Concat(pascal.Select((c, i) => i > 0 && char.IsUpper(c) ? "_" + c : c.ToString()));
}

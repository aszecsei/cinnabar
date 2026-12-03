namespace Cinnabar.Editor.Shell;

/// <summary>The editor's own commands. Their IDs are what ribbon layouts and key bindings refer to.</summary>
static partial class EditorCommands
{
    public const string Palette = "app.commandPalette";
    public const string OpenScene = "file.openScene";
    public const string Save = "file.save";
    public const string SaveAs = "file.saveAs";
    public const string SaveAll = "file.saveAll";
    public const string AddScene = "file.addScene";
    public const string CloseScene = "file.closeScene";
    public const string WorldPreviewOff = "world.previewOff";
    public const string WorldPreviewCamera = "world.previewCamera";
    public const string WorldPinPreview = "world.pinPreview";
    public const string WorldOpenPreviewed = "world.openPreviewed";
    public const string Undo = "edit.undo";
    public const string Redo = "edit.redo";
    public const string Cancel = "edit.cancel";
    public const string CreateEntity = "entity.create";
    public const string CreateVolume = "entity.createVolume";
    public const string CreateReflectionProbe = "entity.createReflectionProbe";

    /// <summary>
    /// The ID of the command that adds an entity of a kind of the catalog, by the kind's ID. The kinds that had a
    /// command before the catalog keep its ID, which key bindings may name.
    /// </summary>
    public static string AddEntity(string template) => template switch
    {
        Document.EntityCatalog.EmptyId => CreateEntity,
        "globalVolume" => CreateVolume,
        "reflectionProbe" => CreateReflectionProbe,
        _ => $"entity.add.{template}",
    };
    public const string DuplicateEntity = "entity.duplicate";
    public const string DeleteEntity = "entity.delete";
    public const string RestartHost = "host.restart";
    public const string StopHost = "host.stop";
    public const string RestartCook = "cook.restart";
    public const string NewScript = "content.newScript";
    public const string NewBehaviour = "content.newBehaviour";
    public const string NewSceneAsset = "content.newScene";
    public const string NewMaterial = "content.newMaterial";
    public const string NewMaterialFunction = "content.newMaterialFunction";
    public const string NewMesh = "content.newMesh";
    public const string NewPrefab = "content.newPrefab";
    public const string NewEffect = "content.newEffect";
    public const string NewAnimationGraph = "content.newAnimationGraph";
    public const string NewUiDocument = "content.newUiDocument";
    public const string NewSpriteSheet = "content.newSpriteSheet";
    public const string NewFume = "content.newFume";
    public const string NewBlackboard = "content.newBlackboard";
    public const string NewCutscene = "content.newCutscene";
    public const string NewDecision = "content.newDecision";
    public const string NewUtilityDecision = "content.newUtilityDecision";
    public const string NewGoapDecision = "content.newGoapDecision";
    public const string NewHtnDecision = "content.newHtnDecision";
    public const string MakePrefab = "prefab.make";
    public const string UnpackPrefab = "prefab.unpack";
    public const string UnpackPrefabCompletely = "prefab.unpackCompletely";
    public const string SelectPrefabAsset = "prefab.selectAsset";
    public const string OpenPrefab = "prefab.open";
    public const string ApplyAllPrefab = "prefab.applyAll";
    public const string RevertAllPrefab = "prefab.revertAll";
    public const string MakeVariant = "prefab.makeVariant";
    public const string EditMesh = "mesh.edit";
    public const string ObjectMode = "mesh.objectMode";
    public const string MeshVertices = "mesh.vertices";
    public const string MeshEdges = "mesh.edges";
    public const string MeshFaces = "mesh.faces";
    public const string MeshBlock = "mesh.block";
    public const string MeshGridToggle = "mesh.grid";
    public const string MeshGridFiner = "mesh.gridFiner";
    public const string MeshGridCoarser = "mesh.gridCoarser";
    public const string MeshSelectThrough = "mesh.selectThrough";
    public const string MeshCreate = "mesh.create";
    public const string MeshPrimitive = "mesh.primitive";
    public const string MeshSides = "mesh.sides";
    public const string MeshSegments = "mesh.segments";
    public const string MeshRings = "mesh.rings";
    public const string MeshSteps = "mesh.steps";
    public const string MeshArc = "mesh.arc";
    public const string MeshThickness = "mesh.thickness";
    public const string MeshTubeRadius = "mesh.tubeRadius";
    public const string MeshCut = "mesh.cut";
    public const string MeshDraw = "mesh.draw";
    public const string MeshApplyPoints = "mesh.applyPoints";
    public const string MeshExtrude = "mesh.extrude";
    public const string MeshPushPull = "mesh.pushPull";
    public const string MeshOffset = "mesh.offset";
    public const string MeshInset = "mesh.inset";
    public const string MeshOutset = "mesh.outset";
    public const string MeshDuplicate = "mesh.duplicate";
    public const string MeshCollapse = "mesh.collapse";
    public const string MeshMergeFaces = "mesh.mergeFaces";
    public const string MeshBridge = "mesh.bridge";
    public const string MeshCap = "mesh.cap";
    public const string MeshCarve = "mesh.carve";
    public const string MeshInvert = "mesh.invert";
    public const string MeshRecalculateNormals = "mesh.recalculateNormals";
    public const string MeshNormalAngle = "mesh.normalAngle";
    public const string MeshClean = "mesh.clean";
    public const string MeshDetach = "mesh.detach";
    public const string MeshExtract = "mesh.extract";
    public const string MeshBevel = "mesh.bevel";
    public const string MeshBevelSegments = "mesh.bevelSegments";
    public const string MeshTransformTexture = "mesh.transformTexture";
    public const string MeshSelectLinked = "mesh.selectLinked";
    public const string MeshGrow = "mesh.grow";
    public const string MeshShrink = "mesh.shrink";
    public const string MeshKeepPlanar = "mesh.keepPlanar";
    public const string MeshEditPivot = "mesh.editPivot";
    public const string MeshCenterPivot = "mesh.centerPivot";
    public const string MeshPivotToGrid = "mesh.pivotToGrid";
    public const string MeshDevMaterial = "mesh.devMaterial";
    public const string MeshTexelDensity = "mesh.texelDensity";
    public const string TextureShiftLeft = "texture.shiftLeft";
    public const string TextureShiftRight = "texture.shiftRight";
    public const string TextureShiftUp = "texture.shiftUp";
    public const string TextureShiftDown = "texture.shiftDown";
    public const string TextureRotateLeft = "texture.rotateLeft";
    public const string TextureRotateRight = "texture.rotateRight";
    public const string TextureScaleUp = "texture.scaleUp";
    public const string TextureScaleDown = "texture.scaleDown";
    public const string TextureResetScale = "texture.resetScale";
    public const string TextureAlignWorld = "texture.alignWorld";
    public const string TextureAlignFace = "texture.alignFace";
    public const string TextureAlignEdge = "texture.alignEdge";
    public const string TextureAlignToFace = "texture.alignToFace";
    public const string TextureFit = "texture.fit";
    public const string TextureFitU = "texture.fitU";
    public const string TextureFitV = "texture.fitV";
    public const string TextureJustifyLeft = "texture.justifyLeft";
    public const string TextureJustifyRight = "texture.justifyRight";
    public const string TextureJustifyTop = "texture.justifyTop";
    public const string TextureJustifyBottom = "texture.justifyBottom";
    public const string TextureJustifyCenter = "texture.justifyCenter";
    public const string TextureFlipU = "texture.flipU";
    public const string TextureFlipV = "texture.flipV";
    public const string TextureHotspot = "texture.hotspot";
    public const string TextureHotspotNext = "texture.hotspotNext";
    public const string TextureHotspotRandom = "texture.hotspotRandom";
    public const string NewFolder = "content.newFolder";
    public const string RenameAsset = "content.rename";
    public const string DuplicateAsset = "content.duplicate";
    public const string DeleteAsset = "content.delete";
    public const string Reimport = "content.reimport";
    public const string ResetLayout = "view.resetLayout";
    public const string Workspace = "window.workspace";

    /// <summary>The ID of the command that makes a workspace the active one, by the workspace's ID.</summary>
    public static string WorkspaceSwitch(string workspace) => $"window.workspace.{workspace}";
    public const string Stats = "view.stats";
    public const string CaptureFrame = "profile.captureFrame";
    public const string CaptureWorstFrame = "profile.captureWorst";
    public const string RecordZones = "profile.record";
    public const string Screenshot = "capture.screenshot";
    public const string CaptureGif = "capture.gif";
    public const string CollapseRibbon = "view.collapseRibbon";
    public const string ViewportScale = "viewport.scale";
    public const string SceneLayout = "viewport.layout";
    public const string ViewProjection = "viewport.projection";
    public const string View2D = "viewport.view2d";

    /// <summary>The ID of the command that puts a scene view, by its number, in the Scene or takes it out.</summary>
    public static string SceneViewToggle(int index) => $"viewport.view.{index}";

    public const string SceneView = "viewport.scene";
    public const string GameView = "viewport.game";
    public const string SelectAll = "edit.selectAll";
    public const string PopOutContentBrowser = "window.popOutContentBrowser";
    public const string PlayMode = "mode.play";
    public const string PauseMode = "mode.pause";
    public const string StepFrame = "mode.step";
    public const string StopMode = "mode.stop";
    public const string HideSelected = "entity.hide";
    public const string ShowAll = "entity.showAll";
    public const string LockSelected = "entity.lock";
    public const string SelectTool = "tool.select";
    public const string MoveTool = "tool.move";
    public const string RotateTool = "tool.rotate";
    public const string ScaleTool = "tool.scale";
    public const string NavPathTool = "tool.nav-path";
    public const string LandscapeTool = "tool.landscape";
    public const string LandscapeBrush = "landscape.brush";
    public const string LandscapeRadius = "landscape.radius";
    public const string LandscapeStrength = "landscape.strength";
    public const string LandscapeFalloff = "landscape.falloff";
    public const string LandscapeLayer = "landscape.layer";
    public const string LandscapeDensity = "landscape.density";
    public const string LocalSpace = "tool.localSpace";
    public const string Snap = "tool.snap";
    public const string FrameSelected = "viewport.frameSelected";
    /// <summary>Opens a graph canvas's add menu at the mouse, which only a focused canvas takes.</summary>
    public const string AddNode = "graph.addNode";
    public const string FrameScene = "viewport.frameScene";
    public const string OrbitSelection = "viewport.orbitSelection";
    public const string DebugView = "view.debugView";
    public const string TemporalAa = "view.temporalAa";
    public const string Bloom = "view.bloom";
    public const string ToneMapping = "view.toneMapping";
    public const string Fog = "view.fog";
    public const string Clouds = "view.clouds";
    public const string Fumes = "view.fumes";
    public const string AmbientOcclusion = "view.ambientOcclusion";
    public const string GlobalIllumination = "view.globalIllumination";
    public const string Shadows = "view.shadows";
    public const string PostEffects = "view.postEffects";
    public const string OcclusionCulling = "view.occlusionCulling";
    public const string MeshletHierarchy = "view.meshletHierarchy";
    public const string ShadingStats = "view.shadingStats";
    public const string Icons = "view.icons";
    public const string AspectMask = "view.aspectMask";
    public const string SafeAreas = "view.safeAreas";
    public const string Thirds = "view.thirds";
    public const string CameraInfo = "view.cameraInfo";
    public const string Helpers = "view.helpers";
    public const string ExposureUp = "view.exposureUp";
    public const string ExposureDown = "view.exposureDown";
    public const string ExposureReset = "view.exposureReset";
    public const string ViewportQuality = "view.quality";
    public const string ViewportAntiAliasing = "view.antiAliasing";
    public const string ViewportGiTechnique = "view.giTechnique";
    public const string ViewportRenderScale = "view.renderScale";
    public const string ViewportReflections = "view.reflections";
    public const string ViewportReflectionsLevel = "view.reflectionsLevel";
    public const string ViewportDenoiser = "view.denoiser";
    public const string CaptureProbe = "reflections.captureProbe";
    public const string CaptureAllProbes = "reflections.captureAllProbes";
    public const string OpenProject = "project.open";
    public const string BuildProject = "project.build";
    public const string ExportProject = "project.export";
    public const string RunGame = "game.run";
    public const string StopGame = "game.stop";
    public const string ProjectOutput = "project.output";
    public const string UserOutput = "project.userOutput";
    public const string ProjectQuality = "project.quality";
    public const string UserQuality = "project.userQuality";
    public const string AtmosphereSelect = "atmosphere.select";
    public const string AtmosphereMode = "atmosphere.mode";
    public const string LinkSun = "atmosphere.linkSun";
    public const string AimSun = "atmosphere.aimSun";
    public const string Stars = "atmosphere.stars";
    public const string Moon = "atmosphere.moon";
    public const string AtmosphereFog = "atmosphere.fog";
    public const string AtmosphereClouds = "atmosphere.clouds";
    public const string AtmosphereWeatherSource = "atmosphere.weatherSource";
    public const string AtmosphereCenterWeather = "atmosphere.centerWeather";

    /// <summary>The commands that set the time of day, the sky, the fog and the weather to a preset.</summary>
    public static string TimeOfDay(string name) => $"atmosphere.time.{name.ToLowerInvariant()}";

    public static string SkyPreset(string name) => $"atmosphere.sky.{name.ToLowerInvariant()}";

    public static string FogPreset(string name) => $"atmosphere.fog.{name.ToLowerInvariant()}";

    public static string WeatherPreset(string name) => $"atmosphere.weather.{name.ToLowerInvariant()}";

    /// <summary>The command that shows or hides a panel.</summary>
    public static string Panel(string panelId) => $"view.panel.{panelId}";

    public static void Register(EditorShell shell)
    {
        RegisterScene(shell);
        RegisterWorld(shell);
        RegisterMesh(shell);
        RegisterTexture(shell);
        RegisterMeshSelection(shell);
        RegisterPlay(shell);
        RegisterSceneView(shell);
        RegisterHost(shell);
        RegisterContent(shell);
        RegisterWindow(shell);
        RegisterRendering(shell);
        RegisterAtmosphere(shell);
        RegisterReflections(shell);
        RegisterProfiler(shell);
        RegisterCapture(shell);
        RegisterGameWindow(shell);
        RegisterProject(shell);
        RegisterCutscenes(shell);
        RegisterCutsceneCameras(shell);
    }

    static string Nearest(IReadOnlyList<string> options, double value) => options.MinBy(o => Math.Abs(double.Parse(o, System.Globalization.CultureInfo.InvariantCulture) - value))!;
    static double Number(string value) => double.Parse(value, System.Globalization.CultureInfo.InvariantCulture);

    static double NearestOf(IReadOnlyList<double> options, double value) => options.MinBy(o => Math.Abs(o - value));

    static string Meters(double meters) => string.Create(System.Globalization.CultureInfo.InvariantCulture, $"{meters:0.##} m");

    static string Percent(double share) => string.Create(System.Globalization.CultureInfo.InvariantCulture, $"{share * 100:0}%");
}

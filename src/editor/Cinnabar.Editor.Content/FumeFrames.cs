using System.Text.RegularExpressions;

namespace Cinnabar.Editor.Content;

/// <summary>
/// A fume's frames setting as New Fume finds it from the OpenVDB files that the author picks (see
/// docs/content/kinds/fumes.md#new-fume): <see cref="Frames"/> is the setting's value, such as
/// <c>smoke/smoke_####.vdb 1 120</c>, or <c>dust.vdb</c> for one still file, and <see cref="Name"/> is a name for the
/// new fume, the files' name without the frame's number. <see cref="Error"/> says why the files make no sequence.
/// </summary>
public sealed record FumeFrames(string Frames, string Name, string? Error)
{
    static readonly Regex Numbered = new(@"^(?<stem>.*?)(?<digits>\d+)(?<rest>\D*)$", RegexOptions.CultureInvariant);

    /// <summary>The most frames that a fume has, as the cooker's <c>FUME_MAX_FRAMES</c>.</summary>
    public const int MaxFrames = 10000;

    /// <summary>
    /// The frames of files, each an absolute path, for a fume in the folder <paramref name="folder"/>. The files are in
    /// that folder or under it, all in one folder, and differ only in a run of digits of one width, which counts up by
    /// one from the first to the last with none missing. A fume's text splits its frames setting at spaces and gives #
    /// to the frame's number, so a path with a space or a # in it, outside the number, makes no fume.
    /// </summary>
    public static FumeFrames Find(IReadOnlyList<string> files, string folder)
    {
        if (files.Count == 0)
        {
            return Fail("Pick the OpenVDB files of a sequence.");
        }
        var root = Path.GetFullPath(folder).TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
        var relative = new List<string>();
        foreach (var file in files)
        {
            var full = Path.GetFullPath(file);
            if (!full.StartsWith(root, StringComparison.OrdinalIgnoreCase))
            {
                return Fail($"{Path.GetFileName(file)} is not in the content browser's folder or under it: a fume names its frames beside itself.");
            }
            if (!string.Equals(Path.GetExtension(full), ".vdb", StringComparison.OrdinalIgnoreCase))
            {
                return Fail($"{Path.GetFileName(file)} is not an OpenVDB file.");
            }
            var path = full[root.Length..].Replace('\\', '/');
            if (path.Any(char.IsWhiteSpace) || path.Contains('#'))
            {
                return Fail($"{path} has a space or a # in its path, which a fume's frames setting cannot name: rename it.");
            }
            relative.Add(path);
        }
        var dirs = relative.Select(r => r.Contains('/') ? r[..r.LastIndexOf('/')] : "").Distinct().ToList();
        if (dirs.Count > 1)
        {
            return Fail("The files are in more than one folder.");
        }
        var dir = dirs[0] == "" ? "" : dirs[0] + "/";
        var names = relative.Select(r => r[dir.Length..]).Distinct().ToList();
        if (names.Count == 1)
        {
            var still = names[0];
            return new FumeFrames(dir + still, Path.GetFileNameWithoutExtension(still), null);
        }
        var frames = new List<(int Number, string Name)>();
        string? stem = null, rest = null;
        var width = 0;
        foreach (var name in names)
        {
            var bare = Path.GetFileNameWithoutExtension(name);
            var m = Numbered.Match(bare);
            if (!m.Success)
            {
                return Fail($"{name} has no frame number.");
            }
            var digits = m.Groups["digits"].Value;
            var thisRest = m.Groups["rest"].Value + Path.GetExtension(name);
            if (stem == null)
            {
                (stem, rest, width) = (m.Groups["stem"].Value, thisRest, digits.Length);
            }
            else if (m.Groups["stem"].Value != stem || thisRest != rest)
            {
                return Fail($"{name} is not named as {names[0]} is: the files are not one sequence.");
            }
            else if (digits.Length != width)
            {
                return Fail($"The frame numbers of {names[0]} and {name} have different widths: a fume pads each number to one width.");
            }
            if (!int.TryParse(digits, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out var number))
            {
                return Fail($"The frame number of {name} is too large.");
            }
            frames.Add((number, name));
        }
        if (frames.Count > MaxFrames)
        {
            return Fail($"A fume has at most {MaxFrames} frames, and these are {frames.Count}.");
        }
        frames.Sort((a, b) => a.Number.CompareTo(b.Number));
        for (var i = 1; i < frames.Count; i++)
        {
            if (frames[i].Number != frames[i - 1].Number + 1)
            {
                return Fail($"Frame {frames[i - 1].Number + 1} is missing, between {frames[i - 1].Name} and {frames[i].Name}.");
            }
        }
        var pattern = $"{dir}{stem}{new string('#', width)}{rest}";
        var fumeName = stem!.TrimEnd('_', '-', '.', ' ');
        if (fumeName == "")
        {
            fumeName = "new_fume";
        }
        return new FumeFrames($"{pattern} {frames[0].Number} {frames[^1].Number}", fumeName, null);
    }

    static FumeFrames Fail(string error) => new("", "", error);
}

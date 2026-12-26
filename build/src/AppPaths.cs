using System;
using System.Collections.Generic;
using System.IO;

// Single place that knows where the grouped PowerShell scripts live.
// The launchers sit in the install root that owns lib\paths.ps1, config.json
// and version.json. InstallRoot() still accepts a launcher one folder down.
static class AppPaths
{
    static readonly Dictionary<string, string> Scripts = BuildMap();

    static Dictionary<string, string> BuildMap()
    {
        Dictionary<string, string> m = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        m["collect.ps1"] = @"scripts\collect.ps1";
        m["run-task.ps1"] = @"scripts\run-task.ps1";
        m["tray.ps1"] = @"scripts\tray.ps1";
        m["settings-server.ps1"] = @"scripts\settings-server.ps1";
        m["setup.ps1"] = @"scripts\setup.ps1";
        m["uninstall.ps1"] = @"scripts\uninstall.ps1";
        m["query.ps1"] = @"scripts\query.ps1";
        m["open-bimpression.ps1"] = @"scripts\open-bimpression.ps1";
        m["actions.ps1"] = @"scripts\ai\actions.ps1";
        m["ai-index.ps1"] = @"scripts\ai\ai-index.ps1";
        m["ai-setup.ps1"] = @"scripts\ai\ai-setup.ps1";
        m["preset.ps1"] = @"scripts\ai\preset.ps1";
        m["signals.ps1"] = @"scripts\ai\signals.ps1";
        m["eval.ps1"] = @"scripts\ai\eval.ps1";
        m["revisit.ps1"] = @"scripts\ai\revisit.ps1";
        m["backup-cold.ps1"] = @"scripts\ops\backup-cold.ps1";
        m["backup-package.ps1"] = @"scripts\ops\backup-package.ps1";
        m["restore.ps1"] = @"scripts\ops\restore.ps1";
        m["register-task.ps1"] = @"scripts\ops\register-task.ps1";
        m["doctor.ps1"] = @"scripts\ops\doctor.ps1";
        m["selftest.ps1"] = @"scripts\ops\selftest.ps1";
        m["verify-files.ps1"] = @"scripts\ops\verify-files.ps1";
        m["check-update.ps1"] = @"scripts\ops\check-update.ps1";
        m["export.ps1"] = @"scripts\ops\export.ps1";
        m["report.ps1"] = @"scripts\ops\report.ps1";
        m["share.ps1"] = @"scripts\ui\share.ps1";
        m["gui-smoke.ps1"] = @"scripts\ui\gui-smoke.ps1";
        m["gui-uia.ps1"] = @"scripts\ui\gui-uia.ps1";
        m["fetch.ps1"] = @"scripts\ext\fetch.ps1";
        m["fetch-media.ps1"] = @"scripts\ext\fetch-media.ps1";
        m["fetch-covers-hd.ps1"] = @"scripts\ext\fetch-covers-hd.ps1";
        m["archive-articles.ps1"] = @"scripts\ext\archive-articles.ps1";
        m["watch-ups.ps1"] = @"scripts\ext\watch-ups.ps1";
        m["watch-comments.ps1"] = @"scripts\ext\watch-comments.ps1";
        m["content-write.ps1"] = @"scripts\ext\content-write.ps1";
        m["drafts.ps1"] = @"scripts\ext\drafts.ps1";
        m["build-exe.ps1"] = @"build\build-exe.ps1";
        m["build-installer.ps1"] = @"build\build-installer.ps1";
        m["build-release.ps1"] = @"build\build-release.ps1";
        m["make-icon.ps1"] = @"build\make-icon.ps1";
        return m;
    }

    public static string InstallRoot()
    {
        string dir = AppDomain.CurrentDomain.BaseDirectory.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        if (File.Exists(Path.Combine(dir, @"lib\paths.ps1"))) return dir;
        string parent = Path.GetDirectoryName(dir);
        if (!string.IsNullOrEmpty(parent) && File.Exists(Path.Combine(parent, @"lib\paths.ps1"))) return parent;
        return dir;
    }

    public static string Script(string root, string name)
    {
        string rel;
        if (!Scripts.TryGetValue(name, out rel)) rel = name;
        string mapped = Path.Combine(root, rel);
        if (File.Exists(mapped)) return mapped;
        string flat = Path.Combine(root, name);
        if (File.Exists(flat)) return flat;
        return mapped;
    }
}

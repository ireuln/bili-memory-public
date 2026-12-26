using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Win32;

class BiliMemoryLauncher
{
    static string Root;
    const string ExtensionId = "mmmmlaojoakhcpcndgkmeafpeklpcefp";
    const string ExtFolderName = "bili-impression";

    static string PsExe
    {
        get
        {
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),
                @"System32\WindowsPowerShell\v1.0\powershell.exe");
        }
    }

    static void Log(string message)
    {
        try
        {
            string dir = Path.Combine(Path.GetTempPath(), "bili-memory-logs");
            Directory.CreateDirectory(dir);
            File.AppendAllText(Path.Combine(dir, "launcher.log"),
                DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff") + " " + message + Environment.NewLine);
        }
        catch { }
    }

    [STAThread]
    static void Main()
    {
        Root = AppPaths.InstallRoot();
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);

        bool settings = false;
        foreach (string a in Environment.GetCommandLineArgs())
        {
            if (a == "-settings" || a == "--settings") settings = true;
        }

        Log("start dir=" + Root + " settings=" + settings);
        List<string> bad = VerifyFiles();
        if (bad.Count > 0)
        {
            bool sumsStale = File.Exists(Path.Combine(Root, "SHA256SUMS.txt"));
            string msg = "检测到文件缺失或被修改。常见原因有三个：\r\n\r\n"
                + "  1. 杀毒软件把脚本隔离了（火绒/Defender 都可能）\r\n"
                + "  2. 手动替换了个别脚本，但没有一起换掉 SHA256SUMS.txt\r\n"
                + "  3. 用编辑器改过脚本（保存后哈希就变了）\r\n\r\n"
                + "不一致的文件：\r\n";
            for (int i = 0; i < bad.Count && i < 8; i++) msg += "  " + bad[i] + "\r\n";
            if (bad.Count > 8) msg += "  ... 共 " + bad.Count + " 个\r\n";
            if (sumsStale)
            {
                msg += "\r\n最省事的做法：重新解压发布包，只保留你的 config.json 与数据目录。";
            }
            else
            {
                msg += "\r\nSHA256SUMS.txt 不见了：请重新解压完整的发布包。";
            }
            UiNotice.Show("B印象 - 完整性检查", msg, NoticeKind.Warn);
            Log("integrity issues: " + string.Join("; ", bad.ToArray()));
            if (!File.Exists(AppPaths.Script(Root, "tray.ps1")) || !File.Exists(AppPaths.Script(Root, "setup.ps1")))
            {
                return;
            }
        }

        if (settings)
        {
            Application.Run(new SettingsForm());
        }
        else if (!File.Exists(Path.Combine(Root, "config.json")))
        {
            Application.Run(new FirstRunWizard());
        }
        else
        {
            StartTray();
        }
    }

    static List<string> VerifyFiles()
    {
        var bad = new List<string>();
        string sums = Path.Combine(Root, "SHA256SUMS.txt");
        if (!File.Exists(sums)) return bad;
        foreach (string raw in File.ReadAllLines(sums, Encoding.UTF8))
        {
            string line = raw.Trim();
            if (line.Length == 0) continue;
            int sp = line.IndexOf("  ");
            if (sp < 0) continue;
            string expected = line.Substring(0, sp).Trim().ToLowerInvariant();
            string rel = line.Substring(sp + 2).Trim();
            string path = Path.Combine(Root, rel.Replace('/', '\\'));
            if (!File.Exists(path)) { bad.Add("缺失: " + rel); continue; }
            string actual = Hash(path);
            if (actual != expected) bad.Add("已修改: " + rel);
        }
        return bad;
    }

    static string Hash(string path)
    {
        using (var sha = SHA256.Create())
        using (var fs = File.OpenRead(path))
        {
            byte[] hash = sha.ComputeHash(fs);
            var sb = new StringBuilder();
            foreach (byte b in hash) sb.Append(b.ToString("x2"));
            return sb.ToString();
        }
    }

    static void StartTray()
    {
        try
        {
            string script = AppPaths.Script(Root, "tray.ps1");
            if (!File.Exists(script)) { Log("missing tray.ps1"); return; }

            // 优先经计划任务拉起托盘：某些安全软件会把"未签名 exe 派生的子进程"
            // 降到 Low 完整性，导致 powershell 连 %TEMP% / 数据目录都写不了。
            const string task = "B-Tray";
            if (RunTaskCom(task)) { Log("started tray via task " + task + " (COM)"); return; }
            Log("COM run failed: " + LastCmdOut);

            const string run = "/Run /TN \"" + task + "\"";
            int rc = RunHidden("schtasks.exe", run, 8000);
            if (rc == 0) { Log("started tray via task " + task); return; }
            Log("task run rc=" + rc + " out=" + LastCmdOut + ", direct fallback");

            var psi = new ProcessStartInfo();
            psi.FileName = PsExe;
            psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\"";
            psi.WorkingDirectory = Root;
            psi.UseShellExecute = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            Process.Start(psi);
            Log("launched tray.ps1 (direct fallback)");
        }
        catch (Exception ex)
        {
            Log("ERROR " + ex);
            UiNotice.Show("B印象", ex.Message, NoticeKind.Error);
        }
    }

    static bool RunTaskCom(string name)
    {
        try
        {
            Type t = Type.GetTypeFromProgID("Schedule.Service");
            if (t == null) { LastCmdOut = "no Schedule.Service"; return false; }
            object svc = Activator.CreateInstance(t);
            t.InvokeMember("Connect", BindingFlags.InvokeMethod, null, svc, new object[] { });
            object root = t.InvokeMember("GetFolder", BindingFlags.InvokeMethod, null, svc, new object[] { "\\" });
            object task = root.GetType().InvokeMember("GetTask", BindingFlags.InvokeMethod, null, root, new object[] { name });
            task.GetType().InvokeMember("Run", BindingFlags.InvokeMethod, null, task, new object[] { null });
            return true;
        }
        catch (Exception ex) { LastCmdOut = ex.GetType().Name + ": " + ex.Message; return false; }
    }

    static string LastCmdOut = "";

    static int RunHidden(string file, string args, int timeoutMs)
    {
        try
        {
            var psi = new ProcessStartInfo(file, args);
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            var p = Process.Start(psi);
            if (p == null) return -1;
            if (!p.WaitForExit(timeoutMs)) { try { p.Kill(); } catch { } return -2; }
            LastCmdOut = (p.StandardOutput.ReadToEnd() + " " + p.StandardError.ReadToEnd()).Trim();
            return p.ExitCode;
        }
        catch (Exception ex) { LastCmdOut = "EX " + ex.Message; return -3; }
    }

    // ---- shared helpers -----------------------------------------------------

    static string DefaultDataDir()
    {
        string d = "D:\\bili-archive";
        if (!Directory.Exists("D:\\"))
            d = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "bili-archive");
        return d;
    }

    // P0-A fix: keep the backup directory next to the data directory, never at a
    // drive root (a normal user cannot write to C:\ and the wizard used to fail).
    static string DefaultBackupDir(string dataDir)
    {
        try
        {
            string parent = Path.GetDirectoryName(Path.GetFullPath(dataDir).TrimEnd('\\'));
            if (string.IsNullOrEmpty(parent) || parent.TrimEnd('\\').Length <= 2)
                parent = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "bili-archive");
            return Path.Combine(parent, "bili-backup");
        }
        catch { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "bili-backup"); }
    }

    static bool IsDirWritable(string dir)
    {
        try
        {
            Directory.CreateDirectory(dir);
            string probe = Path.Combine(dir, ".bili-write-probe");
            File.WriteAllText(probe, "ok");
            File.Delete(probe);
            return true;
        }
        catch { return false; }
    }

    static string FindBrowser(out bool edge)
    {
        edge = false;
        string[] candidates = new string[] {
            @"C:\Program Files\Google\Chrome\Application\chrome.exe",
            @"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
            @"C:\Program Files\Microsoft\Edge\Application\msedge.exe",
            @"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe"
        };
        foreach (string c in candidates)
        {
            if (File.Exists(c))
            {
                edge = c.ToLowerInvariant().Contains("msedge");
                return c;
            }
        }
        try
        {
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe"))
                if (k != null) return (string)k.GetValue("");
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\msedge.exe"))
                if (k != null) { edge = true; return (string)k.GetValue(""); }
        }
        catch { }
        return null;
    }

    static string FindExtensionSource()
    {
        string[] candidates = new string[] {
            Path.Combine(Root, "扩展", ExtFolderName),
            Path.Combine(Root, "release", ExtFolderName)
        };
        foreach (string c in candidates)
            if (File.Exists(Path.Combine(c, "manifest.json"))) return c;
        return null;
    }

    static void CopyDir(string src, string dst)
    {
        Directory.CreateDirectory(dst);
        foreach (string file in Directory.GetFiles(src))
            File.Copy(file, Path.Combine(dst, Path.GetFileName(file)), true);
        foreach (string dir in Directory.GetDirectories(src))
            CopyDir(dir, Path.Combine(dst, Path.GetFileName(dir)));
    }

    static string GetDataRootFromConfig()
    {
        try
        {
            string cfg = Path.Combine(Root, "config.json");
            if (!File.Exists(cfg)) return "";
            var ser = new JavaScriptSerializer();
            var map = ser.Deserialize<Dictionary<string, object>>(File.ReadAllText(cfg, Encoding.UTF8));
            if (map != null && map.ContainsKey("DataRoot")) return (string)map["DataRoot"];
        }
        catch { }
        return "";
    }

    // Detect the extension in Chrome/Edge profiles. "Local Extension Settings"
    // is created for unpacked extensions too and survives restarts, so it is a
    // reliable "has been installed" signal on both browsers.
    static bool DetectExtension()
    {
        try
        {
            string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            string[] userData = new string[] {
                Path.Combine(local, "Google", "Chrome", "User Data"),
                Path.Combine(local, "Microsoft", "Edge", "User Data")
            };
            foreach (string ud in userData)
            {
                if (!Directory.Exists(ud)) continue;
                foreach (string profile in Directory.GetDirectories(ud))
                {
                    string p = Path.GetFileName(profile);
                    if (p != "Default" && !p.StartsWith("Profile ")) continue;
                    if (Directory.Exists(Path.Combine(profile, "Local Extension Settings", ExtensionId))) return true;
                    if (Directory.Exists(Path.Combine(profile, "Extensions", ExtensionId))) return true;
                }
            }
        }
        catch { }
        return false;
    }

    static string InstallExtension(string dataRoot)
    {
        string src = FindExtensionSource();
        string dst = Path.Combine(dataRoot, "扩展", ExtFolderName);
        try
        {
            if (src != null)
            {
                CopyDir(src, dst);
                return dst;
            }
            if (Directory.Exists(dst)) return dst;
            return "";
        }
        catch (Exception ex)
        {
            Log("extension copy failed: " + ex.Message);
            return "";
        }
    }

    static void OpenExtensionGuide(string dataRoot)
    {
        string target = InstallExtension(dataRoot);
        bool edge;
        string browser = FindBrowser(out edge);
        string url = edge ? "edge://extensions/" : "chrome://extensions/";

        string steps =
            "安装浏览器扩展（三步）：\r\n\r\n" +
            "1. 在打开的扩展管理页右上角，打开「开发者模式」；\r\n" +
            "2. 点「加载已解压的扩展程序」；\r\n" +
            "3. 选择这个文件夹：\r\n" +
            (target.Length > 0 ? target : "（发布包未包含扩展文件夹）") + "\r\n\r\n";

        if (target.Length > 0)
        {
            try { Clipboard.SetText(target); steps += "完整路径已复制到剪贴板。\r\n\r\n"; }
            catch { }
        }
        else
        {
            steps += "发布包未包含 bili-impression 文件夹。请把扩展目录放到：\r\n" +
                     Path.Combine(Root, "扩展", ExtFolderName) + "\r\n再点一次。\r\n\r\n";
        }
        steps += "注意：Chrome 137 起已禁止命令行加载扩展，必须这样手动加载一次。";

        if (browser != null)
        {
            try { Process.Start(browser, url); }
            catch (Exception ex) { Log("open browser failed: " + ex.Message); }
        }
        else
        {
            steps += "\r\n\r\n没有找到 Edge 或 Chrome，请手动打开浏览器访问 " + url;
        }
        MessageBox.Show(steps, "安装浏览器扩展", MessageBoxButtons.OK, MessageBoxIcon.Information);
    }

    // ---- first-run wizard ----------------------------------------------------

    class FirstRunWizard : Form
    {
        Panel[] pages;
        int step;
        Label lblError;
        TextBox txtData;
        TextBox txtBackup;
        CheckBox chkTray;
        ComboBox cboLang;
        Label lblStatus;
        Label lblExtState;
        Button btnBack;
        Button btnNext;
        Button btnFinish;
        string dataRoot = "";
        string backupRoot = "";
        bool installing = false;
        bool trayRegistered = false;

        public FirstRunWizard()
        {
            Text = "B印象 - 首次安装";
            Width = 640;
            Height = 470;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            Font = new System.Drawing.Font("Microsoft YaHei UI", 9F);

            pages = new Panel[5];
            for (int i = 0; i < pages.Length; i++)
            {
                pages[i] = new Panel();
                pages[i].SetBounds(16, 12, 590, 340);
                pages[i].Visible = false;
                Controls.Add(pages[i]);
            }

            BuildWelcome(pages[0]);
            BuildDirPage(pages[1]);
            BuildOptions(pages[2]);
            BuildProgress(pages[3]);
            BuildDone(pages[4]);

            lblError = new Label();
            lblError.ForeColor = Color.Firebrick;
            lblError.SetBounds(18, 356, 560, 40);
            Controls.Add(lblError);

            btnBack = new Button(); btnBack.Text = "上一步"; btnBack.SetBounds(370, 405, 80, 30);
            btnBack.Click += delegate { if (step > 0 && !installing) ShowStep(step - 1); };
            Controls.Add(btnBack);

            btnNext = new Button(); btnNext.Text = "下一步"; btnNext.SetBounds(460, 405, 90, 30);
            btnNext.Click += delegate { Next(); };
            Controls.Add(btnNext);

            btnFinish = new Button(); btnFinish.Text = "完成"; btnFinish.SetBounds(560, 405, 70, 30);
            btnFinish.Visible = false;
            btnFinish.Click += delegate { Close(); };
            Controls.Add(btnFinish);

            ShowStep(0);
        }

        void BuildWelcome(Panel p)
        {
            Label title = new Label();
            title.Text = "B印象 首次安装";
            title.Font = new System.Drawing.Font("Microsoft YaHei UI", 15F, System.Drawing.FontStyle.Bold);
            title.SetBounds(0, 0, 560, 40);
            p.Controls.Add(title);

            Label body = new Label();
            body.Text =
                "B印象 把你的 B 站收藏、观看历史、关注动态、收藏夹快照按天采集，保存成\r\n" +
                "本地可检索的文件。数据只写本机磁盘，不碰账号密码，不依赖云端。\r\n\r\n" +
                "运行需要：\r\n" +
                "  · Windows 10 1809 或更高\r\n" +
                "  · 系统自带的 Windows PowerShell 5.1\r\n" +
                "  · Edge 或 Chrome（采集时临时起一个专用浏览器窗口）\r\n\r\n" +
                "接下来需要三步：选数据目录、确认选项、安装。";
            body.SetBounds(0, 52, 560, 230);
            p.Controls.Add(body);
        }

        void BuildDirPage(Panel p)
        {
            Label title = new Label();
            title.Text = "选择数据保存位置";
            title.Font = new System.Drawing.Font("Microsoft YaHei UI", 12F, System.Drawing.FontStyle.Bold);
            title.SetBounds(0, 0, 560, 32);
            p.Controls.Add(title);

            Label l1 = new Label(); l1.Text = "数据目录"; l1.SetBounds(0, 52, 80, 22); p.Controls.Add(l1);
            txtData = new TextBox(); txtData.SetBounds(84, 49, 390, 24); p.Controls.Add(txtData);
            Button b1 = new Button(); b1.Text = "浏览..."; b1.SetBounds(482, 48, 78, 26);
            b1.Click += delegate { Browse(txtData); }; p.Controls.Add(b1);

            Label l2 = new Label(); l2.Text = "备份目录"; l2.SetBounds(0, 92, 80, 22); p.Controls.Add(l2);
            txtBackup = new TextBox(); txtBackup.SetBounds(84, 89, 390, 24); p.Controls.Add(txtBackup);
            Button b2 = new Button(); b2.Text = "浏览..."; b2.SetBounds(482, 88, 78, 26);
            b2.Click += delegate { Browse(txtBackup); }; p.Controls.Add(b2);

            Label note = new Label();
            note.Text = "两个目录都会自动创建。数据目录建议放在空间较大的盘；备份目录默认放在数据目录旁边。\r\n" +
                        "不少于 2 GB 可用空间。";
            note.ForeColor = Color.DimGray;
            note.SetBounds(0, 128, 560, 44);
            p.Controls.Add(note);
        }

        void BuildOptions(Panel p)
        {
            Label title = new Label();
            title.Text = "确认选项";
            title.Font = new System.Drawing.Font("Microsoft YaHei UI", 12F, System.Drawing.FontStyle.Bold);
            title.SetBounds(0, 0, 560, 32);
            p.Controls.Add(title);

            chkTray = new CheckBox();
            chkTray.Text = "开机自动启动托盘（推荐）";
            chkTray.Checked = true;
            chkTray.SetBounds(4, 56, 300, 24);
            p.Controls.Add(chkTray);

            Label l3 = new Label(); l3.Text = "界面语言"; l3.SetBounds(0, 96, 80, 22); p.Controls.Add(l3);
            cboLang = new ComboBox(); cboLang.DropDownStyle = ComboBoxStyle.DropDownList;
            cboLang.Items.Add("zh-CN"); cboLang.Items.Add("en-US");
            cboLang.SelectedIndex = 0;
            cboLang.SetBounds(84, 93, 140, 24);
            p.Controls.Add(cboLang);
        }

        void BuildProgress(Panel p)
        {
            Label title = new Label();
            title.Text = "正在安装";
            title.Font = new System.Drawing.Font("Microsoft YaHei UI", 12F, System.Drawing.FontStyle.Bold);
            title.SetBounds(0, 0, 560, 32);
            p.Controls.Add(title);

            lblStatus = new Label();
            lblStatus.Text = "准备中...";
            lblStatus.SetBounds(0, 52, 560, 200);
            p.Controls.Add(lblStatus);
        }

        void BuildDone(Panel p)
        {
            Label title = new Label();
            title.Text = "安装完成";
            title.Font = new System.Drawing.Font("Microsoft YaHei UI", 13F, System.Drawing.FontStyle.Bold);
            title.SetBounds(0, 0, 560, 34);
            p.Controls.Add(title);

            Label body = new Label();
            body.Text = "托盘图标已经出现在任务栏右下角。下面三件事都可以稍后在托盘菜单里补做：";
            body.SetBounds(0, 44, 560, 40);
            p.Controls.Add(body);

            Button login = new Button(); login.Text = "扫码登录"; login.SetBounds(0, 100, 120, 32);
            login.Click += delegate { RunLogin(); }; p.Controls.Add(login);

            Button ext = new Button(); ext.Text = "安装浏览器扩展"; ext.SetBounds(136, 100, 150, 32);
            ext.Click += delegate { OpenExtensionGuide(dataRoot.Length > 0 ? dataRoot : DefaultDataDir()); RefreshExtState(); }; p.Controls.Add(ext);

            Button settings = new Button(); settings.Text = "打开设置页"; settings.SetBounds(302, 100, 120, 32);
            settings.Click += delegate { OpenSettings(); }; p.Controls.Add(settings);

            lblExtState = new Label();
            lblExtState.Text = "";
            lblExtState.ForeColor = Color.DimGray;
            lblExtState.SetBounds(0, 150, 560, 24);
            p.Controls.Add(lblExtState);
        }

        void Browse(TextBox box)
        {
            using (var dlg = new FolderBrowserDialog())
            {
                if (Directory.Exists(box.Text)) dlg.SelectedPath = box.Text;
                if (dlg.ShowDialog(this) == DialogResult.OK) box.Text = dlg.SelectedPath;
            }
        }

        void ShowStep(int s)
        {
            step = s;
            for (int i = 0; i < pages.Length; i++) pages[i].Visible = (i == s);
            btnBack.Visible = s < 3 && s > 0;
            btnNext.Visible = s < 3;
            btnFinish.Visible = s == 4;
            btnFinish.Text = "完成";
            lblError.Text = "";
            if (s == 1 && txtData.Text.Length == 0)
            {
                txtData.Text = DefaultDataDir();
                txtBackup.Text = DefaultBackupDir(txtData.Text);
            }
            if (s == 4) RefreshExtState();
        }

        void RefreshExtState()
        {
            lblExtState.Text = DetectExtension()
                ? "扩展状态：已检测到（浏览器里已加载）。"
                : "扩展状态：尚未检测到。点「安装浏览器扩展」按提示加载一次即可。";
        }

        void Next()
        {
            lblError.Text = "";
            if (step == 1)
            {
                string d = (txtData.Text ?? "").Trim();
                string b = (txtBackup.Text ?? "").Trim();
                if (d.Length == 0 || b.Length == 0) { lblError.Text = "请填写数据目录和备份目录。"; return; }
                string fullD, fullB;
                try { fullD = Path.GetFullPath(d).TrimEnd('\\'); fullB = Path.GetFullPath(b).TrimEnd('\\'); }
                catch (Exception ex) { lblError.Text = "路径无效：" + ex.Message; return; }
                if (fullD.Length <= 3 || fullB.Length <= 3) { lblError.Text = "不能直接使用磁盘根目录，请选一个子目录。"; return; }
                if (fullD.Equals(fullB, StringComparison.OrdinalIgnoreCase)) { lblError.Text = "数据目录和备份目录不能是同一个。"; return; }
                if (!IsDirWritable(fullD)) { lblError.Text = "数据目录不可写：" + fullD; return; }
                if (!IsDirWritable(fullB)) { lblError.Text = "备份目录不可写：" + fullB; return; }
                dataRoot = fullD;
                backupRoot = fullB;
                ShowStep(2);
                return;
            }
            if (step == 2)
            {
                ShowStep(3);
                Application.DoEvents();
                StartInstall();
                return;
            }
            ShowStep(step + 1);
        }

        void StartInstall()
        {
            installing = true;
            lblStatus.Text = "创建数据目录...";
            Application.DoEvents();
            try
            {
                string example = Path.Combine(Root, "config.example.json");
                var ser = new JavaScriptSerializer();
                var cfg = ser.Deserialize<Dictionary<string, object>>(File.ReadAllText(example, Encoding.UTF8));
                cfg["DataRoot"] = dataRoot;
                cfg["ColdBackup"] = backupRoot;
                cfg["BackupTargets"] = new object[] {
                    new Dictionary<string, object> { { "Path", backupRoot }, { "Kind", "primary" } }
                };
                if (cfg.ContainsKey("Automation") && cfg["Automation"] is Dictionary<string, object>)
                {
                    ((Dictionary<string, object>)cfg["Automation"])["Startup"] = chkTray.Checked ? "tray" : "none";
                }
                cfg["UiLanguage"] = cboLang.SelectedItem.ToString();
                cfg["LogLevel"] = "normal";

                if (cfg.ContainsKey("Dirs") && cfg["Dirs"] is Dictionary<string, object>)
                {
                    foreach (var kv in (Dictionary<string, object>)cfg["Dirs"])
                    {
                        if (kv.Value is string) Directory.CreateDirectory(Path.Combine(dataRoot, (string)kv.Value));
                    }
                }
                File.WriteAllText(Path.Combine(Root, "config.json"), ser.Serialize(cfg), new UTF8Encoding(false));
                Log("wizard: config written, data=" + dataRoot);

                lblStatus.Text = "注册托盘计划任务（B-Tray）...";
                Application.DoEvents();
                string reg = AppPaths.Script(Root, "register-task.ps1");
                if (File.Exists(reg))
                {
                    int rc = RunHidden(PsExe,
                        "-NoProfile -ExecutionPolicy Bypass -File \"" + reg + "\" -Startup " +
                        (chkTray.Checked ? "tray" : "none") + " -Save -Yes", 120000);
                    trayRegistered = (rc == 0);
                    Log("wizard: register-task rc=" + rc + " out=" + LastCmdOut);
                    if (rc != 0) lblStatus.Text = "计划任务注册失败（开机自启可能不生效），继续安装...";
                }
                else
                {
                    Log("wizard: register-task.ps1 missing");
                }

                lblStatus.Text = "启动托盘...";
                Application.DoEvents();
                ShowStep(4);
                StartTray();
                RefreshExtState();
                Log("wizard: done trayRegistered=" + trayRegistered);
            }
            catch (Exception ex)
            {
                Log("wizard ERROR " + ex);
                MessageBox.Show("安装失败：" + ex.Message, "B印象", MessageBoxButtons.OK, MessageBoxIcon.Error);
                ShowStep(2);
            }
            finally
            {
                installing = false;
            }
        }

        void RunLogin()
        {
            try
            {
                string collector = AppPaths.Script(Root, "collect.ps1");
                if (!File.Exists(collector)) { MessageBox.Show("collect.ps1 缺失，无法登录。", "B印象", MessageBoxButtons.OK, MessageBoxIcon.Warning); return; }
                var psi = new ProcessStartInfo();
                psi.FileName = PsExe;
                psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + collector + "\" -Login";
                psi.WorkingDirectory = Root;
                psi.UseShellExecute = true;
                psi.WindowStyle = ProcessWindowStyle.Hidden;
                Process.Start(psi);
                MessageBox.Show("已打开登录窗口，请用手机 B 站 App 扫码。登录成功后窗口会自动关闭。",
                    "B印象", MessageBoxButtons.OK, MessageBoxIcon.Information);
            }
            catch (Exception ex)
            {
                Log("wizard login ERROR " + ex);
                MessageBox.Show("打开登录窗口失败：" + ex.Message, "B印象", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }

        void OpenSettings()
        {
            try
            {
                var psi = new ProcessStartInfo();
                psi.FileName = Path.Combine(Root, "B印象.exe");
                psi.Arguments = "-settings";
                psi.WorkingDirectory = Root;
                psi.UseShellExecute = true;
                Process.Start(psi);
            }
            catch (Exception ex)
            {
                Log("wizard settings ERROR " + ex);
                MessageBox.Show("打开设置页失败：" + ex.Message, "B印象", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }
    }
}

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Windows.Forms;
using Microsoft.Win32;

// Product-style uninstaller window. The scope is laid out like an installer
// page (sections, one decision per row, one primary action); the removal is
// still done by uninstall.ps1 so there is one place that knows how to delete.
//
// Colours live in one place (Theme) and every control carries a role in Tag,
// so following the Windows dark mode is a single recursive pass, and a theme
// switch while the window is open repaints instead of restarting the app.
class BiliMemoryUninstaller
{
    [STAThread]
    static void Main()
    {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        Application.Run(new UninstallForm());
    }
}

class UninstallForm : Form
{
    const int HeadH = 96;
    const int BarH = 68;
    const int WM_SETTINGCHANGE = 0x001A;

    readonly string dir = AppDomain.CurrentDomain.BaseDirectory;
    string dataRoot = "";
    List<string> archives = new List<string>();
    long archiveBytes = 0;
    long dataBytes = 0;

    CheckBox chkData;
    CheckBox chkBackup;
    Button btnRun;
    Button btnCancel;
    Button btnOpen;
    RichTextBox log;
    Label lblStatus;
    Panel body;
    Panel bar;
    Panel runPanel;
    Panel header;

    public UninstallForm()
    {
        Text = "卸载 B印象";
        ClientSize = new Size(780, 640);
        MinimumSize = new Size(780, 640);
        MaximumSize = new Size(780, 640);
        StartPosition = FormStartPosition.CenterScreen;
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        Font = new Font("Segoe UI", 9.5f);

        LoadScope();
        BuildHeader();
        BuildBody();
        BuildRunPanel();
        BuildBar();
        ApplyTheme();
        ApplyTitleBarTheme();
    }

    // ------------------------------------------------------------------ data
    void LoadScope()
    {
        try
        {
            string cfgPath = Path.Combine(dir, "config.json");
            if (File.Exists(cfgPath))
            {
                string raw = File.ReadAllText(cfgPath, Encoding.UTF8);
                Match m = Regex.Match(raw, "\"DataRoot\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"");
                if (m.Success) dataRoot = Regex.Unescape(m.Groups[1].Value);
                foreach (Match a in Regex.Matches(raw, "\"Path\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\""))
                    AddArchives(Regex.Unescape(a.Groups[1].Value));
                m = Regex.Match(raw, "\"ColdBackup\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"");
                if (m.Success) AddArchives(Regex.Unescape(m.Groups[1].Value));
            }
        }
        catch { }
        if (dataRoot.Length > 0 && Directory.Exists(dataRoot)) dataBytes = DirSize(dataRoot);
    }

    void AddArchives(string folder)
    {
        try
        {
            if (string.IsNullOrEmpty(folder) || !Directory.Exists(folder)) return;
            foreach (string f in Directory.GetFiles(folder, "bili-archive-*"))
            {
                string name = Path.GetFileName(f);
                if (!Regex.IsMatch(name, @"^bili-archive-\d{8}-\d{4}\.(7z|zip)$")) continue;
                if (archives.Contains(f)) continue;
                archives.Add(f);
                archiveBytes += new FileInfo(f).Length;
            }
        }
        catch { }
    }

    static long DirSize(string path)
    {
        long sum = 0;
        try
        {
            foreach (string f in Directory.GetFiles(path, "*", SearchOption.AllDirectories))
            {
                try { sum += new FileInfo(f).Length; } catch { }
            }
        }
        catch { }
        return sum;
    }

    static string FmtSize(long bytes)
    {
        if (bytes >= 1024L * 1024L * 1024L) return Math.Round(bytes / 1073741824.0, 2).ToString("0.##") + " GB";
        if (bytes >= 1024L * 1024L) return Math.Round(bytes / 1048576.0, 1).ToString("0.#") + " MB";
        if (bytes >= 1024L) return Math.Round(bytes / 1024.0, 0).ToString("0") + " KB";
        if (bytes > 0) return bytes.ToString() + " B";
        return "0";
    }

    // ---------------------------------------------------------------- chrome
    void BuildHeader()
    {
        header = new Panel();
        header.Bounds = new Rectangle(0, 0, ClientSize.Width, HeadH);
        header.Tag = "win";
        header.Paint += delegate(object s, PaintEventArgs e)
        {
            using (Pen p = new Pen(Theme.Line)) e.Graphics.DrawLine(p, 0, HeadH - 1, header.Width, HeadH - 1);
        };

        Label title = new Label();
        title.Text = "卸载 B印象";
        title.Font = new Font("Segoe UI Semibold", 17f);
        title.AutoSize = true;
        title.Location = new Point(30, 22);
        title.Tag = "title";
        header.Controls.Add(title);

        Label sub = new Label();
        sub.Text = "选择要清理的内容。工具目录不会被自动删除，最后会告诉你怎么处理。";
        sub.AutoSize = true;
        sub.Location = new Point(32, 60);
        sub.Tag = "sub";
        header.Controls.Add(sub);

        Controls.Add(header);
    }

    void BuildBody()
    {
        body = new Panel();
        body.Bounds = new Rectangle(0, HeadH, ClientSize.Width, ClientSize.Height - HeadH - BarH);
        body.Tag = "win";
        Controls.Add(body);

        int y = 14;
        y = Section("会自动清理", "每次卸载都会做，不需要确认。", y, "green");
        y = Row("计划任务", "每天 04:00 的自动采集任务 DSH-Bili*；删掉后不再自动跑。", y);
        y = Row("开机启动", "登录 Windows 自动起托盘；删掉后要自己双击 B印象.exe。", y);
        y = Row("桌面快捷方式", "“最新备份”的入口；删掉不影响备份文件本身。", y);
        y = Row("临时文件", "打包和冷备份留在 %TEMP% 的中间文件，删了不影响数据。", y);

        y += 10;
        y = Section("请你选择", "默认都保留。勾选表示删除，删掉不可恢复。", y, "amber");

        chkData = new CheckBox();
        chkData.Text = "数据目录    " + (dataRoot.Length > 0 ? (dataBytes > 0 ? FmtSize(dataBytes) : "不存在") : "未配置");
        chkData.Font = new Font("Segoe UI Semibold", 10f);
        chkData.AutoSize = true;
        chkData.Location = new Point(32, y + 2);
        chkData.Tag = "ink";
        body.Controls.Add(chkData);
        y += 28;

        Hint((dataRoot.Length > 0 ? dataRoot : "—") + Environment.NewLine +
            "观看记录、收藏、封面、关注和浏览器登录态。删掉不可恢复；登录态一起失效，下次要重新扫码。", y, 52);
        y += 56;

        if (archives.Count > 0)
        {
            chkBackup = new CheckBox();
            chkBackup.Text = "备份包    " + archives.Count + " 个 / " + FmtSize(archiveBytes);
            chkBackup.Font = new Font("Segoe UI Semibold", 10f);
            chkBackup.AutoSize = true;
            chkBackup.Location = new Point(32, y + 2);
            chkBackup.Tag = "ink";
            body.Controls.Add(chkBackup);
        }
        else
        {
            // A disabled checkbox reads as unreadable in dark mode; use a label.
            Label none = new Label();
            none.Text = "备份包    没有找到";
            none.Font = new Font("Segoe UI Semibold", 10f);
            none.AutoSize = true;
            none.Location = new Point(32, y + 2);
            none.Tag = "muted";
            body.Controls.Add(none);
        }
        y += 28;

        Hint("只删 bili-archive-*.7z / *.zip 文件，所在文件夹保留。如果这是唯一的备份，删掉就找不回来了。", y, 40);
        y += 46;

        y += 10;
        y = Section("不会自动删", "里面还有脚本和密码提示，留给你手动处理。", y, "slate");

        Label tool = new Label();
        tool.Text = dir;
        tool.AutoSize = false;
        tool.Width = 700;
        tool.Height = 18;
        tool.Location = new Point(34, y);
        tool.Tag = "muted";
        body.Controls.Add(tool);

        Label toolHint = new Label();
        toolHint.Text = "卸载完成后确认没有要留的东西，再删掉这个文件夹。";
        toolHint.AutoSize = true;
        toolHint.Location = new Point(34, y + 20);
        toolHint.Tag = "muted";
        body.Controls.Add(toolHint);
    }

    int Section(string title, string note, int y, string accentRole)
    {
        Panel bar = new Panel();
        bar.Tag = accentRole;
        bar.Bounds = new Rectangle(20, y - 1, 4, 24);
        body.Controls.Add(bar);

        Label t = new Label();
        t.Text = title;
        t.Font = new Font("Segoe UI Semibold", 11f);
        t.AutoSize = true;
        t.Location = new Point(34, y);
        t.Tag = "section";
        body.Controls.Add(t);

        int offset = TextRenderer.MeasureText(title, t.Font).Width + 14;
        Label n = new Label();
        n.Text = note;
        n.AutoSize = true;
        n.Location = new Point(34 + offset, y + 3);
        n.Tag = "note";
        body.Controls.Add(n);

        Panel rule = new Panel();
        rule.Bounds = new Rectangle(30, y + 28, 720, 1);
        rule.Tag = "rule";
        body.Controls.Add(rule);
        return y + 36;
    }

    int Row(string name, string text, int y)
    {
        Label l = new Label();
        l.Text = name;
        l.Font = new Font("Segoe UI Semibold", 9.5f);
        l.AutoSize = true;
        l.Location = new Point(36, y);
        l.Tag = "rowname";
        body.Controls.Add(l);

        Label d = new Label();
        d.Text = text;
        d.AutoSize = false;
        d.Width = 600;
        d.Height = 20;
        d.Location = new Point(170, y + 1);
        d.AutoEllipsis = true;
        d.Tag = "rowdesc";
        body.Controls.Add(d);
        return y + 24;
    }

    void Hint(string text, int y, int height)
    {
        Label h = new Label();
        h.Text = text;
        h.AutoSize = false;
        h.Width = 640;
        h.Height = height;
        h.Location = new Point(54, y);
        h.Tag = "hint";
        body.Controls.Add(h);
    }

    void BuildRunPanel()
    {
        runPanel = new Panel();
        runPanel.Bounds = new Rectangle(0, HeadH, ClientSize.Width, ClientSize.Height - HeadH - BarH);
        runPanel.Tag = "win";
        runPanel.Visible = false;
        Controls.Add(runPanel);

        lblStatus = new Label();
        lblStatus.Text = "正在清理…";
        lblStatus.Font = new Font("Segoe UI Semibold", 12f);
        lblStatus.AutoSize = true;
        lblStatus.Location = new Point(30, 14);
        lblStatus.Tag = "title";
        runPanel.Controls.Add(lblStatus);

        log = new RichTextBox();
        log.ReadOnly = true;
        log.BorderStyle = BorderStyle.None;
        log.Font = new Font("Consolas", 9.5f);
        log.DetectUrls = false;
        log.WordWrap = false;
        log.Bounds = new Rectangle(30, 52, ClientSize.Width - 60, ClientSize.Height - HeadH - BarH - 72);
        log.Tag = "log";
        runPanel.Controls.Add(log);
    }

    void BuildBar()
    {
        bar = new Panel();
        bar.Bounds = new Rectangle(0, ClientSize.Height - BarH, ClientSize.Width, BarH);
        bar.Tag = "panel";
        bar.Paint += delegate(object s, PaintEventArgs e)
        {
            using (Pen p = new Pen(Theme.Line)) e.Graphics.DrawLine(p, 0, 0, bar.Width, 0);
        };
        Controls.Add(bar);

        btnRun = new Button();
        btnRun.Text = "开始卸载";
        btnRun.Font = new Font("Segoe UI Semibold", 10f);
        btnRun.FlatStyle = FlatStyle.Flat;
        btnRun.FlatAppearance.BorderSize = 0;
        btnRun.Size = new Size(124, 36);
        btnRun.Location = new Point(bar.Width - 154, 16);
        btnRun.Tag = "primary";
        btnRun.Click += OnRun;
        bar.Controls.Add(btnRun);

        btnCancel = new Button();
        btnCancel.Text = "取消";
        btnCancel.Font = new Font("Segoe UI", 10f);
        btnCancel.FlatStyle = FlatStyle.Flat;
        btnCancel.FlatAppearance.BorderColor = Theme.Line;
        btnCancel.Size = new Size(96, 36);
        btnCancel.Location = new Point(bar.Width - 262, 16);
        btnCancel.Tag = "secondary";
        btnCancel.Click += delegate { Close(); };
        bar.Controls.Add(btnCancel);

        btnOpen = new Button();
        btnOpen.Text = "打开工具目录";
        btnOpen.Font = new Font("Segoe UI", 10f);
        btnOpen.FlatStyle = FlatStyle.Flat;
        btnOpen.FlatAppearance.BorderColor = Theme.Line;
        btnOpen.Size = new Size(136, 36);
        btnOpen.Location = new Point(bar.Width - 410, 16);
        btnOpen.Tag = "secondary";
        btnOpen.Visible = false;
        btnOpen.Click += delegate { try { Process.Start("explorer.exe", "\"" + dir + "\""); } catch { } };
        bar.Controls.Add(btnOpen);
    }

    // --------------------------------------------------------------- theming
    void ApplyTheme()
    {
        BackColor = Theme.WindowBg;
        ForeColor = Theme.Ink;
        PaintRoles(this);
        if (log != null)
        {
            log.BackColor = Theme.LogBg;
            log.ForeColor = Theme.Ink;
        }
        Invalidate(true);
    }

    void PaintRoles(Control parent)
    {
        foreach (Control c in parent.Controls)
        {
            string role = c.Tag as string;
            switch (role)
            {
                case "win": c.BackColor = Theme.WindowBg; c.ForeColor = Theme.Ink; break;
                case "panel": c.BackColor = Theme.CardBg; c.ForeColor = Theme.Ink; break;
                case "title": c.ForeColor = Theme.Ink; break;
                case "sub": c.ForeColor = Theme.Muted; break;
                case "section": c.ForeColor = Theme.Ink; break;
                case "note": c.ForeColor = Theme.Muted; break;
                case "rowname": c.ForeColor = Theme.Ink; break;
                case "rowdesc": c.ForeColor = Theme.Muted; break;
                case "hint": c.ForeColor = Theme.Muted; break;
                case "muted": c.ForeColor = Theme.Muted; break;
                case "ink": c.ForeColor = Theme.Ink; c.BackColor = Theme.WindowBg; break;
                case "rule": c.BackColor = Theme.Line; break;
                case "green": c.BackColor = Theme.Green; break;
                case "amber": c.BackColor = Theme.Amber; break;
                case "slate": c.BackColor = Theme.Slate; break;
                case "primary":
                    c.BackColor = Theme.Accent;
                    c.ForeColor = Color.White;
                    break;
                case "secondary":
                    Button b = c as Button;
                    if (b != null)
                    {
                        b.BackColor = Theme.CardBg;
                        b.ForeColor = Theme.Ink;
                        b.FlatAppearance.BorderColor = Theme.Line;
                    }
                    break;
                case "log":
                    c.BackColor = Theme.LogBg;
                    c.ForeColor = Theme.Ink;
                    break;
            }
            if (c.HasChildren) PaintRoles(c);
        }
    }

    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);

    void ApplyTitleBarTheme()
    {
        try
        {
            int dark = Theme.Dark ? 1 : 0;
            DwmSetWindowAttribute(Handle, 20, ref dark, sizeof(int));
        }
        catch { }
    }

    protected override void WndProc(ref Message m)
    {
        base.WndProc(ref m);
        if (m.Msg == WM_SETTINGCHANGE)
        {
            try
            {
                string area = Marshal.PtrToStringAuto(m.LParam);
                if (string.IsNullOrEmpty(area) || area == "ImmersiveColorSet")
                {
                    Theme.Apply(Theme.Detect());
                    ApplyTheme();
                    ApplyTitleBarTheme();
                }
            }
            catch { }
        }
    }

    // ------------------------------------------------------------------ run
    void OnRun(object sender, EventArgs e)
    {
        List<string> plan = new List<string>();
        if (chkData.Checked) plan.Add("数据目录");
        if (chkBackup != null && chkBackup.Checked) plan.Add(archives.Count + " 个备份包");
        string what = plan.Count == 0
            ? "只清理计划任务、快捷方式和临时文件，数据和备份都会保留。"
            : "将删除：" + string.Join("、", plan.ToArray()) + "。这一步不可恢复。";

        DialogResult ok = MessageBox.Show(this, what + Environment.NewLine + Environment.NewLine + "确定继续吗？",
            "确认卸载", MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
        if (ok != DialogResult.Yes) return;

        body.Visible = false;
        runPanel.Visible = true;
        runPanel.BringToFront();
        bar.BringToFront();
        btnRun.Enabled = false;
        btnCancel.Enabled = false;
        log.Clear();

        string args = "-NoProfile -ExecutionPolicy Bypass -File \"" + Path.Combine(dir, "uninstall.ps1") + "\" -Yes -NoPause";
        if (chkData.Checked) args += " -RemoveData";
        if (chkBackup.Checked) args += " -RemoveBackups";

        ProcessStartInfo psi = new ProcessStartInfo();
        psi.FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),
            @"System32\WindowsPowerShell\v1.0\powershell.exe");
        psi.Arguments = args;
        psi.WorkingDirectory = dir;
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        psi.StandardOutputEncoding = Encoding.UTF8;
        psi.StandardErrorEncoding = Encoding.UTF8;

        Process p = new Process();
        p.StartInfo = psi;
        p.OutputDataReceived += delegate(object s, DataReceivedEventArgs ev) { if (ev.Data != null) Append(ev.Data, false); };
        p.ErrorDataReceived += delegate(object s, DataReceivedEventArgs ev) { if (ev.Data != null) Append(ev.Data, true); };

        p.Start();
        p.BeginOutputReadLine();
        p.BeginErrorReadLine();
        p.EnableRaisingEvents = true;
        p.Exited += delegate
        {
            try { BeginInvoke((Action)delegate { Finish(p.ExitCode); }); } catch { }
        };
    }

    void Append(string line, bool error)
    {
        try
        {
            BeginInvoke((Action)delegate
            {
                string text = line.Replace("\t", "    ");
                log.SelectionStart = log.TextLength;
                log.SelectionLength = 0;
                log.SelectionColor = error ? Theme.Red : Theme.Ink;
                log.AppendText(text + Environment.NewLine);
                log.ScrollToCaret();
            });
        }
        catch { }
    }

    void Finish(int code)
    {
        bool ok = code == 0;
        lblStatus.Text = ok ? "清理完成" : (code == 1 ? "已取消" : "清理未能完成（退出码 " + code + "）");
        lblStatus.ForeColor = ok ? Theme.Green : Theme.Red;

        Label tail = new Label();
        tail.Text = ok
            ? "还剩一步：手动删除工具目录。里面还有 config.json 和备份密码提示。"
            : "可能有文件被占用或权限不足，可以关闭后重试。";
        tail.AutoSize = false;
        tail.Width = 660;
        tail.Height = 22;
        tail.Location = new Point(30, 44);
        tail.Tag = "hint";
        tail.ForeColor = Theme.Muted;
        runPanel.Controls.Add(tail);
        tail.BringToFront();

        btnOpen.Visible = true;
        btnOpen.BringToFront();
        btnCancel.Text = "关闭";
        btnCancel.Enabled = true;
        btnCancel.BringToFront();
    }
}

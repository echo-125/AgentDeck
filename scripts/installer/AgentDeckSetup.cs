using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

[assembly: AssemblyTitle("AgentDeck 安装程序")]
[assembly: AssemblyProduct("AgentDeck")]
[assembly: AssemblyVersion("1.2.0.0")]
[assembly: AssemblyFileVersion("1.2.0.0")]

static class Program {
    const string AppName = "AgentDeck";
    const string AppVersion = "1.2.0";
    const string ExeName = "AgentDeck.exe";
    const string UninstallExeName = "Uninstall.exe";
    const string UninstallKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\AgentDeck";

    static string DefaultInstallDir {
        get {
            return Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Programs",
                AppName
            );
        }
    }

    static string DesktopShortcut {
        get {
            return Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory),
                AppName + ".lnk"
            );
        }
    }

    static string StartMenuShortcut {
        get {
            return Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.StartMenu),
                "Programs",
                AppName + ".lnk"
            );
        }
    }

    [STAThread]
    static int Main(string[] args) {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);

        bool uninstall = false;
        bool silent = false;
        bool createDesktop = true;
        bool createStartMenu = true;
        bool launchAfter = true;
        string installDir = DefaultInstallDir;

        foreach (string arg in args) {
            string a = arg.Trim();
            if (string.Equals(a, "--uninstall", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(a, "/uninstall", StringComparison.OrdinalIgnoreCase)) {
                uninstall = true;
            } else if (string.Equals(a, "/S", StringComparison.OrdinalIgnoreCase) ||
                       string.Equals(a, "--silent", StringComparison.OrdinalIgnoreCase)) {
                silent = true;
            } else if (string.Equals(a, "--no-launch", StringComparison.OrdinalIgnoreCase)) {
                launchAfter = false;
            } else if (string.Equals(a, "--no-desktop", StringComparison.OrdinalIgnoreCase)) {
                createDesktop = false;
            } else if (a.StartsWith("--dir=", StringComparison.OrdinalIgnoreCase)) {
                installDir = a.Substring(6).Trim('"');
            }
        }

        if (uninstall) {
            return RunUninstall(silent);
        }

        if (silent) {
            try {
                DoInstall(installDir, createDesktop, createStartMenu, launchAfter);
                return 0;
            } catch (Exception ex) {
                Console.Error.WriteLine(ex.Message);
                return 1;
            }
        }

        using (var form = new SetupForm(installDir)) {
            Application.Run(form);
            return form.Succeeded ? 0 : 1;
        }
    }

    static void StopExistingProcesses() {
        foreach (string name in new[] { "AgentDeck", "agentdeck-ime" }) {
            foreach (Process p in Process.GetProcessesByName(name)) {
                try {
                    if (!p.HasExited) {
                        p.Kill();
                        p.WaitForExit(3000);
                    }
                } catch {
                } finally {
                    p.Dispose();
                }
            }
        }
        Thread.Sleep(250);
    }

    static void ExtractResource(string resName, string destPath) {
        Assembly asm = Assembly.GetExecutingAssembly();
        using (Stream s = asm.GetManifestResourceStream(resName)) {
            if (s == null) {
                throw new InvalidOperationException("安装包缺少内置资源: " + resName);
            }
            string dir = Path.GetDirectoryName(destPath);
            if (!string.IsNullOrEmpty(dir)) {
                Directory.CreateDirectory(dir);
            }
            using (var fs = new FileStream(destPath, FileMode.Create, FileAccess.Write, FileShare.None)) {
                s.CopyTo(fs);
            }
        }
    }

    static void CreateShortcut(string lnkPath, string targetPath, string workDir, string description) {
        string dir = Path.GetDirectoryName(lnkPath);
        if (!string.IsNullOrEmpty(dir)) {
            Directory.CreateDirectory(dir);
        }
        Type shellType = Type.GetTypeFromProgID("WScript.Shell");
        object shell = Activator.CreateInstance(shellType);
        object shortcut = shellType.InvokeMember("CreateShortcut", BindingFlags.InvokeMethod, null, shell, new object[] { lnkPath });
        Type scType = shortcut.GetType();
        scType.InvokeMember("TargetPath", BindingFlags.SetProperty, null, shortcut, new object[] { targetPath });
        scType.InvokeMember("WorkingDirectory", BindingFlags.SetProperty, null, shortcut, new object[] { workDir });
        scType.InvokeMember("IconLocation", BindingFlags.SetProperty, null, shortcut, new object[] { targetPath + ",0" });
        scType.InvokeMember("Description", BindingFlags.SetProperty, null, shortcut, new object[] { description });
        scType.InvokeMember("Save", BindingFlags.InvokeMethod, null, shortcut, null);
        Marshal.FinalReleaseComObject(shortcut);
        Marshal.FinalReleaseComObject(shell);
    }

    static void RegisterUninstall(string installDir, string exePath, string uninstallPath) {
        using (RegistryKey key = Registry.CurrentUser.CreateSubKey(UninstallKeyPath)) {
            if (key == null) return;
            key.SetValue("DisplayName", AppName);
            key.SetValue("DisplayVersion", AppVersion);
            key.SetValue("Publisher", "AgentDeck");
            key.SetValue("InstallLocation", installDir);
            key.SetValue("DisplayIcon", exePath + ",0");
            key.SetValue("UninstallString", "\"" + uninstallPath + "\" --uninstall");
            key.SetValue("NoModify", 1, RegistryValueKind.DWord);
            key.SetValue("NoRepair", 1, RegistryValueKind.DWord);
        }
    }

    internal static void DoInstall(string installDir, bool createDesktop, bool createStartMenu, bool launchAfter) {
        StopExistingProcesses();
        Directory.CreateDirectory(installDir);

        string exePath = Path.Combine(installDir, ExeName);
        ExtractResource("AgentDeck.exe", exePath);

        // Preserve user configuration on upgrade.
        string cfgPath = Path.Combine(installDir, "config.toml");
        if (!File.Exists(cfgPath)) {
            Assembly asm = Assembly.GetExecutingAssembly();
            if (asm.GetManifestResourceStream("config.toml") != null) {
                ExtractResource("config.toml", cfgPath);
            }
        }

        string selfPath = Application.ExecutablePath;
        string uninstallPath = Path.Combine(installDir, UninstallExeName);
        if (!string.Equals(Path.GetFullPath(selfPath), Path.GetFullPath(uninstallPath), StringComparison.OrdinalIgnoreCase)) {
            File.Copy(selfPath, uninstallPath, true);
        }

        if (createDesktop) {
            CreateShortcut(DesktopShortcut, exePath, installDir, "AgentDeck 局域网语音输入法");
        }
        if (createStartMenu) {
            CreateShortcut(StartMenuShortcut, exePath, installDir, "AgentDeck 局域网语音输入法");
        }
        RegisterUninstall(installDir, exePath, uninstallPath);

        if (launchAfter) {
            var psi = new ProcessStartInfo {
                FileName = exePath,
                WorkingDirectory = installDir,
                UseShellExecute = true,
            };
            Process.Start(psi);
        }
    }

    static int RunUninstall(bool silent) {
        if (!silent) {
            var answer = MessageBox.Show(
                "确定要卸载 AgentDeck 吗？\n\n（个人配置 config.toml 与历史记录可选择保留在目录中）",
                "卸载 AgentDeck",
                MessageBoxButtons.YesNo,
                MessageBoxIcon.Question
            );
            if (answer != DialogResult.Yes) return 0;
        }

        StopExistingProcesses();
        try { if (File.Exists(DesktopShortcut)) File.Delete(DesktopShortcut); } catch {}
        try { if (File.Exists(StartMenuShortcut)) File.Delete(StartMenuShortcut); } catch {}

        string installDir = DefaultInstallDir;
        try {
            using (RegistryKey key = Registry.CurrentUser.OpenSubKey(UninstallKeyPath)) {
                if (key != null) {
                    string loc = key.GetValue("InstallLocation") as string;
                    if (!string.IsNullOrEmpty(loc)) installDir = loc;
                }
            }
            Registry.CurrentUser.DeleteSubKeyTree(UninstallKeyPath, false);
        } catch {}

        try {
            using (RegistryKey runKey = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run", true)) {
                if (runKey != null) {
                    runKey.DeleteValue("AgentDeckIME", false);
                }
            }
        } catch {}

        try {
            string exePath = Path.Combine(installDir, ExeName);
            if (File.Exists(exePath)) File.Delete(exePath);
        } catch {}

        // Remove self cleanly after exit.
        string selfPath = Application.ExecutablePath;
        if (selfPath.StartsWith(installDir, StringComparison.OrdinalIgnoreCase)) {
            var psi = new ProcessStartInfo {
                FileName = "cmd.exe",
                Arguments = "/C ping -n 2 127.0.0.1 >nul & del /f /q \"" + selfPath + "\"",
                WindowStyle = ProcessWindowStyle.Hidden,
                CreateNoWindow = true,
                UseShellExecute = false,
            };
            try { Process.Start(psi); } catch {}
        }

        if (!silent) {
            MessageBox.Show("AgentDeck 已卸载（快捷方式与程序文件已移除）。", "卸载完成", MessageBoxButtons.OK, MessageBoxIcon.Information);
        }
        return 0;
    }

    sealed class SetupForm : Form {
        public bool Succeeded { get; private set; }
        readonly TextBox _dirBox;
        readonly CheckBox _desktopChk;
        readonly CheckBox _startMenuChk;
        readonly CheckBox _launchChk;
        readonly Button _installBtn;

        public SetupForm(string initialDir) {
            Text = "安装 AgentDeck";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            ClientSize = new Size(430, 240);
            Font = new Font("Microsoft YaHei UI", 9.5f);
            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch {}

            var title = new Label {
                Text = "AgentDeck 语音输入法",
                Font = new Font("Microsoft YaHei UI", 13f, FontStyle.Bold),
                AutoSize = true,
                Location = new Point(22, 18),
            };
            var subtitle = new Label {
                Text = "将安装到当前用户目录，无需管理员权限。",
                ForeColor = Color.FromArgb(90, 96, 106),
                AutoSize = true,
                Location = new Point(24, 46),
            };
            var pathLabel = new Label {
                Text = "安装目录：",
                AutoSize = true,
                Location = new Point(24, 80),
            };
            _dirBox = new TextBox {
                Text = initialDir,
                Location = new Point(24, 102),
                Width = 304,
            };
            var browseBtn = new Button {
                Text = "浏览…",
                Location = new Point(336, 100),
                Size = new Size(70, 26),
            };
            browseBtn.Click += (s, e) => {
                using (var dlg = new FolderBrowserDialog()) {
                    dlg.SelectedPath = _dirBox.Text;
                    if (dlg.ShowDialog(this) == DialogResult.OK) {
                        _dirBox.Text = dlg.SelectedPath;
                    }
                }
            };

            _desktopChk = new CheckBox {
                Text = "创建桌面快捷方式",
                Checked = true,
                AutoSize = true,
                Location = new Point(24, 138),
            };
            _startMenuChk = new CheckBox {
                Text = "创建开始菜单快捷方式",
                Checked = true,
                AutoSize = true,
                Location = new Point(190, 138),
            };
            _launchChk = new CheckBox {
                Text = "安装完成后立即启动 AgentDeck",
                Checked = true,
                AutoSize = true,
                Location = new Point(24, 166),
            };

            _installBtn = new Button {
                Text = "立即安装",
                Location = new Point(236, 198),
                Size = new Size(86, 28),
            };
            _installBtn.Click += OnInstallClick;

            var cancelBtn = new Button {
                Text = "取消",
                Location = new Point(330, 198),
                Size = new Size(76, 28),
                DialogResult = DialogResult.Cancel,
            };
            AcceptButton = _installBtn;
            CancelButton = cancelBtn;

            Controls.AddRange(new Control[] {
                title, subtitle, pathLabel, _dirBox, browseBtn,
                _desktopChk, _startMenuChk, _launchChk, _installBtn, cancelBtn
            });
        }

        void OnInstallClick(object sender, EventArgs e) {
            string dir = _dirBox.Text.Trim();
            if (string.IsNullOrEmpty(dir)) {
                MessageBox.Show(this, "请选择有效的安装目录。", "提示", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
            _installBtn.Enabled = false;
            try {
                DoInstall(dir, _desktopChk.Checked, _startMenuChk.Checked, _launchChk.Checked);
                Succeeded = true;
                MessageBox.Show(this, "AgentDeck 已安装完成！\n\n以后可直接双击桌面图标使用。", "安装完成", MessageBoxButtons.OK, MessageBoxIcon.Information);
                Close();
            } catch (Exception ex) {
                MessageBox.Show(this, "安装失败：" + ex.Message, "错误", MessageBoxButtons.OK, MessageBoxIcon.Error);
                _installBtn.Enabled = true;
            }
        }
    }
}

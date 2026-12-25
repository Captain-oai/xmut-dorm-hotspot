using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Windows.Forms;

[assembly: AssemblyTitle("XMUT-hotspot")]
[assembly: AssemblyDescription("XMUT-hotspot launcher")]
[assembly: AssemblyProduct("XMUT-hotspot")]
[assembly: AssemblyCompany("XMUT")]
[assembly: AssemblyCopyright("MIT License")]
[assembly: AssemblyVersion("1.0.2.0")]
[assembly: AssemblyFileVersion("1.0.2.0")]
[assembly: AssemblyInformationalVersion("1.0.2")]

internal static class Launcher
{
    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [STAThread]
    private static int Main(string[] args)
    {
        string baseDir = AppDomain.CurrentDomain.BaseDirectory;
        string nested = Path.Combine(Path.Combine(Path.Combine(baseDir, "PPPoE-Hotspot"), "win"), "Hotspot.ps1");
        string flat = Path.Combine(Path.Combine(baseDir, "win"), "Hotspot.ps1");
        string script = File.Exists(nested) ? nested : flat;
        string logPath = Path.Combine(Path.GetTempPath(), "XMUT-hotspot-launcher.log");
        try
        {
            if (FocusExisting()) return 0;
            if (!File.Exists(script))
            {
                Fail("找不到程序文件：\n" + nested + "\n或\n" + flat + "\n\n请确认 XMUT-hotspot.exe 与 PPPoE-Hotspot 文件夹在同一目录，或在仓库根目录运行。", logPath);
                return 1;
            }
            string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),
                Path.Combine("WindowsPowerShell", Path.Combine("v1.0", "powershell.exe")));
            if (!File.Exists(powershell)) powershell = "powershell.exe";
            var psi = new ProcessStartInfo
            {
                FileName = powershell,
                Arguments = "-NoLogo -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File \"" + script + "\"",
                WorkingDirectory = Path.GetDirectoryName(script),
                UseShellExecute = false,
                CreateNoWindow = true,
                WindowStyle = ProcessWindowStyle.Hidden
            };
            Process process = Process.Start(psi);
            if (process != null && process.WaitForExit(1500) && process.ExitCode != 0)
            {
                Fail("启动脚本提前退出（退出码 " + process.ExitCode + "）。\n请改用 PPPoE-Hotspot\\Hotspot.cmd 查看错误信息。", logPath);
                return 1;
            }
            return 0;
        }
        catch (Exception ex)
        {
            Fail("启动 XMUT-hotspot 失败：\n" + ex.Message, logPath);
            return 1;
        }
    }

    private static bool FocusExisting()
    {
        foreach (Process process in Process.GetProcessesByName("powershell"))
        {
            try
            {
                if (process.MainWindowHandle == IntPtr.Zero) continue;
                string title = process.MainWindowTitle ?? "";
                if (title.IndexOf("PPPoE Hotspot", StringComparison.OrdinalIgnoreCase) < 0) continue;
                ShowWindow(process.MainWindowHandle, 9);
                SetForegroundWindow(process.MainWindowHandle);
                return true;
            }
            catch
            {
            }
        }
        return false;
    }

    private static void Fail(string message, string logPath)
    {
        try
        {
            File.AppendAllText(logPath, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " +
                message.Replace("\r", " ").Replace("\n", " ") + Environment.NewLine);
        }
        catch
        {
        }
        MessageBox.Show(message + "\n\n日志：" + logPath, "XMUT-hotspot", MessageBoxButtons.OK, MessageBoxIcon.Error);
    }
}

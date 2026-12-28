using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Threading;
using System.Windows.Forms;

[assembly: AssemblyTitle("XMUT-hotspot")]
[assembly: AssemblyDescription("XMUT-hotspot launcher")]
[assembly: AssemblyProduct("XMUT-hotspot")]
[assembly: AssemblyCompany("XMUT")]
[assembly: AssemblyCopyright("MIT License")]
[assembly: AssemblyVersion("1.0.3.0")]
[assembly: AssemblyFileVersion("1.0.3.0")]
[assembly: AssemblyInformationalVersion("1.0.3")]

internal static class Launcher
{
    [STAThread]
    private static int Main()
    {
        string baseDir = AppDomain.CurrentDomain.BaseDirectory;
        string nested = Path.Combine(Path.Combine(Path.Combine(baseDir, "PPPoE-Hotspot"), "win"), "Hotspot.ps1");
        string flat = Path.Combine(Path.Combine(baseDir, "win"), "Hotspot.ps1");
        string script = File.Exists(nested) ? nested : flat;
        try
        {
            if (!File.Exists(script))
            {
                return Fail("MissingPanel", "找不到 win\\Hotspot.ps1。请完整解压下载包，并将启动器和 PPPoE-Hotspot 文件夹放在一起。");
            }
            string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),
                Path.Combine("WindowsPowerShell", Path.Combine("v1.0", "powershell.exe")));
            if (!File.Exists(powershell))
                return Fail("MissingPowerShell", "找不到系统自带的 Windows PowerShell 5.1，请检查系统组件。");
            string readyName = @"Local\XMUT-hotspot-ready-" + Guid.NewGuid().ToString("N");
            var psi = new ProcessStartInfo
            {
                FileName = powershell,
                Arguments = "-NoLogo -NoProfile -NonInteractive -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File \"" +
                    script + "\" -LauncherReady " + readyName,
                WorkingDirectory = Path.GetDirectoryName(script),
                UseShellExecute = false,
                CreateNoWindow = true,
                WindowStyle = ProcessWindowStyle.Hidden
            };
            // The same script handles EXE and CMD launches. Stay only until the
            // panel renders, another instance takes over or startup fails.
            using (var ready = new EventWaitHandle(false, EventResetMode.AutoReset, readyName))
            using (Process process = Process.Start(psi))
            {
                if (process == null) return Fail("NoProcess", "无法启动 Windows PowerShell。");
                Stopwatch startup = Stopwatch.StartNew();
                while (!ready.WaitOne(200))
                {
                    if (process.HasExited)
                    {
                        if (process.ExitCode != 0)
                            return Fail("PowerShell ExitCode=" + process.ExitCode, "启动脚本提前退出。请双击 Hotspot.cmd 查看具体错误。");
                        break;
                    }
                    if (startup.Elapsed.TotalSeconds >= 60)
                        return Fail("PanelReadyTimeout", "仍未收到面板的启动确认。请检查任务栏，若面板仍未出现，请双击 Hotspot.cmd 查看具体错误。");
                }
            }
            return 0;
        }
        catch (Exception ex)
        {
            return Fail(ex.GetType().Name + " 0x" + ex.HResult.ToString("X8"), "无法启动宽带热点。请双击 Hotspot.cmd 查看具体错误。");
        }
    }

    private static int Fail(string detail, string message)
    {
        string status;
        try
        {
            string logPath = Path.Combine(Path.GetTempPath(), "XMUT-hotspot-launcher.log");
            File.AppendAllText(logPath, DateTime.Now.ToString("s") + " Launcher " + detail + Environment.NewLine);
            status = "日志位置：" + logPath;
        }
        catch
        {
            status = "无法写入启动日志。";
        }
        MessageBox.Show(message + "\n\n" + detail + "\n" + status, "XMUT-hotspot", MessageBoxButtons.OK, MessageBoxIcon.Error);
        return 1;
    }
}

#requires -Version 5.1
# All entry points reach this gate before constructing WPF controls. Its lifetime
# belongs to the non-elevated panel, independently of the elevated host.
function Enter-HotspotPanel([string]$Name) {
    if (!$Name) { $Name = 'Local\PPPoEHotspot-Panel-' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
    $created = $false
    $gate = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::AutoReset, $Name, [ref]$created)
    if ($created) { return $gate }
    # A cold-start click is retained until the first window can process it.
    try { [void]$gate.Set() } finally { $gate.Dispose() }
}

function Show-RequestedHotspotPanel($Gate, $Panel, $Dialog) {
    if (!$Gate.WaitOne(0)) { return }
    if ($Panel.WindowState -eq 'Minimized') { $Panel.WindowState = 'Normal' }
    if ($Dialog) { [void]$Dialog.Activate() } else { [void]$Panel.Activate() }
}

function Confirm-HotspotPanel([string]$Name) {
    if ($Name -cnotmatch '\ALocal\\XMUT-hotspot-ready-[0-9a-f]{32}\z') { return }
    # ContentRendered may run again after the launcher has exited.
    try { $ready = [Threading.EventWaitHandle]::OpenExisting($Name) }
    catch [Threading.WaitHandleCannotBeOpenedException] { return }
    try { [void]$ready.Set() } finally { $ready.Dispose() }
}

function Show-HotspotPanelFailure($Failure, [string]$ReadyName) {
    # Only record the failure location and type. Exception messages can include
    # user-supplied settings, full paths or script source.
    $reason = $Failure.Exception.GetBaseException()
    $detail = 'Panel {0} (0x{1:X8}), line {2}' -f $reason.GetType().Name, $reason.HResult, $Failure.InvocationInfo.ScriptLineNumber
    try {
        $path = Join-Path ([IO.Path]::GetTempPath()) 'XMUT-hotspot-launcher.log'
        [IO.File]::AppendAllText($path, ('{0:s} {1}' -f [DateTime]::Now, $detail) + [Environment]::NewLine)
        $log = "日志位置：$path"
    } catch { $log = '无法写入启动日志。' }
    Add-Type -AssemblyName System.Windows.Forms
    Confirm-HotspotPanel $ReadyName
    [void][Windows.Forms.MessageBox]::Show("面板无法打开，请完整解压下载包后重试。若仍失败，请记录以下信息。$([Environment]::NewLine)$detail$([Environment]::NewLine)$log", '宽带热点启动失败', 'OK', 'Error')
}

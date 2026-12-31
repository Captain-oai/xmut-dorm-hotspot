#requires -Version 5.1
# Interactive acceptance check on an already extracted, trusted Windows ZIP.
# Launch (and close) the panel only. Never activate the privileged host.
param([Parameter(Mandatory)][string]$ExtractedDirectory, [switch]$CheckDiagnostics)
$ErrorActionPreference = 'Stop'
$root = (Get-Item -LiteralPath $ExtractedDirectory).FullName
$exe = Join-Path $root 'XMUT-hotspot.exe'
$app = Join-Path $root 'PPPoE-Hotspot'
$scriptFile = Join-Path $app 'win\Hotspot.ps1'
foreach ($path in $exe,$scriptFile,(Join-Path $app 'Hotspot.cmd'),(Join-Path $app 'win\Hotspot.cmd')) {
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw '请指定完整解压的 Windows 包根目录。' }
}
if ($root -match '[%!]') { throw '请使用路径中不含百分号和感叹号的测试目录。' }
$version = (Get-Item -LiteralPath $exe).VersionInfo.ProductVersion
$name = 'Local\PPPoEHotspot-Panel-' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
try {
    $existing = [Threading.EventWaitHandle]::OpenExisting($name)
    $existing.Dispose()
    throw '请先关闭已有的面板，再运行此项测试。'
} catch [Threading.WaitHandleCannotBeOpenedException] {}

# Only inspect child processes launched by this test, using the exact script
# path, parent PID and creation time. Never close an unrelated window by title.
function Get-TestPanel {
    foreach ($child in Get-CimInstance -ClassName Win32_Process -Filter "Name='powershell.exe'") {
        if ($child.ParentProcessId -notin $parents.Id -or $child.CreationDate -lt $since -or
            !$child.CommandLine -or !$child.CommandLine.Contains('"' + $scriptFile + '"')) { continue }
        $process = Get-Process -Id $child.ProcessId -ErrorAction SilentlyContinue
        if ($process -and $process.MainWindowHandle -and $process.MainWindowTitle.EndsWith("PPPoE Hotspot v$version")) {
            $process
        }
    }
}

# Optional interactive test. Only invoke the diagnosis and report preview
# inside this test's panel. Never invoke Toggle, Action or either copy control.
function Test-PanelDiagnosis($Owner) {
    Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
    $rootElement = [Windows.Automation.AutomationElement]::FromHandle($Owner.MainWindowHandle)
    function Get-PanelElement([string]$Id) {
        $filter = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty,$Id)
        $rootElement.FindFirst([Windows.Automation.TreeScope]::Descendants,$filter)
    }
    $check = Get-PanelElement Check
    $toggle = Get-PanelElement Toggle
    if (!$check -or !$toggle -or !$check.Current.IsEnabled) { throw 'Missing diagnostics entry point' }
    $caption = $toggle.Current.Name
    $enabled = $toggle.Current.IsEnabled
    # Inspect only. A recovery request requires separate user confirmation.
    if ($caption -eq '开启热点' -and $enabled) {
        $recover = Get-PanelElement Recover
        if (!$recover -or !$recover.Current.IsEnabled -or $recover.Current.Name -ne '一键恢复') { throw 'Missing idle recovery button' }
        Write-Output 'PASS: independent recovery button present while idle (not invoked).'
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $check.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    do {
        Start-Sleep -Milliseconds 200
        $preview = Get-PanelElement PreviewReport
        if ($preview -and $preview.Current.IsEnabled) { break }
        if ($clock.Elapsed.TotalSeconds -gt 18) { throw 'Diagnosis did not finish in time' }
    } while ($true)
    if ($toggle.Current.Name -ne $caption -or $toggle.Current.IsEnabled -ne $enabled) { throw 'Diagnosis disturbed the main switch' }
    $summary = Get-PanelElement Summary
    if (!$summary -or !$summary.Current.Name) { throw 'No diagnostic finding' }
    $preview.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    $limit = [datetime]::UtcNow.AddSeconds(5)
    do {
        Start-Sleep -Milliseconds 150
        $report = Get-PanelElement ReportText
        if ($report) { break }
    } while ([datetime]::UtcNow -lt $limit)
    if (!$report) { throw 'Preview missing' }
    $text = $report.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value
    if (!$text.StartsWith("PPPoE Hotspot v$version") -or $text -cnotmatch 'Reason=([a-zA-Z]+)\b') { throw 'Invalid report preview' }
    Write-Output "PASS: actual diagnosis and preview, reason $($Matches[1]), main switch unchanged."
    (Get-PanelElement Dismiss).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 200
    # Close during a second request to exercise non-blocking shutdown.
    $check.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 300
}

$parents = @()
$since = Get-Date
try {
    $parents += Start-Process -FilePath $exe -PassThru -WindowStyle Hidden
    foreach ($folder in $app,(Join-Path $app 'win')) {
        $parents += Start-Process -FilePath $env:ComSpec -WorkingDirectory $folder -ArgumentList '/d /c Hotspot.cmd' -WindowStyle Hidden -PassThru
    }
    $parents += Start-Process -FilePath $exe -PassThru -WindowStyle Hidden
    $limit = $since.AddSeconds(60)
    do {
        Start-Sleep -Milliseconds 500
        $panels = @(Get-TestPanel)
        if ($panels.Count -gt 1) { throw '多个面板同时打开。' }
        # A CMD owning the only panel waits for it until the end of this test.
        $waiting = @($parents | Where-Object { !$_.HasExited })
        if ($panels.Count -eq 1 -and $waiting.Count -le 1) { break }
    } while ((Get-Date) -lt $limit)
    if ($panels.Count -ne 1) { throw '未看到本次测试启动的面板。' }
    $owner = $panels[0]
    $parents += Start-Process -FilePath $exe -PassThru -WindowStyle Hidden
    if (!$parents[-1].WaitForExit(30000) -or $parents[-1].ExitCode -ne 0) { throw '重复打开面板失败。' }
    $check = @(Get-TestPanel)
    if ($check.Count -ne 1 -or $check[0].Id -ne $owner.Id) { throw '重复打开时面板进程发生变化。' }
    if ($CheckDiagnostics) { Test-PanelDiagnosis $owner }
} finally {
    foreach ($panel in @(Get-TestPanel)) {
        if (!$panel.CloseMainWindow() -or !$panel.WaitForExit(10000)) { throw '请关闭测试面板并检查启动日志。' }
    }
}
foreach ($entry in $parents) {
    if (!$entry.WaitForExit(10000) -or $entry.ExitCode -ne 0) { throw '启动入口未正常退出。' }
}
Write-Output "PASS: extracted Windows v$version, EXE + both CMD entries, one panel, clean close. No hotspot started."

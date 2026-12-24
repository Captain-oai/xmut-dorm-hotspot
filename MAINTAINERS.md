# 宽带热点 v1.0.0 维护与验收

学生日常使用请看 [使用说明](README.md)。此文档供维护者在 Windows 11 上复测和本地打包。运行环境是 Windows PowerShell 5.1。所有命令在源码根目录执行。

## 先跑自动检查

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run.ps1
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\win\Hotspot.ps1 -CheckNetwork
```

第一条命令逐组启动新进程，检查语法、配置保护、PPPoE、无线电、路由、DHCP、可选服务、共享授权、恢复、二维码和窗口。网络查询只读，故障和服务变更使用模拟对象。附加 `-DecodeQr` 可用已安装的 Python、OpenCV 和 NumPy 做独立二维码解码。无交互桌面的 CI 环境可附加 `-SkipLayout` 跳过 WPF 窗口检查（`.github/workflows/tests.yml` 即如此调用）。第二条命令显示当前电脑的预检结果，使用自动识别和默认 DNS。遇到未拨号等情况会输出中文提示，不进行拨号或联网测速。

## 明确选择后才运行的无线硬件测试

```powershell
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\tests\Test-WfdHardware.ps1 -Run
```

仅在允许发射无线热点的环境中运行。先关闭其他热点与投屏，打开电脑 Wi-Fi 开关。此测试短暂广播随机名称和密码的测试热点，检查唯一虚拟网卡上线、停止后消失。脚本不修改现有配置，不调用服务控制、路由、NAT 或防火墙写操作。Windows 自身可能联动系统共享。此测试只能证明 Wi-Fi Direct 能启停。

## 端到端验收表

每项记一行，记录系统版本、无线网卡驱动、终端系统版本、预期与实际结果。不要记录网络名称、账户、密码、设备地址或完整日志。

| 操作 | 应观察到的结果 |
|---|---|
| 无线开关关闭时检查网络，再打开开关 | 在系统允许查询时给出开关提示，打开后继续检查拨号 |
| 拨通有线 PPPoE，确认它是首选出口，点「检查网络」 | 能识别拨号和 DNS，错误出口不会被强制改写 |
| 开启热点，如有共享冲突先取消，再单次允许 | 取消不暂停服务。允许前重查端口与接口，成功后显示「已开启」 |
| iPhone 或 iPad 与 Android 分别扫码加入，临时关闭移动数据 | 自动分配 IPv4、网关与 DNS，能同时浏览网页并持续播放视频，记录实际延迟及断流 |
| 锁屏、唤醒、忘记后重连，再换密码 | 可重新获取地址。旧密码失效，新密码与二维码可用 |
| 开启等待恢复选项，断开拨号并在两分钟内重新拨通同名宽带 | 先停止共享，宽带出口重新核对后恢复。超时应退出 |
| 正常停止，连续启停三次 | 无本次 NAT、临时规则或活动热点残留，暂停的系统共享恢复，原有转发设置保持 |

## 代码与故障定位

- `win/Hotspot.ps1` 和 `Hotspot.xaml` 负责窗口，`Common.ps1` 管理用户配置、会话和启动参数。关闭窗口不会停止后台热点。管理员授权须为同一 Windows 账户。
- `win/Activate-Hotspot.ps1` 负责阶段切换、回收和两分钟重连窗口。`Wireless.ps1` 和 `WifiRadio.cs` 检查无线开关和发布状态。只匹配本次时间段、同名热点的 WLAN 事件 8007。启动失败和清理失败分别保留。
- `win/Upstream.ps1` 和 `RasBroadband.cs` 识别 PPPoE 与默认路由。`NetworkState.ps1` 管理系统共享、网关、WinNAT、转发和防火墙。单次授权匹配会话与请求编号，超时、取消或出口变化需重试。不要移除确认后的复查。
- `win/DhcpSrv.cs` 分配 IPv4 地址，`NetAux.cs` 提供可选 DNS 与 HTTP 代理，`WifiQr.cs` 在本机生成二维码。
- 本地状态目录为 `%LOCALAPPDATA%\PPPoE-Hotspot`。`events.log` 记录时间、阶段和故障码，`state.json` 含最后一次状态和详细提示，可能涉及本机信息。反馈前只提取必要内容并遮挡隐私。

## 异常后的处理

先重新打开窗口并正常关闭热点。若显示恢复失败，记录具体恢复项。核对 `SharedAccess` 原状态、名为 `DSHHotspot` 的 NAT、对应会话的 `DSH-` 防火墙规则、热点网卡和拨号接口的 IPv4 转发。只读核对示例见下方，部分系统需要管理员权限。

```powershell
Get-Service -Name SharedAccess
Get-NetNat | Where-Object Name -eq 'DSHHotspot'
Get-NetFirewallRule -DisplayName 'DSH-*' | Select-Object DisplayName, Enabled
Get-NetIPInterface -AddressFamily IPv4 | Select-Object InterfaceAlias, Forwarding
```

暂停过的系统共享应恢复到原状态。确认为本次暂停且仍未恢复时，可在 Windows 服务管理器中启动 Internet Connection Sharing。仅凭相同名称无法证明规则或 NAT 属于本次运行。无法确认时先保留现场，请管理员核对。不要整体清空防火墙、删除其他 NAT 或执行网络重置。旧版全局放行规则经严格匹配后会被禁用，正常停止不会自动重开。强行结束进程、断电和网卡移除可能跳过清理。

## 生成本地交付包

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Build-StudentBundle.ps1 -OutputDirectory .\dist
```

指定全新的输出目录。打包脚本按文件清单导出，检查可疑文本、逐项回读两个 ZIP 并写入 `SHA256SUMS.txt`。学生包仅包含运行文件与指南。源码包另含测试、此文档及打包工具。不要上传历史仓库、运行目录或原始诊断数据。自动检查无法替代发布前人工复核，尤其要检查图片、许可署名和测试样本。

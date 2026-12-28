# 宽带热点 v1.0.3 维护与验收

学生日常使用请看 [使用说明](README.md)。此文档供维护者在 Windows 11 上复测和本地打包。运行环境是 Windows PowerShell 5.1。所有命令在源码根目录执行。

## 先跑自动检查

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run.ps1
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\win\Hotspot.ps1 -CheckNetwork
```

第一条命令逐组启动新进程，检查语法、配置保护、PPPoE、无线电、路由、DHCP、可选服务、共享授权、恢复、二维码和窗口。网络查询只读，故障和服务变更使用模拟对象。附加 `-DecodeQr` 可用已安装的 Python、OpenCV 和 NumPy 做独立二维码解码。无交互桌面的 CI 环境可附加 `-SkipLayout` 跳过 WPF 窗口检查（`.github/workflows/tests.yml` 即如此调用）。第二条命令显示当前电脑的预检结果，使用自动识别和默认 DNS。WinNAT 检查只读，不会触发自动恢复。遇到未拨号等情况会输出中文提示，不进行拨号或联网测速。

## 明确选择后才运行的无线硬件测试

```powershell
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\tests\Test-WfdHardware.ps1 -Run
```

仅在允许发射无线热点的环境中运行。先关闭其他热点与投屏，打开电脑 Wi-Fi 开关。此测试短暂广播随机名称和密码的测试热点，检查唯一虚拟网卡上线、停止后消失。若网卡提供 NET_LUID，还会核对在线与离线时的绑定。脚本不修改现有配置，不调用服务控制、路由、NAT 或防火墙写操作。Windows 自身可能联动系统共享。此测试不覆盖手机获取地址和访问外网。

## v1.0.3 真机发布门槛

先锁定同一份 Windows ZIP 和 SHA-256，再在至少两台使用不同无线芯片及驱动的 Windows 11 电脑上执行下表。优先覆盖 Intel 和 Realtek，也可以用实际取得的其他组合。每台电脑一行，逐项填写通过、失败或未测试。模拟、只读检查和单次启动都不能替代这两台电脑的完整验收。候选包有变动时重新核对哈希并复测。

下列命令仅在本地显示系统 build、架构、系统报告的无线设备型号和驱动版本、候选包哈希。它不会启动热点或把测试标为通过。分享前请自行核对型号中不含个人信息。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Get-Compatibility.ps1 -WindowsZip .\dist\PPPoE-Hotspot-Windows.zip
```

要单独复测桌面入口，请先关闭已有面板，完整解压已核验的 Windows 包，然后将下方路径换成含 EXE 的目录。此测试会短暂打开一个面板，混合启动 EXE 和两个 CMD 入口，只关闭本次测试启动的面板。测试不会点击「开启热点」。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-PanelLaunch.ps1 -ExtractedDirectory .\extracted
```

| Windows build / 架构 | 无线芯片 / 驱动 | ZIP 哈希 | 解压启动 / 单实例 | 开热点 | 手机系统 / 扫码取址 | DNS / 外网 | 三轮启停 / 恢复 | 断线重连 |
|---|---|---|---|---|---|---|---|---|
| 电脑 A 待填 | 待填 | 待填 | 未测试 | 未测试 | 未测试 | 未测试 | 未测试 | 未测试 |
| 电脑 B 待填 | 待填 | 待填 | 未测试 | 未测试 | 未测试 | 未测试 | 未测试 | 未测试 |

有条件时另测 MediaTek、Qualcomm、USB 无线网卡、多网卡和 ARM64，用同一格式追加记录。未取得的环境标为未测试。遇到明确不支持或冲突的环境，记录提示、停止阶段及原网络是否完好。任何归属不明的写操作、恢复失败或主路径回归都阻止发布。仅凭无线设备型号无法确认 Wi-Fi Direct 发布能力。

## 端到端验收表

每项记一行，记录系统版本、无线网卡驱动、终端系统版本、预期与实际结果。不要记录网络名称、账户、密码、设备地址或完整日志。

| 操作 | 应观察到的结果 |
|---|---|
| 完整解压候选 ZIP，快速混用根目录 EXE 和两个 CMD 入口 | 只有一个面板，最小化后再次打开可恢复窗口，未点「开启热点」前不触发提权 |
| 无线开关关闭时检查网络，再打开开关 | 在系统允许查询时给出开关提示，打开后继续检查拨号 |
| 拨通有线 PPPoE，确认它是首选出口，点「检查网络」 | 能识别拨号和 DNS，错误出口不会被强制改写 |
| 开启热点，如有共享冲突先取消，再单次允许 | 取消不暂停服务。允许前重查端口与接口，成功后显示「已开启」 |
| iPhone 或 iPad 与 Android 分别扫码加入，临时关闭移动数据 | 自动分配 IPv4、网关与 DNS，能同时浏览网页并持续播放视频，记录实际延迟及断流 |
| 锁屏、唤醒、忘记后重连，再换密码 | 可重新获取地址。旧密码失效，新密码与二维码可用 |
| 开启等待恢复选项，断开拨号并在两分钟内重新拨通同名宽带 | 先停止共享，宽带出口重新核对后恢复。超时应退出 |
| 正常停止，连续启停三次 | 无本次 NAT、临时规则或活动热点残留，暂停的系统共享恢复，原有转发设置保持 |
| 默认模式与按需开启模式分开测试 | 默认只向手机分配宽带 DNS，未启动本机 DNS 转发和代理。可选模式须另测转发失效切换和请求完整性 |

## v1.0.3 恢复验收

v2 记录在暂停共享、迁移已核实的旧规则、设置地址、创建 NAT、启用转发和创建规则前持久化。它保存阶段、接口身份、原 DHCP 状态及本次启用转发的标记。先确认归属，再恢复本次更改。创建 NAT 时若中断在取得实例标识之前，遗留的同名对象需要人工核对。新版本兼容 v1 记录。

进程终止后，系统共享、网关、DHCP 和转发状态缺少可证明归属的会话编号。下次授权时程序只比对这些状态，仍需核对的项目会提示并保留记录。不要手改注册表或在记录未结清时降级。如需回退，先用创建记录的版本正常关闭并确认恢复完成，再从独立目录打开已核验的旧版。

需要在拨号前单独恢复上次的 NAT 和临时规则时，在当前用户的管理员 Windows PowerShell 中，从项目根目录运行以下命令。它与正常启动使用相同的互斥锁、归属检查和清理逻辑。它会更改已核实的旧配置，不会发射热点或暂停系统共享。只读检查请用「检查网络」。

```powershell
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\win\Activate-Hotspot.ps1 -RecoverOnly
```

防火墙的 `InterfaceAlias` 可能只剩十进制 NET_LUID。新版把适配器的 NET_LUID 以字符串写入恢复记录，避免整数精度丢失。数字绑定必须同记录一致。对于没有编号的旧记录，使用 [ConvertInterfaceLuidToAlias](https://learn.microsoft.com/windows/win32/api/netioapi/nf-netioapi-convertinterfaceluidtoalias) 反查并逐字核对名称。若 Windows 返回矛盾的名称，或旧记录无法反查，保留配置。不要把 ifIndex、厂商名或某台电脑的数值当成归属证据。

以下是待验证场景。模拟测试只验证分支行为。异常关闭和重启场景应在可恢复的专用测试机上验证，避免影响日常使用的共享、虚拟机或容器。分别记录启动前、停止后及再次启动时的 NAT、规则和服务状态。

| 场景 | 预期结果 |
|---|---|
| v1.0.3 正常启动，随后点「关闭热点」 | 每次使用新的 NAT 名称，正常停止立即回收本次 NAT 和临时防火墙规则 |
| 另一 Windows 账户尝试在同一台机器启动新版热点 | 不允许第二个热点并行运行，也不会把仍在使用的资源当成残留 |
| 模拟运行中断，再点「检查网络」 | 只读提示，不修改已有网络配置 |
| 异常关机或重启，保留有效归属记录及匹配资源 | 重新拨号并点击「开启热点」，同意管理员权限后再次核对归属。只能回收记录匹配的 NAT 与临时防火墙规则 |
| 已有 v1.0.0 固定名 `DSHHotspot`、其他软件 NAT、记录缺失或资源身份变化 | 不接管或删除无法核实的资源，遇到 NAT 冲突时提示检查 |
| 同一次开机内异常退出 | 单独核验系统共享、网卡地址及转发状态，不能仅凭 NAT 恢复成功判断网络已完全恢复 |

## 代码与故障定位

- `win/Launcher.cs` 从应用目录或源码目录打开窗口。`win/PanelInstance.ps1` 在加载 WPF 前取得当前用户会话的命名事件，后续启动请求激活已有窗口。EXE 等待面板就绪最多 60 秒。若启动失败，检查 `%TEMP%\XMUT-hotspot-launcher.log` 中的阶段、错误类型和行号，或使用包内 `Hotspot.cmd` 查看控制台提示。
- `win/Preflight.ps1` 在面板的后台任务中只读检查。只检查当前选项需要的端口，读取受限时保留待复核提示。系统支持 Wi-Fi Direct API 仍需实际发射验证。使用组件 ID、PnP ID 或原有描述回退，等待最多 30 次、每次 500 毫秒。配置前再次检查唯一活动网卡及其 GUID。
- `win/Hotspot.ps1` 和 `Hotspot.xaml` 负责窗口，`Common.ps1` 管理用户配置、会话和启动参数。关闭窗口不会停止后台热点。管理员授权须为同一 Windows 账户。
- `win/Activate-Hotspot.ps1` 负责阶段切换、回收和两分钟重连窗口。`Wireless.ps1` 和 `WifiRadio.cs` 检查无线开关和发布状态。只匹配本次时间段、同名热点的 WLAN 事件 8007。启动失败和清理失败分别保留。
- `win/Upstream.ps1` 和 `RasBroadband.cs` 识别 PPPoE 与默认路由。`NetworkState.ps1` 管理系统共享、网关、WinNAT、转发和防火墙。单次授权匹配会话与请求编号，超时、取消或出口变化需重试。不要移除确认后的复查。
- `win/Recovery.ps1` 和 `win/RecoveryRules.ps1` 负责核对上次会话及其临时资源。恢复记录由管理员进程写入 64 位注册表视图 `HKLM\SOFTWARE\PPPoE-Hotspot\Recovery` 的 `Pending` 值。不要手动编辑、复制或上传该值。程序不安装常驻清理服务。
- `win/DhcpSrv.cs` 分配 IPv4 地址。发射前和监听前分别核对租约，锁定、格式异常或校验失败时保留原文件。最近一小时写入的零字节文件与意外截断无法区分，需等旧租约到期。新版空池包含校验头。单次可恢复的 UDP 错误只影响该包。确认租约前必须持久化成功，连续写入失败会停止分配。已确认的客户端报告地址冲突时，若主租约文件写入失败，程序会将冲突地址编号和隔离截止时间另存到 `leases.declines.txt`，重启后仍按原定的十分钟隔离。两处都写失败时会停止分配，此时重启无法保证保留这次冲突，请先排查存储故障。`NetAux.cs` 提供可选 DNS 与 HTTP 代理，`WifiQr.cs` 在本机生成二维码。
- `Test-Preflight.ps1`、`Test-Publisher.ps1`、`Test-Session.ps1` 分别覆盖只读冲突判断、延迟上线与多网卡归属、默认与可选服务编排和拔卡退出。`Test-NetAux.ps1` 只在回环地址上模拟 DNS 和 HTTP 会话，测试不会请求外网。
- 本地状态目录为 `%LOCALAPPDATA%\PPPoE-Hotspot`。`events.log` 记录时间、阶段和故障码，`state.json` 含最后一次状态和详细提示，可能涉及本机信息。反馈前只提取必要内容并遮挡隐私。

## 系统共享兼容性验收

使用 `Win32_Service.StopService` 请求正常停止，返回 0 表示请求已受理。SharedAccess 自动重启后可能已经释放热点所需的 UDP 端口。应等待过渡状态结束并连续确认两次空闲。上次暂停请求已获授权且 Windows 重新占用端口时，再核对网卡、宽带、服务进程及端口，最多补发一次请求。遇到其他程序占用、依赖或权限错误时退出。服务本来在运行且本次已成功请求暂停时，退出要检查它是否已恢复。

测试覆盖不同服务时序、端口延迟释放、其他进程接管和依赖冲突。实机请在没有其他设备依赖 Windows 共享时测试正常启停，检查 DHCP 端口绑定、网关、临时规则清理和服务最终状态。

## WinNAT 兼容性验收

- 测试时使用短名称，避免部分 Windows 设备创建长名称时触发 `New-NetNat` 错误 122。恢复记录和防火墙规则保留完整的 32 位十六进制会话标识。短名称只用于与记录比对，不能单凭前缀决定归属。
- 在没有其他 NAT 的测试机上检查启动、正常停止和意外退出后的再次启动。提供程序延迟激活时最多轮询 12 次，每次间隔 250 毫秒，持续核对同一实例。遇到静态端口映射、未知外部地址或资源替换时应停止自动回收。
- Windows 可以在多块接口的本地 IPv4 地址上自动分配多个端口范围。检查这些地址是否属于当前设备，避免把正常端口池误判成静态端口转发。不要假定网卡名、端口数量或起始端口相同。
- 反馈故障时记录阶段和错误码。例如 `WinNAT` 阶段的 `0x0000007A` 对应 Windows 错误 122。不要附带配置、个人路径或完整日志。

## 异常后的处理

若后台热点仍在运行，先在原账户的窗口中正常关闭。若显示恢复失败，记录具体恢复项。v1.0.1 使用 `HS` 加 8 个 Base32 字符组成的 10 位名称。早期测试包使用 `DSHHotspot-<32 位随机标识>`，仍可依有效记录核验。v1.0.0 使用固定名 `DSHHotspot`。从旧版升级前先正常停止旧热点。新目录或新账户不会隔离系统级 NAT。

若上次异常退出，重新拨通宽带后点「开启热点」并同意管理员授权。程序只尝试回收能核实归属的 NAT 和临时防火墙规则。仍有冲突时请先阅读 [WinNAT 排查](docs/performance.md#winnat)。以下命令只读，部分系统需要管理员权限。

```powershell
Get-Service -Name SharedAccess
Get-NetNat | Select-Object Name, InternalIPInterfaceAddressPrefix, Active
Get-NetFirewallRule -DisplayName 'DSH-*' | Select-Object DisplayName, Enabled
Get-NetIPInterface -AddressFamily IPv4 | Select-Object InterfaceAlias, Forwarding
Get-NetIPAddress -AddressFamily IPv4 | Select-Object InterfaceAlias, IPAddress, PrefixLength
```

暂停过的系统共享应恢复到原状态。确认为本次暂停且仍未恢复时，可在 Windows 服务管理器中启动 Internet Connection Sharing。仅凭相同名称无法证明规则或 NAT 属于本次运行。无法确认时先保留现场，请管理员核对。不要整体清空防火墙、删除其他 NAT 或执行网络重置。旧版全局放行规则经严格匹配后会被禁用，正常停止不会自动重开。强行结束进程、断电和网卡移除可能跳过清理。

## 生成本地交付包

仅调试启动器时，可独立编译 `XMUT-hotspot.exe`。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Build-Launcher.ps1
```

制作候选包时，从待审核代码生成两个 ZIP。将两条命令中的版本换成实际标签。候选标签可使用 `v1.0.3-rc.1` 格式，序号从 1 开始且不带前导零。面板、启动器和文档仍使用基础版本。打包脚本始终从源码编译启动器，忽略目录中已有的 EXE，并将许可证按原始字节打包。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Build-StudentBundle.ps1 -OutputDirectory .\dist -Tag v1.0.3
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Bundle.ps1 -OutputDirectory .\dist -Tag v1.0.3
```

指定全新的输出目录。打包脚本按文件清单导出，检查可疑文本、逐项回读两个 ZIP 并写入 `SHA256SUMS.txt`。学生包根目录包含 `XMUT-hotspot.exe`，运行时文件与指南位于 `PPPoE-Hotspot/` 内。源码包另含测试、此文档及打包工具。不要上传历史仓库、运行目录或原始诊断数据。自动检查无法替代发布前人工复核，尤其要检查图片、许可署名和测试样本。

`Test-Bundle.ps1` 独立核对两个 ZIP 的哈希与文件数，并逐项比对包内启动器与本次编译件、其他文件与工作树原件（含许可证及 `.github`）。若维护上传目录，请使用 `dist\pppoe-hotspot\XMUT-hotspot.exe` 作为该目录的启动器，避免再次编译产生不同哈希。CI 在推送 main、PR 和以 v 开头的标签上执行测试与打包校验，不会自动发布。

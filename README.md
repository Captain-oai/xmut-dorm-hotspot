<div align="center">

<img src="docs/logo.svg" width="96" alt="PPPoE Hotspot logo">

# PPPoE Hotspot

**把 Windows 上已拨通的 PPPoE 宽带共享为 Wi‑Fi 热点**
**Share a Windows PPPoE connection with phones and tablets over Wi‑Fi.**

v1.0.3 · Windows 11 · PowerShell 5.1 · Wi‑Fi Direct · WinNAT · MIT

[![Release](https://img.shields.io/github/v/release/Captain-oai/xmut-dorm-hotspot?display_name=tag&sort=semver)](https://github.com/Captain-oai/xmut-dorm-hotspot/releases)
[![Stars](https://img.shields.io/github/stars/Captain-oai/xmut-dorm-hotspot?style=flat)](https://github.com/Captain-oai/xmut-dorm-hotspot/stargazers)
[![License](https://img.shields.io/github/license/Captain-oai/xmut-dorm-hotspot?style=flat)](LICENSE)
![Windows](https://img.shields.io/badge/Windows-11-0078D4?logo=windows&logoColor=white)
![PowerShell](https://img.shields.io/badge/PowerShell-5.1-5391FE?logo=powershell&logoColor=white)

[使用说明](#三分钟上手) · [下载](https://github.com/Captain-oai/xmut-dorm-hotspot/releases/latest) · [常见问题](#常见问题) · [开发与验证](#开发与验证) · [English](README.en.md)

</div>

![PPPoE Hotspot 主界面，示例名称每台电脑不同](docs/window.png)

## 背景与目的

本项目最初的出发点是解决一个具体的网络共享问题：在**厦门理工学院（XMUT）**校园宽带环境下，电脑通过 PPPoE 拨号接入校园网，需要把已经拨通的网络通过 Wi‑Fi 共享给手机、iPad 等终端使用。

实际使用中发现，Windows 自带的“移动热点”无法正确识别 PPPoE 上游；同时系统共享服务（ICS/SharedAccess）会占用 DHCP/DNS 等相关端口，与第三方热点工具发生资源冲突，导致热点无法稳定启动或无法正常分配地址。为此也考察过路由器反向共享等备选方案，试图绕开系统共享端口被占用带来的限制，最终选择了更可控的本机方案。

因此，本项目没有依赖 Windows 原生移动热点，而是采用 **Wi‑Fi Direct 软 AP + WinNAT + 自带 DHCP/DNS/可选 HTTP 代理** 的方式实现共享；启动前会检查 PPPoE 出口、已有 WinNAT 和端口占用情况，退出时尽量恢复本次临时改动的网络配置。

> 本项目为个人开源项目，与厦门理工学院官方无关；程序不代替学校认证或宽带拨号，使用前请遵守学校及运营商的相关规定。

## 功能特性

- **不依赖系统移动热点**：使用 Wi‑Fi Direct 软 AP 发布热点，支持 WPA2 密码与二维码加入。
- **只共享真正的 PPPoE 出口**：通过 RAS 识别 PPPoE 接口，检查默认路由和 DNS；出口不明确时停止启动，不强行改写系统路由。
- **自带 DHCP**：`192.168.137.20`–`192.168.137.199`，支持租约持久化、地址冲突处理和 MTU 提示（DHCP option 26）。
- **可选的网络服务**：本机 UDP DNS 转发（带缓存）与 HTTP 代理，默认均关闭。
- **启动前检查与退出恢复**：检查已有 WinNAT、端口占用、ICS、无线开关与 Wi‑Fi Direct 网卡；正常停止后移除本次临时 NAT、防火墙规则和转发改动。
- **配置与密码保护**：热点密码使用当前 Windows 账户的数据保护功能加密保存；不收集校园账号、宽带密码或上网内容。
- **轻量依赖**：Windows 自带 PowerShell 5.1 与系统组件即可运行，不需要 Python、Node.js 或手机端 App。
- **桌面启动器**：双击 `XMUT-hotspot.exe` 打开界面。与备用入口 `Hotspot.cmd` 混合启动时，同一账户在当前桌面会话只打开一个面板。打开面板无需管理员权限。

## 三分钟上手

1. **电脑先上网。** 插好网线，按学校要求完成认证，再在 Windows 中拨通 PPPoE 宽带。确认电脑能打开网页。**必须打开电脑的 Wi‑Fi 开关**，用于发出热点，无需连接其他无线网络。先关闭其他热点和无线投屏。
2. **开启热点。** 完整解压后双击最外层的 `XMUT-hotspot.exe`。可先点「检查网络」，只读检查系统组件、无线设备、宽带、出口、DNS 和共享冲突。「待启动验证」表示还要实际开启一次，才能知道网卡能否发出热点。确认热点名和密码后点击「开启热点」，使用当前 Windows 账户同意管理员权限。若提示系统共享占用端口，请按下方说明选择。等到界面显示「已开启」。
3. **手机或平板加入。** 点击「显示入网二维码」，用手机相机或系统 Wi‑Fi 扫码功能加入。也可以勾选「显示密码」，在设备上选择同名 Wi‑Fi 后手动输入。IP 和 DNS 保持自动；未启用 HTTP 代理时，代理选择关闭或无。

二维码仅在电脑上生成，包含热点密码，请勿将其截图发到群里或上传到问题反馈区。

关闭窗口后热点会继续运行。要停止共享，重新打开 `XMUT-hotspot.exe`（或 `Hotspot.cmd`），点击「关闭热点」。电脑休眠、关机或退出登录会中断共享。

### 双击后没有看到窗口，怎么办？

确认整个 ZIP 已解压，启动器与 `PPPoE-Hotspot` 文件夹在一起。可双击文件夹内的 `Hotspot.cmd` 查看启动提示。启动器故障日志位于 `%TEMP%\XMUT-hotspot-launcher.log`。反馈时只需提供故障阶段、错误类型和行号，不要附上个人目录或整份日志。

### 重启后提示防火墙规则无法确认归属，怎么办？

先退出旧窗口，完整解压新版。拨通宽带后双击 `XMUT-hotspot.exe`，点「检查网络」。提示检测到上次热点记录时，点「开启热点」并同意管理员权限。无需手动删除规则或关闭防火墙。

重启后，Windows 可能把离线的虚拟网卡显示为数字。程序会核对本机保存的网卡标识和名称，兼容只记录了名称的早期版本。每台电脑单独识别 Wi-Fi Direct 网卡，不需要沿用其他电脑的网卡型号或连接名称。若仍提示不能确认归属，请保留配置，按[排查指南](docs/performance.md#winnat)核对。

### 提示已有 WinNAT 怎么办？

重新下载或换目录不会重置这台电脑上的网络配置。先确认其他 Windows 账户和旧窗口都已正常停止共享。

- **旧版提示参数值无效或错误 122**。当前版本使用 10 位共享名称，兼容对名称长度有限制的 Windows 系统。退出旧窗口，重新运行 `XMUT-hotspot.exe`（或 `Hotspot.cmd`）。
- **上次热点意外退出或电脑重启**。重新拨通宽带，点「开启热点」并同意管理员权限。程序会核对上次的会话记录，尝试清理能确认归属的 NAT 和临时防火墙规则。「检查网络」仅提示，不会执行清理。
- **名称正好是 `DSHHotspot`，没有后缀**。v1.0.0 使用这个固定名称，缺少新版的归属记录。升级后也会保留。请先按 [WinNAT 排查步骤](docs/performance.md#winnat) 核实，避免误删其他共享配置。
- **其他程序的 NAT 或归属不明的配置**。程序会保留并提示冲突。请联系该配置的维护者，勿一键清空 NAT。

### 提示系统共享占用端口，怎么选？

默认情况下，只有程序确认 Windows 系统共享占用了热点所需端口时，才会显示「仅本次允许暂停系统共享（推荐）」。推荐是因为这是本次继续开启热点的唯一方式（只暂停本次，关闭热点后会尝试恢复）；暂停期间，依赖原有共享的其他设备可能断网。

- 没有其他设备依赖这台电脑的系统共享时，点「仅本次允许暂停系统共享（推荐）」。正常关闭热点时，程序会尝试恢复系统共享。
- Windows 可能在暂停后立即重启系统共享。程序会再次检查端口。端口已释放时继续启动。如果仍由同一个系统服务占用，在重新核对网卡和宽带后最多再请求暂停一次。其他程序接管端口时直接退出。
- 如果其他设备还需要上网，或你不确定，点「取消启动」。60 秒内没有选择也会取消本次启动，不会暂停系统共享。

[苹果设备连接指南](docs/client-ios.md) · [安卓设备连接指南](docs/client-android.md) · [掉线与速度排查](docs/performance.md)

## 使用条件与兼容性

- 目标环境为 **Windows 11**、系统自带的 **Windows PowerShell 5.1**、支持 **Wi‑Fi Direct** 的无线网卡，以及可用的 **WinNAT** 和 **Windows 防火墙**组件。
- v1.0.3 候选版尚待两台不同无线芯片和驱动的电脑完成实测。程序依据 Windows 提供的设备信息识别，发现多块活动虚拟网卡或网卡身份变化时会停止配置。只读检查无法保证实际发射和手机联网成功。
- 需要能在当前 Windows 账户下提升管理员权限。启动器只在相关 PowerShell 进程中指定执行策略，不改系统策略。
- 适用于 **Windows 上已建立的 PPPoE 拨号连接**。默认要求恰好一条活动 PPPoE；同时拨通多条时，在高级设置填写宽带连接名称。电脑只接局域网、由路由器拨号，或校园网只有 Wi‑Fi 802.1X 而没有 PPPoE 时，不适用。
- 校园认证方式由各校决定：本项目不代替认证客户端、网页门户或拨号。其他学校只要同样具备 Windows PPPoE 上游，通常可以按相同方式使用；专用客户端、VLAN、仅网页认证等环境需要自行确认兼容性。
- 同一台电脑一次只能运行一个新版热点，即使切换 Windows 账户也一样。若 `Get-NetNat` 列出其他软件创建的 NAT，热点会停止启动，以免影响原有网络。
- 其他 VPN、TUN、代理或虚拟网卡若持有更优先的默认路由，会被检查并提示；请先确认实际出口。
- 当前提供 **IPv4** 共享，使用 `192.168.137.0/24`；不处理 IPv6。已有 NAT、网段冲突或其他出口优先时会提示检查，不会覆盖其他 NAT。
- 电脑的 Wi‑Fi 网卡需要空闲用于发射热点。若电脑只能通过同一块 Wi‑Fi 网卡连接校园网，不能同时把它当作热点上游。

## 哪些设置需要改

通常保留默认值即可。以下选项在「高级设置」中。

| 选项 | 默认值 | 何时调整 |
|---|---|---|
| 宽带连接名称 | 自动识别 | 同时拨通多条宽带时填写 Windows 显示的名称 |
| IPv4 DNS | 使用宽带提供的 DNS | 拨号没有提供解析地址时，填写运营商或管理员给出的 IPv4 地址 |
| 等待宽带恢复 | 开启 | 上游中断后停止共享，等待两分钟。同名拨号恢复并重新通过路由检查后重开热点 |
| 始终允许临时暂停系统共享 | 关闭 | 开启后，遇到系统共享占用所需端口时会自动暂停，不再逐次询问。若有其他设备依赖原有共享，请保持关闭 |
| 本机 DNS 转发 | 关闭 | 默认直接向手机提供最多两个宽带 DNS。启用后由电脑通过 UDP 转发，首选解析服务不可用时尝试备用地址，合计限时 3 秒。手动填写 DNS 时只使用该地址 |
| HTTP 代理 | 关闭 | 仅转发公网 IPv4 的 HTTP 80 和 CONNECT 443。明文 HTTP 每条连接一个请求，会改写 User-Agent。无认证，同热点设备均可使用。需在手机端手动设代理 `192.168.137.1:8080`（步骤见[苹果](docs/client-ios.md) / [安卓](docs/client-android.md) 指南）。不解密 HTTPS，不转发 UDP/QUIC |

保存设置在点击「开启热点」时完成。密码使用当前 Windows 账户的数据保护功能加密。改密码后需要设备重新加入。

## 工作原理

```text
手机 / 平板
   │  Wi‑Fi (WPA2)
   ▼
Windows Wi‑Fi Direct 虚拟网卡（192.168.137.1/24）
   │  DHCP（本工具，UDP 67）
   │  可选：DNS 转发（UDP 53）、HTTP 代理（TCP 8080）
   ▼
WinNAT（192.168.137.0/24 → PPPoE 接口）
   │
   ▼
Windows PPPoE 宽带连接 → 校园宽带
```

- `win/Hotspot.ps1` + `Hotspot.xaml`：WPF 窗口、配置与状态显示。
- `win/PanelInstance.ps1` 与 `win/Preflight.ps1` 分别负责面板单实例与只读预检。
- `win/Activate-Hotspot.ps1`：启动、监控、重连与清理流程。
- `win/Upstream.ps1` + `RasBroadband.cs`：识别 PPPoE 接口、默认路由与 DNS。
- `win/NetworkState.ps1`：网关地址、WinNAT、IPv4 转发、防火墙规则与系统共享临时暂停/恢复。
- `win/DhcpSrv.cs`：DHCP 服务；`win/NetAux.cs`：可选 DNS 转发与 HTTP 代理；`win/WifiQr.cs`：本机生成入网二维码。

## 常见问题

**为什么不用 Windows 自带的移动热点？**

Windows 原生移动热点不识别 PPPoE 上游，并且系统共享服务（ICS/SharedAccess）会占用 DHCP/DNS 等端口，与第三方热点工具产生资源冲突。本项目改为自己创建 Wi‑Fi Direct 软 AP，并使用 WinNAT 与自带 DHCP，从根源上避开这组端口冲突。

**其他学校/其他人能用吗？**

只要对方的环境满足“Windows 上已建立 PPPoE 拨号连接 + 支持 Wi‑Fi Direct 的无线网卡 + 无冲突的 WinNAT”，就可以用他们自己的校园网账号完成认证和拨号后直接使用；本项目不依赖特定账号，也不会串用你的账号。不同学校的认证方式、共享策略和客户端限制不同，不保证所有校园网都适用。

**会收集校园账号或宽带密码吗？**

不会。程序只读取 Windows 已建立的 PPPoE 会话与接口/路由信息，不打开拨号电话簿，不保存校园账号或宽带密码，也不记录上网内容。热点自身密码使用当前 Windows 账户加密保存。

**上次启动提示与现在的网络不符**

打开窗口看到的「上次启动提示」是历史信息。点「检查网络」读取当前配置。「宽带就绪」说明电脑端的拨号、选路和 DNS 配置符合要求，热点还需要手动开启。检测过程不会拨号、改变路由或访问外部网站。

**其他网络的优先级更高**

程序只共享已拨通的宽带。若另一块网卡或虚拟网络正在接管默认出口，界面会标明接口名称。请先确认系统实际使用的网络，避免把其他线路共享给手机。填写宽带名称不会强制更改系统路由。

**看到热点却没有网络**

先看电脑上的界面是否显示「等待拨号」。确认电脑仍可以通过目标宽带上网，检查手机有没有保留旧的手动代理。保持 IP 和 DNS 自动，再尝试忽略网络并重连。

**提示无法读取或保存地址记录**

请先检查文件占用、磁盘空间和当前账户的写入权限，稍后重试。如果提示记录损坏，请保留原文件并联系维护者。直接清空记录可能让正在使用的地址再次分配给另一台设备。

**看不到热点或无法启动**

若提示 `0x80342002`，表示启动时无线网卡处于断电状态。点击「打开 Wi‑Fi 设置」，关闭飞行模式并打开 Wi‑Fi，等几秒再试。此时显示「未连接」也可以开热点。

请勿直接在 ZIP 内运行。确认没有其他热点或无线投屏正在使用网卡。若提示已有 NAT 或端口冲突，先确认占用者用途，勿清空系统网络配置。详见[启动故障排查](docs/performance.md)。

**支持 IPv6 吗？**

当前版本只提供 IPv4 共享，不处理 IPv6 转发或分配。电脑或校园网侧可以保留 IPv6，但手机经热点主要使用 IPv4。

**开启后可以关闭窗口吗？**

可以关闭。再次打开同一份程序即可查看状态和停止共享。不要用任务管理器强制结束后台进程，以免留下 NAT 或防火墙规则。

**从旧版升级**

升级前请在旧窗口点「关闭热点」，等待完成后再运行新版本。从 v1.0.0 升级时，同一 Windows 账户会沿用已保存的设置。若从更早的脚本版迁移，界面可能提供「停止旧版热点」。请使用当前窗口显示的密码，手机端清除不再使用的代理。能够确认来自旧版的三条全局防火墙放行规则会在首次迁移时禁用，保留规则记录。新版退出不会重新扩大放行范围。原来单独运行的系统修改脚本造成的历史变更需要单独核对。

## 文件与隐私

运行文件保存在 `%LOCALAPPDATA%\PPPoE-Hotspot`，包括加密配置、当前状态、停止请求、租约和简短的状态日志。租约使用设备标识摘要和到期时间。状态可能包含本地错误信息。不要上传运行目录、抓包或原始日志。

当前版本每次为 NAT 生成独立名称。管理员进程在变更前将阶段、网卡身份和需恢复的设置写入本机注册表 `HKEY_LOCAL_MACHINE`。记录只在本机用于核对归属，请勿上传。程序不安装常驻服务。

程序会创建临时热点、设置网关地址和 IPv4 转发、创建本次 NAT 和按接口限制的防火墙规则。正常停止时立即尝试恢复。强行终止、断电或网卡突然消失后，下次启动只自动清理能核实归属的 NAT 和临时防火墙规则。系统共享、网卡地址和转发状态如有未结清项，会保留记录并提示核对。请先处理该提示，再考虑回退旧版。路由轮询有间隔，不能保证每个应用和数据包的实际路径。

## 开发与验证

源码版在 Windows PowerShell 中执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run.ps1
```

可运行离线检查。无需管理员权限，不会启动热点或改动电脑网络。测试覆盖 DHCP、DNS、默认路由、加密配置、界面及网络状态恢复。无线网卡兼容性、手机接入和外网速度仍须在使用环境中实测。

如需用独立工具验证二维码，可在安装了 Python 3、OpenCV 与 NumPy 的开发环境中运行同一命令并附加 `-DecodeQr`。日常使用和默认测试均不依赖 Python。

维护与验收清单见 [MAINTAINERS.md](https://github.com/Captain-oai/xmut-dorm-hotspot/blob/main/MAINTAINERS.md)。修改启动器后可先重建 `XMUT-hotspot.exe`：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Build-Launcher.ps1
```

打包脚本会重新编译启动器并核对版本。请使用新的输出目录。Windows 包根目录放置 `XMUT-hotspot.exe`，其余运行文件位于 `PPPoE-Hotspot/`。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Build-StudentBundle.ps1 -Tag v1.0.3 -OutputDirectory .\dist
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Bundle.ps1 -Tag v1.0.3 -OutputDirectory .\dist
```

发布前请确认没有把运行目录、日志、抓包、旧 Git 历史或旧版系统修改脚本带入仓库。更多说明见 [CONTRIBUTING.md](https://github.com/Captain-oai/xmut-dorm-hotspot/blob/main/CONTRIBUTING.md)。

## 参与贡献

欢迎提交 Issue 和 Pull Request。提交前请先运行上面的离线测试，并在描述中说明 Windows 版本、无线网卡型号和复现步骤；不要附带密码、二维码、原始抓包或含个人信息的日志。详见 [CONTRIBUTING.md](https://github.com/Captain-oai/xmut-dorm-hotspot/blob/main/CONTRIBUTING.md)。

## 许可证与声明

本项目使用 [MIT 许可](LICENSE)。

本项目为个人开源项目，与厦门理工学院官方无关。使用前请确认学校及宽带运营商允许多设备共享；因使用本工具产生的网络策略、账号或设备问题由使用者自行负责。

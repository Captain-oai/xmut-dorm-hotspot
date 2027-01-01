<p align="center">
  <img src="docs/cover.svg" width="100%" alt="XMUT · PPPoE Hotspot — 电脑拨通宽带，手机扫码上网">
</p>

<p align="center">
  <a href="https://github.com/Captain-oai/xmut-dorm-hotspot/releases/download/v1.1.0/PPPoE-Hotspot-Windows.zip"><img src="docs/download.svg" width="244" alt="下载 Windows 版 v1.1.0"></a>
</p>

<p align="center">
  <a href="https://github.com/Captain-oai/xmut-dorm-hotspot/releases">所有版本</a>
  &nbsp; · &nbsp;
  <a href="https://github.com/Captain-oai/xmut-dorm-hotspot/releases/download/v1.1.0/SHA256SUMS.txt">SHA-256</a>
  &nbsp; · &nbsp;
  <a href="README.en.md">English</a>
</p>

Windows 的「移动热点」找不到拨号宽带？**PPPoE Hotspot** 可以把 Windows 11 已拨通的 PPPoE 连接共享给手机和平板。完整解压即可运行，手机无需安装 App。

## 主要特性

- **扫码入网**　手机扫码即可加入热点，也可手动输入 Wi-Fi 密码。
- **桌面快捷方式**　支持一键在桌面生成宽带热点快捷方式。点「高级设置」右侧的「创建桌面快捷方式」，无需移动 `XMUT-hotspot.exe`。若创建成功后图标未立即显示，右键单击桌面空白处，选择「刷新」即可。
- **诊断与恢复**　连接遇到问题时，点「一键诊断」查看建议。热点意外退出后，可用「一键恢复」清理上次共享的残留配置。

## 快速开始

1. **电脑拨号**　接好网线，完成校园认证和宽带拨号。确认电脑能打开网页。打开 Wi-Fi 开关，无需连接其他无线网络。
2. **开启热点**　解压 [Windows 压缩包](https://github.com/Captain-oai/xmut-dorm-hotspot/releases/download/v1.1.0/PPPoE-Hotspot-Windows.zip)，双击 `XMUT-hotspot.exe`。确认名称和密码，点「开启热点」。请用**当前 Windows 账户**批准管理员权限，不能换另一个账户授权。
3. **手机扫码**　看到「已开启」后，点「显示入网二维码」，扫码加入并打开网页确认。也可用密码手动连接。

> **关窗口后，热点仍在运行。** 要停止共享或升级版本，请重新打开面板，点「关闭热点」并等待网络恢复。

[iPhone / iPad](docs/client-ios.md)　·　[Android](docs/client-android.md)　·　[速度与掉线](docs/performance.md)

<details>
<summary><strong>查看面板截图</strong> · 以宽带尚未拨通为例</summary>

<p align="center">
  <img src="docs/window.png" width="392" alt="一键诊断显示电脑 Wi-Fi 已打开、宽带尚未连接，并提供打开宽带拨号设置的按钮">
</p>

</details>

## 连不上时，点「一键诊断」

面板优先显示第一个确认的问题和对应操作。从诊断卡打开 Windows 设置，返回后会自动复查，也可点「重新检测」。

| 现象 | 建议操作 |
| --- | --- |
| 宽带未连接 | 点「打开宽带拨号设置」，在 Windows 中完成拨号。 |
| 无线不可用 | 关闭飞行模式，打开 Wi-Fi。若开关不可用，检查网卡、驱动和 WLAN 服务。 |
| 出口冲突 | 确认 PPPoE 是首选出口。多条拨号同时连接时，在高级设置里填写宽带名称。 |
| 共享占用端口 | 确认没有其他设备依赖原共享后，才允许本次暂停系统共享。不确定时取消启动。 |
| 连上却没网 | 先在电脑上打开网页。手机暂时关闭移动数据，IP 和 DNS 选自动，默认关闭手动代理。必要时忽略网络后重连。 |
| 等待拨号 | 在两分钟内重新拨通原连接。程序会复查出口并尝试恢复共享。 |

诊断只读取本机状态，不会自动拨号、访问外部网站或修改网络。请在手机上打开网页验证联网。

**重开面板后没有二维码？** 如果面板暂时读不到本次热点的密码，会自动重试。你仍可以关闭热点。看到「后台待确认」时，请先等面板复查，避免重复启动。

**上次热点意外退出？** 停止共享后，点面板底部的「一键恢复」。确认后用当前 Windows 账户授权，无需先拨号。程序只会清理能确认属于上次热点的 NAT 和临时防火墙规则，热点保持关闭。若仍提示有设置待核对，请保留记录，查看[恢复指南](docs/performance.md#winnat)。

<details>
<summary><strong>暂时无法确认，或仍看到上次的错误</strong></summary>

空闲检查限时 12 秒。运行中只看本次共享的状态，后台超过 30 秒没有更新、会话变化或刚刚重拨时，旧建议会失效。请稍后点「重新检测」。

「历史记录」保留上一次失败的阶段和可识别的错误码。预检通过后，仍需实际开启才能验证网卡能否发出热点。

需要反馈时，点「预览故障报告」，核对内容后再点「复制故障报告」。报告只含版本、系统 build、架构、检查时间和预设状态或错误码，不含网络名称、密码、二维码、IP、路径和原始日志。程序不会自动上传。

</details>

<details>
<summary><strong>没有弹出窗口、找不到热点或提示网络冲突</strong></summary>

- **窗口没打开**　确认已解压整个 ZIP，启动器与 `PPPoE-Hotspot` 文件夹位于同一层。可运行文件夹内的 `Hotspot.cmd` 查看启动提示。
- **没有收到启动信号**　若 Windows 要求输入另一位管理员的凭据，请取消。先登录能授权的 Windows 账户，再用这个账户打开面板并开启热点。
- **找不到热点**　检查系统移动热点、其他无线共享程序和无线投屏是否占用网卡。出现 `0x80342002` 时，关闭飞行模式、打开 Wi-Fi，等几秒再试。
- **已有 WinNAT 或防火墙规则无法核实**　先在原账户中正常停止旧热点。意外退出后，可以先点「一键恢复」。正常开启热点时也会核对上次记录。不要清空 NAT、关闭防火墙或重置全局网络。参见 [WinNAT 排查](docs/performance.md#winnat)。
- **地址记录无法保存**　检查磁盘空间、写入权限和文件占用。租约与备用冲突记录都无法写入时，程序会停止分配地址。保留原文件，处理冲突前请勿清空租约或降级。

[更多启动问题](docs/performance.md#热点无法启动) · [已连接但不稳定](docs/performance.md#热点已开启但连接不稳)

</details>

## 适用范围

- **宽带**　电脑上已有 Windows PPPoE 拨号连接。路由器代拨、只有网页认证或 802.1X 登录的网络不适用。校园认证和拨号仍由你完成。
- **电脑**　Windows 11、系统自带的 Windows PowerShell 5.1、支持 Wi-Fi Direct 的空闲无线网卡，以及可用的 WinNAT 和 Windows 防火墙。打开面板和诊断无需提权，开启共享和「一键恢复」需要当前账户的管理员权限。
- **网络**　每台电脑同时运行一个热点，仅共享 IPv4，使用 `192.168.137.0/24`。其他 NAT、重叠网段或接管默认出口的 VPN 可能阻止启动。程序不会强改路由。

<details>
<summary><strong>高级设置</strong> · 日常使用保留默认值即可</summary>

| 选项 | 默认值 | 何时调整 |
| --- | --- | --- |
| 宽带连接名称 | 自动识别 | 多条拨号同时在线时，填写 Windows 显示的连接名称。 |
| IPv4 DNS | 使用宽带下发的地址 | 宽带没有提供有效 DNS 时，填写运营商或管理员提供的地址。 |
| 等待宽带恢复 | 开启 | 断线后等待两分钟。若希望断线就结束本次共享，可关闭。 |
| 始终允许临时暂停系统共享 | 关闭 | 仅在确认其他设备不依赖原共享时考虑开启。保持关闭会逐次询问。 |
| 本机 DNS 转发 | 关闭 | 默认直接给手机提供最多两个宽带 DNS。启用后仅转发 UDP 查询，主备查询合计限时 3 秒。若大响应需要改用 TCP，请关闭此选项。 |
| HTTP 代理 | 关闭 | 仅在可信热点中按需开启。手机还需手动配置 `192.168.137.1:8080`，关闭后记得清除手机代理。 |

代理无需认证，同一热点上的设备均可使用。它只转发公网 IPv4 的 HTTP 80 和 CONNECT 443。明文 HTTP 每条连接处理一个请求，会改写 User-Agent。HTTPS 只建立隧道，不解密内容，也不处理 UDP 或 QUIC。

</details>

<details>
<summary><strong>本地数据与退出恢复</strong></summary>

热点密码由当前 Windows 账户通过 DPAPI 加密保存。**二维码包含密码**，请勿公开截图。点击「复制 Wi-Fi 密码」后，留意剪贴板历史与跨设备同步。

程序不收集校园账号、宽带密码或浏览内容。配置、状态、租约和简短日志保存在 `%LOCALAPPDATA%\PPPoE-Hotspot`，租约使用设备标识摘要。请勿公开运行目录、抓包或原始日志。

开启共享前，后台会在本机注册表 `HKEY_LOCAL_MACHINE` 记录会话、接口身份和待恢复设置。取消启动后，后台在下一次检查时停止新增操作，并清理已完成的更改。正常停止时尝试还原地址、转发及原有共享，移除本次 NAT 和临时防火墙规则。断电或进程被强制终止后，下次启动只自动清理能核实归属的 NAT 和临时规则。未结清的设置会保留记录，等待核对。

</details>

<details>
<summary><strong>工作原理与开发验证</strong></summary>

Windows 的 RAS 接口用于识别已连接的 PPPoE 宽带。Wi-Fi Direct 提供 WPA2 热点，内置 DHCP 分配 `192.168.137.20` 至 `192.168.137.199`，手机通过网关 `192.168.137.1` 和 WinNAT 使用电脑的宽带出口。

| 模块 | 源码 |
| --- | --- |
| WPF 面板与二维码 | [Hotspot.ps1](win/Hotspot.ps1) · [Hotspot.xaml](win/Hotspot.xaml) · [WifiQr.cs](win/WifiQr.cs) |
| 只读诊断 | [Diagnostics.ps1](win/Diagnostics.ps1) · [Preflight.ps1](win/Preflight.ps1) |
| 拨号识别与共享会话 | [Upstream.ps1](win/Upstream.ps1) · [Activate-Hotspot.ps1](win/Activate-Hotspot.ps1) |
| 网络配置与恢复 | [NetworkState.ps1](win/NetworkState.ps1) · [Recovery.ps1](win/Recovery.ps1) |
| 地址分配与可选服务 | [DhcpSrv.cs](win/DhcpSrv.cs) · [NetAux.cs](win/NetAux.cs) |

在源码根目录使用 Windows PowerShell 运行离线测试，无需管理员权限，不会开启热点。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run.ps1
```

已安装 Python、NumPy 和 OpenCV 时，可加 `-DecodeQr` 独立验证二维码。构建与 ZIP 校验见[维护清单](https://github.com/Captain-oai/xmut-dorm-hotspot/blob/main/MAINTAINERS.md)。

</details>

**v1.1.0 正式版** 已通过离线测试、二维码解码和单台 Windows 11 电脑的面板检查。测试时未拨通 PPPoE，手机联网、真实断线重连及连续三轮启停恢复尚未实测。

---

## 写在最后

这个小工具的起点，是厦门理工学院（XMUT）的宿舍宽带。我的想法很简单，电脑拨通宽带后，手机扫个码也能上网。

**v1.1.0 是最后一个版本，元旦零点发布，之后不再维护。** 谢谢每一个用过它的人。

希望多年以后，它依然能在某间宿舍里派上用场。

**新年快乐，祝大家永不断网！**

—— Captain-oai

<details>
<summary>彩蛋 · 一个新年愿望</summary>

希望学校能给人工智能专业的同学每人每天 20 亿 Token。

</details>

这是个人开源项目，与学校官方无关。请仅在学校及运营商允许共享的网络中使用。

[MIT](LICENSE)　·　[更新记录](https://github.com/Captain-oai/xmut-dorm-hotspot/blob/main/CHANGELOG.md)　·　[贡献](https://github.com/Captain-oai/xmut-dorm-hotspot/blob/main/CONTRIBUTING.md)　·　[安全问题](https://github.com/Captain-oai/xmut-dorm-hotspot/blob/main/SECURITY.md)

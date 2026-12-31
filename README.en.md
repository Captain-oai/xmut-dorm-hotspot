<p align="center">
  <img src="docs/cover.svg" width="100%" alt="XMUT · PPPoE Hotspot for Windows 11">
</p>

<p align="center">
  <a href="https://github.com/Captain-oai/xmut-dorm-hotspot/releases/download/v1.1.0/PPPoE-Hotspot-Windows.zip"><strong>↓ Download for Windows · v1.1.0</strong></a>
  &nbsp; · &nbsp;
  <a href="https://github.com/Captain-oai/xmut-dorm-hotspot/releases/download/v1.1.0/SHA256SUMS.txt">SHA-256</a>
  &nbsp; · &nbsp;
  <a href="https://github.com/Captain-oai/xmut-dorm-hotspot/releases">Releases</a>
  &nbsp; · &nbsp;
  <a href="README.md">简体中文</a>
</p>

**PPPoE Hotspot** shares an existing Windows 11 PPPoE connection over Wi-Fi. It works independently of Windows Mobile Hotspot and uses the components included with Windows. Your phone or tablet can join with its built-in QR scanner.

## Quick start

1. **Connect the PC.** Plug in Ethernet, complete any campus sign-in and dial PPPoE in Windows. Check that the PC can load a web page. Turn on the Wi-Fi radio without joining another network.
2. **Start the hotspot.** Extract the entire Windows ZIP and open `XMUT-hotspot.exe` at the top level. Check the network name and password. Click **开启热点** and approve the administrator prompt with the **same Windows account** that opened the panel. Another account’s credentials won’t work.
3. **Join from a phone.** When the panel says **已开启**, click **显示入网二维码**. Scan the QR code or enter the password manually. Open a web page on the phone to check connectivity.

> **Closing the window leaves sharing active.** To stop sharing or upgrade, reopen the panel, click **关闭热点** and wait for network settings to be restored.

[Apple devices](docs/client-ios.md) · [Android](docs/client-android.md) · [Troubleshooting](docs/performance.md) · Guides are in Chinese.

<details>
<summary><strong>View the panel</strong> · An example with no active PPPoE connection</summary>

<p align="center">
  <img src="docs/window.png" width="392" alt="The diagnostic panel identifies an inactive broadband connection and offers to open Windows dial-up settings.">
</p>

</details>

## Diagnose a connection

Click **一键诊断**. The panel shows the first confirmed problem and suggests one action. When you return from Windows Settings, it checks again. Click **重新检测** to repeat the check manually.

| Symptom | What to do |
| --- | --- |
| No active PPPoE connection | Open Windows dial-up settings and connect the PC. If several connections are active, enter the exact connection name under **高级设置**. |
| Wi-Fi is unavailable | Turn off airplane mode and enable Wi-Fi. Check the adapter, driver and WLAN service if the switch is unavailable. |
| Sharing conflicts | Check other hotspots, wireless displays, VPNs and virtual networks. Approve a temporary pause in Windows Internet Connection Sharing only if other devices can safely disconnect. |
| Phone connects but cannot browse | Check the PC first. Temporarily turn off mobile data. Use automatic IP and DNS settings. Disable the manual proxy unless you enabled the optional proxy on the PC. Forget and rejoin the network if necessary. |
| Waiting for broadband | Redial the same PPPoE connection within two minutes. The host rechecks the route before resuming. |

Diagnostics never dial the connection, probe external sites, request elevation or change network settings. The idle check times out after 12 seconds. While sharing, diagnostics read the current session only. A missing or stale heartbeat leaves the result unconfirmed. If the panel cannot match saved credentials to the running hotspot, it hides the QR code and retries automatically. You can still stop a confirmed session. A running PC hotspot cannot confirm internet access on the phone.

**Did the hotspot exit unexpectedly?** With sharing stopped, click **一键恢复** at the bottom of the panel. Confirm the prompt and approve it with the same Windows account. You can do this before dialing PPPoE. Recovery removes only verified NAT and temporary firewall rules left by the previous session. It leaves the hotspot off.

<details>
<summary><strong>Startup failures and recovery</strong></summary>

Keep the executable beside the extracted `PPPoE-Hotspot` directory. If the panel fails to open, run `PPPoE-Hotspot\Hotspot.cmd` to see startup errors.

If Windows asks for a different administrator’s credentials, cancel the prompt. Sign in to Windows with an account that can approve the request, then reopen the panel and start the hotspot from that account.

Only one hotspot can run on a PC at a time, even across Windows accounts. A conflicting WinNAT entry, an overlapping subnet or a VPN taking priority can block startup. The app leaves other applications’ NAT entries and the default route intact.

Before changing network settings, the host records the session, adapter identity and pending changes under `HKEY_LOCAL_MACHINE`. Stopping normally attempts to reverse the changes. Normal startup performs the same ownership checks as **一键恢复**. Check unresolved sharing, address and forwarding settings separately. See the [WinNAT guide](docs/performance.md#winnat).

The host needs a verifiable interface identity to change forwarding. If neither the lease file nor the backup conflict record can be saved, address allocation stops. An unresolved conflict may be lost after restart. Preserve these records and resolve any recovery issues before downgrading.

</details>

## Requirements

- Windows 11 with Windows PowerShell 5.1, WinNAT, Windows Firewall and an available Wi-Fi Direct adapter. Starting the hotspot and using **一键恢复** require administrator rights on the current account.
- A PPPoE connection dialed by Windows and selected as the preferred IPv4 route. Router-dialed, portal-only and 802.1X-only networks are outside the supported setup.
- IPv4 sharing uses `192.168.137.0/24`. Clients receive addresses from `192.168.137.20` through `192.168.137.199`.

<details>
<summary><strong>Advanced settings and privacy</strong></summary>

The local UDP DNS relay and HTTP proxy are off by default. Clients normally receive up to two DNS servers supplied by PPPoE. The relay can try the backup server within a three-second total budget. A manual override supplies only the specified server. Turn off the UDP relay if large replies need TCP. If PPPoE DNS or MTU changes persist, the host stops sharing and prompts you to start again.

If enabled, the proxy requires manual setup on the phone at `192.168.137.1:8080`. Any client on the same hotspot can use it without authentication. It accepts public IPv4 HTTP on port 80 and CONNECT on port 443. It processes one plain HTTP request per connection, rewrites User-Agent for plain HTTP and tunnels HTTPS without decrypting it.

Windows DPAPI protects the saved Wi-Fi password under the current account. The QR code contains this password. Keep screenshots private and consider clipboard history before clicking **复制 Wi-Fi 密码**. The app does not collect campus credentials, broadband passwords or browsing data.

Click **预览故障报告** to review a report, then **复制故障报告** to copy it. Reports include versions, architecture, time and predefined states or error codes. They exclude credentials, addresses, network names, device identifiers, paths and logs. Nothing is uploaded automatically.

</details>

## Verification

The v1.1.0 release passed local offline tests, QR decoding and panel checks on one Windows 11 PC. No PPPoE connection was active during testing. Phone connectivity, live reconnection and three consecutive start/stop recovery cycles remain untested.

Run the offline suite from the source directory without administrator privileges. It does not start a hotspot.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run.ps1
```

Add `-DecodeQr` for independent QR checks if Python, NumPy and OpenCV are installed. See the [maintainer guide](https://github.com/Captain-oai/xmut-dorm-hotspot/blob/main/MAINTAINERS.md) for build and hardware checks.

---

## A final note

I built this little tool to share a dorm room connection at Xiamen University of Technology (XMUT). **v1.1.0 is the final release.** Maintenance ends at midnight on New Year’s Day, when this version goes live.

Thanks to everyone who gave it a try. May you always stay connected!

— Captain-oai

This independent project is unaffiliated with the university. Share a connection only where your university and network provider allow it.

[MIT license](LICENSE) · [Changelog](https://github.com/Captain-oai/xmut-dorm-hotspot/blob/main/CHANGELOG.md) · [Security](https://github.com/Captain-oai/xmut-dorm-hotspot/blob/main/SECURITY.md)

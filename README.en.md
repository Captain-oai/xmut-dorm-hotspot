# PPPoE Hotspot (Windows) · v1.0.3

Share an existing Windows PPPoE connection with phones and tablets over Wi‑Fi.

[简体中文](README.md) · [Download](https://github.com/Captain-oai/xmut-dorm-hotspot/releases/latest) · [License](LICENSE)

## Background

This project started from a practical problem at Xiamen University of Technology (XMUT): a Windows PC connects to the campus broadband over PPPoE, and that connection needs to be shared with phones and tablets over Wi‑Fi.

Windows' built-in Mobile Hotspot does not work well with a PPPoE upstream, and the ICS/SharedAccess service occupies DHCP/DNS-related ports, which conflicts with third-party hotspot tools and prevents reliable operation. Router-based reverse sharing and other alternatives were evaluated to work around the port conflict; the final choice was a local, controllable implementation.

Instead of relying on Windows Mobile Hotspot, the project uses a Wi‑Fi Direct soft AP, WinNAT, and its own DHCP/DNS/optional HTTP proxy. It checks the PPPoE uplink, existing WinNAT instances, and port usage before starting, and restores temporary network changes on exit.

This is a personal open-source project and is not affiliated with Xiamen University of Technology. It does not perform campus authentication or PPPoE dialing on your behalf; follow your school's and ISP's rules when using it.

## Features

- Wi‑Fi Direct soft AP (WPA2) with an in-app QR code for joining.
- Shares only an existing Windows PPPoE uplink and verifies the default route and DNS.
- Built-in DHCP (`192.168.137.20`–`192.168.137.199`) handles transient datagram errors. When a lease file is locked or damaged, the server preserves it and stops allocation to avoid duplicate addresses.
- By default, clients receive up to two DNS servers from PPPoE. The optional UDP relay tries the backup on failure within a three-second total budget. A manual DNS override supplies just one server.
- The optional HTTP proxy handles one plaintext request per connection and supports half-closes in HTTPS tunnels. Only public IPv4 HTTP 80 and CONNECT 443 are allowed. Both optional services remain off by default.
- Preflight checks for WinNAT, port conflicts, ICS, Wi‑Fi radio and Wi‑Fi Direct adapters; temporary changes are cleaned up on stop.
- Password stored with Windows DPAPI; no campus account, broadband password or browsing data is collected.
- No Python, Node.js or mobile app required: Windows 11 + built-in PowerShell 5.1.
- Double-click `XMUT-hotspot.exe` to open the panel without elevation. Both CMD fallbacks share the same panel within the current user's desktop session. Startup failures are logged in `%TEMP%\XMUT-hotspot-launcher.log`.

## Requirements

- Windows 11, Windows PowerShell 5.1, administrator rights for the hotspot host.
- A Wi‑Fi adapter and driver that support Wi‑Fi Direct, with the Wi‑Fi radio switched on.
- An active Windows PPPoE connection (RAS). Multiple PPPoE connections are supported by filling in the connection name.
- WinNAT and Windows Firewall components available.
- Only one hotspot instance can run on a PC at a time, even across Windows accounts. Another application's WinNAT configuration will block startup. Check the entries with `Get-NetNat`.
- PPPoE must remain the preferred route. A VPN or tunnel taking priority can prevent sharing.
- IPv4 only; the hotspot subnet is `192.168.137.0/24`.

The read-only check flags adapter use, overlapping networks and port conflicts. Publishing requires an actual start to verify driver support. The candidate still needs end-to-end testing on two Windows 11 computers with different wireless chipsets and drivers.

Campus authentication is not handled by this tool. It works with any Windows PPPoE uplink regardless of school, as long as the prerequisites above are met; 802.1X-only, router-dialed or vendor-client-bound networks are not directly supported.

## Quick start

1. Connect the Ethernet cable, complete your school's authentication, and dial the PPPoE connection in Windows. Confirm the PC has internet access. Turn on the Wi‑Fi radio; no Wi‑Fi connection is needed for the hotspot itself.
2. Extract the whole folder and double-click `XMUT-hotspot.exe` in the outer folder (starts without a console window; `Hotspot.cmd` remains as a fallback). Optionally click **检查网络** (Check network) first. Confirm the hotspot name and password, click **开启热点** (Start hotspot), and approve the UAC prompt for the current Windows account.
3. Click **显示入网二维码** (Show QR code) and scan it with a phone, or reveal the password and connect manually. Keep IP and DNS on automatic; set proxy to off/none unless the HTTP proxy option is enabled.

To stop sharing, open `XMUT-hotspot.exe` (or `Hotspot.cmd`) again and click **关闭热点** (Stop hotspot). Closing the window does not stop the hotspot.

## WinNAT conflicts and recovery

After a reboot Windows can report a numeric interface identifier for a temporary firewall rule. The app checks it against the adapter recorded on this PC. For older sessions it asks Windows to resolve the identifier and requires an exact match with the stored name. The Wi-Fi Direct check also recognizes virtual adapters with localized descriptions. You do not need to copy adapter names from another PC.

**Before upgrading**, stop the hotspot in the old window. Extracting a fresh copy leaves system network settings in place. **检查网络** (Check network) inspects WinNAT without changing it.

- After a crash or reboot, reconnect PPPoE, click **开启热点** (Start hotspot) and approve the UAC prompt. The app checks its previous session record and attempts to remove only the NAT and temporary firewall rules it can verify. It installs no background service.
- Windows can restart Internet Connection Sharing immediately after a stop request. The app checks that the required UDP ports are free twice before continuing. If SharedAccess reclaims them, it can retry once after rechecking the adapters and the port owner. It will not force-stop other services.
- An entry named exactly `DSHHotspot` uses the fixed name from v1.0.0. There is no matching v1.0.1 recovery record for that name. The app leaves it intact. Check with the owner before changing any shared network settings.
- Other applications' NAT entries and entries with missing or mismatched ownership details are preserved. Avoid clearing all NAT entries. See the [WinNAT troubleshooting steps in Chinese](docs/performance.md#winnat).

The elevated host records the session, adapter identity and pending changes under `HKEY_LOCAL_MACHINE` before changing the network. Normal shutdown attempts to restore changes immediately. After an interruption, check Internet Connection Sharing, adapter addresses and IPv4 forwarding separately. Resolve any pending recovery record before downgrading.

See the [Chinese README](README.md), [iOS guide](docs/client-ios.md) and [Android guide](docs/client-android.md) for connection details.

## Tests

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run.ps1
```

The offline checks require no administrator rights and do not start a hotspot or modify network settings. See [MAINTAINERS.md](https://github.com/Captain-oai/xmut-dorm-hotspot/blob/main/MAINTAINERS.md) for hardware and end-to-end acceptance steps.

Rebuild the launcher after editing `win/Launcher.cs`:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Build-Launcher.ps1
```

`Build-StudentBundle.ps1 -Tag v1.0.3` recompiles the launcher, checks version consistency and preserves the original license. Run `tests\Test-Bundle.ps1 -Tag v1.0.3 -OutputDirectory .\dist` to verify the ZIP hashes and packaged files.

## License

[MIT](LICENSE). Personal open-source project, not affiliated with Xiamen University of Technology.

# PPPoE Hotspot (Windows)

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
- Built-in DHCP (`192.168.137.20`–`192.168.137.199`) with leases, conflict handling and MTU option 26.
- Optional local DNS forwarder and optional HTTP proxy (both off by default).
- Optional HTTP proxy for proxied phone HTTP(S) traffic: plaintext HTTP requests are re-sent from the Windows network stack with a Windows Chrome `User-Agent`; HTTPS `CONNECT` is tunneled without decryption; UDP/QUIC is not proxied.
- Preflight checks for WinNAT, port conflicts, ICS, Wi‑Fi radio and Wi‑Fi Direct adapters; temporary changes are cleaned up on stop.
- Password stored with Windows DPAPI; no campus account, broadband password or browsing data is collected.
- No Python, Node.js or mobile app required: Windows 11 + built-in PowerShell 5.1.

## Requirements

- Windows 11, Windows PowerShell 5.1, administrator rights for the hotspot host.
- A Wi‑Fi adapter and driver that support Wi‑Fi Direct, with the Wi‑Fi radio switched on.
- An active Windows PPPoE connection (RAS). Multiple PPPoE connections are supported by filling in the connection name.
- WinNAT and Windows Firewall components available.
- No pre-existing WinNAT (for example from Docker Desktop, Hyper-V or WSL) and no VPN/TUN holding a preferred default route.
- IPv4 only; the hotspot subnet is `192.168.137.0/24`.

Campus authentication is not handled by this tool. It works with any Windows PPPoE uplink regardless of school, as long as the prerequisites above are met; 802.1X-only, router-dialed or vendor-client-bound networks are not directly supported.

## Quick start

1. Connect the Ethernet cable, complete your school's authentication, and dial the PPPoE connection in Windows. Confirm the PC has internet access. Turn on the Wi‑Fi radio; no Wi‑Fi connection is needed for the hotspot itself.
2. Extract the whole folder and double-click `Hotspot.cmd` in the root. Optionally click **检查网络** (Check network) first. Confirm the hotspot name and password, click **开启热点** (Start hotspot), and approve the UAC prompt for the current Windows account.
3. Click **显示入网二维码** (Show QR code) and scan it with a phone, or reveal the password and connect manually. Keep IP and DNS on automatic; set proxy to off/none unless the HTTP proxy option is enabled.

To stop sharing, open `Hotspot.cmd` again and click **关闭热点** (Stop hotspot). Closing the window does not stop the hotspot.

See the Chinese README and [docs/](docs/) for detailed guides and troubleshooting.

## Tests

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run.ps1
```

The offline checks require no administrator rights and do not start a hotspot or modify network settings. See [MAINTAINERS.md](https://github.com/Captain-oai/xmut-dorm-hotspot/blob/main/MAINTAINERS.md) for hardware and end-to-end acceptance steps.

## License

[MIT](LICENSE). Personal open-source project, not affiliated with Xiamen University of Technology.

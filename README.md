# Socket Scout — Switch Port Identifier, LLDP / CDP Listener & Wi-Fi AP Scout

Need to **find which switch port I am plugged into** or **check wall jack VLAN ID** without tracing cables through a packed patch panel or logging into a switch CLI? **Socket Scout** is a passive **LLDP CDP listener for Windows, Linux, and macOS** that plugs straight into any unlabeled Ethernet jack and reveals the upstream **switch hostname, model, physical port ID, native VLAN / PVID, management IP, link speed/duplex warnings, and PoE state** within seconds—or switches automatically into **Wi-Fi Access Point Scout** mode when you select a wireless adapter.

![Socket Scout Identified Port Hero Card, Captured Frame History, and TLV Detail Inspector](docs/images/socket-scout-port-hero.png)

> **Full Documentation:** Read the print-ready [**User Manual (`USER_MANUAL.pdf`)**](USER_MANUAL.pdf) for step-by-step walkthroughs of Wired LLDP/CDP identification, Wi-Fi AP Scout & Disconnected Survey mode, Shared Device Library integration, and CLI handoffs.

---

## Download & Installation

### Recommended: Scout Launcher (Full Network Suite)
Install and keep **Socket Scout** alongside companion diagnostics (ARP Scout, Syslog Scout, Packet Scout, Route Scout, Net Bench) updated from one hub with synchronized Dark/Light mode and Shared Device Identity:
- [**Scout Launcher Repository**](https://github.com/Tom-McGuire/Net-App-Launcher)
- [**Download Scout Launcher Releases**](https://github.com/Tom-McGuire/Net-App-Launcher/releases)

### Standalone Download
- [**Download Socket Scout Releases**](https://github.com/Tom-McGuire/Socket-Scout/releases) — prebuilt archives for **Windows (`x64`)**, **Linux (`x64`)**, and **macOS (`Universal`)**, including the headless `socket_scout_cli` worker.

---

## Capture Dependencies & OS Permissions

> **Zero-dependency exploration:** **Demo Mode** (`Load Demo`) and **Offline PCAP / PCAPNG Import** (`Open PCAP`) work immediately with **no packet capture drivers or elevated permissions required**.

### Live Wired Capture (LLDP / CDP)
| Platform | Required Capture Tool | Notes & Permissions |
| :--- | :--- | :--- |
| **Windows** | [**Npcap**](https://npcap.com/) or [**Wireshark**](https://www.wireshark.org/) (provides `dumpcap.exe` / `tshark.exe`) | Install Npcap with standard user access (if installed in `AdminOnly` mode, run Socket Scout as Administrator). |
| **Linux** | `tcpdump`, `dumpcap`, or `tshark` | Grant non-root capture capabilities once:<br/>`sudo setcap cap_net_raw,cap_net_admin=eip $(which tcpdump)` |
| **macOS** | Built-in `tcpdump` or Wireshark `dumpcap` | Install Wireshark's `ChmodBPF` helper or run with BPF read permissions. |

### Live Wi-Fi AP Scout & Disconnected Survey
- **Windows:** Uses built-in `netsh wlan` (no external tools). Enable **Settings → Privacy & security → Location → Let desktop apps access your location** so Windows exposes AP BSSIDs.
- **Linux:** Uses `iw` and/or `nmcli` (NetworkManager). Works both while connected and in disconnected nearby survey mode.
- **macOS:** Uses `system_profiler` / `wdutil`. Grant Location Services permission to avoid `<redacted>` SSID/BSSID fields.

### Unsigned Binary Security Prompts (Windows & macOS)
Socket Scout is a free, open-source project and is not signed with commercial EV certificates:
- **Windows SmartScreen:** Click **"More info"** → **"Run anyway"**.
- **macOS Gatekeeper:** Right-click `socket_scout.app`, select **Open**, and confirm the prompt (or run `xattr -c socket_scout.app` in Terminal).

---

## Key Capabilities

### 1. Instant Wired Switch Port & VLAN Identification (LLDP & CDP)
- Passively listens for **LLDP** (IEEE 802.1AB, `0x88CC`) and **Cisco CDP v1/v2** (`0x2000`) multicast advertisements using an unbuffered BPF capture stream:
  ```text
  ether proto 0x88cc or (ether[12:2] <= 1500 and ether[20:2] == 0x2000)
  ```
- **Identified Port Hero Card:** Immediately highlights Switch Hostname, Model, Physical Port ID, Active VLAN ID / PVID, Management IP (with one-click copy and **Configure NIC for Subnet** handoff to `IP-Switcher`), Chassis MAC, PoE class/wattage, and an amber **`DEGRADED LINK`** warning badge whenever IEEE 802.3 MAC/PHY TLVs report `< 1000 Mbps` or `Half-Duplex`.
- **4-Tab Detail Inspector:** Inspect **Summary** (including Advertised Capabilities & Operational MAU Type), **Raw TLV Tree**, **Hex / ASCII Dump**, and the generated **CLI Command**.

### 2. Wi-Fi Access Point (AP) Scout & Disconnected Survey Mode
- Selecting any Wi-Fi adapter in Zone 2 automatically switches Socket Scout to **Wi-Fi AP Scout** mode—displaying connected AP BSSID, SSID, Band (`2.4 GHz` / `5 GHz` / `6 GHz`), Channel & Width, RSSI / SNR, Tx/Rx PHY speed, OUI Vendor, and live roaming history.
- **Works While Disconnected:** Disconnected Wi-Fi adapters remain selectable so you can scan all visible nearby Access Points, filter by expected SSID, and diagnose missing or weak wireless coverage.

### 3. Headless CLI Worker (`socket_scout_cli`) & Suite Control Server
- Pure-Dart `socket_scout_cli` worker supporting `listen`, `import-pcap --file <path>`, `wifi-scan`, `history list|export`, `adapters`, `version`, `capabilities`, and `gui status|results|shutdown`.
- Built-in `SuiteControlServer` on loopback port **`44108`** for automated control via `scout socket ...` and `scout mcp`.
- Supports startup CLI flags: `--adapter-ip <ipv4>`, `--adapter-name <name>`, `--open-pcap <filepath>`, and `--data-dir <dir>`.

### 4. Shared Device Library, Persistence & Exports
- Persists wired and Wi-Fi discovery history locally in SQLite (`socket_scout.db`) and automatically syncs genuine switches (`switch`) and Access Points (`ap`) into the Network Suite `SharedDeviceDatabase` (`shared_devices.db`) while strictly isolating demo presets.
- Export discoveries or nearby Wi-Fi surveys to **CSV**, **JSON**, or formatted **Engineering Reports** with one click.

---

## Building from Source (Developers)

### Build Prerequisites
- **Flutter SDK:** `stable` channel (Dart `^3.13.0`)
- **Linux:** `clang`, `cmake`, `ninja-build`, `pkg-config`, `libgtk-3-dev`, `liblzma-dev`, `libsqlite3-dev`
- **Windows:** Visual Studio 2022 (*Desktop development with C++*)
- **macOS:** Xcode 15+ and Command Line Tools

### Common Commands
```bash
# Install dependencies
flutter pub get

# Run static analysis & automated tests
flutter analyze
flutter test

# Run the desktop app
flutter run -d linux   # or windows / macos

# Build the pure-Dart CLI worker bundle
dart build cli --target=bin/socket_scout_cli.dart -o build/cli

# Build desktop release binary
flutter build linux --release   # or windows / macos
```

---

## License

This project is licensed under the [MIT License](LICENSE).

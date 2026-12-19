# Third-party notices

Adb Toolkit is built on the following open-source components.
License texts saved in this repository are named next to each entry; the
remaining components link to their upstream license text.

## iadb-ios (ADB protocol layer)
- Source: https://github.com/h33h/iadb-ios
- License: MIT, Copyright (c) 2026 h33h — see `LICENSE-iadb-ios.txt`
- Used for: ADB transport, USB/Wi-Fi pairing, shell, sync file transfer.
- Local patches: `ADBMessage.version` corrected to `0x01000000`; `isValid`
  checks magic in addition to CRC. Upstream does not ship a release with
  these fixes.

## SwiftTerm (terminal emulator)
- Source: https://github.com/migueldeicaza/SwiftTerm (exact 1.2.0, SwiftPM)
- License: MIT, Copyright (c) 2019-2022 Miguel de Icaza and xterm.js authors
  — see `LICENSE-SwiftTerm.txt`
- Used for: VT100/xterm terminal engine and iOS terminal view for ADB shell
  and the SSH terminal (`TerminalView.swift`, `TerminalPane.swift`).

## UPnPCast (DLNA / UPnP)
- Source: https://github.com/CreatureSurvive/UPnPCast
- License: MIT, Copyright (c) 2026 CreatureSurvive — see `LICENSE-UPnPCast.txt`
- Used for: device description parsing, SOAP actions, DIDL-Lite,
  AVTransport and RenderingControl. SSDP discovery itself lives in
  `Sources/AdbToolkit/SSDP.swift`.

## swift2rtc (ONVIF discovery / camera client)
- Source: https://github.com/baby-zzz/swift2rtc
- Commit: `1d7d8b87b3731d6cf6f00627f81858e94ab8b5c8`, vendored under
  `ThirdParty/Swift2RTC` (only `Sources/Swift2RTCCore` and
  `Sources/Swift2RTCOnvif`; upstream `Swift2RTCRTSP` player is not included).
- License: ISC, Copyright (c) 2026 Baby Zzz's LLC — see `LICENSE-swift2rtc.txt`
- Used for: WS-Discovery unicast/multicast probes, ONVIF SOAP client
  (WS-Security UsernameToken + HTTP Digest fallback), media profiles and
  stream URI resolution for camera discovery (`CameraDiscovery.swift`).
  Playback still uses the existing Vendor FFmpeg RTSP player.
- Local changes: manifest lowered to swift-tools-version 6.0 / Swift 5
  language mode (upstream requires Swift 6.2); `package` access modifiers
  changed to internal/public as needed across the two targets; `@concurrent`
  replaced with a detached task; RTSP player target omitted; added
  `WSDiscovery.discoverUnicast` (one UDP socket sweep using the upstream Probe
  builder/parser) for subnet-wide unicast discovery. No protocol changes.

## FlyingFox (local HTTP)
- Source: https://github.com/swhitty/FlyingFox
- License: MIT, Copyright (c) 2022 Simon Whitty — see `LICENSE-FlyingFox.txt`
- Used for: the local HTTP file server the TV pulls media from
  (HTTP/1.1, Range / 206, HEAD, content types).

## AMSMB2 (SMB2/3 client)
- Source: https://github.com/amosavian/AMSMB2 (revision
  `8d8e19ebeaf71cca1f66b3689034b58ba333c44f`) with libsmb2
  (https://github.com/sahlberg/libsmb2) at `aedafb2c8742c83188e27841e270fdaad6035d41`,
  vendored under `ThirdParty/AMSMB2` (`AMSMB2/` and
  `Dependencies/libsmb2/{lib,include}`).
- License: MIT for AMSMB2 — see `LICENSE-AMSMB2.txt`; libsmb2 LGPL-2.1-or-later
  — see `LICENSE-libsmb2.txt`. The package keeps a dynamic library product as
  required by LGPL.
- Used for: SMB2/3 LAN file browsing, text preview and download
  (`SmbStore.swift`, `SmbView.swift`).
- Local patches: preserve the difference between NULL password (anonymous) and
  empty-string password (Guest + empty password) instead of converting all
  empty passwords to NULL; guest/unauthenticated attempts offer SMB dialects
  up to 3.0.2 and disable session signing per MS-SMB2 3.2.5.3.1 (ported from
  libsmb2 PR #563), so Windows guest sharing does not fail on signing or the
  mandatory signed TreeConnect of SMB 3.1.1. Login flow tries Guest first,
  then anonymous. Upstream `fix: empty password handling` (497ce6e) remains
  included.
- Additional local API (`SMB2ShareKind` / `SMB2ShareInfo`,
  `listShareInfos(enumerateHidden:)`): exposes the MS-SRVS `SHARE_INFO_1`
  share type already parsed by AMSMB2 so the printer page can list SMB
  printer queues. `ShareProperties.type` is now optional instead of force
  unwrapped.

## Citadel (SSH client)
- Source: https://github.com/orlandos-nl/Citadel (exact 0.12.1, SwiftPM)
- License: MIT, Copyright (c) 2022 Orlandos — see `LICENSE-Citadel.txt`
- Used for: SSH client connection, password / Ed25519 key authentication,
  OpenSSH private-key parsing and PTY shell channels (`SSHStore.swift`
  wraps it; the SSH protocol itself is not reimplemented).

## SwiftNIO SSH (fork) / SwiftNIO / SwiftCrypto
- Source: https://github.com/Wellz26/swift-nio-ssh (exact 0.3.8)
- Source: https://github.com/apple/swift-nio (exact 2.106.1)
- Source: https://github.com/apple/swift-crypto (exact 3.15.1)
- License: Apache License 2.0 — see `LICENSE-swift-nio-ssh.txt`
- Used for: SSH transport, key exchange and cryptography underneath Citadel.
  Citadel 0.12.1 pins the Wellz26 fork of `swift-nio-ssh`; the same version
  is pinned explicitly in `Package.swift`. Transitive packages also include
  swift-atomics https://github.com/apple/swift-atomics (Apache-2.0),
  swift-log https://github.com/apple/swift-log (Apache-2.0),
  BigInt https://github.com/attaswift/BigInt (MIT), and CCitadelBcrypt
  (bundled in Citadel; OpenBSD/ISC-style bcrypt implementation for encrypted
  OpenSSH keys).

## RoyalVNCKit (VNC/RFB client)
- Source: https://github.com/royalapplications/royalvnc
- License: MIT, Copyright (c) 2025 Royal Apps — see `LICENSE-RoyalVNCKit.txt`
- Vendored: `ThirdParty/RoyalVNCKit` is the source at commit
  `090b96eddeee183e9fec293c5cd881d302a4349d` (upstream repository archived).
  Only its `Package.swift` differs: CryptoSwift uses upstream 1.10.0 instead
  of the `royalapplications/CryptoSwift` `foundationessentials` branch (the
  xtool-generated `.xtool-tmp` builder package has no `Package.resolved`, so
  SwiftPM precomputation rejects branch requirements), and the non-Apple-only
  Cstb/stb_image dependency and demo executables are omitted. The package
  exports a dynamic library product; xtool embeds it under `Frameworks/`
  (`PackLib` handles `.dynamicLibrary`).
- Used for: RFB protocol, frame encodings, VNC / Apple Remote Desktop /
  UltraVNC authentication, framebuffer storage and clipboard redirection
  (`VNCSession.swift`). The iOS framebuffer view is app-level rendering in
  `RemoteDesktopCanvas.swift` because upstream's iOS view is marked WIP; the
  protocol itself is not reimplemented.
- Transitive: CryptoSwift (see its own section below); D3DES (public domain,
  vendored under `ThirdParty/RoyalVNCKit/Sources/d3des`) and system `libz`
  on Apple platforms. Cstb https://github.com/troughton/Cstb (MIT / public
  domain) is not used on Apple platforms and is omitted from the vendored
  manifest; `LICENSE-Cstb.txt` is retained for reference.

## IEEE OUI data (MAC vendor lookup)
- Source: https://github.com/silverwind/oui-data (BSD-2-Clause)
- License: BSD-2-Clause, Copyright (c) silverwind — see `LICENSE-OUI.txt`.
- Used for: NetBIOS NBSTAT MAC vendor lookup on the LAN scanner page. The
  MA-L (6 hex digit) subset is generated into
  `Sources/AdbToolkit/Resources/oui.txt` by `scripts/update-oui.py`
  (40,275 prefixes, prefix + vendor name only). Data derived from the public
  IEEE OUI registry; no code imported.

## CryptoSwift (RoyalVNCKit dependency)
- Source: https://github.com/krzyzanowskim/CryptoSwift (exact 1.10.0, SwiftPM)
- License: zlib-style license, Copyright (C) 2014-3099 Marcin Krzyżanowski
  — see `LICENSE-CryptoSwift.txt`
- Used for: AES and related cryptography inside RoyalVNCKit's VNC
  authentication and DES/AES paths. Version 1.10.0 includes the
  FoundationEssentials changes from the former royalapplications fork branch.

## RDPKit (RDP client)
- Source: https://github.com/steelbrain/RDPKit (exact 0.10.0, SwiftPM)
- License: MIT, Copyright (c) 2026 Steelbrain — see `LICENSE-RDPKit.txt`
- Used for: RDP negotiation, TLS / CredSSP (NLA via NTLM), RDPGFX and bitmap
  decoding, Display Control, clipboard text, keyboard/pointer input
  (`RDPSession.swift`). Pure Swift; no FreeRDP or C RDP core. Standard RDP
  Security is not supported. CredSSP below version 5 is refused by default;
  after user confirmation `RDPLegacyCredSSPConsent` allows it for that one
  connection only (not for redirection targets).
- Transitive: swift-nio (also pinned above);
  swift-nio-ssl https://github.com/apple/swift-nio-ssl 2.37.5 (Apache-2.0 —
  see `LICENSE-swift-nio-ssl.txt`; embeds
  BoringSSL https://github.com/google/boringssl, distributed under the Apache
  License 2.0); swift-certificates
  https://github.com/apple/swift-certificates 1.19.4 and swift-asn1
  https://github.com/apple/swift-asn1 1.6.0 (Apache-2.0; swift-certificates
  is referenced only by swift-nio-ssl's tests, pinned to stay compatible with
  swift-crypto 3.15.1).

## SwiftTorrent (BitTorrent engine)
- Source: https://github.com/warppipe/swift-torrent (commit
  `79ab342c50621d69bce0d6f61228fcaf70c4ae48`), vendored under
  `ThirdParty/SwiftTorrent`.
- License: MIT (declared in the upstream README's "License" section; the
  repository does not ship a separate LICENSE file at this revision — see
  `LICENSE-SwiftTorrent.txt` for the MIT text included for compliance).
- Local patches in `ThirdParty/SwiftTorrent/Sources/SwiftTorrent`:
  `TorrentHandle.pause()` now closes peer connections and clears scheduler
  state; torrent paths from `.torrent` and BEP-9 metadata are validated
  against traversal/absolute paths (plus a defensive check in `DiskIO`);
  verified downloaded bytes/rate are tracked for the UI; and
  `Session.removeTorrent(deleteFiles:)` only deletes that torrent's files
  instead of the whole session save root.
- Used for: magnet / `.torrent` download engine (`TorrentStore.swift`,
  `TorrentView.swift`). Tracker-based peer discovery and BEP-9 metadata
  exchange; the app adds a small public tracker list when a magnet has no
  `tr=` entry. The app does not use libtorrent (no usable iOS 17 SwiftPM
  package at the time of writing).
- Transitive: swift-nio-extras
  https://github.com/apple/swift-nio-extras (exact 1.32.1, Apache-2.0),
  plus the already-listed swift-nio 2.106.1 and swift-crypto 3.15.1 versions.

## System frameworks / official APIs (no third-party code)
- Apple AirPrint (`UIPrintInteractionController`) for the system print panel
  and printer selection (`PrintStore.swift`, `PrintView.swift`).
- Home Assistant official REST + WebSocket API via `URLSession`
  (`HomeAssistantStore.swift`, `HomeAssistantView.swift`); long-lived token
  is stored in the iOS Keychain.
- RTSP playback uses the already-listed FFmpeg libraries through the
  Objective-C++/C glue in `Sources/ScrcpyBridge/RTSPPlayer.m`
  (`Libavformat` RTSP demux -> `libavcodec`/VideoToolbox -> CoreVideo).
  Brand RTSP path templates are UI presets, not third-party code.

## scrcpy-mobile (live mirroring)
- Source: https://github.com/wsvn53/scrcpy-mobile
- License: MIT, Copyright (c) 2022 Ethan — see `LICENSE-scrcpy-mobile.txt`
- Used for: the Objective-C ADB/scrcpy runtime and SDL integration. The
  protocol, decoder and controller are reused, not reimplemented.

## scrcpy / scrcpy-server
- Source: https://github.com/Genymobile/scrcpy
- License: Apache License 2.0 — see `LICENSE-scrcpy.txt`
- Used for: the on-device server and the core mirroring implementation.
  Nothing is installed persistently on the Android device.

## adb-mobile
- Source: https://github.com/wsvn53/adb-mobile
- Used for: ADB client, TLS pairing, mDNS and device transport for mirroring.
  It contains Android Open Source Project code (Apache License 2.0).
- Local build fixes: iOS mDNS forwards to the project's dns-sd backend;
  Android liblog calls are routed to stderr. No protocol changes.

## SDL3
- Source: https://github.com/libsdl-org/SDL
- License: zlib — see `LICENSE-SDL3.txt`
- Used for: mirror window, touch input and event delivery.

## FFmpeg
- Version: n8.1.1 (libavcodec 62.28.101)
- Source: https://ffmpeg.org/releases/ffmpeg-n8.1.1.tar.xz
- License: LGPL-2.1-or-later — see `LICENSE-FFmpeg.txt`
- Used for: H.264 stream parsing and hardware-accelerated decoding through
  VideoToolbox; also RTSP demuxing/decoding for the camera monitor
  (`RTSPPlayer.m`). Built without GPL or non-free components; the upstream build
  patch for VideoToolbox colour-space handling is retained.

静态链接说明：iOS App 把 `libavcodec.a`、`libavformat.a`、`libavutil.a`、
`libavfilter.a`、`libswscale.a`、`libswresample.a`、`libavdevice.a` 直接链进主
可执行文件，路径为 `Vendor/scrcpy-mobile/libs/iphoneos/arm64/`。按 LGPL-2.1 §6
的要求，本项目提供重建该库所需的源码地址与构建脚本：

- `scripts/rebuild-ffmpeg.sh`：下载 n8.1.1 源码，用 iOS arm64 工具链按
  `--enable-lgpl --disable-gpl --disable-nonfree --enable-videotoolbox`
  重新编译，产物直接替换到 Vendor 目录。
- `scripts/extract-ffmpeg-objects.sh`：把静态库里已有的目标文件解包出来，
  便于把修改后的版本重新链接进 App。

使用者可以据此把 FFmpeg 替换成自己修改的版本并重新构建，这是 LGPL 对静态
链接分发所要求的权利。

## 调研结论与设计参考（未复用代码）

Swift / iOS 没有成熟的 WS-Discovery / NetBIOS 现成库，调研过但**未作为依赖引入**：

- [Shiny.Net.Discovery](https://github.com/shinyorg/shiny)（MIT）：.NET 库，不能直接用于 iOS Swift。
- [flutter_local_device_discovery](https://github.com/amirsaleemahmad/flutter_local_device_discovery)（MIT）：Flutter 插件，不能直接接入原生 Swift iOS。
- [TOSMBClient / libDSM](https://github.com/TimOliver/TOSMBClient)（MIT / LGPL-2.1）：项目老旧，且 SMB 本体已使用 AMSMB2（libsmb2）。
- [mDNSShark](https://github.com/Shapehaven-Innovations/mDNSShark)（Apache-2.0）：不含 WS-Discovery / NetBIOS。

局域网扫描的按 IP 归并主机思路参考 mDNSShark（Apache-2.0）；多路发现归并与名称优先级
逻辑借鉴 Android 版 [Network Scanner](https://github.com/usamaiqb/network-scanner)（GPL-3.0），
**只借思路、未复制代码、未引入其 GPL 代码**；Bonjour 服务类型清单与分组展示参考
[KozBon](https://github.com/kelvinkosbab/KozBon)（MIT）。以上项目均**未作为依赖引入**；
Bonjour 浏览、SSDP、端口探测、SMB/打印机的 WS-Discovery / NetBIOS / LLMNR 均使用本项目已有或自行按规范实现的代码；摄像头 ONVIF 发现与取流使用 swift2rtc（见上）。

iOS 组播需要 multicast entitlement，自签安装大概率没有，因此发现以单播探测 + mDNS（Bonjour）+
TCP 端口扫描兜底。SMB 共享枚举接口在 5.3.3 暴露了 MS-SRVS 共享类型，打印页会列出 SMB
Printer 打印队列；iOS 系统打印面板仍不能直接向 SMB 队列出纸，只做展示并提示改用 AirPrint。
SMB 替代库对比评估见 `docs/5.3.3-research.md`：结论是继续使用 libsmb2（AMSMB2 vendored
封装），不引入纯 Swift SMB2-only 库。5.3.3 的局域网扫描/打印机调研也记录在同一文档。

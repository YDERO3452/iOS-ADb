# Third-party notices

Adb Toolkit is built on the following open-source components.
Each license text is kept in this repository next to this file.

## iadb-ios (ADB protocol layer)
- Source: https://github.com/h33h/iadb-ios
- License: MIT, Copyright (c) 2026 h33h — see `LICENSE-iadb-ios.txt`
- Used for: ADB transport, USB/Wi-Fi pairing, shell, sync file transfer.
- Local patches: `ADBMessage.version` corrected to `0x01000000`; `isValid`
  checks magic in addition to CRC. Upstream does not ship a release with
  these fixes.

## UPnPCast (DLNA / UPnP)
- Source: https://github.com/CreatureSurvive/UPnPCast
- License: MIT, Copyright (c) 2026 CreatureSurvive — see `LICENSE-UPnPCast.txt`
- Used for: SSDP discovery, device description parsing, SOAP actions,
  DIDL-Lite, AVTransport and RenderingControl.

## FlyingFox (local HTTP)
- Source: https://github.com/swhitty/FlyingFox
- License: MIT, Copyright (c) 2022 Simon Whitty — see `LICENSE-FlyingFox.txt`
- Used for: the local HTTP file server the TV pulls media from
  (HTTP/1.1, Range / 206, HEAD, content types).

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
- Source: https://github.com/FFmpeg/FFmpeg
- License: LGPL 2.1 or later — see `LICENSE-FFmpeg.txt`
- Used for: H.264 stream parsing and hardware-accelerated decoding through
  VideoToolbox. Built without GPL components; the upstream build patch for
  VideoToolbox colour-space handling is retained.

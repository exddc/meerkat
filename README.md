<h1 align="center">
  <img src="Meerkat/Assets.xcassets/AppIcon.appiconset/AppIcon-256.png" alt="Meerkat app icon" width="128" height="128"><br>
  Meerkat
</h1>

<p align="center">
  Peek at your local cameras from the menu bar.
</p>

<p align="center">
  <a href="https://github.com/exddc/meerkat/releases/latest"><strong>Download</strong></a> ·
  <a href="#supported-cameras"><strong>Supported Cameras</strong></a> ·
  <a href="#development"><strong>Development</strong></a>
</p>

<p align="center">
  <a href="https://github.com/exddc/meerkat/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/exddc/meerkat?label=release"></a>
  <img alt="Requires macOS 26 or later" src="https://img.shields.io/badge/macOS-26%2B-blue?logo=apple">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/github/license/exddc/meerkat"></a>
</p>

<p align="center">
  <img src="docs/meerkat-desktop-1600x900.png" alt="Meerkat's panel open below the menu bar, showing a two-by-two grid of live camera feeds">
</p>

Meerkat is a native macOS menu bar app that plays a live grid of the cameras on your local network. Click the icon and your cameras are there. Video comes straight from the cameras over your LAN, with no vendor app, cloud relay, or remote access.

- **Instant panel.** Streams stay connected in the background, so the grid shows live video as soon as it opens.
- **Quick setup.** Enter a camera's IP address and Meerkat finds a stream that plays.
- **Across your Macs.** Cameras, their credentials, and panel preferences sync to your other Macs through iCloud. Video stays on your network.

## Install

Requires macOS 26 (Tahoe) or later.

Download the universal DMG from the [latest release](https://github.com/exddc/meerkat/releases/latest), open it, and drag Meerkat to your Applications folder. The app is signed and notarized, and it updates itself through [Sparkle](https://sparkle-project.org).

## Supported Cameras

| Camera | Stream | Notes |
| --- | --- | --- |
| Reolink | HTTPS-FLV | Tested with RLC-520A and RLC-810A |
| Tapo | RTSP (`/stream1`, `/stream2`) | Enable RTSP and use the camera's stream credentials |
| Eufy | RTSP (`/live0`, `/live1`) | Enable RTSP and use the camera's stream credentials |
| Other ONVIF cameras | RTSP with H.264 | Enable ONVIF and use an ONVIF user |

You can also enter a complete HTTPS-FLV or RTSP stream URL.

## Usage

Open Settings from the gear button in the panel and click **Add camera**. Enter the camera's local IP address, plus a username and password if the camera requires them. Your Mac and the cameras must be on the same network.

Meerkat tries the default Reolink FLV endpoint and Tapo's `/stream1` first, then the H.264 streams the camera advertises over ONVIF, then the remaining known endpoints. It saves the first stream that plays.

Settings also let you:

- Show or hide each camera in the grid, or duplicate one to reuse its connection details.
- Show camera labels always, never, or on hover.
- Start Meerkat at login.
- Disconnect cameras while the panel is closed.
- Turn off iCloud sync to stop sharing changes with your other Macs.

## Development

Open `Meerkat.xcodeproj` in Xcode 26 or later. To run the app, select your team under **Signing & Capabilities** for the Meerkat target and change the bundle identifier to one your team owns. The iCloud capability requires a paid Apple Developer account. Leave both changes out of your commits.

Unit tests run without a signing team:

```sh
xcodebuild -project Meerkat.xcodeproj -scheme Meerkat -only-testing:MeerkatTests CODE_SIGN_ENTITLEMENTS="" test
```

To test without real cameras, run the [camera mock server](mock/README.md). It serves Tapo, Eufy, Reolink, and ONVIF streams on your Mac. [Metrics](docs/metrics.md) explains how to profile CPU, memory, and long-running impact, and [App Updates](docs/updates.md) covers releases.

## Contributing

Contributions are welcome. Please open an issue or pull request. If a camera that is not on the supported list works with Meerkat, open an issue and I'll add it to the list.

## License

MIT. See [LICENSE](LICENSE).

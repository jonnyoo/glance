<h1 align="center">
  <br>
  <a href="https://tryglance.app"><img src="glance/Assets.xcassets/appicon.imageset/appicon.png" alt="Glance" width="150"></a>
  <br>
  Glance
  <br>
</h1>

<h3 align="center">Face unlock for your Mac</h3>

<p align="center">
  <a href="https://github.com/jonnyoo/glance/releases/latest"><picture><source media="(prefers-color-scheme: dark)" srcset="https://shieldcn.dev/github/release/jonnyoo/glance.svg?size=sm&mode=dark"><img alt="Latest release" src="https://shieldcn.dev/github/release/jonnyoo/glance.svg?size=sm&mode=light"></picture></a>
  <a href="https://github.com/jonnyoo/glance/releases"><picture><source media="(prefers-color-scheme: dark)" srcset="https://shieldcn.dev/github/downloads/jonnyoo/glance.svg?variant=secondary&size=sm&mode=dark"><img alt="Total downloads" src="https://shieldcn.dev/github/downloads/jonnyoo/glance.svg?variant=secondary&size=sm&mode=light"></picture></a>
  <a href="https://github.com/jonnyoo/glance/stargazers"><picture><source media="(prefers-color-scheme: dark)" srcset="https://shieldcn.dev/github/stars/jonnyoo/glance.svg?variant=secondary&size=sm&mode=dark"><img alt="GitHub stars" src="https://shieldcn.dev/github/stars/jonnyoo/glance.svg?variant=secondary&size=sm&mode=light"></picture></a>
  <picture><source media="(prefers-color-scheme: dark)" srcset="https://shieldcn.dev/badge/macOS-15%2B.svg?variant=secondary&logo=apple&size=sm&mode=dark"><img alt="macOS 15+" src="https://shieldcn.dev/badge/macOS-15%2B.svg?variant=secondary&logo=apple&size=sm&mode=light"></picture>
  <picture><source media="(prefers-color-scheme: dark)" srcset="https://shieldcn.dev/badge/Swift-SwiftUI.svg?variant=secondary&logo=swift&size=sm&mode=dark"><img alt="Swift and SwiftUI" src="https://shieldcn.dev/badge/Swift-SwiftUI.svg?variant=secondary&logo=swift&size=sm&mode=light"></picture>
  <a href="LICENSE"><picture><source media="(prefers-color-scheme: dark)" srcset="https://shieldcn.dev/github/license/jonnyoo/glance.svg?variant=ghost&size=sm&mode=dark"><img alt="MIT License" src="https://shieldcn.dev/github/license/jonnyoo/glance.svg?variant=ghost&size=sm&mode=light"></picture></a>
</p>

<p align="center">
  <a href="https://tryglance.app"><b>Website</b></a> ·
  <a href="https://tryglance.app/download"><b>Download</b></a> ·
  <a href="https://tryglance.app/faq"><b>FAQ</b></a> ·
  <a href="https://tryglance.app/changelog"><b>Changelog</b></a>
</p>

**Glance is a free, open-source macOS app that unlocks your Mac with your face using your webcam, like Face ID on iPhone.** It runs entirely on-device and needs macOS 15+ on an Apple Silicon or Intel Mac.

Unlock your Mac with a glance — no typing, no reaching for the Touch ID key. Face recognition uses Apple's Vision and Core ML frameworks, so your face data and your Mac password never touch the internet. The UI lives in your MacBook's notch, with fluid Dynamic Island–style animations.

https://github.com/user-attachments/assets/e12a840d-4e03-4295-8bb9-c85986caa1b5

<p align="center"><i>Demo: Glance unlocks a MacBook from the lock screen using face recognition, with the scan animation playing in the notch.</i></p>

---

> [!WARNING]
>
> ## Read before downloading
>
> ## Glance is not as secure as Apple's Face ID or Touch ID
>
> MacBooks don't come equipped with the depth sensors that make iPhone Face ID trustworthy and secure. An
> iPhone builds a 3D map of your face; a MacBook webcam sees a flat 2D image. That means:
>
> - Glance defeats, with reasonable confidence, a printed photo and a photo on a phone screen (heavy liveness detection must be turned on)
> - Glance does not reliably defeat a video of you
> - macOS has no API that lets a third-party app authorize a login, so Glance unlocks by typing
> your stored password on the lock screen
>
> Glance is a convenience feature, not a security upgrade. Only continue if you accept the tradeoff.

## Installation

**Requirements:**

- macOS 15 Sequoia or later
- Apple Silicon or Intel Mac

<a href="https://github.com/jonnyoo/glance/releases/latest/download/Glance.dmg" target="_self"><img width="200" src="https://github.com/user-attachments/assets/cdb8af97-1ee2-4669-b7cb-dcfb56c9dd61" alt="Download for Mac" /></a>

Open the `.dmg` file and drag Glance to `/Applications`, then open it.

## Permissions

| Permission | Why |
|---|---|
| **Camera** | To see your face. Frames are processed in memory and never written to disk. |
| **Accessibility** | To type your password into the lock screen. |
| **Touch ID** | Gates the key that encrypts your face data and password. |
| **Location** | Optional. Only used by Trusted places to check where you are and which Wi-Fi you're on. |

## How it works

1. Launch the app and follow the onboarding to enroll your face. Glance guides you through capturing your face, turning your head in nine directions. Each frame becomes a 512-number *embedding* — a mathematical fingerprint — and the image is thrown away.
2. Enter your Mac password once, encrypted behind Touch ID.
3. When your Mac locks or wakes from sleep, the animation appears in the notch and starts searching for a face.
4. If it's you — and the liveness checks agree you're a real person — Glance types the password and you're in.

## Features

| Feature | Description |
|---|---|
| **Face unlock** | Triggers on wake, on lock, or on pressing space at the lock screen. Pick any combination. |
| **Trusted places** | Only use Glance at locations or on Wi-Fi networks you trust. Everywhere else it stays paused. |
| **Multiple identities** | Enroll several people, or several versions of yourself — with glasses, a beard, different lighting. Toggle any of them off without deleting. |
| **Liveness checks** | Watches for the motion and reflections that separate a real face from a photo. *Light* or *Heavy* strictness, or off. |
| **Notch UI** | A closed pill that expands into a scan animation with success and failure states. Hover to retry — or turn animations off entirely and Glance stays invisible. |
| **Camera & display** | Choose which camera to use, including external webcams, or different cameras for the built-in display vs. an external monitor. |
| **Auto-locking sessions** | The Touch ID session re-locks itself after an idle period you choose, so an unattended Mac doesn't stay authorized forever. |
| **Trackpad haptics** | Hovering over the notch will trigger haptics |
| **Edge light** | Lights up the edges of your screen when it's too dark for the camera to see your face. |
| **Notchless Mac support** | On Macs without a notch, Glance shows a pill-shaped, Dynamic Island–style design instead. |
| **Your data, your call** | Edit or delete your enrollment or stored password at any time, or clear all Glance data at once. The encrypted files are removed immediately. |

---

# Privacy and Security

Glance is designed to keep biometric data and credentials on-device.

### Face data

Glance never stores camera images. During enrollment, each captured face is converted into a **512-dimensional embedding** using an ArcFace-based Core ML model. The original frame is then discarded.

Embeddings are stored locally and encrypted with **AES-GCM**.

### Credentials

Your Mac password is stored as encrypted data and is never written to disk in plaintext. The encryption key is a **256-bit AES key stored in the macOS Keychain**, protected by `userPresence` — requiring Touch ID or your device password.

The key is only held in memory while an authorized Glance session is active.

### Unlock pipeline

Glance won't type your password simply because a face matches. An unlock requires all of the following:

1. A valid Glance session is authorized.
2. The Mac is actually at the lock screen.
3. An enabled identity matches above the configured similarity threshold.
4. Liveness checks accept the detected face.
5. Accessibility permission is available to enter the password.

Face recognition and liveness detection run independently and must both succeed before the password is entered. 

### Local by design

Face recognition, face enrollment, and liveness detection run entirely on-device using Vision and Core ML. Glance does not send face data, camera frames, or credentials to a server.

### How it tells a face from a photo

Five independent cues over a rolling ~2s window, in two roles:

- **Deny cues** are evidence of a spoof — screen glare, or a device-shaped rectangle framing the
face. Either one fails the scan outright and overrides anything else.
- **Confirm cues** are evidence of a real face — flat-vs-3D landmark geometry, nose parallax
across head turns, blinks. Any one is enough, and their absence is never a failure, since a
live person can sit still and not blink.

Light detection only includes deny cues. Heavy detection includes both deny and confirm cues.

### Face Lab

Face Lab is a hidden debug console to test face recognition and liveness detection with real values.

**To open it:** Settings → About, then click the app icon 5 times. A
debug section should appear in the sidebar.

---

## FAQ

**Can I unlock my Mac with my face?**
Yes. Glance uses your Mac's built-in or external webcam to recognize your face at the lock screen and unlock it, similar to Face ID on iPhone. Macs don't support Face ID natively.

**Is Glance free?**
Yes. Glance is free and open source under the MIT License.

**Does Glance work on Intel Macs and Macs without a notch?**
Yes. It runs on Apple Silicon and Intel Macs with macOS 15 Sequoia or later. On Macs without a notch, the UI appears as a Dynamic Island–style pill.

**Is Glance as secure as Face ID?**
No. Mac webcams can't capture depth, so Glance can't match Face ID's security. It blocks printed photos and photos on a phone screen with reasonable confidence, but not reliably a video of you. Treat it as a convenience feature.

**Does Glance upload my face or password?**
No. Face recognition runs on-device with Vision and Core ML. Camera images are never stored, face embeddings are encrypted with AES-GCM, and your password is encrypted with a key kept in the macOS Keychain behind Touch ID.

More answers at [tryglance.app/faq](https://tryglance.app/faq).

---

## Building from source

### Prerequisites

- macOS 15+
- Xcode 26+

### Installation

1. Clone repository:
   ```bash
     git clone https://github.com/jonnyoo/glance.git
     cd glance
   ```
2. Open in Xcode:
   ```bash
     open glance.xcodeproj
   ```
3. Run the project:
   - Click `run` or press `Cmd + R`.

## Contributing

Not currently accepting PRs. Feel free to fork this project.

App feedback goes to [tryglance.app/feedback](https://tryglance.app/feedback).

## Acknowledgements

- **[The Boring Notch](https://github.com/TheBoredTeam/boring.notch)** — for the notch window
physics.
- **[InsightFace](https://github.com/deepinsight/insightface)** — the ArcFace model doing the
recognition.
- **[Alcove](https://tryalcove.com)** — big design inspiration.

## License

[MIT](LICENSE) © Jonathan Zhou

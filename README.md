<div align="center">

# MetalDroid

**ColorOS 17 and Android 17 on your Mac, in a window shaped like the phone.**

![macOS 15+](https://img.shields.io/badge/macOS-15%2B-000?style=flat-square)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-required-000?style=flat-square)
![Swift 6](https://img.shields.io/badge/Swift-6-000?style=flat-square)
[![MIT license](https://img.shields.io/badge/license-MIT-000?style=flat-square)](LICENSE)

<img src="docs/phones.png" alt="ColorOS 17 running in MetalDroid: the home screen and the Settings app, each in a phone frame" width="640">

</div>

MetalDroid is a native SwiftUI app that runs Android in a virtual machine and draws it with the Mac's GPU at up to 120 Hz.

- **One click.** Pick ColorOS or Android. MetalDroid downloads it, checks it, sets it up and starts it.
- **Just the phone.** A running system is only the device in its frame. Logs and settings stay hidden until you ask.
- **Fast.** OpenGL ES and Vulkan run on the Mac's GPU. ColorOS starts in about 14 seconds.
- **Your own ROMs.** Import GSIs, OTA payloads, super images and boot images.
- **Honest.** Progress, logs and frame rates are measured. A ROM that can't boot is reported as one.

> [!NOTE]
> This is an early project, tested on only one Mac. Expect rough edges.

## Contents

[Install](#install) · [Use it](#use-it) · [What can boot](#what-can-boot) · [Your own ROM](#your-own-rom) · [ColorOS 17](#coloros-17) · [Speed](#speed) · [Limits](#limits) · [Troubleshooting](#troubleshooting) · [How it works](#how-it-works) · [Contributing](#contributing) · [License](#license)

## Install

**[Download MetalDroid.dmg](https://github.com/spec-vfx/MetalDroid/releases/latest/download/MetalDroid.dmg)** for Apple Silicon Macs with macOS 15 or later.

1. Open the file and drag MetalDroid into Applications.
2. Open MetalDroid. The first time, macOS says it can't check the app, because it isn't notarized by Apple. Click **Done**, go to **System Settings > Privacy & Security**, scroll down and click **Open Anyway**.
3. Click **Agree and Download** to get Google's Android tools (433 MB). MetalDroid needs Google's graphics library and `adb`, and Google's [terms](https://developer.android.com/studio/terms) don't allow anyone else to pass them on. If you already have them from Android Studio, MetalDroid uses those and skips this step.

That's all. You don't need Homebrew or Android Studio. 16 GB of memory is recommended, and macOS 26 or later is better, because Android's 4 KB memory pages can be mapped exactly.

### Build it yourself

You need [Homebrew](https://brew.sh) and Command Line Tools with Swift 6 (`xcode-select --install`). Full Xcode is optional.

```sh
brew install glib libslirp meson ninja pixman pkgconf

./scripts/engine.sh          # builds the GPU engine from QEMU 11.2.0, about two minutes
./scripts/bundle.sh          # builds and signs dist/MetalDroid.app
open dist/MetalDroid.app
```

You can skip `engine.sh` and run `brew install qemu` and `brew install --cask android-platform-tools` instead. Android then draws on the CPU, which is much slower.

`scripts/release.sh` makes the files for a release. The **Release files** workflow runs it on macOS 15, so the result works there too.

## Use it

<img src="docs/home.png" alt="MetalDroid's home screen with a running ColorOS 17 phone" width="760">

Click **+ ColorOS 17** or **+ Android 17**. If another VM already has the images, MetalDroid copies those instead, which is instant.

| | Download | Disk space |
| --- | --- | --- |
| ColorOS 17 | 4.7 GB | about 21 GB, or 12 GB if the images are already there |
| Android 17 | 1.3 GB | about 6 GB, or 4 GB |

ColorOS comes from the AxisGSI community port on SourceForge. The rest comes from Google's Android build server. Interrupted downloads continue where they stopped, and every download is checked against a known SHA-256.

Click a phone to start it. Then:

| To | Do this |
| --- | --- |
| Go back, go home, rotate, take a screenshot, turn off | Move the pointer to the phone's right edge, or use the **Device** menu |
| Move the phone | Drag its frame |
| Resize it | Drag an edge, or press Command-Plus and Command-Minus |
| Scroll and pinch | Use the trackpad |
| Paste text from the Mac | Command-V |
| See logs | Command-L |

## What can boot

A ROM needs a kernel and a vendor partition written for the hardware it runs on. A phone's own kernel and vendor target its Snapdragon or MediaTek chip and cannot start in any VM. So every Android VM needs a **virtual-device base**, and an OEM skin supplies only the system side on top.

| Image | Result |
| --- | --- |
| Virtual-device image (Cuttlefish arm64) | Works on QEMU. Android 17 (`aosp_cf_arm64_only_phone`, build 17174557) boots to the home screen in about 14 seconds, with network, touch and ADB. Use the QEMU backend: the Virtualization.framework one lacks the console ports this image needs. |
| AOSP or LineageOS GSI | Goes on top of a base. A GSI alone has no kernel or vendor. |
| LineageOS `virtio_arm64only` disk | Meant for VMs. Uses UEFI boot. Not yet tested. |
| ColorOS 17 port (AxisGSI, PLG110) | Works on top of the Cuttlefish base above. See [ColorOS 17](#coloros-17). |
| ColorOS, HyperOS, One UI, OxygenOS OTA | Will not boot as is. Needs a community port adapted to generic hardware, like the one above. |

## Your own ROM

Click **Use Your Own ROM**, or drop images, a zip or a folder on the window. For a GSI, import a Cuttlefish `*-img-*.zip` from [ci.android.com](https://ci.android.com) into a VM first, with every partition selected, then the GSI into the same VM. MetalDroid replaces `system` inside `super`.

If it doesn't start, turn on **Settings > Advanced > Detailed boot logs** and look at the Serial tab in Logs. The status changes to On only when Android reports `sys.boot_completed=1`.

For Cuttlefish images MetalDroid stands in for the usual launcher: it supplies the boot settings, console ports, network cards and a fixed set of sensor readings. Bluetooth, mobile data and Wi-Fi have no host side, so they do not work; the network appears as Ethernet.

## ColorOS 17

Tested with `ColorOS-17-PLG110-1789230151842-18092026-AxisGSI.zip` on Cuttlefish build 17174557.

MetalDroid changes its own copy of `system.img` in three places, always keeping file sizes the same:

- The screen compositor no longer restarts during boot, which cost about 5 seconds.
- OPPO's crash recorder no longer waits for a hardware service that a VM doesn't have, which cost about 10 seconds.
- The default live wallpapers are converted from 10-bit to 8-bit video, because the VM's decoders can't play 10-bit.

After each boot it also turns off NFC, clears a false charger warning, mutes two components that log errors for every frame, and switches HEVC video to Android's own decoder. The decoder fix applies to every Cuttlefish VM.

Known problems:

- NFC, Wi-Fi, Bluetooth and mobile data don't work. The network appears as Ethernet.
- ColorOS's updater crashes, because a VM has no update service. Don't expect system updates.
- 10-bit HEVC video, which includes many HDR clips, doesn't play.
- It runs with permissive SELinux, so treat it as less protected than a phone.

## Speed

Measured with the GPU engine. Your results will depend on your Mac.

**ColorOS 17** at 1256x2760 and 120 Hz

| Test | Result |
| --- | --- |
| Start to home screen | about 14 seconds |
| Scrolling just after start | 0.8% of frames late, median 5 ms |
| Scrolling once settled | 0.5% late, median 5 ms |

**Android 17** at 1080x2424 and 120 Hz

| Test | Result |
| --- | --- |
| Start to home screen | about 14 seconds |
| Scrolling Settings | 0.3% to 0.8% late, median 5 ms |
| WebGL, 51 thousand triangles | 111 to 120 fps |
| WebGL, 1 million triangles | 92 to 98 fps |
| Vulkan app, 512 thousand triangles | 105 to 118 fps (CPU driver: 0.8 fps) |
| Vulkan app, 1 million triangles | 88 to 105 fps (CPU driver: 0.5 fps) |
| Vulkan app, 2 million triangles | 64 to 67 fps |

These are frames Android drew. In the app window, 116 of 120 WebGL frames per second reached the screen. To see live numbers, turn on the overlay in a phone's settings.

## Limits

- **Graphics.** The Mac GPU renderer runs both OpenGL ES and Vulkan on the Mac's GPU. Vulkan goes through gfxstream and MoltenVK, so features Metal lacks are missing for games too. No commercial game has been tested. Virtualization.framework offers Linux guests a 2D display only, so Android always renders on the CPU there.
- **Frame rate.** The overlay shows measured numbers for what Android draws and what reaches your screen. macOS slows drawing for windows that are covered. Without the GPU engine, QEMU delivers about 30 frames per second and at most 2160 rows, so taller screens are scaled down.
- **Bridged networking** needs root with QEMU, or an entitlement from Apple with Virtualization.framework.
- **Webcam** passthrough is not available on either backend.
- **Clipboard** goes one way: Command-V types the Mac clipboard into Android.
- **Permissive SELinux** only works on userdebug and eng builds.
- **OTAs** must be full packages. Incremental OTAs, `.new.dat.br` and `.tgz` packages need converting first.

## Troubleshooting

- **macOS won't open it.** See step 2 under [Install](#install).
- **It's slow, or MetalDroid says it draws on the CPU.** Google's tools or the GPU engine are missing. Use the button at the top of the home window. If you built the app yourself, run `./scripts/engine.sh`, then `./scripts/bundle.sh`.
- **`engine.sh` stops with an error.** It lists any Homebrew packages you're missing. Otherwise the reason is in `engine/build/qemu/configure.log` or `build.log`.
- **A phone doesn't start.** Turn on **Settings > Advanced > Detailed boot logs**, start it again and read the Serial tab in Logs (Command-L).
- **"Not enough disk space".** MetalDroid checks before it downloads anything. Free up the amount it names.
- **`swift build` works but nothing boots.** Virtualization.framework only starts VMs from a signed app. Use `bundle.sh`.

## How it works

```mermaid
flowchart LR
  A[Android guest] -- OpenGL ES, Vulkan --> G[virtio-gpu]
  G --> S[gfxstream + MoltenVK]
  S --> M[Mac GPU]
  M -- finished frames --> R[(Shared memory)]
  R --> V[Metal view at 120 Hz]
  V -- touch, keys --> A
```

QEMU runs Android's CPU code directly on the Mac through Hypervisor.framework. MetalDroid's build of QEMU connects the guest's virtual GPU to gfxstream, the library Google's emulator uses. Finished frames land in shared memory, and the app draws from there without another copy.

| Folder | What's inside |
| --- | --- |
| `Sources/MetalDroidCore` | Profiles, image formats, disk assembly, both VM backends, ADB, the one-click installer |
| `Sources/MetalDroidRender` | Metal view, touch and keyboard input, frame statistics |
| `Sources/MetalDroidApp` | The SwiftUI app |
| `Sources/CFrameRing` | The shared-memory frame format, used by both the app and QEMU |
| `engine` | The bridge from QEMU to gfxstream, and the script that patches QEMU |
| `scripts` | Build, bundle and test |

Your data lives in `~/Library/Application Support/MetalDroid/`: profiles and settings as JSON, imported images, and each VM's disks. Files you import are never changed; ColorOS fixes go into MetalDroid's own copy. VM disks are APFS clones, so snapshots only take up space for what changes. Set `METALDROID_HOME` to use a different folder.

## Contributing

Bug reports and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md). Run the tests with:

```sh
./scripts/test.sh
```

## License

MetalDroid is under the [MIT license](LICENSE), with these exceptions:

| Part | License |
| --- | --- |
| `engine/patch.py`, which contains changes to QEMU | [GPL-2.0-or-later](LICENSES/GPL-2.0.txt) |
| `engine/shim/rutabaga_gfx_ffi.h`, from ChromiumOS | [BSD-3-Clause](engine/shim/LICENSE.rutabaga_gfx) |
| Geist font | [SIL Open Font License 1.1](Sources/MetalDroidApp/Resources/Geist-LICENSE.txt) |

> [!IMPORTANT]
> The app contains QEMU, which is GPL-2.0, and the libraries it needs: GLib and gettext (LGPL-2.1), libslirp and PCRE2 (BSD-3-Clause) and pixman (MIT). Each release comes with their source in `MetalDroid-third-party-source.tar`, and their licenses are inside the app. If you give your own build to anyone, you must offer the same.

This repository contains no Android or ColorOS images. MetalDroid downloads them from the sources above, and their own licenses apply.

MetalDroid is an independent project. It isn't affiliated with or endorsed by OPPO, Google, Apple or the AxisGSI project. ColorOS and OPPO are trademarks of OPPO. Android is a trademark of Google LLC.

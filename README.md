# KeyHaptics

A tiny macOS menu bar app that makes your MacBook trackpad vibrate while you type, and flashes the keyboard backlight.

- **Enter** – long, fading vibration
- **Space** – a quick series of pulses (3 by default)
- **Other keys** – optional light click
- **Touching the trackpad** – a light click the moment a finger lands (ignored right after a key press, so resting palms don't buzz)
- **Pinch-to-zoom** – a click every few percent of zoom (and on two-finger double-tap smart zoom)
- **Three-finger swipe** – a click (or any effect) once the fingers have travelled a few percent of the trackpad, in any direction; works whatever the system does with the gesture (Spaces, full-screen apps, Mission Control). Three, four, or both finger counts, and the threshold are configurable
- Keyboard backlight goes off instantly on Enter/Space and fades back in smoothly
- Everything is configurable in **⌨︎ → Settings…** (effect, strength, pulse count, gap, fade length, backlight, zoom step, per-feature on/off)
- **Updates itself** – checks GitHub Releases at launch and every 6 hours, installs a newer build and relaunches (switch off with **⌨︎ → Update automatically**)

> MacBooks have no vibrating keyboard – the feedback comes from the trackpad's Taptic Engine.

## Install

1. Download `KeyHaptics.zip` from [Releases](../../releases) (or from the latest **Actions** run → Artifacts).
2. Unzip, drag `KeyHaptics.app` to `/Applications`.
3. The app is not notarized. First launch: right-click → **Open** → **Open**.
   If macOS says the app is damaged: `xattr -dr com.apple.quarantine /Applications/KeyHaptics.app`
4. Grant **System Settings → Privacy & Security → Input Monitoring** to KeyHaptics, then relaunch it.

Requires macOS 12+ and a MacBook with a Force Touch trackpad (2015 or newer).

From the first release that has the updater (1.2) on, new versions install themselves. The app has to live somewhere you can write to (`/Applications` is fine) and must not be run straight from the downloaded zip.

## Build

```bash
./build.sh          # universal app in ./build/KeyHaptics.app (ad-hoc signed: no self-update)
```

Needs Xcode Command Line Tools (`xcode-select --install`).

### Releasing a new version

Push a tag: `git tag v1.4 && git push origin v1.4`. GitHub Actions builds the app, sets its version to `1.4`, signs it and attaches `KeyHaptics.zip` to a release. Running copies pick it up on their next check.

### Signing and the updater

The updater installs a downloaded app only if it is signed with the **same certificate** as the running one, so a swapped or tampered zip is rejected. For that, releases are signed with a self-signed certificate stored in the repository secrets `CODESIGN_P12_BASE64` and `CODESIGN_P12_PASSWORD` (a PKCS#12 file and its password). Builds signed ad-hoc (local `./build.sh`, pull requests) can't update themselves, and macOS asks for Input Monitoring again whenever the signature changes. To sign a local build with the same certificate set `SIGN_IDENTITY` (and `KEYCHAIN`) before running `./build.sh`.

If the certificate is ever replaced, installed copies refuse the new builds: install that one version by hand, once.

## How it works / caveats

- Key presses are observed with a listen-only `CGEventTap` (needs Input Monitoring). Nothing is logged or sent anywhere.
- Haptics use the private `MultitouchSupport` framework, because the public `NSHapticFeedbackManager` only fires while a finger touches the trackpad. If the private call fails, the app falls back to the public API (the menu shows which mode is active).
- Finger touches are detected through the same private `MultitouchSupport` framework (contact frames of the trackpad that owns the actuator). Swipes are recognised from the same finger frames (the centre of 3 or 4 fingers moving far enough), not from what macOS does with the gesture. Pinch-to-zoom uses a global `NSEvent` monitor for magnify gestures.
- If there is no vibration on keys, the menu shows **Keys: no Input Monitoring access** – grant it to KeyHaptics (and keep the app in `/Applications`, not in Downloads). Granting access while the app runs makes it restart itself.
- Backlight uses the private `CoreBrightness` `KeyboardBrightnessClient`. It can break on any macOS update, and it will not work if the backlight is off.
- Private APIs mean this app can't be shipped on the App Store.

## По-русски

Menu bar приложение для Mac: при печати трекпад вибрирует (Enter — длинная затухающая вибрация, пробел — серия быстрых), а подсветка клавиатуры на Enter/пробел мгновенно гаснет и плавно загорается. Также есть вибрация при касании трекпада, при зуме щипком и при свайпе тремя пальцами. Всё настраивается в меню ⌨︎ → «Настройки…». Приложение само обновляется: раз в 6 часов проверяет Releases на GitHub и ставит новую сборку, если она подписана тем же сертификатом (выпуск версии: `git tag v1.4 && git push origin v1.4`). Установка: скачай `KeyHaptics.zip` из Releases, открой правым кликом → «Открыть» и дай доступ Input Monitoring.

## License

MIT

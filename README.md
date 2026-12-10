# Edifier Volume

A small macOS menu bar app that controls the **internal volume of Edifier S3000MKII speakers** from the Mac keyboard. No more reaching for the remote.

Audio keeps flowing through the cable (line in, optical…). Only the volume command goes over Bluetooth, just like Edifier's official ConneX app does.

> Personal, unofficial project. Not affiliated with Edifier.

## Why

When the speakers are wired to the Mac, lowering the Mac's volume attenuates the signal before it reaches the speakers' amplifier. That changes the tonal balance, especially the bass. The speakers' own volume could only be changed with the infrared remote, and Macs have no infrared transmitter.

## Features

- **⌘ + Volume Up** / **⌘ + Volume Down**: raises or lowers the speakers' volume by one step (out of 50).
- **⌘ + Mute**: mutes, then restores the previous level.
- The volume keys alone still control the Mac, as before.
- Volume overlay under the menu bar icon, like the one macOS shows.
- Volume slider in the menu.
- **Customizable shortcuts**: in the *Keyboard Shortcuts* menu, click an action, then press the new key combination.
- Option to open the app at login.
- Reconnects automatically when the speakers are turned back on.
- English and French interface, following the macOS language.

## Compatibility

| | |
|---|---|
| Speakers | **Edifier S3000MKII** (the only model tested) |
| Mac | Apple silicon or Intel |
| macOS | 13 Ventura or later (tested on macOS 27, Apple silicon) |

Other ConneX-compatible Edifier models use the same kind of protocol, but with different identifiers and sometimes a different volume scale. They won't work without changes (see [docs/PROTOCOL.md](docs/PROTOCOL.md)).

## Installation

1. Download `EdifierVolume.zip` from the [Releases](../../releases) page and unzip it.
2. Drag **EdifierVolume.app** into your **Applications** folder.
3. Open the app. The first time, macOS blocks it, because it isn't signed by a developer registered with Apple:
   - go to **System Settings > Privacy & Security**;
   - at the bottom, click **Open Anyway** next to "EdifierVolume", then confirm.
4. Allow **Bluetooth** access when macOS asks.
5. For the keyboard shortcuts, turn on **EdifierVolume** in **System Settings > Privacy & Security > Accessibility**. This access is only used to intercept the shortcuts you chose.
6. A speaker icon appears in the menu bar, showing the current volume.

The speakers must be on and within Bluetooth range. You don't need to pair them with the Mac or switch them to their Bluetooth input: they can stay on their wired input.

## Good to know

- The speakers accept **only one Bluetooth control connection at a time**. While the app is connected, the ConneX app on your phone can't connect. Quit Edifier Volume if you need ConneX.
- At the start of each series of key presses, the app reads the speakers' actual volume first, since it may have been changed with the remote. If the speakers don't answer, it sends nothing.
- **Raising the volume is rate-limited** to 10 steps per second: extra presses are dropped, not queued. Key presses delivered late (for example after the Mac froze for a moment) can't raise the volume or unmute. Lowering the volume is never limited.
- After the app is updated or rebuilt, macOS may no longer recognize its Accessibility permission. Remove EdifierVolume from the list with "−", then add it again with "+".

## Building from source

You need Apple's command line developer tools:

```bash
xcode-select --install
```

Then, in the project folder:

```bash
./build.sh
```

Builds the app (Apple silicon and Intel), installs it into `~/Applications` and launches it.

```bash
./build.sh --zip
```

Creates `dist/EdifierVolume.zip`, ready to share.

All the code is in [`main.swift`](main.swift), with no external dependencies. Interface texts live in `Resources/<language>.lproj/`. To add a language, copy `Resources/en.lproj`, translate it, and add the language code to `CFBundleLocalizations` in `Info.plist`.

## How it works

Over Bluetooth Low Energy (BLE), the S3000MKII expose the same control service the ConneX app uses. The app connects to it, reads the volume (command `66`) and sets it (command `67`). The details are in [docs/PROTOCOL.md](docs/PROTOCOL.md).

## Credits

The protocol was worked out with the help of projects that control other Edifier devices:

- [hspmn/Volufier](https://github.com/hspmn/Volufier) (Edifier MR5, macOS)
- [achrovisual/edifier-ble](https://github.com/achrovisual/edifier-ble) (Edifier MR3)
- [kralonur/edifier-speakers-ble](https://github.com/kralonur/edifier-speakers-ble) (Edifier M60 / M90)
- [wh201906/mEDIFIER](https://github.com/wh201906/mEDIFIER) (Edifier headphones)

## License

[MIT](LICENSE)

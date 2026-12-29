# Changelog

All notable changes to NexusBridges are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.1.7] - 2026-12-29

### Fixed
- When several files were sent in a row to a shared folder, one could now and then be refused while the app was still tidying up after the previous one.
- Shared folders could be lost if the app was closed right after unpairing a device, when their file had been locked by another program at startup.
- The check that keeps the app's own private files from being sent now treats any file it cannot read as unreadable, even if Windows gives no reason.

## [0.1.6] - 2026-12-26

### Changed
- Sending many small files is much faster: there is no fixed pause between files any more. In our tests on one PC, a queue of 100 files went from 23 s to 2.5 s.
- Large files are sent and received outside the interface thread, so big transfers are faster in most cases.
- If the other device asks to slow down, the queue waits and tries again instead of failing.
- Searching for devices checks more addresses at once and finishes sooner.
- The app starts faster and closing animations respond at once.
- The background stays still while a dialog is open, which uses less processor.
- When you exit during a transfer, the warning explains what will happen and updates if the transfer changes.

### Fixed
- Paired devices, networks, shared folders and device notes could be lost if their file could not be read at startup, for example because another program had it locked.
- The icon and text in the drop menu were not centred in their row.
- Wrong plural in "and N more".
- In the folder browser, a late answer could replace a folder you had just created.

## [0.1.5] - 2026-11-16

### Changed
- Browsing folders on the other device is calmer: hold over a folder for 0.8 s to open it and 1.2 s to go in, with a ring that fills while you wait. After going in, move away and come back to go deeper, so folders no longer open one after another by themselves.
- Smoother, slower transitions between folders, solid borders, and a key hint at the bottom of the folder browser.
- The folder browser in the destination menu keeps its width and no longer highlights two rows at once with the keyboard and the mouse.
- "Preparing" and "Waiting" show a soft pulsing line instead of a moving dashed one.
- Preparing a folder is about four times faster: its files are checked in parallel.

### Fixed
- A send could still be refused as protected data, now and then, while the app was saving its own settings.
- On a slow start, Settings could show no receive folder until something else changed.

## [0.1.4] - 2026-11-06

### Changed
- Opening and closing Settings is smooth again.
- The device card is tidier: the label next to the name, the status below, and "Send files…" on the right. Why you can't send yet shows when you point at the button.
- "Folders it can use" is now "Folders you share with them", so it is clear they are folders of this computer.
- Selectors and tabs are centred, with more room around the text.

### Fixed
- With a nickname, queues and results showed the nickname twice instead of the real name. The diagram popover now shows the real name too.
- Shared folders that are no longer available (a removed USB drive or microSD) now say so in Configure.
- Folder names from the other device are shown without hidden direction characters.
- Two shared folders with the same name are no longer mixed up, and dropping on "Back" in the folder portal sends to the open folder.
- A file that was rarely refused as protected data while the app saved its own settings now goes through.
- A new folder called ".git" is refused when you create it, with a clear message.

## [0.1.3] - 2026-11-05

### Added
- Choose the destination folder on the other device: a menu on your own devices with its favourites, recent folders and the folders it shares with you.
- Drag and drop into a specific folder: hold over a device and its folders open, so you can drop where you want.
- Configure panel for each device: a local nickname, the folders it can use, favourites and history. The nickname stays on your computer.

## [0.1.2] - 2026-11-05

### Added
- System tray: closing the window keeps the app running, so your devices can still send you files. Open it from the tray icon, and use Exit in its menu to close it for good. You can turn this off in Settings.
- When something arrives with the window hidden, the app comes back to the front. Nothing is answered by accident: a keypress in another program does not accept anything.
- The installer is available in English and Spanish, and explains what to do if the app is running in the tray.

## [0.1.1] - 2026-11-04

### Added
- Send whole folders and several files at once, with a SHA-256 check of every file.
- Drag and drop from the Explorer onto a device, or onto the "To send" tray to prepare a send.
- Send queues, with one continuous progress for everything you sent together.
- Settings screen: device name, theme (dark, light or Windows), language, receive folder, excluded folders, trusted networks and ignored devices.
- Time left during a transfer: "Arrives in 3 min" appears after 5 seconds.

### Changed
- The progress bar of a transfer is thicker and sits at the bottom of the card, with Cancel above it.

## [0.1.0] - 2026-10-30

First public release, for Windows.

### Added
- Automatic discovery of other NexusBridges devices on the local network, plus a manual search.
- Trusted networks: the app only works on the networks you approve.
- One-time pairing between two devices with a 6-digit code compared on both screens, with "mine" and "someone else's" devices.
- Send a single file to a paired device, with progress, a SHA-256 check and the "comes from another computer" mark of Windows on every received file.
- Files from your own devices arrive without asking; files from someone else's device need your confirmation.
- The first time something arrives, the app asks where to save it (`Downloads\NexusBridges` by default).
- "Show in folder" for the last received file. Nothing received is ever opened or run automatically, and nothing is overwritten.
- Dark interface with an animated network diagram, English and Spanish.
- Windows installer with firewall rules limited to the local subnet.

[Unreleased]: https://github.com/Davidstron23/nexusBridges/compare/v0.1.7...HEAD
[0.1.7]: https://github.com/Davidstron23/nexusBridges/compare/v0.1.6...v0.1.7
[0.1.6]: https://github.com/Davidstron23/nexusBridges/compare/v0.1.5...v0.1.6
[0.1.5]: https://github.com/Davidstron23/nexusBridges/compare/v0.1.4...v0.1.5
[0.1.4]: https://github.com/Davidstron23/nexusBridges/compare/v0.1.3...v0.1.4
[0.1.3]: https://github.com/Davidstron23/nexusBridges/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/Davidstron23/nexusBridges/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/Davidstron23/nexusBridges/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/Davidstron23/nexusBridges/releases/tag/v0.1.0

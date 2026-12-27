# Product source

| Path | Purpose |
|---|---|
| [DiskitApp/](DiskitApp/) and [Diskit.xcworkspace/](Diskit.xcworkspace/) | macOS app and Xcode workspace; scheme `DiskitApp` |
| [DiskitAppTests/](DiskitAppTests/) | macOS app tests |
| [DiskitGTKApp/](DiskitGTKApp/), [DiskitKDEApp/](DiskitKDEApp/) | Supported Linux frontends |
| [DiskitWinApp/](DiskitWinApp/) | Windows WinUI app; project `DiskitWinApp.vcxproj` |
| [Packages/DiskitKit/](Packages/DiskitKit/) | Shared Swift modules, platform adapters and package tests |
| [tests/](tests/README.md) | Launch checks |
| [tools/](tools/README.md) | Build and maintenance tools |
| [localization/](localization/README.md) | Shared string catalog and localization data |

See [architecture](../docs/architecture.md) for code responsibilities and
[build instructions](../docs/build.md) for platform commands.

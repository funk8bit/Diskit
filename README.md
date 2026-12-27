# Diskit

Diskit shows what is using the space on a disk, and helps you manage it. It scans
a folder or a whole volume, draws the result as a sunburst or a treemap, and lets
you gather files from anywhere in it to move, trash or delete together.

It is a native app on each system: SwiftUI and AppKit on macOS, WinUI on Windows,
and a choice of GTK 4 or Qt/KDE on Linux. All four share one scanner core written
in Swift.

> [!CAUTION]
> Diskit can move and delete files. Delete asks before each action; Move and Trash
> start when you press Run. Bugs may still exist, so keep backups of anything you
> can't replace. By design you can easily delete large amounts of data, take the
> recommendation of backup seriously.

Representative screenshots are below. Each app will inherit theming and color
from its desktop environment as supported by those environments. 

macOS:

![Diskit on macOS: a sunburst beside its largest items](docs/images/macos.png)

Linux, GTK:

![Diskit with GTK: a sunburst beside its largest items](docs/images/gtk.png)

Linux, KDE:

![Diskit with KDE: a treemap below its folders and file types](docs/images/kde.png)

Windows:

![Diskit on Windows: a sunburst beside its largest items](docs/images/windows.png)

## Features

- **Sunburst** and **treemap** views, with ranked lists of the largest items and
  a breakdown by file type
- **Gather** items while you browse, then move, trash or delete them in one go
- Sizes as the disk allocates them, and a notice when the folder has changed
  since the scan
- On Windows, a fast scan that reads an NTFS volume's master file table
- 13 languages, some with regional variants. Further languages are easy to [add](docs/translating.md);
  submit a PR. Please note translations are machine supplied and may be inexact,
  apologies ahead of time for any errors and please submit a correction. 

## Downloads and requirements

Get them from the [releases page](https://github.com/funk8bit/Diskit/releases).

| Download | For | Needs |
|---|---|---|
| `Diskit-…-macos.dmg` | macOS | macOS 14 or later, Apple silicon or Intel |
| `Diskit-…-windows-x86_64-setup.exe` | Windows, installer | 64-bit Windows 10 version 1809 or later |
| `Diskit-…-windows-x86_64.zip` | Windows, without installing | The same |
| `Diskit-…-windows-arm64-setup.exe` | Windows on ARM, installer | The same, with an ARM processor |
| `Diskit-…-windows-arm64.zip` | Windows on ARM, without installing | The same, with an ARM processor |
| `Diskit-…-linux-x86_64-gtk.tar.gz` | Linux, GTK | GTK 4.14 and glibc 2.38 or later: Ubuntu 24.04, Debian 13 |
| `Diskit-…-linux-x86_64-kde.tar.gz` | Linux, KDE | Qt 6.10, KDE Frameworks 6 with Kirigami and KIO: Ubuntu 26.04 |

Each download has a README saying how to install it. `SHA256SUMS` lists the
checksums.

## Building from source

See [docs/build.md](docs/build.md).

## Documentation

- [Changes](CHANGELOG.md)
- [Building](docs/build.md)
- [Translating](docs/translating.md): adding a language or correcting one
- [Architecture](docs/architecture.md)
- [User actions](docs/user-actions.md): what each click, key and menu does, and
  the codes such as D14 and M12 that comments cite

## Licence

Copyright © 2026 Richard Lawrence

Diskit is free software: you can redistribute it and modify it under the terms of
the [GNU General Public License, version 3](LICENSE.txt), as published by the
Free Software Foundation. It comes without any warranty; the licence has the
details.

Additional permission under section 7 of that licence: you may link or combine
Diskit, or a work based on it, with Microsoft's Windows App SDK, the components
that come with it, and Microsoft's Visual C++ runtime, and convey the result,
though those libraries are under Microsoft's own terms. The corresponding source
of the result need not include theirs. Everything else in it stays under the GNU
General Public License, version 3.

## Use of AI

This app was built with extensive AI support, guided by a human being. Multiple
LLMs including Claude, Astra and local models were used on this project.

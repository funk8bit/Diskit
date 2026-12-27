# Building Diskit

Run the commands from the top of the source tree. Each one needs a new build
folder. This reports what your machine is missing for its platform (`python`
instead of `python3` on Windows):

```sh
python3 -B src/tools/check-build-env.py
```

## macOS

Needs Xcode with the macOS 14 SDK or newer, and Python 3.

```sh
xcodebuild build -quiet -workspace src/Diskit.xcworkspace -scheme DiskitApp \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath build/macos ONLY_ACTIVE_ARCH=NO
```

The app is `build/macos/Build/Products/Release/diskit.app`, for Apple silicon
and Intel, signed to run on your own Mac.

## Linux

Both clients need [Swift 6.4](https://www.swift.org/install/linux/), a C++20
compiler, CMake 3.24, Ninja, pkg-config and Python 3.

- GTK: the development files of GTK 4.12 or later.
- KDE: the development files of Qt 6.8 or later (Base, Declarative and Tools),
  Kirigami and KIO.

```sh
src/tools/build-gtk-product "$PWD/build/gtk" Release
cmake --install build/gtk/gtk-product --prefix "$HOME/.local"

src/tools/build-kde-product "$PWD/build/kde" Release
cmake --install build/kde/kde-product --prefix "$HOME/.local"
```

The programs are `diskit` and `diskit-kde`. Swift is linked into them, so they
don't need it to run. They do need the GTK or Qt version they were built with,
or a later one.

`src/tools/build-linux-download gtk|kde <image> <new-build-folder>` does the same
in a Docker image that has the packages above, which is how the downloads are
built to run on other distributions.

## Windows

Needs 64-bit Windows, Visual Studio with the C++ desktop and Windows App SDK
tools, the Swift toolchain that `src/tools/Enter-WindowsSwiftEnvironment.ps1`
names, and Python 3. In PowerShell:

```powershell
./src/tools/Build-WinUIFrontend.ps1 -Configuration Release -BuildRoot "$PWD/build/windows"
```

The program is `DiskitWinApp.exe` in `build/windows/native/bin/x64/Release`. It
needs the files beside it, the Windows App SDK's and the Visual C++ runtime's
among them, and nothing installed. For Windows on ARM add `-Architecture ARM64`;
that needs Visual Studio's ARM64 C++ and ATL tools and the .NET Framework 4.8.1
SDK too, and puts the program in `ARM64` instead of `x64`.

# Architecture

Diskit shares a Swift scanning and product model across native desktop clients.
Clients own controls, drawing, input, accessibility and desktop integration.

## Shared Swift package

Modules live under [src/Packages/DiskitKit/Sources/](../src/Packages/DiskitKit/Sources/).

| Module | Responsibility |
|---|---|
| `DiskitScanner` | `ScanService` manages scan lifetimes and updates. `TreeStore` holds filesystem nodes and size accounting; query code produces ranked results, file-type summaries and visualization projections. |
| `DiskitProductCore` | Shared navigation, selection, results modes, tree state, gathered-item decisions, presentation models and chart geometry. `ProductSession` combines shared state transitions; callers execute their effects. |
| `DiskitMacAdapter`, `DiskitLinuxAdapter`, `DiskitWindowsAdapter` | Platform filesystem access, metadata, volume details and change notifications. They supply scan roots to the scanner; Linux and Windows use C syscall shims. |
| `DiskitWindowsMFT`, `DiskitWindowsMFTAdapter` | NTFS Master File Table decoding and its integration with the scanner. |
| `DiskitFrontendCore` | `FrontendSession` coordinates asynchronous scans, commands, queries and JSON snapshots for bridge clients. `FrontendEnvironment` supplies platform capabilities without importing adapters. |
| `DiskitFrontendBridge` | C entry points, opaque session handles, callbacks and native adapter wiring. Exposes shared product geometry through `CDiskitProduct`. |
| `DiskitLocalization` | Typed message keys, arguments and English diagnostic fallbacks. Native clients resolve translated presentation text. |

## Native clients

| Source | Organization |
|---|---|
| [src/DiskitApp/](../src/DiskitApp/) | macOS SwiftUI/AppKit. `DiskitApp.swift` contains the app, views and `ScanViewModel`, which uses `ProductSession`, `ScanService` and `MacMetadataAdapter` directly. `TreemapTree.swift` and `TreemapWorkspace.swift` implement the tree/workspace UI. |
| [src/DiskitGTKApp/](../src/DiskitGTKApp/) | C++ GTK 4. `ProductApplication` coordinates the native UI and bridge session; pane and chart classes render results. |
| [src/DiskitKDEApp/](../src/DiskitKDEApp/) | C++ Qt/KDE with QML/Kirigami. `Session` connects bridge data and commands to QML; `Chart`, tree models and native-action classes provide rendering and desktop behavior. |
| [src/DiskitWinApp/](../src/DiskitWinApp/) | C++/WinRT with WinUI. `App` and `MainWindow` own the native shell; workspace, gathered-item and rendering code is split into companion files. Calls the Swift bridge with Windows filesystem/MFT capabilities. |

GTK and KDE are both supported Linux frontends. Both call the Swift dynamic
bridge, which supplies Linux capabilities to `FrontendSession`. Their C API
headers are [DiskitFrontendBridge.h](../src/DiskitGTKApp/include/DiskitFrontendBridge.h)
and [DiskitProduct.h](../src/Packages/DiskitKit/Sources/CDiskitProduct/include/DiskitProduct.h).

Windows has its own bridge header in [src/DiskitWinApp/](../src/DiskitWinApp/).

## Supporting code

- [src/localization/](../src/localization/) holds the shared string catalog,
  plural rules and string applicability data. [src/tools/](../src/tools/) contains
  catalog generation and build tools.
- `DiskitCommandCore` handles CLI options and reports. Linux and Windows
  command modules supply platform integration to their CLI targets. Profilers and
  `DiskitStalenessBenchmark` exercise scanner behavior.
- Swift module tests live in the package's [Tests/](../src/Packages/DiskitKit/Tests/).
  macOS also has [app tests](../src/DiskitAppTests/).
  [src/tests/](../src/tests/) holds the launch checks.

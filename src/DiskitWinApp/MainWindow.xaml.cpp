#include "pch.h"
#include "MainWindow.xaml.h"
#include "ProductStrings.h"

#include <array>
#include <cmath>
#include <cstring>
#include <cwctype>
#include <limits>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <winioctl.h>
#include <winrt/Microsoft.UI.Composition.h>
#include <winrt/Microsoft.UI.Xaml.Documents.h>
#include <winrt/Microsoft.UI.Xaml.Hosting.h>
#include <winrt/Windows.Foundation.Numerics.h>
#include <winrt/Windows.ApplicationModel.DataTransfer.h>
#include <winrt/Windows.Storage.h>

#if __has_include("MainWindow.g.cpp")
#include "MainWindow.g.cpp"
#endif

using namespace winrt;
using namespace winrt::Windows::Data::Json;
using namespace Microsoft::UI::Xaml;
using namespace Microsoft::UI::Xaml::Controls;
using namespace Microsoft::UI::Xaml::Media;
using namespace Microsoft::UI::Xaml::Shapes;

namespace
{
    int64_t ProfileCounter()
    {
        LARGE_INTEGER value{};
        QueryPerformanceCounter(&value);
        return value.QuadPart;
    }

    double ProfileMilliseconds(int64_t start, int64_t end)
    {
        if (start == 0 || end < start) return -1;
        LARGE_INTEGER frequency{};
        QueryPerformanceFrequency(&frequency);
        return static_cast<double>(end - start) * 1000.0 /
            static_cast<double>(frequency.QuadPart);
    }

    // The row a key acts on or moves from: the focused row, else, with focus
    // on the list itself, the selected one.
    int32_t ListCurrentRow(winrt::Microsoft::UI::Xaml::Controls::ListView const& list)
    {
        uint32_t focused = 0;
        auto item = winrt::Microsoft::UI::Xaml::Input::FocusManager::GetFocusedElement(list.XamlRoot());
        if (item && list.Items().IndexOf(item, focused)) return static_cast<int32_t>(focused);
        return list.SelectedIndex();
    }

    // The row a key moves a one-selection list to (D15 decision): Up, Down,
    // Page Up or Page Down from the current row, or Home or End. Other keys,
    // and relative keys with no selection, which keep native focus movement,
    // give none.
    std::optional<int32_t> ListMoveTarget(
        winrt::Microsoft::UI::Xaml::Controls::ListView const& list,
        winrt::Windows::System::VirtualKey key,
        int32_t count)
    {
        using winrt::Windows::System::VirtualKey;
        int32_t current = list.SelectedIndex() < 0 ? -1 : ListCurrentRow(list);
        if (count <= 0 || (current < 0 && key != VirtualKey::Home && key != VirtualKey::End)) return std::nullopt;
        // simplified: a page is the list height over the current row's
        // height, as rows share one template; rows of uneven height page
        // unevenly (upgrade: measure the realized rows in the viewport).
        int32_t page = 1;
        if (current >= 0 && static_cast<uint32_t>(current) < list.Items().Size())
        {
            auto selected = list.Items().GetAt(static_cast<uint32_t>(current))
                .try_as<winrt::Microsoft::UI::Xaml::Controls::ListViewItem>();
            if (selected && selected.ActualHeight() > 0)
            {
                page = (std::max)(1, static_cast<int32_t>(list.ActualHeight() / selected.ActualHeight()) - 1);
            }
        }
        int32_t next = 0;
        switch (key)
        {
        case VirtualKey::Home: next = 0; break;
        case VirtualKey::End: next = count - 1; break;
        case VirtualKey::Up: next = current - 1; break;
        case VirtualKey::Down: next = current + 1; break;
        case VirtualKey::PageUp: next = current - page; break;
        case VirtualKey::PageDown: next = current + page; break;
        default: return std::nullopt;
        }
        return std::clamp(next, 0, count - 1);
    }

    // Scrolls a row into view and gives it keyboard focus. A row that was
    // never realized, such as End's, can take focus only once it is laid out.
    void FocusListRow(ListView const& list, int32_t index)
    {
        list.ScrollIntoView(list.Items().GetAt(static_cast<uint32_t>(index)));
        list.UpdateLayout();
        if (auto row = list.ContainerFromIndex(index).try_as<Control>()) row.Focus(FocusState::Keyboard);
    }

    // The list row an input event came from, or null.
    ListViewItem ListRowFromSource(winrt::Windows::Foundation::IInspectable const& source)
    {
        for (auto element = source.try_as<DependencyObject>(); element; element = VisualTreeHelper::GetParent(element))
        {
            if (auto row = element.try_as<ListViewItem>()) return row;
        }
        return nullptr;
    }

    // The row a one-selection list keeps of those just selected: the pressed
    // one when a Shift-click selected the native range, else the last.
    ListViewItem ListRowToKeep(SelectionChangedEventArgs const& event, ListViewItem const& pressed)
    {
        if (pressed && (GetKeyState(VK_SHIFT) & 0x8000) != 0) return pressed;
        return event.AddedItems().GetAt(event.AddedItems().Size() - 1).try_as<ListViewItem>();
    }

    // Whether a key ends what the last press on a list began: not a held
    // Shift or Ctrl, which repeats during a click.
    bool EndsListPress(winrt::Windows::System::VirtualKey key)
    {
        using winrt::Windows::System::VirtualKey;
        return key != VirtualKey::Shift && key != VirtualKey::Control;
    }

    // A named part of a control's applied template, or null.
    FrameworkElement FindTemplatePart(DependencyObject const& root, std::wstring_view name)
    {
        int32_t count = VisualTreeHelper::GetChildrenCount(root);
        for (int32_t index = 0; index < count; ++index)
        {
            auto child = VisualTreeHelper::GetChild(root, index);
            if (auto element = child.try_as<FrameworkElement>(); element && element.Name() == name) return element;
            if (auto nested = FindTemplatePart(child, name)) return nested;
        }
        return nullptr;
    }

    // Whether keyboard focus is on the element or inside it.
    bool FocusWithin(UIElement const& element)
    {
        auto root = element.XamlRoot();
        if (!root) return false;
        auto focused = Input::FocusManager::GetFocusedElement(root).try_as<DependencyObject>();
        for (; focused; focused = VisualTreeHelper::GetParent(focused))
        {
            if (focused == element) return true;
        }
        return false;
    }

    // Selects a row, or none for -1, of a one-selection list for a selection
    // made elsewhere, such as in the chart. WinUI sends Tab to a list's current
    // row, which follows a selection set from none but not one set from
    // another row, so the old one is cleared first. In a list with
    // focus that would move the focus too, so there it is not.
    void SelectListRow(ListView const& list, int32_t index)
    {
        if (list.SelectedIndex() == index) return;
        if (!FocusWithin(list)) list.SelectedIndex(-1);
        list.SelectedIndex(index);
    }

    // Focus that was inside a list it rebuilt returns to the list. The old
    // rows leave the tree only at the next layout pass, where the focused
    // one moves focus on to the next control, the Gathered Clear button;
    // that pass runs here, so the list takes focus back at once.
    void RestoreListFocus(ListView const& list)
    {
        list.UpdateLayout();
        list.Focus(FocusState::Programmatic);
    }

    // A one-row grid (its first child in a star column, the others in Auto
    // columns, two Auto rows defined) puts the others on its second row,
    // keeping their columns, when its width is short of every visible child's
    // natural width; the first child then spans the row. A narrow pane or a
    // long translation then wraps between controls instead of clipping them.
    void StackWhenNarrow(Grid const& row)
    {
        double available = row.ActualWidth();
        auto children = row.Children();
        if (available <= 0 || children.Size() < 2) return;
        // The grid spaces every column, an empty one (a collapsed control's) too.
        uint32_t columns = row.ColumnDefinitions().Size();
        double needed = row.ColumnSpacing() * (columns > 0 ? columns - 1 : 0);
        for (auto const& child : children)
        {
            if (child.Visibility() != Visibility::Visible) continue;
            child.Measure({ std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity() });
            needed += child.DesiredSize().Width;
        }
        bool stack = needed > available;
        Grid::SetColumnSpan(children.GetAt(0).as<FrameworkElement>(), stack ? static_cast<int32_t>(columns) : 1);
        for (uint32_t index = 1; index < children.Size(); ++index)
        {
            Grid::SetRow(children.GetAt(index).as<FrameworkElement>(), stack ? 1 : 0);
        }
        row.RowSpacing(stack ? 8.0 : 0.0);
    }

    winrt::Windows::UI::Color NativeColor(uint32_t color)
    {
        return {
            static_cast<uint8_t>(color >> 24),
            static_cast<uint8_t>(color >> 16),
            static_cast<uint8_t>(color >> 8),
            static_cast<uint8_t>(color)
        };
    }

    // Takes ownership of the icon.
    Microsoft::UI::Xaml::Media::ImageSource ImageFromIcon(HICON icon, int iconSize)
    {
        BITMAPINFO bitmapInfo{};
        bitmapInfo.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        bitmapInfo.bmiHeader.biWidth = iconSize;
        bitmapInfo.bmiHeader.biHeight = -iconSize;
        bitmapInfo.bmiHeader.biPlanes = 1;
        bitmapInfo.bmiHeader.biBitCount = 32;
        bitmapInfo.bmiHeader.biCompression = BI_RGB;

        void* dibPixels = nullptr;
        HDC deviceContext = CreateCompatibleDC(nullptr);
        HBITMAP bitmap = deviceContext
            ? CreateDIBSection(
                deviceContext, &bitmapInfo, DIB_RGB_COLORS,
                &dibPixels, nullptr, 0)
            : nullptr;
        HGDIOBJ previous = bitmap
            ? SelectObject(deviceContext, bitmap)
            : nullptr;
        bool drawn = bitmap && dibPixels &&
            DrawIconEx(
                deviceContext, 0, 0, icon,
                iconSize, iconSize, 0, nullptr, DI_NORMAL);

        Microsoft::UI::Xaml::Media::ImageSource source{ nullptr };
        if (drawn)
        {
            try
            {
                Microsoft::UI::Xaml::Media::Imaging::WriteableBitmap writable(
                    iconSize, iconSize);
                auto access = writable.PixelBuffer().as<
                    ::Windows::Storage::Streams::IBufferByteAccess>();
                uint8_t* destination = nullptr;
                check_hresult(access->Buffer(&destination));
                std::memcpy(
                    destination, dibPixels,
                    static_cast<size_t>(iconSize * iconSize * 4));
                writable.Invalidate();
                source = writable;
            }
            catch (...)
            {
                source = nullptr;
            }
        }

        if (previous) SelectObject(deviceContext, previous);
        if (bitmap) DeleteObject(bitmap);
        if (deviceContext) DeleteDC(deviceContext);
        DestroyIcon(icon);
        return source;
    }

    // The large shell icon of a path, or null. Safe off the UI thread; the
    // caller owns the icon.
    HICON ShellIconHandle(std::wstring const& path)
    {
        SHFILEINFOW shellInfo{};
        if (SHGetFileInfoW(
                path.c_str(), 0, &shellInfo, sizeof(shellInfo),
                SHGFI_ICON | SHGFI_LARGEICON | SHGFI_ADDOVERLAYS) == 0)
        {
            return nullptr;
        }
        return shellInfo.hIcon;
    }

    // Catalog key of a drive's media description. Opens the device, so it
    // runs off the UI thread.
    std::string MediaKeyForDrive(std::wstring const& root, UINT driveType)
    {
        if (driveType == DRIVE_REMOTE) return "volume.media.network";
        if (root.size() < 2 || root[1] != L':') return "volume.media.local";
        std::string fallback = driveType == DRIVE_REMOVABLE
            ? "volume.media.removable"
            : "volume.media.local";

        std::wstring device = L"\\\\.\\";
        device.append(root, 0, 2);
        HANDLE handle = CreateFileW(
            device.c_str(), 0, FILE_SHARE_READ | FILE_SHARE_WRITE,
            nullptr, OPEN_EXISTING, 0, nullptr);
        if (handle == INVALID_HANDLE_VALUE) return fallback;

        STORAGE_PROPERTY_QUERY query{};
        query.PropertyId = StorageDeviceProperty;
        query.QueryType = PropertyStandardQuery;
        std::array<uint8_t, 1024> descriptorBytes{};
        DWORD returned = 0;
        bool hasDescriptor = DeviceIoControl(
            handle, IOCTL_STORAGE_QUERY_PROPERTY,
            &query, sizeof(query), descriptorBytes.data(),
            static_cast<DWORD>(descriptorBytes.size()), &returned, nullptr) &&
            returned >= sizeof(STORAGE_DEVICE_DESCRIPTOR);
        STORAGE_BUS_TYPE busType = hasDescriptor
            ? reinterpret_cast<STORAGE_DEVICE_DESCRIPTOR const*>(
                descriptorBytes.data())->BusType
            : BusTypeUnknown;

        query.PropertyId = StorageDeviceSeekPenaltyProperty;
        DEVICE_SEEK_PENALTY_DESCRIPTOR seekPenalty{};
        returned = 0;
        bool hasSeekPenalty = DeviceIoControl(
            handle, IOCTL_STORAGE_QUERY_PROPERTY,
            &query, sizeof(query), &seekPenalty, sizeof(seekPenalty),
            &returned, nullptr) &&
            returned >= sizeof(seekPenalty);
        CloseHandle(handle);

        if (busType == BusTypeSd || busType == BusTypeMmc) return "volume.media.sd-card";
        if (busType == BusTypeUsb && driveType == DRIVE_REMOVABLE) return "volume.media.usb";
        if (busType == BusTypeNvme) return "volume.media.nvme";
        if (hasSeekPenalty) return seekPenalty.IncursSeekPenalty ? "volume.media.hdd" : "volume.media.ssd";
        if (busType == BusTypeUsb) return "volume.media.usb";
        return fallback;
    }

    bool ProcessIsElevated()
    {
        HANDLE token{};
        if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return false;
        TOKEN_ELEVATION elevation{};
        DWORD returned = 0;
        bool elevated = GetTokenInformation(
            token, TokenElevation, &elevation, sizeof(elevation), &returned) &&
            elevation.TokenIsElevated != 0;
        CloseHandle(token);
        return elevated;
    }

    // The \\?\ form of a path, which file queries take without the system's
    // long-path policy.
    std::wstring ExtendedPath(std::wstring const& path)
    {
        return path.rfind(L"\\\\?\\", 0) == 0 ? path
            : path.rfind(L"\\\\", 0) == 0 ? L"\\\\?\\UNC\\" + path.substr(2)
            : L"\\\\?\\" + path;
    }

    // Explorer's command line takes a path shorter than MAX_PATH; given a
    // longer one it opens its default folder and still reports success. A
    // longer path goes over in its 8.3 short form where the volume keeps short
    // names; the \\?\ form lets the query run without the system's
    // long-path policy. Otherwise the path is returned as it is.
    std::wstring ExplorerPath(std::wstring const& path)
    {
        if (path.size() < MAX_PATH) return path;
        std::wstring extended = ExtendedPath(path);
        DWORD needed = GetShortPathNameW(extended.c_str(), nullptr, 0);
        if (needed == 0) return path;
        std::wstring shortPath(needed, L'\0');
        DWORD length = GetShortPathNameW(extended.c_str(), shortPath.data(), needed);
        if (length == 0 || length >= needed) return path;
        shortPath.resize(length);
        if (shortPath.rfind(L"\\\\?\\UNC\\", 0) == 0) shortPath = L"\\\\" + shortPath.substr(8);
        else if (shortPath.rfind(L"\\\\?\\", 0) == 0) shortPath.erase(0, 4);
        return shortPath.size() < MAX_PATH ? shortPath : path;
    }

    // Tooltip and help text for an MFT action: why it is worth choosing and,
    // in an unelevated window, why Windows will ask before it starts.
    std::wstring MFTActionHelp(std::string_view actionKey)
    {
        return ps::Format(ProcessIsElevated() ? "mft.help" : "mft.help-approval",
            { { L"action", ps::Text(actionKey) } });
    }

    // The folder an MFT scan of `path` reads: its final, normalized path
    // (true case; junctions and mount points resolved) on a lettered local
    // NTFS volume. Empty when the MFT route cannot measure that folder.
    std::wstring MFTScanTarget(std::wstring const& path)
    {
        HANDLE handle = CreateFileW(
            path.c_str(), FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            nullptr, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, nullptr);
        if (handle == INVALID_HANDLE_VALUE) return {};
        BY_HANDLE_FILE_INFORMATION information{};
        bool directory = GetFileInformationByHandle(handle, &information) &&
            (information.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
        std::wstring final(MAX_PATH, L'\0');
        DWORD length = GetFinalPathNameByHandleW(
            handle, final.data(), static_cast<DWORD>(final.size()),
            FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
        if (length >= final.size())
        {
            final.resize(length);
            length = GetFinalPathNameByHandleW(
                handle, final.data(), static_cast<DWORD>(final.size()),
                FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
        }
        CloseHandle(handle);
        if (!directory || length == 0 || length >= final.size()) return {};
        final.resize(length);
        if (final.rfind(L"\\\\?\\", 0) == 0) final.erase(0, 4);
        if (final.size() < 3 || final[1] != L':' || final[2] != L'\\' ||
            !std::iswalpha(final[0]))
        {
            return {};
        }
        std::wstring root = final.substr(0, 3);
        // A volume mounted in a folder has its own MFT; only the lettered
        // volume's own folders are on the drive root's MFT.
        wchar_t volume[MAX_PATH + 1]{};
        if (!GetVolumePathNameW(final.c_str(), volume, static_cast<DWORD>(std::size(volume))) ||
            _wcsicmp(volume, root.c_str()) != 0)
        {
            return {};
        }
        UINT driveType = GetDriveTypeW(root.c_str());
        if (driveType != DRIVE_FIXED && driveType != DRIVE_REMOVABLE) return {};
        wchar_t filesystem[MAX_PATH + 1]{};
        if (!GetVolumeInformationW(
                root.c_str(), nullptr, 0, nullptr, nullptr, nullptr,
                filesystem, static_cast<DWORD>(std::size(filesystem))) ||
            _wcsicmp(filesystem, L"NTFS") != 0)
        {
            return {};
        }
        return final;
    }

    // A volume card's capacity under the shared overview rule: used is
    // capacity minus filesystem free. Empty when the sizes are unknown or
    // inconsistent (a zero capacity among them).
    struct VolumeCapacity
    {
        uint64_t capacity{};
        uint64_t used{};
        uint64_t free{};
    };

    std::optional<VolumeCapacity> SharedVolumeCapacity(int64_t total, int64_t free, int64_t available)
    {
        std::string json;
        du_frontend_volume_overview(total, free, available, nullptr,
            [](void* context, uint8_t const* bytes, size_t count) {
                static_cast<std::string*>(context)->assign(reinterpret_cast<char const*>(bytes), count);
            }, &json);
        auto document = diskit::json::Document::Parse(json);
        if (!document) return std::nullopt;
        auto capacity = document->Root()["capacity"];
        if (!capacity["usedBytes"].IsNumber()) return std::nullopt;
        return VolumeCapacity{
            capacity["capacityBytes"].Integer<uint64_t>(),
            capacity["usedBytes"].Integer<uint64_t>(),
            capacity["freeBytes"].Integer<uint64_t>() };
    }

    // COM for one worker thread, released however the thread's work ends.
    struct WorkerApartment
    {
        bool initialized = SUCCEEDED(CoInitializeEx(
            nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE));
        WorkerApartment() = default;
        WorkerApartment(WorkerApartment const&) = delete;
        WorkerApartment& operator=(WorkerApartment const&) = delete;
        ~WorkerApartment() { if (initialized) CoUninitialize(); }
    };

    // The Windows error number mft.start-failed presents for an HRESULT.
    DWORD WindowsErrorCode(HRESULT failure)
    {
        return HRESULT_FACILITY(failure) == FACILITY_WIN32
            ? static_cast<DWORD>(HRESULT_CODE(failure)) : static_cast<DWORD>(failure);
    }
}

namespace winrt::DiskitWinApp::implementation
{
    // Shell icon and description for a canonical type key, resolved from the
    // extension alone (no file is opened) and cached by type.
    std::pair<Media::ImageSource, std::wstring> MainWindow::TypePresentation(std::wstring const& type)
    {
        if (auto found = m_typePresentation.find(type); found != m_typePresentation.end()) return found->second;
        // Large enough for every type of a typical volume, so a reordered
        // summary does not refetch icons; still bounded for pathological trees.
        if (m_typePresentation.size() >= 4096) m_typePresentation.clear();
        bool generic = type.empty() || type == L"no type";
        std::wstring probe = generic ? L"file" : L"file." + type;
        SHFILEINFOW info{};
        Media::ImageSource image{ nullptr };
        std::wstring description;
        if (SHGetFileInfoW(probe.c_str(), FILE_ATTRIBUTE_NORMAL, &info, sizeof(info),
                SHGFI_USEFILEATTRIBUTES | SHGFI_ICON | SHGFI_SMALLICON | SHGFI_TYPENAME) != 0)
        {
            if (info.hIcon) image = ImageFromIcon(info.hIcon, 16);
            description = info.szTypeName;
        }
        if (description.empty()) description = ps::Text(generic ? "file-type.description-no-extension" : "file-type.description-file");
        return m_typePresentation.insert_or_assign(type, std::pair{ image, description }).first->second;
    }

    // Window text from the shared catalog; dynamic text is set where it changes.
    void MainWindow::ApplyProductText()
    {
        using Automation::AutomationProperties;
        auto label = [](auto const& element, std::string_view key) {
            AutomationProperties::SetName(element, ps::Text(key));
        };
        auto tip = [](auto const& element, std::wstring const& text) {
            ToolTipService::SetToolTip(element, box_value(hstring(text)));
        };
        Title(ps::Text("window.title"));
        // The chosen locale picks the fonts, so Han text draws in that locale's
        // forms rather than the system language's fallback font.
        RootLayout().Language(ps::Language());
        m_metricLabel = ps::Text("metric.allocated-short");
        OverviewTitleText().Text(ps::Text("overview.title"));
        OverviewDescriptionText().Text(ps::Text("overview.description"));
        OverviewProductText().Text(ps::Text("window.title"));
        OverviewStatusText().Text(ps::Text("status.ready"));
        OverviewChooseText().Text(ps::Text("overview.choose-location"));
        OverviewChooseHelpText().Text(ps::Text("overview.drop.help"));
        OverviewFolderButton().Content(box_value(ps::Action("scan-folder.compact")));
        label(OverviewFolderButton(), "scan-folder.tooltip");
        OverviewMFTFolderButton().Content(box_value(ps::Text("mft.scan-folder")));
        label(OverviewMFTFolderButton(), "mft.scan-folder-accessible");
        OverviewAccessText().Text(ps::Text("overview.access"));
        OverviewAccessHelpText().Text(ps::Text("overview.access.help"));
        OverviewFollowLinksText().Text(ps::Text("policy.links"));
        label(OverviewFollowLinksToggle(), "policy.links");
        OverviewFollowLinksHelpText().Text(ps::Text("policy.links.help"));
        OverviewCrossVolumesText().Text(ps::Text("scan.cross-volumes"));
        label(OverviewCrossVolumesToggle(), "scan.cross-volumes");
        OverviewCrossVolumesHelpText().Text(ps::Text("policy.volumes.help"));
        OverviewLocationsText().Text(ps::Text("overview.locations"));

        VolumesButton().Content(box_value(ps::Text("navigation.volumes")));
        label(VolumesButton(), "navigation.volumes");
        tip(VolumesButton(), ps::Text("navigation.volumes.tooltip"));
        ScanButton().Content(box_value(ps::Action("scan-folder.compact")));
        label(ScanButton(), "scan-folder.compact");
        tip(ScanButton(), ps::Text("scan-folder.tooltip"));
        RescanButton().Content(box_value(ps::Text("rescan.label")));
        label(RescanButton(), "rescan.label");
        tip(RescanButton(), ps::Text("rescan.tooltip"));
        CancelButton().Content(box_value(ps::Text("cancel.label")));
        label(CancelButton(), "cancel.label");
        tip(CancelButton(), ps::Text("cancel.tooltip"));
        RevealButton().Content(box_value(ps::Text("inspection.reveal")));
        label(RevealButton(), "inspection.reveal-in-explorer");
        OpenButton().Content(box_value(ps::Text("open.label")));
        label(OpenButton(), "open.label");
        tip(OpenButton(), ps::Text("open.tooltip"));
        // Without these, WinUI shows its own English On and Off in every language.
        OverviewFollowLinksToggle().OnContent(box_value(ps::Text("toggle.on")));
        OverviewFollowLinksToggle().OffContent(box_value(ps::Text("toggle.off")));
        OverviewCrossVolumesToggle().OnContent(box_value(ps::Text("toggle.on")));
        OverviewCrossVolumesToggle().OffContent(box_value(ps::Text("toggle.off")));
        MetricText().Text(ps::Text("metric.allocated"));
        ElevatedText().Text(ps::Text("elevated.indicator"));
        label(ElevatedIndicator(), "elevated.indicator");
        tip(ElevatedIndicator(), ps::Text("elevated.indicator-help"));
        AutomationProperties::SetHelpText(ElevatedIndicator(), ps::Text("elevated.indicator-help"));

        label(BackButton(), "navigation.back");
        tip(BackButton(), ps::Text("navigation.back"));
        label(ForwardButton(), "navigation.forward");
        tip(ForwardButton(), ps::Text("navigation.forward"));
        label(ParentButton(), "navigation.parent");
        tip(ParentButton(), ps::Text("navigation.parent"));
        BreadcrumbText().Text(ps::Text("navigation.no-folder"));
        SunburstButton().Content(box_value(ps::Text("chart.mode.sunburst")));
        label(SunburstButton(), "chart.sunburst");
        TreemapButton().Content(box_value(ps::Text("chart.mode")));
        label(TreemapButton(), "chart.treemap");

        label(StateIcon(), "status.icon");
        StateText().Text(ps::Text("status.ready"));
        ProgressText().Text(ps::Text("bridge.ready"));
        label(IssuesButton(), "issues.open");
        IssuesTitleText().Text(ps::Text("issues.heading"));
        IssuesExplanationText().Text(ps::Text("issues.explanation"));

        label(WorkspaceTabs(), "workspace.pane");
        WorkspaceTreeTab().Text(ps::Text("tree.title"));
        WorkspaceTypesTab().Text(ps::Text("workspace.types-title"));
        label(WorkspaceTree(), "tree.title");
        TreeRevealRetryButton().Content(box_value(ps::Text("tree.retry")));
        label(WorkspaceWidthSplitter(), "workspace.resize-width");
        AutomationProperties::SetHelpText(WorkspaceWidthSplitter(), ps::Text("workspace.resize-help"));
        label(WorkspaceHeightSplitter(), "workspace.resize-height");
        AutomationProperties::SetHelpText(WorkspaceHeightSplitter(), ps::Text("workspace.resize-help"));
        WorkspaceTypesTitleText().Text(ps::Text("workspace.types-title"));
        WorkspaceTypesClearText().Text(ps::Text("workspace.clear-emphasis"));
        label(WorkspaceTypesClearButton(), "workspace.clear-emphasis");
        WorkspaceTypesRetryButton().Content(box_value(ps::Text("workspace.retry")));
        WorkspaceTypesLegend().Text(ps::Text("workspace.type-legend"));
        label(WorkspaceTypesList(), "workspace.types-title");
        AutomationProperties::SetHelpText(WorkspaceTypesList(), ps::Text("workspace.types-help"));

        TreemapGroupLabel().Text(ps::Text("graph.grouping"));
        TreemapGroupHierarchyButton().Content(box_value(ps::Text("treemap.colors.hierarchy")));
        TreemapGroupFileTypeButton().Content(box_value(ps::Text("graph.grouping.file-type")));
        label(TreemapGroupTypeSelector(), "graph.types.select");
        label(TreemapGroupPreviousButton(), "graph.page.previous");
        label(TreemapGroupNextButton(), "graph.page.next");
        label(VisualizationCanvas(), "chart.accessible-name");
        AutomationProperties::SetHelpText(VisualizationCanvas(), ps::Text("chart.keyboard-help"));
        label(VisualizationCallout(), "chart.details");
        label(MFTPreparationOverlay(), "bridge.mft-reading");
        MFTPreparationTitle().Text(ps::Text("bridge.mft-reading"));
        MFTPreparationDetail().Text(ps::Text("mft.preparing-index"));
        SunburstCenterParent().Text(ps::Format("navigation.parent-arrow", { { L"label", ps::Text("navigation.parent-short") } }));
        VisualizationSummary().Text(ps::Text("chart.empty"));
        AutomationProperties::SetHelpText(HiddenDepthIndicator(), ps::Text("chart.hidden-depth-help"));

        label(ModeSelector(), "results.mode.label");
        ModeRankedItem().Content(box_value(ps::Text("results.mode")));
        ModeFileTypeItem().Content(box_value(ps::Text("results.mode.file-type")));
        label(SortSelector(), "results.sort-label");
        SortLargestItem().Content(box_value(ps::Text("sort.largest")));
        SortSmallestItem().Content(box_value(ps::Text("sort.smallest")));
        label(RankedList(), "ranked.column");
        RankedPlaceholderItem().Content(box_value(ps::Text("results.none")));
        label(FileTypeList(), "workspace.types-title");
        RankedSelectionSummary().Text(ps::Text("selection.none"));

        AggregateCloseButton().Content(box_value(ps::Text("aggregate.close")));
        label(AggregatePreviousButton(), "graph.page.previous");
        label(AggregateNextButton(), "graph.page.next");
        tip(AggregatePreviousButton(), ps::Text("graph.page.previous"));
        tip(AggregateNextButton(), ps::Text("graph.page.next"));
        CapacityTitle().Text(ps::Text("capacity.title"));
        CapacityAccountedLabel().Text(ps::Text("capacity.accounted"));
        CapacityUnfinishedLabel().Text(ps::Text("capacity.unfinished"));
        CapacityUnaccountedLabel().Text(ps::Text("capacity.unaccounted"));
        CapacityFreeLabel().Text(ps::Text("capacity.free"));
        CapacityOverlapText().Text(ps::Text("capacity.overlap-note"));
        tip(CapacityOverlapText(), ps::Text("capacity.overlap-explanation"));
    }

    MainWindow::MainWindow()
    {
        InitializeComponent();
        ApplyProductText();

        m_bridgeContext = MakeBridgeContext();
        m_treeWorkspace = std::make_unique<diskit::workspace::TreeWorkspace>(
            [dispatcher = DispatcherQueue()](std::function<void()> work) {
                dispatcher.TryEnqueue([work = std::move(work)] { work(); });
            });
        m_session = du_frontend_create(&MainWindow::SnapshotCallback, m_bridgeContext.get());
        m_treeWorkspace->Attach(m_session);
        LoadWorkspacePreferences();
        InitializeWorkspaceTree();
        InitializeWorkspaceItems();
        InitializeGathered();

        OverviewFolderButton().Click([this](auto&&, auto&&) { ChooseFolder(); });
        OverviewMFTFolderButton().Click([this](auto&&, auto&&) { ChooseFolder(true); });
        // Scan Folder takes focus at launch, once it can, unless a launch scan
        // has already left the overview.
        OverviewFolderButton().Loaded([this](auto&&, auto&&) {
            if (m_showingOverview) FocusOverviewFolder();
        });
        if (Elevated())
        {
            // An administrator window puts the privacy & access card on the
            // left half and Scan Folder on the right. Its folder dialog, and
            // any shell extensions the dialog loads, run with administrator
            // rights.
            OverviewFirstColumn().Width(GridLengthHelper::FromValueAndType(1, GridUnitType::Star));
            OverviewSecondColumn().Width(GridLengthHelper::FromValueAndType(1, GridUnitType::Star));
            Grid::SetColumn(OverviewAccessCard(), 0);
            Grid::SetColumn(OverviewChooseCard(), 1);
            ElevatedIndicator().Visibility(Visibility::Visible);
        }
        {
            auto help = MFTActionHelp("mft.scan-folder-help");
            ToolTipService::SetToolTip(OverviewMFTFolderButton(), box_value(hstring(help)));
            Automation::AutomationProperties::SetHelpText(OverviewMFTFolderButton(), hstring(help));
        }
        OverviewNotice().Closed([this](auto&&, auto&&) {
            OverviewNotice().Visibility(Visibility::Collapsed);
        });
        VolumeRows().SizeChanged([this](auto&&, auto&&) { LayoutVolumeCards(); });
        VolumesButton().Click([this](auto&&, auto&&) {
            if (!m_scanActive) ShowOverview();
        });
        ScanButton().Click([this](auto&&, auto&&) { ChooseFolder(); });
        auto rescan = [this] {
            // An open folder is read again into the results shown; at the top,
            // the scan starts anew. Both repeat the options the scan started
            // with (D28 decision).
            if (m_session && du_frontend_rescan_folder(m_session, m_followLinks, m_crossVolumes)) return;
            StartScan(
                m_rootPath,
                m_useMFT,
                m_maximumMFTReadSize,
                m_reuseMFTReadBuffer,
                m_avoidCommonMFTAttributeCopy,
                m_useContiguousMFTDisplayNameDecoding,
                m_collectMFTTreeStoreAttribution,
                m_useSingleProbeNameInterning,
                m_collectMFTEdgeAttribution,
                true);
        };
        RescanButton().Click([rescan](auto&&, auto&&) { rescan(); });
        CancelButton().Click([this](auto&&, auto&&) { if (m_session) du_frontend_cancel(m_session); });
        RevealButton().Click([this](auto&&, auto&&) { InspectSelectedItem(ShellAction::Reveal); });
        OpenButton().Click([this](auto&&, auto&&) { InspectSelectedItem(ShellAction::Open); });
        BackButton().Click([this](auto&&, auto&&) { if (m_session) { ++m_chartInspection; du_frontend_back(m_session); } });
        ForwardButton().Click([this](auto&&, auto&&) { if (m_session) { ++m_chartInspection; du_frontend_forward(m_session); } });
        // The Back, Forward and Parent actions (mouse XButton1/XButton2,
        // Browser Back/Forward keys, Alt+Left, Alt+Right, Alt+Up) act as the
        // toolbar buttons anywhere in the window, and do nothing when that
        // button is disabled.
        auto navigate = [this](Control const& button, void (*action)(void*)) {
            CancelPendingGather();
            if (!m_session || !button.IsEnabled()) return;
            ++m_chartInspection;
            action(m_session);
        };
        RootLayout().AddHandler(UIElement::PointerPressedEvent(),
            box_value(Input::PointerEventHandler([this, navigate](auto&&, Input::PointerRoutedEventArgs const& args) {
                m_deselectTimer.Stop();
                auto kind = args.GetCurrentPoint(nullptr).Properties().PointerUpdateKind();
                // Taps, double-taps and selection come only from the primary
                // button, touch or pen.
                m_primaryPress = args.Pointer().PointerDeviceType() != Microsoft::UI::Input::PointerDeviceType::Mouse ||
                    kind == Microsoft::UI::Input::PointerUpdateKind::LeftButtonPressed;
                if (kind != Microsoft::UI::Input::PointerUpdateKind::XButton1Pressed &&
                    kind != Microsoft::UI::Input::PointerUpdateKind::XButton2Pressed) return;
                bool forward = kind == Microsoft::UI::Input::PointerUpdateKind::XButton2Pressed;
                navigate(forward ? ForwardButton() : BackButton(), forward ? du_frontend_forward : du_frontend_back);
                args.Handled(true);
            })), true);
        // Taken while tunnelling, before the focused control, so a list, tree
        // or chart never also moves on Alt+arrow.
        RootLayout().AddHandler(UIElement::PreviewKeyDownEvent(),
            box_value(Input::KeyEventHandler([this, navigate, rescan](auto&&, Input::KeyRoutedEventArgs const& args) {
                using Windows::System::VirtualKey;
                auto key = args.Key();
                if (EndsListPress(key)) m_deselectTimer.Stop();
                bool alt = args.KeyStatus().IsMenuKeyDown || (GetKeyState(VK_MENU) & 0x8000) != 0;
                bool control = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
                bool shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
                bool controlOnly = control && !alt && !shift;
                // Ctrl+1, Ctrl+2, Ctrl+R and F6 act on the results as their
                // buttons do, each only while its button is enabled (D10
                // decision).
                bool results = ResultsLayout().Visibility() == Visibility::Visible;
                if (key == VirtualKey::GoBack || (alt && key == VirtualKey::Left))
                    navigate(BackButton(), du_frontend_back);
                else if (key == VirtualKey::GoForward || (alt && key == VirtualKey::Right))
                    navigate(ForwardButton(), du_frontend_forward);
                else if (alt && key == VirtualKey::Up)
                    navigate(ParentButton(), du_frontend_parent);
                else if (controlOnly && (key == VirtualKey::Number1 || key == VirtualKey::Number2))
                {
                    auto button = key == VirtualKey::Number1 ? SunburstButton() : TreemapButton();
                    if (results && button.IsEnabled()) button.IsChecked(true);
                }
                else if (controlOnly && key == VirtualKey::R)
                {
                    if (results && RescanButton().IsEnabled()) rescan();
                }
                else if (key == VirtualKey::F6 && !alt && !control && !shift)
                {
                    if (results) VisualizationCanvas().Focus(FocusState::Keyboard);
                }
                else return;
                args.Handled(true);
            })), true);
        // Escape bubbles, so a chart, list or tree that closes a member page
        // or callout takes it first; otherwise it cancels a running scan, as
        // Cancel does (D10 decision).
        RootLayout().KeyDown([this](auto&&, Input::KeyRoutedEventArgs const& args) {
            if (args.Key() != Windows::System::VirtualKey::Escape || !m_session || !CancelButton().IsEnabled()) return;
            du_frontend_cancel(m_session);
            args.Handled(true);
        });
        // A folder dropped on the window is scanned as a chosen one is (D10
        // decision), while a Gather run does not hold the scan.
        RootLayout().AllowDrop(true);
        RootLayout().DragOver([this](auto&&, DragEventArgs const& args) {
            if (m_gatherRunning || m_choosingFolder ||
                !args.DataView().Contains(winrt::Windows::ApplicationModel::DataTransfer::StandardDataFormats::StorageItems()))
            {
                return;
            }
            args.AcceptedOperation(winrt::Windows::ApplicationModel::DataTransfer::DataPackageOperation::Link);
            // The system caption and glyph would name a link; a drop scans.
            args.DragUIOverride().IsCaptionVisible(false);
            args.DragUIOverride().IsGlyphVisible(false);
        });
        RootLayout().Drop([this](auto&&, DragEventArgs const& args) { ScanDroppedFolder(args); });
        ParentButton().Click([this](auto&&, auto&&) { if (m_session) { ++m_chartInspection; du_frontend_parent(m_session); } });
        SunburstCenterButton().Click([this](auto&&, auto&&) {
            // On an open group page the centre is that group, so a click
            // acts as one on its piece of the chart.
            if (m_session && !m_groupType.empty())
            {
                auto button = SunburstCenterButton();
                auto centre = button.TransformToVisual(VisualizationCanvas()).TransformPoint({
                    static_cast<float>(button.ActualWidth() / 2), static_cast<float>(button.ActualHeight() / 2) });
                VisualizationCanvas().Focus(FocusState::Programmatic);
                SelectVisualizationItem(centre.X, centre.Y, false);
            }
            else if (m_session && m_canGoParent)
            {
                // A double-click goes up one level.
                if (std::exchange(m_centerRepeat, false)) return;
                VisualizationCanvas().Focus(FocusState::Programmatic);
                ++m_chartInspection;
                du_frontend_parent(m_session);
            }
        });
        SunburstCenterButton().AddHandler(UIElement::PointerPressedEvent(),
            box_value(Input::PointerEventHandler([this](auto&&, Input::PointerRoutedEventArgs const& event) {
                if (!event.GetCurrentPoint(nullptr).Properties().IsLeftButtonPressed()) return;
                auto now = GetTickCount64();
                m_centerRepeat = now - m_centerPressedAt < GetDoubleClickTime();
                // The press after a pair starts a new one.
                m_centerPressedAt = m_centerRepeat ? 0 : now;
            })), true);
        ModeSelector().SelectionChanged([this](auto&&, auto&&) {
            if (m_applyingSnapshot || ModeSelector().SelectedIndex() < 0) return;
            m_fileTypeMode = ModeSelector().SelectedIndex() == 1;
            PresentResultsList();
            UpdateAggregateControls();
            if (m_fileTypeMode && m_fileTypeState != L"ready")
            {
                if (m_fileTypeListInitialized && !m_fileTypeRows.empty())
                {
                    m_fileTypeState = L"ready";
                }
                else
                {
                    m_fileTypeState = L"computing";
                    FileTypeList().Items().Clear();
                    ListViewItem message;
                    message.IsEnabled(false);
                    message.Content(box_value(ps::Text("file-type.computing")));
                    Automation::AutomationProperties::SetName(
                        message,
                        ps::Text("file-type.computing"));
                    FileTypeList().Items().Append(message);
                }
            }
            int32_t selectedRow = RankedList().SelectedIndex();
            SetItemCommandsEnabled(
                !m_fileTypeMode && selectedRow >= 0 &&
                static_cast<size_t>(selectedRow) < m_rankedRows.size() &&
                RowInspectable(m_rankedRows[static_cast<size_t>(selectedRow)]));
            SetHoveredVisualizationNode(UINT32_MAX, false);
            ApplyAllRegionEmphasis();
            if (m_session)
            {
                ++m_chartInspection;
                du_frontend_file_type_mode(m_session, m_fileTypeMode);
            }
        });
        SortSelector().SelectionChanged([this](auto&&, auto&&) {
            if (!m_applyingSnapshot && m_session && SortSelector().SelectedIndex() >= 0)
            {
                du_frontend_sort(m_session, SortSelector().SelectedIndex() == 1);
            }
        });
        RankedList().SelectionChanged(
            [this](auto&&, SelectionChangedEventArgs const& event) {
                if (!m_applyingSnapshot && event.AddedItems().Size() > 0)
                {
                    auto added = ListRowToKeep(event, m_rankedPressedRow);
                    m_applyingSnapshot = true;
                    for (uint32_t index = 0;
                        index < RankedList().Items().Size();
                        ++index)
                    {
                        auto item = RankedList().Items()
                            .GetAt(index)
                            .try_as<ListViewItem>();
                        if (item && item != added) item.IsSelected(false);
                    }
                    m_applyingSnapshot = false;
                }
                UpdateRightPaneSelectionIndicators();
                SelectRankedItem();
            });
        FileTypeList().SelectionChanged(
            [this](auto&&, SelectionChangedEventArgs const& event) {
                if (!m_applyingSnapshot && event.AddedItems().Size() > 0)
                {
                    auto added = ListRowToKeep(event, m_fileTypePressedRow);
                    m_applyingSnapshot = true;
                    for (uint32_t index = 0;
                        index < FileTypeList().Items().Size();
                        ++index)
                    {
                        auto item = FileTypeList().Items()
                            .GetAt(index)
                            .try_as<ListViewItem>();
                        if (item && item != added) item.IsSelected(false);
                    }
                    m_applyingSnapshot = false;
                }
                UpdateRightPaneSelectionIndicators();
                SelectFileType();
            });
        // Remember whether a pointer or a key reached the list last, since the
        // native toggle must not unselect a clicked row at once, and whether
        // the press found its row selected: the native toggle waits for the
        // release.
        RankedList().AddHandler(UIElement::PointerPressedEvent(),
            box_value(Input::PointerEventHandler([this](auto&&, Input::PointerRoutedEventArgs const& event) {
                m_rankedPressedRow = ListRowFromSource(event.OriginalSource());
                m_rankedPressedSelected = m_rankedPressedRow && m_rankedPressedRow.IsSelected();
            })), true);
        // The Results list takes the chart keyboard (D15 decision): Up, Down,
        // Home, End, Page Up and Page Down move and select, never gathering;
        // Enter acts as a double-click; Space acts as a click, so Ctrl+Space
        // or Space in Gather Items mode is a Gather click.
        RankedList().PreviewKeyDown(
            [this](auto&&, Input::KeyRoutedEventArgs const& event) {
                using Windows::System::VirtualKey;
                auto key = event.Key();
                if (EndsListPress(key)) m_rankedPressedRow = nullptr;
                int32_t count = static_cast<int32_t>(m_rankedRows.size());
                if (count == 0 || RankedList().Items().Size() != static_cast<uint32_t>(count)) return;
                if (key == VirtualKey::Enter || key == VirtualKey::Space)
                {
                    int32_t index = ListCurrentRow(RankedList());
                    if (index < 0 || index >= count || !m_session) return;
                    auto const& row = m_rankedRows[static_cast<size_t>(index)];
                    if (key == VirtualKey::Enter)
                    {
                        CancelPendingGather(row.id);
                        ++m_chartInspection;
                        du_frontend_select(m_session, row.id, true);
                    }
                    else
                    {
                        ApplyLocalSelection(row.id);
                        du_frontend_select(m_session, row.id, false);
                        // A Smaller Objects group only selects (D5 decision).
                        if (GatherInput() && !row.aggregate) RequestGather(row.id);
                    }
                    event.Handled(true);
                    return;
                }
                auto next = ListMoveTarget(RankedList(), key, count);
                if (!next) return;
                event.Handled(true);
                if (*next == RankedList().SelectedIndex())
                {
                    FocusListRow(RankedList(), *next);
                    return;
                }
                // The list selects the row, as ApplyLocalSelection does: a
                // row never realized, such as End's, ignored its own
                // IsSelected, leaving no row selected.
                m_applyingSnapshot = true;
                RankedList().SelectedIndex(*next);
                m_applyingSnapshot = false;
                FocusListRow(RankedList(), *next);
                UpdateRightPaneSelectionIndicators();
                SelectRankedItem();
            });
        FileTypeList().AddHandler(UIElement::PointerPressedEvent(),
            box_value(Input::PointerEventHandler([this](auto&&, Input::PointerRoutedEventArgs const& event) {
                m_fileTypePressedRow = ListRowFromSource(event.OriginalSource());
            })), true);
        // The File types list moves and selects the same way; Space selects
        // the type, keeping it selected as a click does (D15 decision), and
        // Enter opens its group page (D12 decision).
        FileTypeList().PreviewKeyDown(
            [this](auto&&, Input::KeyRoutedEventArgs const& event) {
                if (EndsListPress(event.Key())) m_fileTypePressedRow = nullptr;
                int32_t count = static_cast<int32_t>(m_fileTypeRows.size());
                if (count == 0 || FileTypeList().Items().Size() != static_cast<uint32_t>(count)) return;
                if (event.Key() == Windows::System::VirtualKey::Enter)
                {
                    int32_t index = ListCurrentRow(FileTypeList());
                    if (index < 0 || index >= count) return;
                    OpenFileTypePage(m_fileTypeRows[static_cast<size_t>(index)].type);
                    event.Handled(true);
                    return;
                }
                std::optional<int32_t> next;
                if (event.Key() == Windows::System::VirtualKey::Space)
                {
                    int32_t index = ListCurrentRow(FileTypeList());
                    if (index >= 0 && index < count) next = index;
                }
                else next = ListMoveTarget(FileTypeList(), event.Key(), count);
                if (!next) return;
                event.Handled(true);
                if (*next == FileTypeList().SelectedIndex())
                {
                    FocusListRow(FileTypeList(), *next);
                    return;
                }
                // As the Results rows: the list selects the type.
                m_applyingSnapshot = true;
                FileTypeList().SelectedIndex(*next);
                m_applyingSnapshot = false;
                FocusListRow(FileTypeList(), *next);
                UpdateRightPaneSelectionIndicators();
                SelectFileType();
            });
        RankedList().PointerExited([this](auto&&, auto&&) {
            SetHoveredVisualizationNode(UINT32_MAX, false, 0, 0, false);
        });
        // Checked/Unchecked cover pointer, keyboard and UI Automation Toggle;
        // the active mode's button cannot be toggled off.
        SunburstButton().Checked([this](auto&&, auto&&) {
            SetVisualizationMode(diskit::renderer::Mode::Sunburst);
        });
        TreemapButton().Checked([this](auto&&, auto&&) {
            SetVisualizationMode(diskit::renderer::Mode::Treemap);
        });
        SunburstButton().Unchecked([this](auto&&, auto&&) {
            if (!TreemapActive()) SunburstButton().IsChecked(true);
        });
        TreemapButton().Unchecked([this](auto&&, auto&&) {
            if (TreemapActive()) TreemapButton().IsChecked(true);
        });
        VisualizationCanvas().SizeChanged([this](auto&&, auto&&) { VisualizationSizeChanged(); });
        VisualizationCanvas().Tapped([this](auto&&, Input::TappedRoutedEventArgs const& event) {
            if (!m_primaryPress) return;
            auto point = event.GetPosition(VisualizationCanvas());
            if (GatherInput())
            {
                uint32_t node = HitVisualization(point.X, point.Y);
                bool root = !m_visualizationItems.empty() && node == m_visualizationItems.front().id;
                // The map's view folder takes a Gather click like any folder
                // (D5 decision); the Sunburst center is not an item.
                if (node == UINT32_MAX || (root && !TreemapActive())) return;
                GatherClickVisualizationNode(node);
                return;
            }
            SelectVisualizationItem(point.X, point.Y, false);
        });
        VisualizationCanvas().PointerMoved([this](auto&&, Input::PointerRoutedEventArgs const& event) {
            HoverVisualizationAt(event.GetCurrentPoint(VisualizationCanvas()).Position());
        });
        VisualizationCanvas().PointerExited([this](auto&&, auto&&) {
            SetHoveredVisualizationNode(UINT32_MAX, false);
        });
        // Scrolling closes a shown callout and keeps the highlight (D14 decision).
        VisualizationCanvas().PointerWheelChanged([this](auto&&, auto&&) {
            if (m_calloutArea) return;
            if (!m_hoverPendingTree) CancelHoverDelay();
            SetHoveredVisualizationNode(m_hoveredNode, false);
        });
        // The center button, hit-testable above the scan root, covers the
        // canvas; hovering it shows the folder in view's callout ("Show its
        // details").
        SunburstCenterButton().AddHandler(UIElement::PointerMovedEvent(),
            box_value(Input::PointerEventHandler([this](auto&&, Input::PointerRoutedEventArgs const& event) {
                HoverVisualizationAt(event.GetCurrentPoint(VisualizationCanvas()).Position());
            })), true);
        SunburstCenterButton().PointerExited([this](auto&&, auto&&) {
            SetHoveredVisualizationNode(UINT32_MAX, false);
        });
        VisualizationCanvas().DoubleTapped([this](auto&&, Input::DoubleTappedRoutedEventArgs const& event) {
            if (!m_primaryPress) return;
            auto point = event.GetPosition(VisualizationCanvas());
            CancelPendingGather(HitVisualization(point.X, point.Y));
            SelectVisualizationItem(point.X, point.Y, true);
            event.Handled(true);
        });
        VisualizationCanvas().KeyDown([this](auto&&, Input::KeyRoutedEventArgs const& event) {
            HandleVisualizationKey(event);
        });
        // A press focuses the chart, as F6 does, so its keys follow a click;
        // the canvas is not a control, which a press focuses.
        VisualizationCanvas().AddHandler(UIElement::PointerPressedEvent(),
            box_value(Input::PointerEventHandler([this](auto&&, auto&&) {
                m_chartPointerPressed = true;
                VisualizationCanvas().Focus(FocusState::Pointer);
            })), true);
        // At the release of a press on the chart, which is not a control,
        // WinUI moves pointer focus to the ScrollViewer that holds it, where
        // no chart key works; the chart keeps the focus its press gave it.
        VisualizationCanvas().LosingFocus([this](auto&&, Input::LosingFocusEventArgs const& args) {
            if (args.FocusState() != FocusState::Pointer) return;
            auto next = args.NewFocusedElement();
            for (auto parent = VisualTreeHelper::GetParent(VisualizationCanvas()); next && parent;
                 parent = VisualTreeHelper::GetParent(parent))
            {
                if (parent == next) { args.TryCancel(); return; }
            }
        });
        VisualizationCanvas().AddHandler(UIElement::PointerReleasedEvent(),
            box_value(Input::PointerEventHandler([this](auto&&, auto&&) { m_chartPointerPressed = false; })), true);
        VisualizationCanvas().AddHandler(UIElement::PointerCaptureLostEvent(),
            box_value(Input::PointerEventHandler([this](auto&&, auto&&) { m_chartPointerPressed = false; })), true);
        VisualizationCanvas().GotFocus([this](auto&&, auto&&) {
            m_visualizationFocused = true;
            PaintMapFocus();
            ShowFocusedChartDetails();
        });
        VisualizationCanvas().LostFocus([this](auto&&, auto&&) {
            m_visualizationFocused = false;
            PaintMapFocus();
            if (TreemapActive() && m_hoveredNode == UINT32_MAX) SetHoveredVisualizationNode(UINT32_MAX, false);
        });
        m_mapSurface = std::make_unique<diskit::paint::MapSurface>(VisualizationCanvas(), 3);
        m_mapSurface->Lost = [this] { RecoverMapPaint(); };
        MapPaintRetryButton().Click([this](auto&&, auto&&) {
            if (m_mapRetryTimer) m_mapRetryTimer.Stop();
            m_mapRecoveries = 0;
            PaintMap();
        });
        VisualizationCanvas().Loaded([this](auto&&, auto&&) {
            auto root = VisualizationCanvas().XamlRoot();
            if (m_mapScaleObserved || !root) return;
            m_mapScaleObserved = true;
            // A new monitor scale repaints the same layout at its pixel density.
            root.Changed([this](auto const& changed, auto&&) {
                if (m_mapSurface && std::abs(changed.RasterizationScale() - m_mapSurface->Scale()) > 0.001) PaintMap();
            });
        });
        RootLayout().ActualThemeChanged([this](auto&&, auto&&) {
            DrawVisualization();
            if (m_rankedHoverPainted) UpdateRankedHover(m_hoveredNode, true);
            ApplyGatheredRowEmphasis();
        });
        AggregateCloseButton().Click([this](auto&&, auto&&) { CloseAggregateList(); });
        // Escape in the Results list closes an open member page, as in the
        // chart; with none and no scan to cancel, it unselects.
        RightPane().KeyDown([this](auto&&, Input::KeyRoutedEventArgs const& event) {
            if (event.Key() != Windows::System::VirtualKey::Escape) return;
            if (MemberPageOpen()) CloseAggregateList();
            else if (!CancelButton().IsEnabled() && m_selectedNode != UINT32_MAX && FocusWithin(RankedList()))
                ClearRankedSelection();
            else return;
            event.Handled(true);
        });
        AggregatePreviousButton().Click([this](auto&&, auto&&) {
            if (m_session) du_frontend_aggregate_page(m_session, m_aggregatePage.id, m_aggregatePage.page - 1);
        });
        AggregateNextButton().Click([this](auto&&, auto&&) {
            if (m_session) du_frontend_aggregate_page(m_session, m_aggregatePage.id, m_aggregatePage.page + 1);
        });
        // In the narrow Treemap column the member page's buttons kept their
        // room and its page text had none (at 480 DIPs); text that
        // does not fit between them takes the bar's second row and wraps.
        // The choice reads the bar's width and the controls'
        // natural widths, which the text's row does not change, so it
        // settles at once (no cycle).
        auto pageRow = [this](auto&&...) {
            auto bar = AggregateBar();
            double available = bar.ActualWidth();
            if (available <= 0) return;
            auto text = AggregatePageText();
            double needed = bar.ColumnSpacing() * 3;
            for (FrameworkElement element : { FrameworkElement(AggregateCloseButton()), FrameworkElement(text),
                     FrameworkElement(AggregatePreviousButton()), FrameworkElement(AggregateNextButton()) })
            {
                if (element.Visibility() != Visibility::Visible) continue;
                element.Measure({ std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity() });
                needed += element.DesiredSize().Width;
            }
            bool below = needed > available;
            Grid::SetRow(text, below ? 1 : 0);
            Grid::SetColumn(text, below ? 0 : 1);
            Grid::SetColumnSpan(text, below ? 4 : 1);
            // Below, it wraps between words (Wrap had broken a Russian word at 225%).
            text.TextWrapping(below ? TextWrapping::WrapWholeWords : TextWrapping::NoWrap);
            bar.RowSpacing(below ? 4.0 : 0.0);
        };
        AggregateBar().SizeChanged(pageRow);
        AggregateCloseButton().SizeChanged(pageRow);
        AggregatePageText().RegisterPropertyChangedCallback(TextBlock::TextProperty(), pageRow);
        CapacityPanel().SizeChanged([this](auto&&, auto&&) { LayoutCapacityLegend(); });
        // The Results commands reflow when the row's width or a command's
        // size or visibility changes (labels, text size, Volumes, the metric).
        ResultCommandFrame().SizeChanged([this](auto&&, auto&&) { LayoutResultCommands(); });
        for (auto const& child : ResultCommandBar().Children())
        {
            auto element = child.as<FrameworkElement>();
            element.SizeChanged([this](auto&&, auto&&) { LayoutResultCommands(); });
            element.RegisterPropertyChangedCallback(UIElement::VisibilityProperty(),
                [this](auto&&, auto&&) { LayoutResultCommands(); });
        }
        // Ranked Items' selectors, the Gathered header and actions and the File
        // Types header wrap when their width, a control's size or visibility,
        // or a selection changes.
        for (auto const& row : { RankedHeader(), GatheredHeader(), GatheredActions(), WorkspaceTypesHeader() })
        {
            auto restack = [weak = winrt::make_weak(row)](auto&&...) {
                if (auto grid = weak.get()) StackWhenNarrow(grid);
            };
            row.SizeChanged(restack);
            for (auto const& child : row.Children())
            {
                auto element = child.as<FrameworkElement>();
                element.SizeChanged(restack);
                element.RegisterPropertyChangedCallback(UIElement::VisibilityProperty(), restack);
                if (auto box = element.try_as<ComboBox>()) box.SelectionChanged(restack);
            }
        }
        // Clear's label wraps rather than run past a File Types pane narrower
        // than it: in German at 225% text it had been cut. Its room
        // is the header's column less the header's spacing before Clear, not
        // the header: the column's StackPanel arranges the header at its
        // desired width, which Clear sets, so a MaxWidth following the header
        // never fell below Clear's own width. The column's width
        // follows the pane, not Clear, so this feeds nothing back.
        WorkspaceTypesTop().SizeChanged([this](auto&&, Microsoft::UI::Xaml::SizeChangedEventArgs const& args) {
            // A collapsed pane (the compact Tree tab) keeps the last width.
            double room = args.NewSize().Width - WorkspaceTypesHeader().ColumnSpacing();
            if (room > 0) WorkspaceTypesClearButton().MaxWidth(room);
        });
        // The right column's sizes follow its height and its panes' controls.
        auto resize = [this](auto&&...) { ApplyRightColumnSizes(); };
        RightColumn().SizeChanged(resize);
        for (FrameworkElement element : { FrameworkElement(RankedHeader()), FrameworkElement(AggregateBar()),
                 FrameworkElement(RankedSelectionSummary()), FrameworkElement(ModeSelector()), FrameworkElement(SortSelector()),
                 FrameworkElement(GatheredHeader()), FrameworkElement(GatheredStatusText()), FrameworkElement(GatheredErrorText()),
                 FrameworkElement(GatheredProgress()), FrameworkElement(GatheredActions()), FrameworkElement(GatheredCancelButton()) })
        {
            element.SizeChanged(resize);
            element.RegisterPropertyChangedCallback(UIElement::VisibilityProperty(), resize);
        }
        // A stale cause can name a long path; the status keeps room for the
        // rest of the row and trims, with the whole cause in its tooltip.
        ResultStatusBar().SizeChanged([this](auto&&, Microsoft::UI::Xaml::SizeChangedEventArgs const& args) {
            StateText().MaxWidth(args.NewSize().Width * 0.6);
        });
        StartMemoryPressureMonitor();
        PopulateVolumes();
        ApplyWorkspaceLayout();
    }

    MainWindow::~MainWindow()
    {
        // No pressure signal reaches the session once teardown begins.
        StopMemoryPressureMonitor();
        // Destroying the session synchronizes its callbacks before the tree
        // workspace's delivery context is released.
        du_frontend_destroy(std::exchange(m_session, nullptr));
        // Detaching presents nothing: the window's XAML is already released,
        // and a tree rebuild here throws out of this destructor (abort()).
        m_treeWorkspace->Changed = nullptr;
        m_treeWorkspace->Invalidated = nullptr;
        m_treeWorkspace->TypesChanged = nullptr;
        m_treeWorkspace->Attach(nullptr);
        m_bridgeContext.reset();
    }

    void MainWindow::ConfigureFlowDirection(bool rtl)
    {
        RootLayout().FlowDirection(rtl ? FlowDirection::RightToLeft : FlowDirection::LeftToRight);
        // Arrows are not mirrored glyphs: Back points the way the layout reads back.
        BackButton().Content(box_value(hstring{ rtl ? L"\x2192" : L"\x2190" }));
        ForwardButton().Content(box_value(hstring{ rtl ? L"\x2190" : L"\x2192" }));
    }

    std::string MainWindow::Utf8(std::wstring const& value)
    {
        if (value.empty()) return {};
        int count = WideCharToMultiByte(CP_UTF8, 0, value.data(), static_cast<int>(value.size()), nullptr, 0, nullptr, nullptr);
        std::string result(static_cast<size_t>(count), '\0');
        WideCharToMultiByte(CP_UTF8, 0, value.data(), static_cast<int>(value.size()), result.data(), count, nullptr, nullptr);
        return result;
    }

    std::optional<std::string> MainWindow::PathUtf8(std::wstring const& value)
    {
        if (value.empty()) return std::string{};
        // With valid arguments, the only failure is an unpaired surrogate
        // (ERROR_NO_UNICODE_TRANSLATION); any failure refuses the path.
        int count = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value.data(), static_cast<int>(value.size()),
            nullptr, 0, nullptr, nullptr);
        if (count <= 0) return std::nullopt;
        std::string result(static_cast<size_t>(count), '\0');
        if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value.data(), static_cast<int>(value.size()),
                result.data(), count, nullptr, nullptr) != count)
        {
            return std::nullopt;
        }
        return result;
    }

#if defined DISKIT_PROFILE_DIAGNOSTICS || defined DISKIT_WORKSPACE_BENCHMARK
    DWORD MainWindow::WriteDiagnosticFile(
        std::wstring const& destination, std::string const& bytes, bool publish, std::wstring& failure)
    {
        auto quoted = [](std::wstring const& path) { return L"“" + path + L"”"; };
        auto lastError = [] { DWORD error = GetLastError(); return error ? error : ERROR_GEN_FAILURE; };
        std::wstring path = publish ? destination + L".tmp" : destination;
        // A receipt is a new file only: never replace an existing file or
        // follow a reparse point planted at its path.
        HANDLE file = publish
            ? CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr)
            : CreateFileW(path.c_str(), GENERIC_WRITE, FILE_SHARE_READ, nullptr, CREATE_NEW,
                FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
        DWORD error = ERROR_SUCCESS;
        std::wstring step;
        if (file == INVALID_HANDLE_VALUE)
        {
            error = lastError();
            failure = L"Creating " + quoted(path) + L" failed with Windows error " + std::to_wstring(error) +
                L" (" + std::wstring(hresult_error(HRESULT_FROM_WIN32(error)).message()) + L")";
            return error;
        }
        DWORD size = static_cast<DWORD>(bytes.size());
        DWORD written{};
        if (!WriteFile(file, bytes.data(), size, &written, nullptr))
        {
            error = lastError();
            step = L"Writing " + quoted(path);
        }
        else if (written != size)
        {
            error = ERROR_WRITE_FAULT;
            step = L"Writing " + quoted(path) + L" stopped after " + std::to_wstring(written) + L" of " +
                std::to_wstring(size) + L" bytes and";
        }
        else if (!publish && !FlushFileBuffers(file))
        {
            error = lastError();
            step = L"Flushing " + quoted(path);
        }
        if (!CloseHandle(file) && error == ERROR_SUCCESS)
        {
            error = lastError();
            step = L"Closing " + quoted(path);
        }
        // A reader holding the destination open, even one sharing
        // delete, refuses the replace with error 5 until it closes the file;
        // the replace is retried while it reads.
        // simplified: retried on the calling (UI) thread for up to 500 ms.
        // Ceiling: a reader holding the file longer still ends the run, and
        // the window waits meanwhile; the upgrade renames with POSIX
        // semantics (FileRenameInfoEx), which replaces a file open with
        // delete sharing at once.
        ULONGLONG deadline = GetTickCount64() + 500;
        while (error == ERROR_SUCCESS && publish &&
            !MoveFileExW(path.c_str(), destination.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
        {
            error = lastError();
            if ((error == ERROR_ACCESS_DENIED || error == ERROR_SHARING_VIOLATION) && GetTickCount64() < deadline)
            {
                error = ERROR_SUCCESS;
                Sleep(10);
            }
            else step = L"Replacing " + quoted(destination) + L" with " + quoted(path);
        }
        if (error == ERROR_SUCCESS) return ERROR_SUCCESS;
        failure = step + L" failed with Windows error " + std::to_wstring(error) + L" (" +
            std::wstring(hresult_error(HRESULT_FROM_WIN32(error)).message()) + L")";
        // The file this call created is incomplete or unpublished.
        if (!DeleteFileW(path.c_str()))
        {
            DWORD left = lastError();
            failure += L"; deleting " + quoted(path) + L" also failed with Windows error " + std::to_wstring(left) +
                L" (" + std::wstring(hresult_error(HRESULT_FROM_WIN32(left)).message()) + L")";
        }
        return error;
    }

    void MainWindow::ReportDiagnosticFailure(std::wstring const& message)
    {
        std::wstring line = L"diskit: " + message + L"\n";
        OutputDebugStringW(line.c_str());
        // A driver that redirected standard error reads it there; a process
        // started without one has only the debugger line above.
        HANDLE standardError = GetStdHandle(STD_ERROR_HANDLE);
        if (standardError && standardError != INVALID_HANDLE_VALUE)
        {
            auto encoded = Utf8(line);
            DWORD written{};
            if (!WriteFile(standardError, encoded.data(), static_cast<DWORD>(encoded.size()), &written, nullptr))
            {
                OutputDebugStringW(L"diskit: the line above could not be written to standard error.\n");
            }
        }
    }
#endif

#ifdef DISKIT_PROFILE_DIAGNOSTICS
    void MainWindow::ConfigureProfileEvidence(std::wstring const& path)
    {
        m_profileEvidence = path;
    }
#endif

    void MainWindow::StartScan(
        std::wstring const& path,
        bool useMFT,
        uint32_t maximumMFTReadSize,
        bool reuseMFTReadBuffer,
        bool avoidCommonMFTAttributeCopy,
        bool useContiguousMFTDisplayNameDecoding,
        bool collectMFTTreeStoreAttribution,
        bool useSingleProbeNameInterning,
        bool collectMFTEdgeAttribution,
        bool repeatOptions)
    {
        if (!m_session || path.empty()) return;
        // Every start route passes here. An ordinary root that is not valid
        // UTF-16 is refused before the current scan is replaced; an MFT root
        // goes to the bridge as UTF-16, unchanged.
        auto encoded = useMFT ? std::optional<std::string>(std::string{}) : PathUtf8(path);
        if (!encoded)
        {
            auto message = ps::Text("operation.invalid-name");
            if (m_showingOverview) ShowOverviewNotice(InfoBarSeverity::Error, message);
            else StateText().Text(message);
            return;
        }
        // A click still waiting holds a node number of the scan this start
        // replaces.
        CancelPendingGather();
        m_useMFT = useMFT;
        m_maximumMFTReadSize = maximumMFTReadSize;
        m_reuseMFTReadBuffer = reuseMFTReadBuffer;
        m_avoidCommonMFTAttributeCopy = avoidCommonMFTAttributeCopy;
        m_useContiguousMFTDisplayNameDecoding =
            useContiguousMFTDisplayNameDecoding;
        m_collectMFTTreeStoreAttribution =
            collectMFTTreeStoreAttribution;
        m_useSingleProbeNameInterning =
            useSingleProbeNameInterning;
        m_collectMFTEdgeAttribution = collectMFTEdgeAttribution;
#ifdef DISKIT_PROFILE_DIAGNOSTICS
        m_profileEvidenceWritten = false;
#endif
        m_profileStartCounter = ProfileCounter();
        m_profileFirstChartCounter = 0;
        if (m_bridgeContext)
        {
            std::lock_guard lock(m_bridgeContext->pendingLock);
            m_bridgeContext->completeArrivedCounter = 0;
            m_bridgeContext->staleArrivedCounter = 0;
        }
        // A new target must not show the previous scan's chart while its first
        // snapshot is on the way; a rescan in place keeps it until then.
        bool newTarget = m_showingOverview || path != m_rootPath;
        m_showingOverview = false;
        if (newTarget)
        {
            m_visualizationItems.clear();
            m_visualizationInitialized = false;
            m_centerName.clear();
            m_centerBytes = 0;
            DrawVisualization();
        }
        OverviewLayout().Visibility(Visibility::Collapsed);
        ResultsLayout().Visibility(Visibility::Visible);
        SetCommandEnabled(VolumesButton(), false);
        m_rootPath = path;
        m_breadcrumbs.clear();
        BreadcrumbText().Text(path);
        Automation::AutomationProperties::SetName(
            BreadcrumbText(), ps::Format("navigation.breadcrumb-accessible", { { L"path", path } }));
        // The shared scan lifecycle decides when Rescan is available.
        SetCommandEnabled(RescanButton(), false);
        m_capacity.reset();
        m_aggregatePage = {};
        UpdateCapacityPresentation();
        SetHoveredVisualizationNode(UINT32_MAX, false);
        // The rows and the member page bar leave here.
        PassFocusToChartButton(RankedList());
        PassFocusToChartButton(FileTypeList());
        PassFocusToChartButton(AggregateBar());
        m_rankedRows.clear();
        m_rankedSnapshot = nullptr;
        m_rankedListInitialized = false;
        m_fileTypeRows.clear();
        m_selectedFileType.clear();
        m_fileTypeListInitialized = false;
        m_fileTypeMode = false;
        m_applyingSnapshot = true;
        ModeSelector().SelectedIndex(0);
        m_applyingSnapshot = false;
        RankedList().Visibility(Visibility::Visible);
        FileTypeList().Visibility(Visibility::Collapsed);
        UpdateAggregateControls();
        RankedList().Items().Clear();
        RankedList().Items().Append(box_value(ps::Text("status.progressive")));
        if (useMFT)
        {
            OverviewFollowLinksToggle().IsOn(false);
            OverviewCrossVolumesToggle().IsOn(false);
        }
        if (!repeatOptions)
        {
            m_followLinks = OverviewFollowLinksToggle().IsOn();
            m_crossVolumes = OverviewCrossVolumesToggle().IsOn();
        }
        if (useMFT)
        {
            du_frontend_start_mft_with_options(
                m_session,
                path.c_str(),
                maximumMFTReadSize,
                reuseMFTReadBuffer,
                avoidCommonMFTAttributeCopy,
                useContiguousMFTDisplayNameDecoding,
                collectMFTTreeStoreAttribution,
                useSingleProbeNameInterning,
                collectMFTEdgeAttribution);
        }
        else
        {
            du_frontend_start(
                m_session, encoded->c_str(), m_followLinks, m_crossVolumes);
        }
    }

    // Elevation starts only from the person's MFT request. The elevated
    // window receives the target and an explicit UI language, nothing else.
    DWORD MainWindow::StartElevatedMFTScan(std::wstring const& path)
    {
        // The app is long-path aware, so its path can exceed MAX_PATH: the
        // buffer grows while Windows reports truncation, and a truncated path
        // is never launched.
        std::wstring executable(MAX_PATH + 1, L'\0');
        for (;;)
        {
            DWORD length = GetModuleFileNameW(
                nullptr, executable.data(), static_cast<DWORD>(executable.size()));
            if (length == 0) return GetLastError();
            if (length < executable.size())
            {
                executable.resize(length);
                break;
            }
            DWORD error = GetLastError();
            if (error != ERROR_INSUFFICIENT_BUFFER)
            {
                return error == ERROR_SUCCESS ? ERROR_INSUFFICIENT_BUFFER : error;
            }
            // 32,767 characters and the terminator are the longest Windows path.
            if (executable.size() >= 32'768) return ERROR_INSUFFICIENT_BUFFER;
            executable.resize((std::min)(executable.size() * 2, size_t{ 32'768 }));
        }
        std::wstring executableDirectory(executable);
        auto separator = executableDirectory.find_last_of(L"\\/");
        if (separator != std::wstring::npos)
        {
            executableDirectory.resize(separator);
        }
        auto quoteArgument = [](std::wstring const& value) {
            std::wstring quoted = L"\"";
            size_t backslashes = 0;
            for (wchar_t character : value)
            {
                if (character == L'\\')
                {
                    ++backslashes;
                }
                else if (character == L'"')
                {
                    quoted.append(backslashes * 2 + 1, L'\\');
                    quoted += character;
                    backslashes = 0;
                }
                else
                {
                    quoted.append(backslashes, L'\\');
                    backslashes = 0;
                    quoted += character;
                }
            }
            quoted.append(backslashes * 2, L'\\');
            quoted += L'"';
            return quoted;
        };
        std::wstring arguments = L"--mft-scan " + quoteArgument(path);
        // The administrator window keeps an explicitly chosen UI language.
        if (!ps::LanguageOverride().empty())
        {
            arguments += L" --language " + quoteArgument(ps::LanguageOverride());
        }
        SHELLEXECUTEINFOW execute{ sizeof(execute) };
        execute.fMask = SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI;
        execute.lpVerb = L"runas";
        execute.lpFile = executable.c_str();
        execute.lpParameters = arguments.c_str();
        execute.lpDirectory = executableDirectory.c_str();
        execute.nShow = SW_SHOWNORMAL;
        return ShellExecuteExW(&execute) ? ERROR_SUCCESS : GetLastError();
    }

    // An MFT scan needs administrator access. An elevated window scans in
    // place; otherwise Windows asks, and the scan opens in a new elevated
    // window. A declined prompt leaves this window as it was.
    void MainWindow::RequestMFTScan(std::wstring const& path)
    {
        if (m_elevationPending) return;
        HideOverviewNotice();
        if (ProcessIsElevated())
        {
            StartScan(path, true);
            return;
        }
        // The prompt is answered on its own thread so this window keeps
        // responding; the outcome returns to the UI thread.
        m_elevationPending = true;
        ShowOverviewNotice(
            InfoBarSeverity::Informational,
            ps::Format("mft.waiting-approval", { { L"path", path } }));
        auto dispatcher = Microsoft::UI::Dispatching::DispatcherQueue::GetForCurrentThread();
        try
        {
            std::thread([weak = get_weak(), dispatcher, path] {
                // Every outcome, a thrown one included, reaches the window.
                DWORD result = ERROR_SUCCESS;
                try
                {
                    WorkerApartment apartment;
                    result = StartElevatedMFTScan(path);
                }
                catch (...)
                {
                    result = WindowsErrorCode(CaughtFailure());
                }
                try
                {
                    dispatcher.TryEnqueue([weak, path, result] {
                        if (auto self = weak.get()) self->ReportElevatedMFTRequest(path, result);
                    });
                }
                catch (...)
                {
                    // simplified: an outcome that cannot even be posted (out
                    // of memory) leaves MFT requests waiting until restart;
                    // the upgrade path is a completion allocated before start.
                    OutputDebugStringW(L"diskit: the MFT request outcome could not be posted; MFT requests stay waiting until diskit restarts.\n");
                }
            }).detach();
        }
        catch (...)
        {
            // No prompt opened, so the request can be made again.
            ReportElevatedMFTRequest(path, WindowsErrorCode(CaughtFailure()));
        }
    }

    void MainWindow::ReportElevatedMFTRequest(std::wstring const& path, DWORD result)
    {
        m_elevationPending = false;
        if (result == ERROR_SUCCESS)
        {
            ShowOverviewNotice(
                InfoBarSeverity::Informational,
                ps::Format("mft.opens-elevated", { { L"path", path } }));
        }
        else if (result == ERROR_CANCELLED)
        {
            ShowOverviewNotice(InfoBarSeverity::Warning, ps::Text("mft.declined"));
        }
        else
        {
            ShowOverviewNotice(
                InfoBarSeverity::Error,
                ps::Format("mft.start-failed", { { L"code", std::to_wstring(result) } }));
        }
    }

    void MainWindow::ShowOverviewNotice(InfoBarSeverity severity, std::wstring const& message, bool retryVolumes)
    {
        OverviewNotice().Severity(severity);
        OverviewNotice().Message(message);
        Button retry{ nullptr };
        if (retryVolumes)
        {
            retry = Button();
            retry.Content(box_value(ps::Text("overview.volumes-retry")));
            retry.Click([this](auto&&, auto&&) {
                HideOverviewNotice();
                PopulateVolumes();
                FocusOverviewFolder();
            });
        }
        OverviewNotice().ActionButton(retry);
        OverviewNotice().Visibility(Visibility::Visible);
        OverviewNotice().IsOpen(true);
        LocalizeNotice(OverviewNotice());
    }

    // WinUI names an InfoBar's severity icon and close button from its own
    // resources, in the Windows display language rather than the chosen one,
    // and renames the icon whenever the severity changes, so this runs after
    // each change. The app shows no Success notices.
    void MainWindow::LocalizeNotice(InfoBar const& notice)
    {
        notice.ApplyTemplate();
        if (auto icon = FindTemplatePart(notice, L"StandardIcon"))
        {
            auto severity = notice.Severity();
            Automation::AutomationProperties::SetName(icon, ps::Text(
                severity == InfoBarSeverity::Error ? "notice.icon.error"
                : severity == InfoBarSeverity::Warning ? "notice.icon.warning"
                : "notice.icon.informational"));
        }
        if (auto close = FindTemplatePart(notice, L"CloseButton"))
        {
            Automation::AutomationProperties::SetName(close, ps::Text("notice.close"));
            ToolTipService::SetToolTip(close, box_value(ps::Text("notice.close")));
        }
    }

    void MainWindow::HideOverviewNotice()
    {
        OverviewNotice().IsOpen(false);
        OverviewNotice().Visibility(Visibility::Collapsed);
    }

    void MainWindow::ChooseFolder(bool mft)
    {
        // The dialog is modal to this window, and a click that arrives while
        // it opens does not open a second one.
        if (m_choosingFolder || (mft && m_elevationPending)) return;
        HideOverviewNotice();
        std::wstring path;
        m_choosingFolder = true;
        try
        {
            HWND owner{};
            auto nativeWindow = this->try_as<::IWindowNative>();
            if (!nativeWindow) throw hresult_no_interface();
            check_hresult(nativeWindow->get_WindowHandle(&owner));
            com_ptr<IFileOpenDialog> dialog;
            check_hresult(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(dialog.put())));
            DWORD options{};
            check_hresult(dialog->GetOptions(&options));
            check_hresult(dialog->SetOptions(options | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM));
            HRESULT shown = dialog->Show(owner);
            if (shown != HRESULT_FROM_WIN32(ERROR_CANCELLED))
            {
                check_hresult(shown);
                com_ptr<IShellItem> item;
                check_hresult(dialog->GetResult(item.put()));
                PWSTR rawPath{};
                check_hresult(item->GetDisplayName(SIGDN_FILESYSPATH, &rawPath));
                path = rawPath;
                CoTaskMemFree(rawPath);
            }
        }
        catch (hresult_error const& error)
        {
            m_choosingFolder = false;
            auto message = ps::Format("error.details", {
                { L"message", ps::Text("notice.action-failed") },
                { L"detail", std::wstring(error.message()) } });
            if (m_showingOverview) ShowOverviewNotice(InfoBarSeverity::Error, message);
            else StateText().Text(message);
            return;
        }
        m_choosingFolder = false;
        if (path.empty()) return;
        if (!mft)
        {
            StartScan(path);
            return;
        }
        auto target = MFTScanTarget(path);
        if (target.empty())
        {
            ShowOverviewNotice(
                InfoBarSeverity::Warning,
                ps::Format("mft.not-ntfs", { { L"path", path } }));
            return;
        }
        RequestMFTScan(target);
    }

    winrt::fire_and_forget MainWindow::ScanDroppedFolder(DragEventArgs args)
    {
        namespace DataTransfer = winrt::Windows::ApplicationModel::DataTransfer;
        auto view = args.DataView();
        if (!view.Contains(DataTransfer::StandardDataFormats::StorageItems())) co_return;
        auto weak = get_weak();
        auto deferral = args.GetDeferral();
        winrt::Windows::Foundation::Collections::IVectorView<winrt::Windows::Storage::IStorageItem> items{ nullptr };
        std::optional<std::wstring> failure;
        try
        {
            items = co_await view.GetStorageItemsAsync();
        }
        catch (hresult_error const& error)
        {
            failure = std::wstring(error.message());
        }
        deferral.Complete();
        auto self = weak.get();
        if (!self) co_return;
        if (failure)
        {
            auto message = ps::Format("error.details", {
                { L"message", ps::Text("notice.action-failed") }, { L"detail", *failure } });
            if (m_showingOverview) ShowOverviewNotice(InfoBarSeverity::Error, message);
            else StateText().Text(message);
            co_return;
        }
        // One folder with a file-system path; files, several items and
        // virtual folders are not scan targets.
        if (m_gatherRunning || m_choosingFolder || items.Size() != 1 ||
            !items.GetAt(0).IsOfType(winrt::Windows::Storage::StorageItemTypes::Folder))
        {
            co_return;
        }
        std::wstring path{ items.GetAt(0).Path() };
        if (path.empty()) co_return;
        HideOverviewNotice();
        StartScan(path);
    }

    void MainWindow::ShowOverview()
    {
        if (m_scanActive) return;
        if (m_gatherRunning) return;
        ReleaseScan();
        HideOverviewNotice();
        PopulateVolumes();
        m_showingOverview = true;
        // The overview has no results to gather (D19 decision).
        GatherModeButton().IsEnabled(false);
        ResultsLayout().Visibility(Visibility::Collapsed);
        OverviewLayout().Visibility(Visibility::Visible);
        FocusOverviewFolder();
    }

    // An administrator window sets no focus (D22 decision).
    void MainWindow::FocusOverviewFolder()
    {
        if (!Elevated()) OverviewFolderButton().Focus(FocusState::Programmatic);
    }

    // WinUI moves focus from a control that turns disabled or leaves the window
    // to another one, which a repeated Enter or Space would press: from Parent
    // to Volumes, where it releases the results, from Open to Gather Items,
    // whose mode it turns on, or from a list row to Scan Folder, where it opens
    // the folder chooser. It goes to the shown chart's button instead, which
    // stays on when pressed; on the chart those keys would open or gather an
    // item.
    void MainWindow::PassFocusToChartButton(UIElement const& leaving)
    {
        if (!FocusWithin(leaving)) return;
        auto focused = Input::FocusManager::GetFocusedElement(leaving.XamlRoot()).try_as<Control>();
        (TreemapActive() ? TreemapButton() : SunburstButton())
            .Focus(focused ? focused.FocusState() : FocusState::Programmatic);
    }

    void MainWindow::SetCommandEnabled(Control const& button, bool enabled)
    {
        if (!enabled) PassFocusToChartButton(button);
        button.IsEnabled(enabled);
    }

    // Volumes releases the scan: nothing is
    // monitored while it shows, so a scan started there asks for current
    // data. The new lifetime publishes its empty state at once.
    void MainWindow::ReleaseScan()
    {
        if (!m_session) return;
        // Retained node IDs belong to the released scan.
        CancelPendingGather();
        // Prompt numbers restart with the replacement's coordinator, so the
        // released lifetime's prompt and dialog must not answer or suppress one.
        m_gatherPrompt = 0;
        m_gatherPromptPending = 0;
        m_gatherChoice.clear();
        if (auto dialog = std::exchange(m_gatherDialog, nullptr)) dialog.Hide();
        ++m_chartInspection;
        m_selectionActions.reset();
        // The bridge needs the old context until the replacement returns;
        // work it already queued keeps it and is dropped.
        auto previous = std::exchange(m_bridgeContext, MakeBridgeContext());
        m_treeWorkspace->Attach(nullptr);
        m_session = du_frontend_create_replacing(
            std::exchange(m_session, nullptr), &MainWindow::SnapshotCallback, m_bridgeContext.get());
        m_treeWorkspace->Attach(m_session);
    }

    MainWindow::OverviewQuery::~OverviewQuery()
    {
        if (homeIcon) DestroyIcon(homeIcon);
        for (auto const& volume : volumes)
        {
            if (volume.icon) DestroyIcon(volume.icon);
        }
    }

    void MainWindow::PopulateVolumes()
    {
        // A request made while a query runs is answered by a fresh query
        // when that one returns; its stale result is dropped.
        ++m_overviewGeneration;
        if (m_overviewQueryActive) return;
        m_overviewQueryActive = true;

        // The profile is a folder scan target even if drive enumeration fails.
        PWSTR rawHome{};
        const HRESULT homeResult = SHGetKnownFolderPath(FOLDERID_Profile, KF_FLAG_DONT_VERIFY, nullptr, &rawHome);
        std::wstring home = SUCCEEDED(homeResult) && rawHome ? rawHome : L"";
        CoTaskMemFree(rawHome);
        // Volume information, free space, media and icons can each wait on a
        // slow or disconnected drive, so none of them runs on the UI thread.
        auto dispatcher = Microsoft::UI::Dispatching::DispatcherQueue::GetForCurrentThread();
        try
        {
            std::thread([weak = get_weak(), dispatcher, home,
                            generation = m_overviewGeneration] {
                // A thrown query reaches the window as its failure, no query.
                std::shared_ptr<OverviewQuery> query;
                HRESULT failure = S_OK;
                try
                {
                    WorkerApartment apartment;
                    query = QueryOverview(home);
                }
                catch (...)
                {
                    failure = CaughtFailure();
                }
                try
                {
                    dispatcher.TryEnqueue([weak, query, failure, generation] {
                        if (auto self = weak.get()) self->FinishOverviewQuery(query.get(), failure, generation);
                    });
                }
                catch (...)
                {
                    // simplified: a result that cannot even be posted (out of
                    // memory) leaves Volumes unlisted until restart; the
                    // upgrade path is a completion allocated before start.
                    OutputDebugStringW(L"diskit: a volume query result could not be posted; volumes stay unlisted until diskit restarts.\n");
                }
            }).detach();
        }
        catch (...)
        {
            // Nothing runs, so the next request starts a fresh query.
            m_overviewQueryActive = false;
            ShowVolumesUnavailable(CaughtFailure());
        }
    }

    // Try Again asks again, as does the next return to Volumes, as the message
    // says.
    void MainWindow::ShowVolumesUnavailable(HRESULT failure)
    {
        std::wstring reason(hresult_error(failure).message());
        // The message ends the reason with its own full stop.
        while (!reason.empty() && (reason.back() == L'.' || std::iswspace(reason.back()))) reason.pop_back();
        ShowOverviewNotice(
            InfoBarSeverity::Error,
            ps::Format("overview.volumes-unavailable", { { L"reason", reason } }),
            true);
    }

    HRESULT MainWindow::CaughtFailure() noexcept
    {
        try
        {
            throw;
        }
        catch (std::system_error const& failure)
        {
            // std::thread reports a start failure as
            // resource_unavailable_try_again without the system's error.
            // simplified: that is presented as out of memory, CreateThread's
            // usual cause.
            if (failure.code() == std::errc::resource_unavailable_try_again) return E_OUTOFMEMORY;
            return to_hresult();
        }
        catch (hresult_error const& failure)
        {
            return failure.code();
        }
        catch (std::exception const&)
        {
            return to_hresult();
        }
        catch (...)
        {
            return E_UNEXPECTED;
        }
    }

    std::shared_ptr<MainWindow::OverviewQuery> MainWindow::QueryOverview(
        std::wstring const& home)
    {
        auto query = std::make_shared<OverviewQuery>();
        query->home = home;
        if (!home.empty())
        {
            query->homeMFT = MFTScanTarget(home);
            query->homeIcon = ShellIconHandle(home);
        }
        // A drive mounted between the size and fill calls makes the fill call
        // report the larger size instead of filling: grow and ask again.
        // simplified: a list still growing after four fills is reported as an
        // enumeration failure; its notice's Try Again asks again.
        std::vector<wchar_t> roots;
        DWORD length = GetLogicalDriveStringsW(0, nullptr);
        for (int fills = 0; length != 0 && length >= roots.size() && fills < 4; ++fills)
        {
            roots.assign(static_cast<size_t>(length) + 1, L'\0');
            length = GetLogicalDriveStringsW(static_cast<DWORD>(roots.size()), roots.data());
        }
        if (length == 0 || length >= roots.size())
        {
            query->enumerationFailed = true;
            return query;
        }
        // Only the returned length is walked; the buffer ends in zeros past it.
        for (size_t offset = 0; offset < length && roots[offset]; offset += wcslen(&roots[offset]) + 1)
        {
            wchar_t const* cursor = &roots[offset];
            UINT driveType = GetDriveTypeW(cursor);
            if (driveType != DRIVE_FIXED &&
                driveType != DRIVE_REMOVABLE &&
                driveType != DRIVE_REMOTE)
            {
                continue;
            }

            wchar_t label[MAX_PATH + 1]{};
            wchar_t filesystem[MAX_PATH + 1]{};
            if (!GetVolumeInformationW(
                    cursor, label, static_cast<DWORD>(std::size(label)),
                    nullptr, nullptr, nullptr,
                    filesystem, static_cast<DWORD>(std::size(filesystem))))
            {
                continue;
            }

            // A volume whose free space cannot be read is still listed; the
            // shared rule then presents its capacity as unavailable.
            ULARGE_INTEGER available{};
            ULARGE_INTEGER capacity{};
            ULARGE_INTEGER free{};
            bool sized = GetDiskFreeSpaceExW(cursor, &available, &capacity, &free);
            auto size = [sized](ULARGE_INTEGER value) {
                return sized && value.QuadPart <= static_cast<uint64_t>(INT64_MAX)
                    ? static_cast<int64_t>(value.QuadPart) : int64_t{ -1 };
            };
            query->volumes.push_back({
                VolumeInfo{
                    cursor,
                    label,
                    filesystem,
                    size(capacity),
                    size(free),
                    size(available),
                    MediaKeyForDrive(cursor, driveType),
                    // A network drive scans as a share, whatever its server's
                    // filesystem, with the sizes the server reports.
                    driveType == DRIVE_REMOTE ||
                    ((driveType == DRIVE_FIXED || driveType == DRIVE_REMOVABLE) &&
                    (_wcsicmp(filesystem, L"NTFS") == 0 ||
                         _wcsicmp(filesystem, L"exFAT") == 0 ||
                         _wcsicmp(filesystem, L"FAT32") == 0)) },
                ShellIconHandle(cursor) });
        }
        return query;
    }

    void MainWindow::FinishOverviewQuery(OverviewQuery* query, HRESULT failure, uint64_t generation)
    {
        m_overviewQueryActive = false;
        if (generation != m_overviewGeneration)
        {
            PopulateVolumes();
            return;
        }
        if (!query)
        {
            ShowVolumesUnavailable(failure);
            return;
        }
        PresentOverview(*query);
    }

    void MainWindow::PresentOverview(OverviewQuery& query)
    {
        VolumeRows().Children().Clear();
        auto secondaryTextStyle = RootLayout().Resources()
            .Lookup(box_value(L"DynamicSecondaryTextStyle")).as<Style>();
        auto cardStyle = RootLayout().Resources()
            .Lookup(box_value(L"DynamicCardStyle")).as<Style>();
        auto accentActionStyle = RootLayout().Resources()
            .Lookup(box_value(L"AccentActionButtonStyle")).as<Style>();
        auto const& home = query.home;

        // Home and volumes share one card shape: shell icon, details, and an
        // action column of one width: the widest action label in the
        // buttons' font, inside the larger of the accent style's and the
        // theme's button padding and the theme's border (replacing
        // 96 DIPs, 164 for long copy, which cut Scan at 225% text).
        double actionWidth = 0;
        {
            auto resources = Application::Current().Resources();
            auto padding = unbox_value_or<Thickness>(resources.TryLookup(box_value(L"ButtonPadding")), Thickness{});
            auto border = unbox_value_or<Thickness>(resources.TryLookup(box_value(L"ButtonBorderThemeThickness")), Thickness{});
            for (auto const& base : accentActionStyle.Setters())
            {
                auto setter = base.try_as<Setter>();
                if (!setter) continue;
                if (setter.Property() == Control::PaddingProperty())
                {
                    auto accent = unbox_value<Thickness>(setter.Value());
                    padding.Left = (std::max)(padding.Left, accent.Left);
                    padding.Right = (std::max)(padding.Right, accent.Right);
                }
                else if (setter.Property() == FrameworkElement::MinWidthProperty())
                {
                    actionWidth = (std::max)(actionWidth, unbox_value<double>(setter.Value()));
                }
            }
            TextBlock probe;
            probe.FontFamily(IssuesButton().FontFamily());
            probe.FontSize(IssuesButton().FontSize());
            probe.Language(IssuesButton().Language());
            for (auto const& label : { ps::Text("volume.scan"), ps::Text("volume.unsupported"), ps::Text("mft.scan") })
            {
                probe.Text(hstring(label));
                probe.Measure({ std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity() });
                actionWidth = (std::max)(actionWidth, std::ceil(probe.DesiredSize().Width + padding.Left + padding.Right + border.Left + border.Right));
            }
        }
        auto makeIconTile = [](HICON& icon) {
            Border tile;
            tile.Width(42);
            tile.Height(36);
            tile.HorizontalAlignment(HorizontalAlignment::Center);
            Microsoft::UI::Xaml::Media::ImageSource shellIcon{ nullptr };
            if (icon) shellIcon = ImageFromIcon(std::exchange(icon, nullptr), 32);
            if (shellIcon)
            {
                Image image;
                image.Width(32);
                image.Height(32);
                image.HorizontalAlignment(HorizontalAlignment::Center);
                image.VerticalAlignment(VerticalAlignment::Center);
                image.Stretch(Stretch::Uniform);
                image.Source(shellIcon);
                tile.Child(image);
            }
            else
            {
                FontIcon fallback;
                fallback.FontSize(28);
                fallback.Glyph(L"\xE7F1");
                tile.Child(fallback);
            }
            return tile;
        };

        Border homeCard;
        homeCard.Style(cardStyle);
        homeCard.Padding(Thickness{ 16, 14, 16, 14 });
        homeCard.BorderThickness(Thickness{ 1, 1, 1, 1 });
        homeCard.CornerRadius(CornerRadius{ 8 });
        Automation::AutomationProperties::SetAutomationId(homeCard, L"overview.home");
        Grid homeContent;
        homeContent.ColumnSpacing(16);
        ColumnDefinition homeIconColumn;
        homeIconColumn.Width(GridLengthHelper::FromPixels(52));
        homeContent.ColumnDefinitions().Append(homeIconColumn);
        ColumnDefinition homeDetails;
        homeDetails.Width(GridLengthHelper::FromValueAndType(1, GridUnitType::Star));
        homeContent.ColumnDefinitions().Append(homeDetails);
        ColumnDefinition homeAction;
        homeAction.Width(GridLengthHelper::Auto());
        homeContent.ColumnDefinitions().Append(homeAction);
        StackPanel homeIcon;
        homeIcon.Width(48);
        homeIcon.HorizontalAlignment(HorizontalAlignment::Center);
        homeIcon.Children().Append(makeIconTile(query.homeIcon));
        Automation::AutomationProperties::SetName(homeIcon, ps::Text("overview.home-icon"));
        homeContent.Children().Append(homeIcon);
        StackPanel homeLabels;
        homeLabels.Spacing(2);
        Grid::SetColumn(homeLabels, 1);
        TextBlock homeTitle;
        homeTitle.Text(ps::Text("overview.home"));
        homeTitle.Style(Application::Current().Resources().Lookup(box_value(L"BodyStrongTextBlockStyle"))
            .as<Style>());
        homeLabels.Children().Append(homeTitle);
        TextBlock homePath;
        homePath.Text(home.empty() ? hstring(ps::Text("overview.home-unavailable")) : hstring(home));
        homePath.Style(secondaryTextStyle);
        homePath.TextWrapping(TextWrapping::Wrap);
        homeLabels.Children().Append(homePath);
        homeContent.Children().Append(homeLabels);
        StackPanel homeActions;
        Grid::SetColumn(homeActions, 2);
        homeActions.VerticalAlignment(VerticalAlignment::Center);
        homeActions.Spacing(6);
        Button homeScan;
        homeScan.Width(actionWidth);
        homeScan.Content(box_value(ps::Text("volume.scan")));
        homeScan.Style(accentActionStyle);
        homeScan.IsEnabled(!home.empty());
        Automation::AutomationProperties::SetName(homeScan, ps::Text("overview.scan-home-accessible"));
        Automation::AutomationProperties::SetAutomationId(homeScan, L"overview.scan-home");
        ToolTipService::SetToolTip(homeScan, box_value(hstring(home)));
        homeScan.Click([this, home](auto&&, auto&&) { StartScan(home); });
        homeActions.Children().Append(homeScan);
        // Home on a local NTFS volume can also be read from that volume's MFT.
        if (auto homeMFT = query.homeMFT; !homeMFT.empty())
        {
            Button homeMFTScan;
            homeMFTScan.Width(actionWidth);
            homeMFTScan.Content(box_value(ps::Text("mft.scan")));
            Automation::AutomationProperties::SetName(homeMFTScan, ps::Text("mft.scan-home-accessible"));
            Automation::AutomationProperties::SetAutomationId(homeMFTScan, L"overview.mft-scan-home");
            auto homeMFTHelp = MFTActionHelp("mft.scan-home-help");
            Automation::AutomationProperties::SetHelpText(homeMFTScan, hstring(homeMFTHelp));
            ToolTipService::SetToolTip(
                homeMFTScan, box_value(hstring(homeMFT + L"\n" + homeMFTHelp)));
            homeMFTScan.Click([this, homeMFT](auto&&, auto&&) { RequestMFTScan(homeMFT); });
            homeActions.Children().Append(homeMFTScan);
        }
        homeContent.Children().Append(homeActions);
        homeCard.Child(homeContent);
        VolumeRows().Children().Append(homeCard);

        if (query.enumerationFailed)
        {
            ShowOverviewNotice(InfoBarSeverity::Error, ps::Text("volume.enumeration-failed"), true);
            LayoutVolumeCards();
            return;
        }

        for (auto& entry : query.volumes)
        {
            auto const& volume = entry.info;
            std::wstring mediaText = ps::Text(volume.mediaKey);
            // The shared rule decides; the native media key stays, since the
            // shared location is unknown on Windows.
            auto capacity = SharedVolumeCapacity(volume.total, volume.free, volume.available);
            std::wstring drive = volume.root;
            if (!drive.empty() && drive.back() == L'\\') drive.pop_back();
            std::wstring displayName = ps::Format("volume.display-name", {
                { L"label", volume.label.empty() ? ps::Text("volume.local-disk") : volume.label },
                { L"drive", drive } });

            Border card;
            card.Style(cardStyle);
            card.Padding(Thickness{ 16, 14, 16, 14 });
            card.BorderThickness(Thickness{ 1, 1, 1, 1 });
            card.CornerRadius(CornerRadius{ 8 });
            std::wstring availability = ps::Text(
                volume.scanSupported ? "volume.scan-available" : "volume.scan-unavailable");
            Automation::AutomationProperties::SetName(
                card, capacity
                    ? ps::Format("volume.card-accessible", {
                        { L"name", displayName }, { L"media", mediaText },
                        { L"filesystem", volume.filesystem },
                        { L"used", FormatBytes(capacity->used) },
                        { L"free", FormatBytes(capacity->free) },
                        { L"availability", availability } })
                    : ps::Format("volume.card-unknown-capacity-accessible", {
                        { L"name", displayName }, { L"media", mediaText },
                        { L"filesystem", volume.filesystem },
                        { L"availability", availability } }));

            Grid content;
            content.ColumnSpacing(16);
            content.RowSpacing(8);
            ColumnDefinition iconColumn;
            // The icon column fits the icon and its media label, which the
            // text size grows (a fixed 48 cut NVMe at 225%).
            iconColumn.Width(GridLengthHelper::Auto());
            content.ColumnDefinitions().Append(iconColumn);
            ColumnDefinition detailsColumn;
            detailsColumn.Width(GridLengthHelper::FromValueAndType(1, GridUnitType::Star));
            content.ColumnDefinitions().Append(detailsColumn);
            ColumnDefinition actionColumn;
            actionColumn.Width(GridLengthHelper::Auto());
            content.ColumnDefinitions().Append(actionColumn);
            RowDefinition titleRow;
            titleRow.Height(GridLengthHelper::Auto());
            content.RowDefinitions().Append(titleRow);
            RowDefinition meterRow;
            meterRow.Height(GridLengthHelper::Auto());
            content.RowDefinitions().Append(meterRow);
            RowDefinition usageRow;
            usageRow.Height(GridLengthHelper::Auto());
            content.RowDefinitions().Append(usageRow);

            StackPanel icon;
            icon.Spacing(3);
            icon.HorizontalAlignment(HorizontalAlignment::Center);
            Grid::SetRowSpan(icon, 3);

            auto iconTile = makeIconTile(entry.icon);
            icon.Children().Append(iconTile);

            TextBlock media;
            media.Text(mediaText);
            media.FontSize(10);
            media.TextAlignment(TextAlignment::Center);
            media.HorizontalAlignment(HorizontalAlignment::Center);
            media.Foreground(ThemeBrushProbe().Background());
            icon.Children().Append(media);
            Automation::AutomationProperties::SetName(
                icon, ps::Format("volume.media-accessible", { { L"media", mediaText } }));
            content.Children().Append(icon);

            StackPanel labels;
            labels.Spacing(2);
            Grid::SetColumn(labels, 1);
            TextBlock name;
            name.Text(displayName);
            name.Style(Application::Current().Resources().Lookup(box_value(L"BodyStrongTextBlockStyle"))
                .as<Style>());
            labels.Children().Append(name);
            TextBlock details;
            details.Text(ps::Format(volume.scanSupported ? "volume.details" : "volume.details-unsupported",
                { { L"root", volume.root }, { L"filesystem", volume.filesystem } }));
            details.Style(secondaryTextStyle);
            details.TextTrimming(TextTrimming::CharacterEllipsis);
            labels.Children().Append(details);
            content.Children().Append(labels);

            StackPanel actions;
            Grid::SetColumn(actions, 2);
            actions.VerticalAlignment(VerticalAlignment::Center);
            actions.Spacing(6);
            Button scan;
            scan.Width(actionWidth);
            if (volume.scanSupported)
            {
                scan.Style(accentActionStyle);
                scan.Content(box_value(ps::Text("volume.scan")));
                Automation::AutomationProperties::SetName(
                    scan, ps::Format("volume.scan-accessible", { { L"root", volume.root } }));
                scan.Click([this, root = volume.root](auto&&, auto&&) { StartScan(root); });
            }
            else
            {
                scan.Content(box_value(ps::Text("volume.unsupported")));
                scan.IsEnabled(false);
                Automation::AutomationProperties::SetName(
                    scan, ps::Format("volume.scan-unavailable-accessible", { { L"root", volume.root } }));
                Automation::AutomationProperties::SetHelpText(
                    scan, ps::Text("volume.unsupported-help"));
            }
            actions.Children().Append(scan);
            // The MFT route reads local NTFS only; a share's server may say NTFS too.
            if (volume.scanSupported && volume.mediaKey != "volume.media.network" &&
                _wcsicmp(volume.filesystem.c_str(), L"NTFS") == 0)
            {
                Button mftScan;
                mftScan.Width(actionWidth);
                mftScan.Content(box_value(ps::Text("mft.scan")));
                Automation::AutomationProperties::SetName(
                    mftScan, ps::Format("mft.scan-volume-accessible", { { L"root", volume.root } }));
                auto mftHelp = MFTActionHelp("mft.scan-volume-help");
                Automation::AutomationProperties::SetHelpText(mftScan, hstring(mftHelp));
                ToolTipService::SetToolTip(mftScan, box_value(hstring(mftHelp)));
                mftScan.Click([this, root = volume.root](auto&&, auto&&) {
                    RequestMFTScan(root);
                });
                actions.Children().Append(mftScan);
            }
            content.Children().Append(actions);

            if (capacity)
            {
                ProgressBar meter;
                Grid::SetRow(meter, 1);
                Grid::SetColumn(meter, 1);
                Grid::SetColumnSpan(meter, 2);
                meter.Minimum(0);
                meter.Maximum(static_cast<double>(capacity->capacity));
                meter.Value(static_cast<double>(capacity->used));
                meter.IsTabStop(false);
                Automation::AutomationProperties::SetName(
                    meter, ps::Format("volume.used-capacity-accessible", { { L"root", volume.root } }));
                content.Children().Append(meter);
            }

            TextBlock usage;
            Grid::SetRow(usage, 2);
            Grid::SetColumn(usage, 1);
            Grid::SetColumnSpan(usage, 2);
            usage.Text(capacity
                ? ps::Printf("volume.capacity", {
                    FormatBytes(capacity->used),
                    FormatBytes(capacity->free) })
                : ps::Text("volume.capacity-unavailable"));
            usage.Style(secondaryTextStyle);
            content.Children().Append(usage);

            card.Child(content);
            VolumeRows().Children().Append(card);
        }

        if (query.volumes.empty())
        {
            Border empty;
            empty.Style(cardStyle);
            empty.Padding(Thickness{ 16, 16, 16, 16 });
            empty.BorderThickness(Thickness{ 1, 1, 1, 1 });
            empty.CornerRadius(CornerRadius{ 8 });
            TextBlock message;
            message.Text(ps::Text("overview.no-volumes"));
            message.TextWrapping(TextWrapping::Wrap);
            message.Style(secondaryTextStyle);
            empty.Child(message);
            VolumeRows().Children().Append(empty);
        }
        LayoutVolumeCards();
    }

    // Cards flow row-major, Home first: two columns where two of the widest
    // card fit side by side, one otherwise. A row takes its tallest card's height.
    void MainWindow::LayoutVolumeCards()
    {
        auto rows = VolumeRows();
        double widest = 0;
        for (auto const& card : rows.Children()) widest = (std::max)(widest, LeastWidth(card));
        uint32_t columns = rows.ActualWidth() >= widest * 2 + rows.ColumnSpacing() ? 2 : 1;
        auto children = rows.Children();
        uint32_t count = children.Size();
        uint32_t rowCount = (count + columns - 1) / columns;
        if (rows.ColumnDefinitions().Size() != columns)
        {
            rows.ColumnDefinitions().Clear();
            for (uint32_t column = 0; column < columns; ++column)
            {
                ColumnDefinition definition;
                definition.Width(GridLengthHelper::FromValueAndType(1, GridUnitType::Star));
                rows.ColumnDefinitions().Append(definition);
            }
        }
        while (rows.RowDefinitions().Size() > rowCount) rows.RowDefinitions().RemoveAtEnd();
        while (rows.RowDefinitions().Size() < rowCount)
        {
            RowDefinition definition;
            definition.Height(GridLengthHelper::Auto());
            rows.RowDefinitions().Append(definition);
        }
        for (uint32_t index = 0; index < count; ++index)
        {
            auto child = children.GetAt(index).as<FrameworkElement>();
            Grid::SetRow(child, static_cast<int32_t>(index / columns));
            Grid::SetColumn(child, static_cast<int32_t>(index % columns));
        }
    }

    std::shared_ptr<MainWindow::BridgeContext> MainWindow::MakeBridgeContext()
    {
        auto context = std::make_shared<BridgeContext>();
        context->window = get_weak();
        context->dispatcher = DispatcherQueue();
        return context;
    }

    void MainWindow::SnapshotCallback(void* context, uint8_t const* bytes, size_t count)
    {
        if (!context || !bytes) return;
        // The window is resolved only on the UI thread. A strong reference
        // taken here could be the last one at exit, running ~MainWindow on
        // this worker inside the session's callback lock, which
        // du_frontend_destroy takes again. The context stays valid for this
        // call: destroy and replacement wait for in-flight callbacks before
        // the window lets it go. The queued work holds it from here.
        auto bridge = static_cast<BridgeContext*>(context)->shared_from_this();
        std::string json;
        {
            std::lock_guard lock(bridge->pendingLock);
            json = std::move(bridge->spare);
        }
        json.assign(reinterpret_cast<char const*>(bytes), count);
        {
            std::lock_guard lock(bridge->pendingLock);
            if (bridge->completeArrivedCounter == 0 &&
                json.find("\"state\":\"complete\"") != std::string::npos)
            {
                bridge->completeArrivedCounter = ProfileCounter();
            }
            if (bridge->staleArrivedCounter == 0 &&
                json.find("\"state\":\"stale\"") != std::string::npos)
            {
                bridge->staleArrivedCounter = ProfileCounter();
            }
            bool scheduled = bridge->pending.has_value();
            if (scheduled && bridge->spare.capacity() < bridge->pending->capacity())
            {
                bridge->spare = std::move(*bridge->pending);
            }
            bridge->pending = std::move(json);
            bridge->pendingArrivedCounter = ProfileCounter();
            if (scheduled) return;
#ifdef DISKIT_WORKSPACE_BENCHMARK
            bridge->pendingQueued = diskit::benchmark::Now();
#endif
        }
        // Low priority lets input and rendering run between snapshots.
        bridge->dispatcher.TryEnqueue(
            Microsoft::UI::Dispatching::DispatcherQueuePriority::Low,
            [bridge, weak = bridge->window] {
                auto window = weak.get();
                if (!window) return;
                // A publication from a replaced lifetime describes released data.
                if (window->m_bridgeContext != bridge)
                {
                    return;
                }
                std::string latest;
                int64_t arrived{};
                {
                    std::lock_guard lock(bridge->pendingLock);
                    if (!bridge->pending) return;
                    latest = std::move(*bridge->pending);
                    bridge->pending.reset();
                    arrived = bridge->pendingArrivedCounter;
#ifdef DISKIT_WORKSPACE_BENCHMARK
                    diskit::benchmark::Record(
                        "snapshot.queue", diskit::benchmark::Now() - bridge->pendingQueued);
                    // From the sampled action to the bridge's snapshot; one
                    // queued before the action belongs to earlier work.
                    if (bridge->pendingQueued >= diskit::benchmark::SampleStart())
                    {
                        diskit::benchmark::Record(
                            "snapshot.arrival", bridge->pendingQueued - diskit::benchmark::SampleStart());
                    }
#endif
                }
                window->m_profileSnapshotArrivedCounter = arrived;
                window->m_profileSnapshotAcceptedCounter = ProfileCounter();
                window->m_profileSnapshotBytes = latest.size();
                window->AcceptSnapshot(std::move(latest));
            });
    }

    std::wstring MainWindow::FormatBytes(uint64_t bytes)
    {
        static constexpr char const* units[] = {
            "size.bytes", "size.kilobytes", "size.megabytes", "size.gigabytes", "size.terabytes", "size.petabytes" };
        double value = static_cast<double>(bytes);
        size_t unit = 0;
        while (value >= 1000.0 && unit + 1 < std::size(units)) { value /= 1000.0; ++unit; }
        // Decimal units; the number follows the regional format.
        if (unit == 0) return ps::Printf("size.bytes", { ps::FormatInteger(bytes) });
        return ps::Printf(units[unit], { ps::FormatDecimal(value, 1) });
    }

    void MainWindow::UpdateRankedItems()
    {
        if (!m_rankedSnapshot) return;
        DISKIT_BENCHMARK_SPAN("snapshot.ranked");
        auto document = std::exchange(m_rankedSnapshot, nullptr);
        // Markers repeat the color each item was drawn with in the chart.
        auto const& graphColors = m_chartColors;

        auto snapshot = document->Root();
        auto aggregatePage = snapshot["aggregatePage"];
        RankedContext context{
            SnapshotInteger<uint32_t>(snapshot["focusedNode"], "focusedNode", UINT32_MAX),
            snapshot["listMode"].String(),
            snapshot["ascending"].Boolean(),
            SnapshotInteger<uint32_t>(aggregatePage["id"], "aggregatePage.id", UINT32_MAX),
            SnapshotInteger<int32_t>(aggregatePage["page"], "aggregatePage.page", -1) };
        auto ranked = snapshot["list"];
        std::vector<RankedRow> nextRows;
        nextRows.reserve(ranked.Size());
        for (auto entry : ranked)
        {
            auto id = SnapshotInteger<uint32_t>(entry["id"], "list.id");
            // A file name is shown as it is; a named group comes from the catalog.
            auto name = entry["nameMessage"].IsObject()
                ? ps::Message(entry["nameMessage"], ps::Text("item.kind.other")) : entry["name"].String();
            auto size = SnapshotInteger<uint64_t>(entry["bytes"], "list.bytes");
            auto kindValue = entry["kind"].String();
            auto kindKey = to_string(kindValue);
            auto kind = ps::Kind(kindValue);
            // The shared core joins the folders between with '/';
            // the parent-folder label and the path show '\'.
            auto relativeParent = entry["relativeParentPath"].String();
            std::replace(relativeParent.begin(), relativeParent.end(), L'/', L'\\');
            bool aggregate = entry["aggregate"].Boolean();
            bool incomplete = entry["incomplete"].Boolean();
            std::optional<uint32_t> parent;
            if (entry["parent"].IsNumber()) parent = entry["parent"].Integer<uint32_t>();
            auto graphColor = graphColors.find(id);
            std::wstring path = m_rankedFocusedPath;
            if (!path.empty() && path.back() != L'\\' && path.back() != L'/')
            {
                path += L'\\';
            }
            if (!relativeParent.empty())
            {
                path += relativeParent;
                if (path.back() != L'\\') path += L'\\';
            }
            path += name;
            // The row takes the iteration's locals; its text is formatted first.
            nextRows.push_back(RankedRow{
                id,
                ps::Format("results.row-accessible", {
                    { L"name", name }, { L"size", FormatBytes(size) }, { L"kind", kind } }),
                std::move(name),
                std::move(relativeParent),
                std::move(kind),
                size,
                std::move(path),
                graphColor != graphColors.end()
                    ? graphColor->second
                    : 0xff7c8799,
                aggregate,
                incomplete,
                std::move(kindKey),
                parent
            });
        }

        // Keep established rows in place while the scanner is still producing
        // snapshots. Values remain live, and the final ranked order is applied
        // once at completion without making the list churn under the pointer.
        // Only within one presentation: a new focus, list mode, sort or
        // aggregate page replaces the rows at once, so no row or menu outlives
        // the scope it describes and an explicit sort reorders immediately.
        if (m_rankedScanning && m_rankedListInitialized && !m_rankedRows.empty() &&
            context == m_rankedContext)
        {
            std::unordered_map<uint32_t, size_t> incomingIndexes;
            incomingIndexes.reserve(nextRows.size());
            for (size_t index = 0; index < nextRows.size(); ++index)
            {
                incomingIndexes.emplace(nextRows[index].id, index);
            }
            std::vector<RankedRow> stableRows;
            stableRows.reserve(std::max(nextRows.size(), m_rankedRows.size()));
            std::vector<bool> used(nextRows.size(), false);
            for (auto const& existing : m_rankedRows)
            {
                auto found = incomingIndexes.find(existing.id);
                if (found == incomingIndexes.end())
                {
                    stableRows.push_back(existing);
                }
                else
                {
                    used[found->second] = true;
                    stableRows.push_back(std::move(nextRows[found->second]));
                }
            }
            for (size_t index = 0; index < nextRows.size(); ++index)
            {
                if (!used[index] && stableRows.size() < nextRows.size())
                {
                    stableRows.push_back(std::move(nextRows[index]));
                }
            }
            nextRows = std::move(stableRows);
        }

        auto selectedRow = RankedRowFor(nextRows, m_selectedNode);
        int32_t selectedIndex = selectedRow == nextRows.end()
            ? -1 : static_cast<int32_t>(std::distance(nextRows.cbegin(), selectedRow));

        auto sameRowStructure = [](RankedRow const& lhs, RankedRow const& rhs) {
            return lhs.id == rhs.id &&
                lhs.name == rhs.name &&
                lhs.relativeParent == rhs.relativeParent &&
                lhs.kind == rhs.kind &&
                lhs.path == rhs.path &&
                lhs.aggregate == rhs.aggregate &&
                lhs.incomplete == rhs.incomplete;
        };
        bool existingPrefix = m_rankedListInitialized &&
            (!m_rankedRows.empty() || nextRows.empty()) &&
            nextRows.size() >= m_rankedRows.size() &&
            std::equal(m_rankedRows.begin(), m_rankedRows.end(), nextRows.begin(),
                sameRowStructure);

        auto secondaryTextStyle = RootLayout().Resources()
            .Lookup(box_value(L"DynamicSecondaryTextStyle")).as<Style>();
        auto captionTextStyle = RootLayout().Resources()
            .Lookup(box_value(L"DynamicCaptionTextStyle")).as<Style>();
        auto makeRankedItem = [this, secondaryTextStyle, captionTextStyle](
            RankedRow const& row) {
            ListViewItem item;
            item.HorizontalContentAlignment(HorizontalAlignment::Stretch);
            item.VerticalContentAlignment(VerticalAlignment::Stretch);
            item.Height(54);
            item.Padding(Thickness{ 8, 5, 8, 5 });
            Automation::AutomationProperties::SetName(item, hstring(row.text));
            // Formatted once for the help text and the size column.
            auto size = FormatBytes(row.bytes);
            Automation::AutomationProperties::SetHelpText(
                item, ps::Format("results.row-help", {
                    { L"path", row.path }, { L"kind", row.kind },
                    { L"size", size } }));
            // A native tooltip names the row's item and its path; a Smaller
            // Objects group discloses that it has none (D14 decision).
            ToolTipService::SetToolTip(item, box_value(hstring(row.name + L"\n" +
                (row.aggregate ? ps::Text("workspace.detail-aggregate") : row.path))));
            // The row's presenter, which draws a selected row's tint, exists
            // only once the row is laid out.
            item.Loaded([this, node = row.id](auto&& sender, auto&&) {
                ApplyGatheredRowEmphasis(sender.template as<ListViewItem>(), node);
            });
            item.PointerEntered([this, node = row.id](auto&&, auto&&) {
                // The native ListView pointer-over state supplies the row's
                // gray hover surface. Only chart-originated hover paints the
                // owned linked-highlight surface inside a row.
                SetHoveredVisualizationNode(node, false, 0, 0, false);
            });
            item.PointerExited([this, node = row.id](auto&&, auto&&) {
                if (m_hoveredNode == ChartNode(node))
                {
                    SetHoveredVisualizationNode(UINT32_MAX, false, 0, 0, false);
                }
            });
            // A new menu for every show, as the chart and item menus have:
            // this row's one menu, shown again soon after a choice
            // closed it, ignored the next pointer choice.
            auto makeMenu = [this, row] {
                MenuFlyout contextMenu;
                // Every item menu: the double-click action first, then Open,
                // Reveal and the Gather entry (D4 decision).
                MenuFlyoutItem expand{ nullptr };
                if (row.aggregate)
                {
                    // Lists this group's ranked members in place of the results,
                    // or closes them when its page is open.
                    expand = MenuFlyoutItem();
                    expand.Click([this, node = row.id](auto&&, auto&&) {
                        if (MemberPageOpen() && m_aggregatePage.id == node) CloseAggregateList();
                        else if (m_session) du_frontend_aggregate_page(m_session, node, 0);
                    });
                    contextMenu.Items().Append(expand);
                }
                MenuFlyoutItem openView;
                openView.Text(ps::Text("navigation.open-view"));
                Automation::AutomationProperties::SetAutomationId(openView, L"results.menu.open-view");
                // Shared activation, as double-click: a folder opens itself, a file its parent.
                openView.Click([this, node = row.id](auto&&, auto&&) {
                    if (m_session) { ++m_chartInspection; du_frontend_select(m_session, node, true); }
                });
                contextMenu.Items().Append(openView);
                MenuFlyoutItem open;
                open.Text(ps::Text("open.label"));
                open.IsEnabled(RowInspectable(row));
                Automation::AutomationProperties::SetAutomationId(open, L"results.menu.open");
                // The menu's Opening has already selected the row.
                open.Click([this, node = row.id](auto&&, auto&&) {
                    // The row's own eligibility enabled this entry; the toolbar
                    // may still await the workspace's actions for it.
                    InspectItem(node, ShellAction::Open);
                });
                contextMenu.Items().Append(open);
                MenuFlyoutItem reveal;
                reveal.Text(ps::Text("inspection.reveal-in-explorer"));
                reveal.IsEnabled(RowInspectable(row));
                Automation::AutomationProperties::SetName(
                    reveal, ps::Format("inspection.reveal-item-in-explorer", { { L"name", row.name } }));
                Automation::AutomationProperties::SetAutomationId(reveal, L"results.menu.reveal");
                reveal.Click([this, node = row.id](auto&&, auto&&) { InspectItem(node, ShellAction::Reveal); });
                contextMenu.Items().Append(reveal);
                contextMenu.Items().Append(MenuFlyoutSeparator());
                auto gather = MakeGatherMenuItem(L"results.menu.gather", [node = row.id] { return node; });
                contextMenu.Items().Append(gather);
                contextMenu.Opening([this, gather, expand, openView, node = row.id, kind = row.kindKey,
                    aggregate = row.aggregate, parent = row.parent](auto&&, auto&&) {
                    // A right-click, Menu key or Shift+F10 selects the row, as a
                    // click does, and never clears it (D3), groups included (D6
                    // decision).
                    ApplyLocalSelection(node);
                    if (m_session) du_frontend_select(m_session, node, false);
                    openView.IsEnabled(du_frontend_can_open_view(node, parent.value_or(0), parent.has_value(),
                        kind.c_str(), m_rankedContext.focusedNode, aggregate));
                    PresentGatherMenuItem(gather, GatherFlags(node, kind, aggregate));
                    if (!expand) return;
                    bool collapse = MemberPageOpen() && m_aggregatePage.id == node;
                    expand.Text(ps::Text(collapse ? "aggregate.collapse" : "aggregate.expand"));
                    Automation::AutomationProperties::SetAutomationId(expand,
                        collapse ? L"results.menu.collapse-aggregate" : L"results.menu.expand-aggregate");
                });
                return contextMenu;
            };
            // Gather Items mode or Ctrl: a click toggles the row's item; any
            // other on the selected row unselects it, unless a double-click
            // opens it. The item handles Tapped for its own selection.
            item.AddHandler(UIElement::TappedEvent(),
                box_value(Input::TappedEventHandler([this, node = row.id, aggregate = row.aggregate](auto&&, auto&&) {
                    if (!m_primaryPress) return;
                    if (!GatherInput())
                    {
                        if (m_rankedPressedSelected) DeselectAfterClick(m_selectedNode);
                        return;
                    }
                    // The row selects at once; the toggle waits for a possible
                    // double-click, which activates it instead.
                    ApplyLocalSelection(node);
                    if (m_session) du_frontend_select(m_session, node, false);
                    // A Smaller Objects group only selects (D5 decision).
                    if (!aggregate) RequestGather(node);
                })), true);
            // A double-click opens a folder, or a file's parent, as the view,
            // as Open View does, and a Smaller Objects group's member page, as
            // Expand does.
            item.AddHandler(UIElement::DoubleTappedEvent(),
                box_value(Input::DoubleTappedEventHandler([this, node = row.id](auto&&, auto&&) {
                    if (!m_primaryPress) return;
                    CancelPendingGather(node);
                    if (m_session) { ++m_chartInspection; du_frontend_select(m_session, node, true); }
                })), true);
            item.ContextRequested([makeMenu](UIElement const& sender, Input::ContextRequestedEventArgs const& args) {
                args.Handled(true);
                Primitives::FlyoutShowOptions options;
                winrt::Windows::Foundation::Point point{};
                if (args.TryGetPosition(sender, point)) options.Position(point);
                makeMenu().ShowAt(sender, options);
            });

            Grid content;
            content.Background(m_transparentBrush);
            content.ColumnSpacing(10);
            ColumnDefinition markerColumn;
            markerColumn.Width(GridLengthHelper::FromPixels(3));
            content.ColumnDefinitions().Append(markerColumn);
            ColumnDefinition nameColumn;
            nameColumn.Width(GridLengthHelper::FromValueAndType(1, GridUnitType::Star));
            content.ColumnDefinitions().Append(nameColumn);
            ColumnDefinition kindColumn;
            kindColumn.Width(GridLengthHelper::Auto());
            content.ColumnDefinitions().Append(kindColumn);
            ColumnDefinition sizeColumn;
            sizeColumn.Width(GridLengthHelper::Auto());
            content.ColumnDefinitions().Append(sizeColumn);

            Border marker;
            marker.Width(3);
            marker.CornerRadius(CornerRadius{ 2 });
            marker.Background(SolidColorBrush(NativeColor(row.graphColor)));

            Border selectionIndicator;
            selectionIndicator.Width(3);
            selectionIndicator.HorizontalAlignment(HorizontalAlignment::Left);
            selectionIndicator.VerticalAlignment(VerticalAlignment::Stretch);
            selectionIndicator.Margin(Thickness{ -6, 4, 0, 4 });
            selectionIndicator.CornerRadius(CornerRadius{ 2 });
            selectionIndicator.IsHitTestVisible(false);
            content.Children().Append(selectionIndicator);
            content.Children().Append(marker);

            StackPanel labels;
            Grid::SetColumn(labels, 1);
            TextBlock nameLabel;
            nameLabel.Text(row.name);
            nameLabel.TextTrimming(TextTrimming::CharacterEllipsis);
            labels.Children().Append(nameLabel);
            TextBlock pathLabel;
            pathLabel.Text(row.relativeParent.empty() ? L" " : hstring(row.relativeParent));
            pathLabel.MinHeight(14);
            pathLabel.Style(captionTextStyle);
            pathLabel.TextTrimming(TextTrimming::CharacterEllipsis);
            labels.Children().Append(pathLabel);
            content.Children().Append(labels);

            TextBlock kindLabel;
            Grid::SetColumn(kindLabel, 2);
            kindLabel.VerticalAlignment(VerticalAlignment::Center);
            kindLabel.Style(secondaryTextStyle);
            kindLabel.Text(row.incomplete ? hstring(row.kind + ps::Text("item.incomplete.suffix")) : hstring(row.kind));
            content.Children().Append(kindLabel);

            TextBlock sizeLabel;
            Grid::SetColumn(sizeLabel, 3);
            sizeLabel.VerticalAlignment(VerticalAlignment::Center);
            sizeLabel.TextAlignment(TextAlignment::Right);
            sizeLabel.Text(size);
            content.Children().Append(sizeLabel);

            // In the narrow Treemap column the name kept a sliver beside the
            // kind and size (30 DIPs). The kind
            // drops, its column going to the name, while the name would keep
            // less than the kind and size together; the row's help text still
            // names it. An incomplete item keeps it, as the kind carries that.
            // simplified: the rule compares widths, not the name's own text.
            // Ceiling: a short name drops a kind it had room for; the upgrade
            // measures the name.
            if (!row.incomplete)
            {
                content.SizeChanged([labels, kindLabel, sizeLabel, spacing = content.ColumnSpacing(),
                    kindWidth = std::make_shared<double>(0.0)](auto&&, Microsoft::UI::Xaml::SizeChangedEventArgs const& args) {
                    if (kindLabel.Visibility() == Visibility::Visible) *kindWidth = kindLabel.DesiredSize().Width;
                    double sizeWidth = sizeLabel.DesiredSize().Width;
                    double name = args.NewSize().Width - 3.0 - spacing * 3.0 - *kindWidth - sizeWidth;
                    bool drop = name < *kindWidth + sizeWidth;
                    kindLabel.Visibility(drop ? Visibility::Collapsed : Visibility::Visible);
                    Grid::SetColumnSpan(labels, drop ? 2 : 1);
                });
            }

            item.Content(content);
            return item;
        };
        auto updateRankedItem = [this](ListViewItem const& item, RankedRow const& row) {
            Automation::AutomationProperties::SetName(item, hstring(row.text));
            auto size = FormatBytes(row.bytes);
            Automation::AutomationProperties::SetHelpText(
                item, ps::Format("results.row-help", {
                    { L"path", row.path }, { L"kind", row.kind },
                    { L"size", size } }));
            auto content = item.Content().try_as<Grid>();
            if (!content || content.Children().Size() < 5) return;
            auto marker = content.Children().GetAt(1).try_as<Border>();
            if (marker)
            {
                // A row whose drawn colour is unchanged keeps its brush.
                auto color = NativeColor(row.graphColor);
                auto current = marker.Background().try_as<SolidColorBrush>();
                if (!current || current.Color() != color) marker.Background(SolidColorBrush(color));
            }
            auto sizeLabel = content.Children().GetAt(4).try_as<TextBlock>();
            if (sizeLabel) sizeLabel.Text(size);
        };

        if (!existingPrefix)
        {
            SetHoveredVisualizationNode(UINT32_MAX, false);
            // Clearing removes a focused row, and focus would move on to the
            // next control, the Gathered Clear button, where a stray Enter or
            // Space clears the list; it stays in the list, on the
            // selected row.
            std::vector<winrt::Windows::Foundation::IInspectable> items;
            for (auto const& row : nextRows)
            {
                items.push_back(makeRankedItem(row));
            }
            if (nextRows.empty()) items.push_back(box_value(ps::Text("results.empty")));
            ReplaceListRows(RankedList(), items, selectedIndex);
        }
        else
        {
            for (size_t index = 0; index < m_rankedRows.size(); ++index)
            {
                // Unchanged rows keep their presented values.
                if (m_rankedRows[index] == nextRows[index]) continue;
                auto item = RankedList().Items().GetAt(
                    static_cast<uint32_t>(index)).try_as<ListViewItem>();
                if (item) updateRankedItem(item, nextRows[index]);
            }
            for (size_t index = m_rankedRows.size(); index < nextRows.size(); ++index)
            {
                RankedList().Items().Append(makeRankedItem(nextRows[index]));
            }
        }
        m_rankedRows = std::move(nextRows);
        m_rankedContext = std::move(context);
        m_rankedListInitialized = true;
        ApplyGatheredRowEmphasis();
        m_applyingSnapshot = true;
        SelectListRow(RankedList(), selectedIndex);
        m_applyingSnapshot = false;
        UpdateRightPaneSelectionIndicators();
        // File Types owns the shared summary and Reveal while it is shown; the
        // ranked rows still refresh underneath for the return to Ranked Items.
        // An open group page shows its members here.
        if (m_fileTypeMode && !TypePageShown()) return;
        SetItemCommandsEnabled(
            selectedIndex >= 0 &&
            RowInspectable(m_rankedRows[static_cast<size_t>(selectedIndex)]));
        if (selectedIndex >= 0)
        {
            auto const& selected = m_rankedRows[static_cast<size_t>(selectedIndex)];
            RankedSelectionSummary().Text(ps::Format("selection.details", {
                { L"name", selected.name }, { L"kind", selected.kind },
                { L"size", FormatBytes(selected.bytes) } }));
        }
        else
        {
            RankedSelectionSummary().Text(ps::Count("results.ranked-count", m_rankedRows.size()));
        }
    }

    void MainWindow::AcceptSnapshot(std::string json)
    {
        DISKIT_BENCHMARK_SPAN("snapshot.accept");
        m_profileMarks.clear();
        m_profileMarks.emplace_back(L"start", ProfileCounter());
        try
        {
            std::shared_ptr<diskit::json::Document const> document;
            {
                DISKIT_BENCHMARK_SPAN("snapshot.parse");
                // The previous snapshot's storage, when nothing holds it any
                // more, takes this one; its text goes back for the next copy.
                std::string spare;
                document = diskit::json::Document::Parse(std::move(json), std::move(m_snapshotDocument), spare);
                m_snapshotDocument = document;
                if (m_bridgeContext)
                {
                    std::lock_guard lock(m_bridgeContext->pendingLock);
                    if (m_bridgeContext->spare.capacity() < spare.capacity()) m_bridgeContext->spare = std::move(spare);
                }
            }
            if (!document || !document->Root().IsObject())
            {
                throw hresult_error(E_INVALIDARG, ps::Text("status.snapshot-invalid"));
            }
            auto root = document->Root();
            m_profileMarks.emplace_back(L"parseMilliseconds", ProfileCounter());
            hstring state{ root["state"].String(L"idle") };
#ifdef DISKIT_WORKSPACE_BENCHMARK
            m_benchmarkState = state.c_str();
#endif
            // The bridge's English stateText, error and message fields are diagnostics only.
            hstring stateText{ ps::Message(root["statusMessage"], ps::Text("status.ready")) };
            if (state == L"stale")
            {
                stateText = hstring(ps::Message(root["staleStatusMessage"], std::wstring(stateText)));
            }
            hstring metricText{ ps::Text(root["metric"].Equals("reported") ? "metric.reported" : "metric.allocated") };
            hstring errorText{ root["error"].String() };
            StateText().Text(std::wstring(stateText));
            // Staleness is one line, as on the other clients: the status row
            // names it and what changed, and its tooltip repeats the cause and
            // explains it; no separate notice.
            hstring staleHelp;
            if (state == L"stale")
            {
                std::wstring cause = ps::Message(root["staleCauseMessage"], {});
                std::wstring help = ps::Text("status.stale-help");
                staleHelp = hstring(cause.empty() ? help : cause + L"\n" + help);
            }
            ToolTipService::SetToolTip(StateText(), staleHelp.empty() ? nullptr : box_value(staleHelp));
            Automation::AutomationProperties::SetHelpText(StateText(), staleHelp);
            if (m_useMFT)
            {
                metricText = hstring(ps::Format("metric.mft", { { L"metric", std::wstring(metricText) } }));
            }
            MetricText().Text(std::wstring(metricText));
            bool scanning = state == L"scanning" || state == L"cancelling";
            m_scanActive = scanning;
            ScanProgress().IsActive(scanning);
            hstring noticeTitle;
            hstring noticeMessage;
            InfoBarSeverity noticeSeverity = InfoBarSeverity::Informational;
            // A folder's failed rescan leaves the state of the results it kept.
            if (state == L"cancelled" && errorText.empty())
            {
                noticeTitle = ps::Text("notice.cancelled");
                noticeMessage = ps::Text("guidance.cancelled");
                noticeSeverity = InfoBarSeverity::Warning;
            }
            else if (state == L"failed")
            {
                noticeTitle = ps::Text("status.failed");
                noticeMessage = errorText.empty()
                    ? hstring(ps::Text("guidance.failed"))
                    : hstring(ps::Message(root["errorMessage"], ps::Text("guidance.failed")));
                noticeSeverity = InfoBarSeverity::Error;
            }
            else if (!errorText.empty())
            {
                noticeTitle = ps::Text("notice.action-failed");
                noticeMessage = ps::Message(root["errorMessage"]["messages"]["detail"], {});
                noticeSeverity = InfoBarSeverity::Warning;
            }
            bool showNotice = !noticeTitle.empty();
            ResultNotice().Title(noticeTitle);
            ResultNotice().Message(noticeMessage);
            ResultNotice().Severity(noticeSeverity);
            Automation::AutomationProperties::SetName(
                ResultNotice(), showNotice
                    ? hstring(ps::Format("notice.accessible", {
                        { L"title", std::wstring(noticeTitle) }, { L"message", std::wstring(noticeMessage) } }))
                    : hstring());
            ResultNotice().IsOpen(showNotice);
            if (showNotice) LocalizeNotice(ResultNotice());
            StateIcon().Glyph(state == L"failed" ? L"\xEA39" : state == L"complete" ? L"\xE930" : state == L"stale" ? L"\xE7BA" : L"\xE946");
            auto capabilities = root["capabilities"];
            SetCommandEnabled(CancelButton(), capabilities["canCancel"].Boolean());
            SetCommandEnabled(RescanButton(), capabilities["canRescan"].Boolean());
            SetCommandEnabled(BackButton(), capabilities["canGoBack"].Boolean());
            SetCommandEnabled(ForwardButton(), capabilities["canGoForward"].Boolean());
            m_canGoParent = capabilities["canGoToParent"].Boolean();
            SetCommandEnabled(ParentButton(), m_canGoParent);
            UpdateGathered(root, std::wstring(state));
            // Disabled during a scan and in a Gather run (D23 decision).
            // WinUI focuses the page's first control when it turns enabled while
            // nothing has focus, and there Enter or Space would release the
            // scan just finished; a control that is no tab stop is passed over.
            bool volumes = state != L"idle" && !scanning && !m_gatherRunning;
            if (VolumesButton().IsEnabled() != volumes)
            {
                VolumesButton().IsTabStop(!volumes);
                SetCommandEnabled(VolumesButton(), volumes);
                VolumesButton().IsTabStop(true);
            }

            auto progress = root["progress"];
            auto nodes = SnapshotInteger<uint64_t>(progress["nodes"], "progress.nodes");
            auto bytes = SnapshotInteger<uint64_t>(progress["bytes"], "progress.bytes");
            auto issues = SnapshotInteger<uint64_t>(progress["issues"], "progress.issues");
            hstring progressPhase{ progress["phase"].String(L"scan") };
            auto totalBytes = SnapshotInteger<uint64_t>(progress["totalBytes"], "progress.totalBytes");
            bool preparingMFT = scanning &&
                (progressPhase == L"mft" ||
                    progressPhase == L"mft-index" ||
                    progressPhase == L"mft-graph");
            MFTPreparationOverlay().Visibility(
                preparingMFT ? Visibility::Visible : Visibility::Collapsed);
            MFTPreparationProgress().IsActive(preparingMFT);
            hstring progressText;
            if (preparingMFT)
            {
                uint64_t percent = totalBytes == 0
                    ? 0
                    : std::min<uint64_t>(100, bytes * 100 / totalBytes);
                bool readingMFT = progressPhase == L"mft";
                MFTPreparationProgress().IsIndeterminate(
                    !readingMFT || totalBytes == 0);
                if (readingMFT && totalBytes > 0)
                {
                    MFTPreparationProgress().Value(static_cast<double>(percent));
                }
                auto detail = hstring(readingMFT
                    ? ps::CountFormat("mft.records-parsed", nodes, { { L"percent", ps::FormatInteger(percent) } })
                    : progressPhase == L"mft-index"
                        ? ps::Count("mft.reconciling", nodes)
                        : ps::Text("mft.creating-graph"));
                MFTPreparationDetail().Text(detail);
                Automation::AutomationProperties::SetName(
                    MFTPreparationOverlay(),
                    readingMFT
                        ? hstring(ps::CountFormat("mft.reading-accessible", nodes,
                            { { L"percent", ps::FormatInteger(percent) } }))
                        : hstring(stateText));
                progressText = readingMFT
                    ? hstring(ps::Format("mft.progress-read", {
                        { L"detail", std::wstring(detail) }, { L"size", FormatBytes(bytes) } }))
                    : detail;
            }
            else
            {
                MFTPreparationProgress().IsIndeterminate(true);
                MFTPreparationDetail().Text(ps::Text("mft.preparing-index"));
                progressText = ps::Format("scan.progress", {
                    { L"items", ps::Count("items.count", nodes) },
                    { L"size", FormatBytes(bytes) },
                    { L"issues", ps::Count("issues.count", issues) } });
            }
            ProgressText().Text(std::wstring(progressText));
            hstring performanceHelpText;
            if (auto performance = root["performance"]; performance.IsObject())
            {
                auto number = [&performance](char const* key) {
                    return std::to_wstring(SnapshotInteger<uint64_t>(performance[key], key));
                };
                performanceHelpText = ps::Format("mft.performance-help", {
                    { L"readParse", number("mftReadAndParseMilliseconds") },
                    { L"semanticIndex", number("semanticIndexMilliseconds") },
                    { L"graphAdapter", number("graphAdapterMilliseconds") },
                    { L"scanner", number("scannerElapsedMilliseconds") },
                    { L"directoryEnumeration", number("directoryEnumerationMilliseconds") },
                    { L"adapterMetadata", number("adapterMetadataMilliseconds") },
                    { L"storeInsertion", number("storeInsertionMilliseconds") },
                    { L"eventDelivery", number("eventDeliveryMilliseconds") },
                    { L"terminalReconciliation", number("terminalReconciliationMilliseconds") },
                    { L"presentationProjection", number("presentationProjectionMilliseconds") },
                    { L"directories", number("enumeratedDirectories") },
                    { L"insertedNodes", number("insertedNodes") },
                    { L"deliveredEvents", number("deliveredEventsBeforeTerminal") } });
            }
            Automation::AutomationProperties::SetHelpText(
                ProgressText(), performanceHelpText);
            std::vector<IssueCount> nextIssueCounts;
            auto issueCounts = progress["issueCounts"];
            nextIssueCounts.reserve(issueCounts.Size());
            for (auto issue : issueCounts)
            {
                nextIssueCounts.push_back(IssueCount{
                    issue["category"].String(),
                    SnapshotInteger<uint64_t>(issue["count"], "progress.issueCounts.count")
                });
            }
            if (nextIssueCounts != m_issueCounts)
            {
                IssueRows().Children().Clear();
                for (auto const& issue : nextIssueCounts)
                {
                    TextBlock row;
                    row.Text(ps::Printf("issues.category-count",
                        { ps::IssueCategory(issue.category), static_cast<uint64_t>(issue.count) }));
                    row.TextWrapping(TextWrapping::Wrap);
                    IssueRows().Children().Append(row);
                }
                if (issues > 0 && nextIssueCounts.empty())
                {
                    TextBlock row;
                    row.Text(ps::Text("issues.unavailable"));
                    row.TextWrapping(TextWrapping::Wrap);
                    IssueRows().Children().Append(row);
                }
                m_issueCounts = std::move(nextIssueCounts);
            }
            IssuesButton().Content(box_value(ps::Count("issues.count", issues)));
            IssuesButton().Visibility(issues > 0 ? Visibility::Visible : Visibility::Collapsed);

            auto breadcrumbs = root["breadcrumbs"];
            std::vector<std::pair<uint32_t, std::wstring>> crumbs;
            std::wstring focusedPath = m_rootPath;
            for (uint32_t i = 0; i < breadcrumbs.Size(); ++i)
            {
                auto breadcrumbName = breadcrumbs.At(i)["name"].String();
                crumbs.emplace_back(SnapshotInteger<uint32_t>(breadcrumbs.At(i)["id"], "breadcrumbs.id"), breadcrumbName);
                // Ranked-item parent paths are relative to the currently
                // focused directory. The first breadcrumb is the scan root;
                // the remaining names reconstruct that absolute directory.
                if (i > 0 && !breadcrumbName.empty())
                {
                    if (!focusedPath.empty() &&
                        focusedPath.back() != L'\\' &&
                        focusedPath.back() != L'/')
                    {
                        focusedPath += L'\\';
                    }
                    focusedPath += breadcrumbName;
                }
            }
            if (!crumbs.empty()) PresentBreadcrumbs(crumbs);

            uint32_t previousSelectedNode = m_selectedNode;
            uint32_t previousFocusedNode = m_fileTypeFocusedNode;
            bool previousFileTypeMode = m_fileTypeMode;
            std::wstring previousGroupType = m_groupType;
            uint32_t previousCurrentNode = m_currentVisualizationNode;
            uint32_t selectedNode = UINT32_MAX;
            if (auto selectedValue = root["selectedNode"]; selectedValue.IsNumber())
            {
                selectedNode = SnapshotInteger<uint32_t>(selectedValue, "selectedNode");
            }
            m_selectedNode = selectedNode;
            if (selectedNode != UINT32_MAX) m_currentVisualizationNode = selectedNode;
            m_metricAllocated = !root["metric"].Equals("reported");
            m_capacity.reset();
            if (auto capacity = root["capacity"]; capacity.IsObject())
            {
                auto field = [&capacity](char const* key) {
                    return SnapshotInteger<uint64_t>(capacity[key], key);
                };
                m_capacity = Capacity{ field("capacityBytes"), field("accountedBytes"),
                    field("unfinishedBytes"), field("unaccountedBytes"), field("freeBytes"),
                    capacity["isFinal"].Boolean(), capacity["allocationExceedsUsed"].Boolean() };
            }
            m_aggregatePage = {};
            if (auto aggregate = root["aggregatePage"]; aggregate.IsObject())
            {
                m_aggregatePage = AggregatePage{ SnapshotInteger<uint32_t>(aggregate["id"], "aggregatePage.id"),
                    SnapshotInteger<int32_t>(aggregate["page"], "aggregatePage.page"),
                    SnapshotInteger<int32_t>(aggregate["pages"], "aggregatePage.pages"),
                    std::wstring(aggregate["state"].String().c_str()) };
            }
            m_metricLabel = ps::Text(m_metricAllocated ? "metric.allocated-short" : "metric.reported-short");
            {
                DISKIT_BENCHMARK_SPAN("snapshot.tree");
                m_treeWorkspace->AcceptSnapshot(root);
            }
            UpdateTreemapGrouping(root);
            auto visualizationEntries = root["visualization"];
            // Ranked Items is dormant while the Treemap workspace replaces
            // it; switching back to Sunburst presents the latest snapshot.
            m_rankedSnapshot = document;
            m_rankedFocusedPath = focusedPath;
            m_rankedScanning = scanning;
            {
                DISKIT_BENCHMARK_SPAN("snapshot.resultsFileTypes");
                UpdateFileTypePresentation(root);
            }
            // A change another surface or the shared core made reaches the
            // window here; the window's own commands advanced it already.
            if (m_selectedNode != previousSelectedNode || m_fileTypeFocusedNode != previousFocusedNode ||
                m_fileTypeMode != previousFileTypeMode || m_groupType != previousGroupType)
            {
                ++m_chartInspection;
            }
            UpdateAggregateControls();
            UpdateCapacityPresentation();
            if (visualizationEntries.Size() > 0)
            {
                auto center = visualizationEntries.At(0);
                // The grouped root (GroupedRoot) of an open group page is named by its type.
                m_centerName = center["nameMessage"].IsObject()
                    ? ps::Message(center["nameMessage"], ps::Text("item.kind.other"))
                    : center["aggregate"].Boolean() && center["kind"].Equals("directory")
                        ? ps::FileType(std::wstring(center["name"].String())) : std::wstring(center["name"].String());
                m_centerBytes = center["bytes"].Integer<uint64_t>();
            }
            else
            {
                m_centerName.clear();
                m_centerBytes = 0;
            }
            m_profileMarks.emplace_back(L"stateAndFileTypesMilliseconds", ProfileCounter());
            bool visualizationChanged = UpdateVisualization(visualizationEntries);
            if (visualizationChanged)
            {
                DrawVisualization();
            }
            bool firstChart = m_profileFirstChartCounter == 0 && visualizationEntries.Size() > 0;
            if (firstChart) m_profileFirstChartCounter = ProfileCounter();
            // The first chart's redraw already refreshed these; a rescan's
            // first chart that matches the kept one was not redrawn.
            if (!firstChart || !visualizationChanged)
            {
                if (previousSelectedNode != m_selectedNode ||
                    previousCurrentNode != m_currentVisualizationNode)
                {
                    PaintMapFocus();
                    UpdateTreemapSelection();
                }
                UpdateSunburstCenter();
                UpdateVisualizationAutomation();
            }
            m_profileMarks.emplace_back(L"chartMilliseconds", ProfileCounter());
            // After the chart, whose drawn colors the markers repeat. Treemap
            // presents only an open group's members.
            if (!TreemapActive() || AggregateListShown()) UpdateRankedItems();
            m_profileMarks.emplace_back(L"rankedItemsMilliseconds", ProfileCounter());
            if (state == L"complete" && m_session)
            {
                du_frontend_snapshot_presented(m_session);
            }
#ifdef DISKIT_PROFILE_DIAGNOSTICS
            if (!m_profileEvidenceWritten &&
                !m_profileEvidence.empty() &&
                (state == L"complete" || state == L"stale" ||
                    state == L"failed"))
            {
                // The receipt copies raw snapshot members, once per scan.
                auto source = JsonObject::Parse(to_hstring(document->Text()));
                JsonObject receipt;
                receipt.SetNamedValue(
                    L"schema", JsonValue::CreateNumberValue(1));
                receipt.SetNamedValue(
                    L"mode",
                    JsonValue::CreateStringValue(
                        L"mft-public"));
                receipt.SetNamedValue(
                    L"processId",
                    JsonValue::CreateNumberValue(GetCurrentProcessId()));
                receipt.SetNamedValue(
                    L"state", JsonValue::CreateStringValue(state));
                receipt.SetNamedValue(
                    L"stale", source.GetNamedValue(L"stale"));
                receipt.SetNamedValue(
                    L"elapsedMilliseconds",
                    source.GetNamedValue(L"elapsedMilliseconds"));
                receipt.SetNamedValue(
                    L"rootName", source.GetNamedValue(L"rootName"));
                receipt.SetNamedValue(
                    L"progress", source.GetNamedValue(L"progress"));
                if (source.HasKey(L"error"))
                {
                    receipt.SetNamedValue(
                        L"error", source.GetNamedValue(L"error"));
                }
                if (source.HasKey(L"performance") &&
                    source.GetNamedValue(L"performance").ValueType() ==
                        JsonValueType::Object)
                {
                    receipt.SetNamedValue(
                        L"performance", source.GetNamedValue(L"performance"));
                }
                receipt.SetNamedValue(
                    L"visualizationCount",
                    JsonValue::CreateNumberValue(visualizationEntries.Size()));
                receipt.SetNamedValue(
                    L"totalListCount", source.GetNamedValue(L"totalListCount"));
                // Native clock from StartScan: first drawn chart and this
                // terminal frame, both after the snapshot was drawn.
                receipt.SetNamedValue(
                    L"nativeFirstChartMilliseconds",
                    JsonValue::CreateNumberValue(
                        ProfileMilliseconds(m_profileStartCounter, m_profileFirstChartCounter)));
                receipt.SetNamedValue(
                    L"nativeTerminalArrivedMilliseconds",
                    JsonValue::CreateNumberValue(
                        ProfileMilliseconds(m_profileStartCounter, m_profileSnapshotArrivedCounter)));
                if (m_bridgeContext)
                {
                    int64_t completeArrived{};
                    int64_t staleArrived{};
                    {
                        std::lock_guard lock(m_bridgeContext->pendingLock);
                        completeArrived = m_bridgeContext->completeArrivedCounter;
                        staleArrived = m_bridgeContext->staleArrivedCounter;
                    }
                    receipt.SetNamedValue(
                        L"nativeCompleteArrivedMilliseconds",
                        JsonValue::CreateNumberValue(
                            ProfileMilliseconds(m_profileStartCounter, completeArrived)));
                    receipt.SetNamedValue(
                        L"nativeStaleArrivedMilliseconds",
                        JsonValue::CreateNumberValue(
                            ProfileMilliseconds(m_profileStartCounter, staleArrived)));
                }
                receipt.SetNamedValue(
                    L"nativeTerminalAcceptedMilliseconds",
                    JsonValue::CreateNumberValue(
                        ProfileMilliseconds(m_profileStartCounter, m_profileSnapshotAcceptedCounter)));
                JsonObject applyStages;
                for (size_t mark = 1; mark < m_profileMarks.size(); ++mark)
                {
                    applyStages.SetNamedValue(
                        m_profileMarks[mark].first,
                        JsonValue::CreateNumberValue(ProfileMilliseconds(
                            m_profileMarks[mark - 1].second, m_profileMarks[mark].second)));
                }
                receipt.SetNamedValue(L"nativeTerminalApply", applyStages);
                receipt.SetNamedValue(
                    L"nativeTerminalSnapshotBytes",
                    JsonValue::CreateNumberValue(static_cast<double>(m_profileSnapshotBytes)));
                receipt.SetNamedValue(
                    L"nativeTerminalPresentedMilliseconds",
                    JsonValue::CreateNumberValue(
                        ProfileMilliseconds(m_profileStartCounter, ProfileCounter())));
                auto encodedReceipt =
                    Utf8(std::wstring(receipt.Stringify().c_str()));
                encodedReceipt.push_back('\n');
                // A new file only, written, flushed and closed before it
                // counts; a failed attempt leaves no file of its own, so the
                // next terminal snapshot or scan can try again.
                std::wstring failure;
                if (WriteDiagnosticFile(m_profileEvidence, encodedReceipt, false, failure) == ERROR_SUCCESS)
                {
                    m_profileEvidenceWritten = true;
                }
                else
                {
                    ReportDiagnosticFailure(L"The profile receipt was not written: " + failure);
                }
            }
#endif
        }
        catch (hresult_error const& error)
        {
            PresentSnapshotError(error);
        }
    }

    void MainWindow::FailSnapshotNumber(std::string_view field)
    {
        auto message = ps::Format("status.snapshot-number-invalid",
            { { L"field", std::wstring(field.begin(), field.end()) } });
        throw hresult_error(E_INVALIDARG, message);
    }

    void MainWindow::PresentSnapshotError(hresult_error const& error)
    {
        StateText().Text(ps::Format("status.snapshot-error", { { L"detail", std::wstring(error.message()) } }));
    }

    void MainWindow::UpdateFileTypePresentation(diskit::json::Value const& snapshot)
    {
        bool nextFileTypeMode = snapshot["listMode"].Equals("fileType");
        bool modeChanged = m_fileTypeMode != nextFileTypeMode;
        auto focusedNode = SnapshotInteger<uint32_t>(snapshot["focusedNode"], "focusedNode", UINT32_MAX);
        bool scopeChanged = focusedNode != m_fileTypeFocusedNode;
        m_fileTypeFocusedNode = focusedNode;
        m_applyingSnapshot = true;
        if (ModeSelector().SelectedIndex() != (nextFileTypeMode ? 1 : 0))
        {
            ModeSelector().SelectedIndex(nextFileTypeMode ? 1 : 0);
        }
        // Present the session's accepted sort, as the mode selector does.
        if (auto ascending = snapshot["ascending"]; ascending.IsBoolean())
        {
            int32_t sortIndex = ascending.Boolean() ? 1 : 0;
            if (SortSelector().SelectedIndex() != sortIndex) SortSelector().SelectedIndex(sortIndex);
        }
        m_applyingSnapshot = false;
        m_fileTypeMode = nextFileTypeMode;
        PresentResultsList();
        UpdateAggregateControls();
        if (!m_fileTypeMode)
        {
            // Nothing presents the selection outside File Types, and the
            // rows read for another folder are not this one's.
            if (scopeChanged)
            {
                m_selectedFileType.clear();
                m_fileTypeRows.clear();
                m_fileTypeListInitialized = false;
            }
            m_fileTypeState = L"inactive";
            if (modeChanged) ApplyAllRegionEmphasis();
            return;
        }

        auto previousFileTypeState = m_fileTypeState;
        m_fileTypeState = snapshot["fileTypeState"].String(L"unavailable");
        std::vector<FileTypeRow> nextRows;
        auto rows = snapshot["fileTypes"];
        nextRows.reserve(rows.Size());
        for (auto row : rows)
        {
            nextRows.push_back(FileTypeRow{
                row["type"].String(L"no type"),
                row["percentage"].Number(),
                SnapshotInteger<uint64_t>(row["bytes"], "fileTypes.bytes")
            });
        }

        bool rebuild = !m_fileTypeListInitialized ||
            nextRows != m_fileTypeRows ||
            previousFileTypeState != m_fileTypeState ||
            (m_fileTypeState == L"ready" &&
                FileTypeList().Items().Size() !=
                    static_cast<uint32_t>(nextRows.size()));
        if (rebuild)
        {
            // As the Results rows, a rebuild keeps focus in the list,
            // on the selected type's row.
            std::vector<winrt::Windows::Foundation::IInspectable> items;
            int32_t focusRow = -1;
            if (m_fileTypeState == L"ready")
            {
                double maximumPercentageWidth = 0;
                double maximumSizeWidth = 0;
                auto measuredTextWidth = [](hstring const& text) {
                    TextBlock probe;
                    probe.Text(text);
                    probe.Measure(Windows::Foundation::Size{
                        std::numeric_limits<float>::infinity(),
                        std::numeric_limits<float>::infinity()
                    });
                    return std::ceil(
                        static_cast<double>(probe.DesiredSize().Width));
                };
                for (auto const& row : nextRows)
                {
                    std::wstring percentageText = ps::Printf("file-type.percentage", { row.percentage });
                    maximumPercentageWidth = std::max(
                        maximumPercentageWidth,
                        measuredTextWidth(hstring(percentageText)));
                    maximumSizeWidth = std::max(
                        maximumSizeWidth,
                        measuredTextWidth(hstring(FormatBytes(row.bytes))));
                }
                for (auto const& row : nextRows)
                {
                    std::wstring percentageText = ps::Printf("file-type.percentage", { row.percentage });
                    ListViewItem item;
                    item.HorizontalContentAlignment(
                        HorizontalAlignment::Stretch);
                    item.Height(48);
                    item.Padding(Thickness{ 8, 5, 8, 5 });
                    std::wstring automationName = ps::Format("file-type.row-accessible", {
                        { L"type", ps::FileType(row.type) }, { L"percent", percentageText },
                        { L"size", FormatBytes(row.bytes) } });
                    Automation::AutomationProperties::SetName(
                        item,
                        hstring(automationName));
                    // A double-click opens the type's group page (D12 decision).
                    item.AddHandler(UIElement::DoubleTappedEvent(),
                        box_value(Input::DoubleTappedEventHandler([this, type = row.type](auto&&, auto&&) {
                            if (m_primaryPress) OpenFileTypePage(type);
                        })), true);
                    Grid content;
                    content.Background(m_transparentBrush);
                    content.ColumnSpacing(12);
                    ColumnDefinition typeColumn;
                    typeColumn.Width(
                        GridLengthHelper::FromValueAndType(
                            1,
                            GridUnitType::Star));
                    content.ColumnDefinitions().Append(typeColumn);
                    ColumnDefinition percentageColumn;
                    percentageColumn.Width(
                        GridLengthHelper::FromPixels(maximumPercentageWidth));
                    content.ColumnDefinitions().Append(percentageColumn);
                    ColumnDefinition sizeColumn;
                    sizeColumn.Width(
                        GridLengthHelper::FromPixels(maximumSizeWidth));
                    content.ColumnDefinitions().Append(sizeColumn);

                    Border selectionIndicator;
                    selectionIndicator.Width(3);
                    selectionIndicator.HorizontalAlignment(
                        HorizontalAlignment::Left);
                    selectionIndicator.VerticalAlignment(
                        VerticalAlignment::Stretch);
                    selectionIndicator.Margin(Thickness{ -6, 4, 0, 4 });
                    selectionIndicator.CornerRadius(CornerRadius{ 2 });
                    selectionIndicator.IsHitTestVisible(false);
                    content.Children().Append(selectionIndicator);

                    // A native tooltip gives the type's description (D14 decision).
                    ToolTipService::SetToolTip(item, box_value(hstring(TypePresentation(row.type).second)));
                    TextBlock typeLabel;
                    typeLabel.Text(ps::FileType(row.type));
                    typeLabel.TextTrimming(
                        TextTrimming::CharacterEllipsis);
                    content.Children().Append(typeLabel);

                    TextBlock percentageLabel;
                    Grid::SetColumn(percentageLabel, 1);
                    percentageLabel.VerticalAlignment(
                        VerticalAlignment::Center);
                    percentageLabel.TextAlignment(TextAlignment::Right);
                    percentageLabel.Text(percentageText);
                    content.Children().Append(percentageLabel);

                    TextBlock sizeLabel;
                    Grid::SetColumn(sizeLabel, 2);
                    sizeLabel.VerticalAlignment(
                        VerticalAlignment::Center);
                    sizeLabel.TextAlignment(TextAlignment::Right);
                    sizeLabel.Text(FormatBytes(row.bytes));
                    content.Children().Append(sizeLabel);
                    item.Content(content);
                    if (row.type == m_selectedFileType) focusRow = static_cast<int32_t>(items.size());
                    items.push_back(item);
                }
            }
            else
            {
                std::wstring text;
                if (m_fileTypeState == L"computing")
                {
                    text = ps::Text("file-type.computing");
                }
                else if (m_fileTypeState == L"empty")
                {
                    text = ps::Text("file-type.empty");
                }
                else if (m_fileTypeState == L"stale")
                {
                    text = ps::Text("file-type.stale");
                }
                else if (m_fileTypeState == L"failed")
                {
                    text = ps::Message(snapshot["fileTypeErrorMessage"], ps::Text("file-type.failed"));
                }
                else
                {
                    text = ps::Text("file-type.unavailable");
                }
                ListViewItem message;
                message.IsEnabled(false);
                message.Content(box_value(hstring(text)));
                Automation::AutomationProperties::SetName(
                    message,
                    hstring(text));
                items.push_back(message);
            }
            ReplaceListRows(FileTypeList(), items, focusRow);
            m_fileTypeRows = std::move(nextRows);
            m_fileTypeListInitialized = true;
            // The Sunburst's type selector lists these rows.
            UpdateTreemapGroupControls();
        }

        // As the shared FileTypeState does: a new focused scope, or accepted
        // rows without the selected type, clear the selection, and the table,
        // region emphasis and automation drop it together.
        if (scopeChanged || (m_fileTypeState == L"ready" &&
            std::none_of(m_fileTypeRows.begin(), m_fileTypeRows.end(),
                [this](FileTypeRow const& row) { return row.type == m_selectedFileType; })))
        {
            ClearFileTypeSelection();
        }

        int32_t selectedIndex = -1;
        for (size_t index = 0; index < m_fileTypeRows.size(); ++index)
        {
            if (m_fileTypeRows[index].type == m_selectedFileType)
            {
                selectedIndex = static_cast<int32_t>(index);
                break;
            }
        }
        m_applyingSnapshot = true;
        SelectListRow(FileTypeList(), selectedIndex);
        m_applyingSnapshot = false;
        UpdateRightPaneSelectionIndicators();
        // An open group page lists its members as ranked rows, which present
        // their own summary and commands.
        if (TypePageShown()) return;
        if (selectedIndex >= 0)
        {
            auto const& selected =
                m_fileTypeRows[static_cast<size_t>(selectedIndex)];
            RankedSelectionSummary().Text(ps::Printf("workspace.type-details", {
                ps::FileType(selected.type), ps::Printf("file-type.percentage", { selected.percentage }),
                FormatBytes(selected.bytes) }));
        }
        else if (m_fileTypeState == L"ready")
        {
            RankedSelectionSummary().Text(ps::Count("file-type.count", m_fileTypeRows.size()));
        }
        else
        {
            RankedSelectionSummary().Text(ps::Text("file-type.none-selected"));
        }
        SetItemCommandsEnabled(false);
    }

    void MainWindow::OpenFileTypePage(std::wstring const& type)
    {
        // The Sunburst groups by type in File Types (D8), so every listed
        // type has a group page there (D12 decision).
        if (!m_session || !m_fileTypeMode || m_fileTypeState != L"ready" || type.empty()) return;
        auto key = to_string(type);
        ++m_chartInspection;
        du_frontend_file_type_group(m_session, key.c_str(), 0);
    }

    void MainWindow::SelectFileType()
    {
        if (m_applyingSnapshot || !m_fileTypeMode) return;
        int32_t index = FileTypeList().SelectedIndex();
        if (index < 0)
        {
            if (FileTypeList().Items().Size() ==
                static_cast<uint32_t>(m_fileTypeRows.size()))
            {
                // The native Multiple-mode toggle clears a clicked selected
                // row; a repeat click keeps it (D12 decision).
                auto listed = std::find_if(m_fileTypeRows.begin(), m_fileTypeRows.end(),
                    [this](auto const& row) { return row.type == m_selectedFileType; });
                if (m_fileTypePressedRow && listed != m_fileTypeRows.end())
                {
                    m_applyingSnapshot = true;
                    FileTypeList().SelectedIndex(static_cast<int32_t>(std::distance(m_fileTypeRows.begin(), listed)));
                    m_applyingSnapshot = false;
                    UpdateRightPaneSelectionIndicators();
                }
                else ClearFileTypeSelection();
            }
            return;
        }
        std::wstring next;
        if (index >= 0 && static_cast<size_t>(index) < m_fileTypeRows.size())
        {
            auto const& row = m_fileTypeRows[static_cast<size_t>(index)];
            next = row.type;
            RankedSelectionSummary().Text(ps::Printf("workspace.type-details", {
                ps::FileType(row.type), ps::Printf("file-type.percentage", { row.percentage }),
                FormatBytes(row.bytes) }));
        }
        if (next == m_selectedFileType) return;
        m_selectedFileType = std::move(next);
        ApplyAllRegionEmphasis();
        UpdateVisualizationAutomation();
    }

    void MainWindow::ClearRankedSelection()
    {
        if (m_selectedNode != UINT32_MAX) ++m_chartInspection;
        m_selectedNode = UINT32_MAX;
        m_applyingSnapshot = true;
        RankedList().SelectedIndex(-1);
        m_applyingSnapshot = false;
        UpdateRightPaneSelectionIndicators();
        SetItemCommandsEnabled(false);
        RankedSelectionSummary().Text(ps::Count("results.ranked-count", m_rankedRows.size()));
        PaintMapFocus();
        UpdateVisualizationAutomation();
        if (m_session) du_frontend_clear_selection(m_session);
    }

    void MainWindow::ClearFileTypeSelection()
    {
        if (m_selectedFileType.empty()) return;
        m_selectedFileType.clear();
        m_applyingSnapshot = true;
        FileTypeList().SelectedIndex(-1);
        m_applyingSnapshot = false;
        UpdateRightPaneSelectionIndicators();
        RankedSelectionSummary().Text(ps::Count("file-type.count", m_fileTypeRows.size()));
        ApplyAllRegionEmphasis();
        UpdateVisualizationAutomation();
    }

    void MainWindow::UpdateRightPaneSelectionIndicators()
    {
        auto update = [this](ListView const& list) {
            for (uint32_t index = 0; index < list.Items().Size(); ++index)
            {
                auto item = list.Items().GetAt(index).try_as<ListViewItem>();
                if (!item) continue;
                auto content = item.Content().try_as<Grid>();
                if (!content || content.Children().Size() == 0) continue;
                auto indicator = content.Children().GetAt(0).try_as<Border>();
                if (!indicator) continue;
                indicator.Background(item.IsSelected()
                    ? ThemeBrushProbe().Background()
                    : m_transparentBrush);
            }
        };
        update(RankedList());
        update(FileTypeList());
    }

    void MainWindow::PresentResultsList()
    {
        // File Types lists the types; an open group page lists its members
        // as ranked rows (D12 decision).
        bool types = m_fileTypeMode && !TypePageShown();
        // Focus in the list being hidden moves to the shown one, not on to
        // the Gathered Clear button. The shown list takes it
        // before the hidden one leaves the layout, so a screen reader never
        // hears the control after it.
        ListView shown = types ? FileTypeList() : RankedList();
        ListView hidden = types ? RankedList() : FileTypeList();
        bool focused = FocusWithin(hidden);
        shown.Visibility(Visibility::Visible);
        if (focused) RestoreListFocus(shown);
        hidden.Visibility(Visibility::Collapsed);
    }

    // Replaces a list's rows. A focused row removed with the others moves
    // focus on to the next control (the Gathered Clear button, or Volumes)
    // at the next layout pass, which a screen reader announces before the
    // list takes focus back. So the focused row stays until the
    // new rows are laid out and the one at focusRow (the first when
    // negative) has focus, and only then leaves.
    void MainWindow::ReplaceListRows(
        ListView const& list,
        std::vector<winrt::Windows::Foundation::IInspectable> const& rows,
        int32_t focusRow)
    {
        auto items = list.Items();
        int32_t kept = -1;
        if (auto root = list.XamlRoot())
        {
            for (auto element = Input::FocusManager::GetFocusedElement(root).try_as<DependencyObject>();
                 element && element != list; element = VisualTreeHelper::GetParent(element))
            {
                if (auto container = element.try_as<ListViewItem>())
                {
                    kept = list.IndexFromContainer(container);
                    break;
                }
            }
        }
        if (kept < 0)
        {
            bool focused = FocusWithin(list);
            items.Clear();
            for (auto const& row : rows) items.Append(row);
            if (focused) RestoreListFocus(list);
            return;
        }
        // Removing and adding rows selects nothing for the user.
        bool applying = std::exchange(m_applyingSnapshot, true);
        for (uint32_t index = items.Size(); index-- > 0;)
        {
            if (index != static_cast<uint32_t>(kept)) items.RemoveAt(index);
        }
        for (auto const& row : rows) items.Append(row);
        bool moved = false;
        if (!rows.empty())
        {
            int32_t target = 1 + std::clamp<int32_t>(focusRow, 0, static_cast<int32_t>(rows.size()) - 1);
            list.ScrollIntoView(items.GetAt(static_cast<uint32_t>(target)));
            list.UpdateLayout();
            if (auto container = list.ContainerFromIndex(target).try_as<Control>())
            {
                moved = container.Focus(FocusState::Programmatic);
            }
        }
        items.RemoveAt(0);
        m_applyingSnapshot = applying;
        // No new row could take focus (a message row is disabled): as before,
        // the list takes it back after the layout pass.
        if (!moved) RestoreListFocus(list);
    }

    void MainWindow::SelectRankedItem()
    {
        if (m_applyingSnapshot) return;
        int32_t index = RankedList().SelectedIndex();
        if (index < 0)
        {
            if (RankedList().Items().Size() ==
                static_cast<uint32_t>(m_rankedRows.size()))
            {
                // The native Multiple-mode toggle clears a clicked selected
                // row; the row's own click unselects it later.
                bool listed = RankedRowFor(m_rankedRows, m_selectedNode) != m_rankedRows.end();
                if (m_rankedPressedRow && listed) ApplyLocalSelection(m_selectedNode);
                else ClearRankedSelection();
            }
            return;
        }
        if (m_session && index >= 0 && static_cast<size_t>(index) < m_rankedRows.size())
        {
            size_t selectedIndex = static_cast<size_t>(index);
            uint32_t node = m_rankedRows[selectedIndex].id;
            ApplyLocalSelection(node);
            du_frontend_select(m_session, node, false);
        }
    }

    void MainWindow::ApplyLocalSelection(uint32_t node)
    {
        uint32_t previous = m_selectedNode;
        if (node != previous) ++m_chartInspection;
        m_selectedNode = node;
        // The chart's Smaller Objects group selects its Results row.
        auto iterator = RankedRowFor(m_rankedRows, node);
        int32_t selectedIndex = iterator == m_rankedRows.end()
            ? -1
            : static_cast<int32_t>(std::distance(m_rankedRows.cbegin(), iterator));

        m_applyingSnapshot = true;
        SelectListRow(RankedList(), selectedIndex);
        m_applyingSnapshot = false;
        UpdateRightPaneSelectionIndicators();

        SetItemCommandsEnabled(iterator != m_rankedRows.end() && RowInspectable(*iterator));
        if (iterator != m_rankedRows.end())
        {
            RankedSelectionSummary().Text(ps::Format("selection.details", {
                { L"name", iterator->name }, { L"kind", iterator->kind },
                { L"size", FormatBytes(iterator->bytes) } }));
        }
        if (previous != node)
        {
            PaintMapFocus();
            UpdateVisualizationAutomation();
        }
    }

    void MainWindow::PresentBreadcrumbs(std::vector<std::pair<uint32_t, std::wstring>> const& crumbs)
    {
        if (crumbs == m_breadcrumbs) return;
        m_breadcrumbs = crumbs;
        // The trail reads as before; each ancestor is a link that opens its
        // folder as a new history entry, and the current folder is text.
        auto text = BreadcrumbText();
        text.Inlines().Clear();
        std::wstring trail;
        std::wstring const separatorText = ps::Text("navigation.breadcrumb-separator");
        for (size_t index = 0; index < crumbs.size(); ++index)
        {
            uint32_t node = crumbs[index].first;
            std::wstring const& name = crumbs[index].second;
            if (index > 0)
            {
                Documents::Run separator;
                separator.Text(separatorText);
                text.Inlines().Append(separator);
                trail += separatorText;
            }
            trail += name;
            Documents::Run run;
            run.Text(name);
            if (index + 1 == crumbs.size())
            {
                text.Inlines().Append(run);
                continue;
            }
            Documents::Hyperlink link;
            link.UnderlineStyle(Documents::UnderlineStyle::None);
            link.Inlines().Append(run);
            Automation::AutomationProperties::SetAutomationId(link,
                hstring(L"navigation.breadcrumb." + std::to_wstring(node)));
            link.Click([this, node](auto&&, auto&&) { if (m_session) { ++m_chartInspection; du_frontend_navigate(m_session, node); } });
            text.Inlines().Append(link);
        }
        Automation::AutomationProperties::SetName(
            text, ps::Format("navigation.breadcrumb-accessible", { { L"path", trail } }));
    }

    void MainWindow::InspectSelectedItem(ShellAction action)
    {
        auto command = action == ShellAction::Open ? OpenButton() : RevealButton();
        if (!command.IsEnabled()) return;
        // The Treemap workspace acts on its shared selection through the item
        // menu's path, whichever surface selected it.
        if (TreemapActive() && m_treeWorkspace->Enabled())
        {
            auto const& state = m_treeWorkspace->State();
            if (state && state->selected) InspectWorkspaceItem(*state->selected, action);
            return;
        }
        if (m_selectedNode == UINT32_MAX) return;
        InspectItem(m_selectedNode, action);
    }

    void MainWindow::InspectItem(uint32_t node, ShellAction action)
    {
        if (!m_session || node == UINT32_MAX) return;
        // The shared session revalidates the retained identity before the
        // native adapter returns a shell path.
        m_chartInspection += 1;
        m_inspectionAction = action;
        du_frontend_inspect(m_session, node, m_chartInspection,
            &MainWindow::InspectionCallback, m_bridgeContext.get());
    }

    void MainWindow::SetItemCommandsEnabled(bool enabled)
    {
        // In the Treemap workspace they follow the shared item actions for
        // the shared selection, on the tree, the map or a member row alike.
        if (TreemapActive() && m_treeWorkspace->Enabled()) enabled = WorkspaceSelectionInspectable();
        SetCommandEnabled(RevealButton(), enabled);
        SetCommandEnabled(OpenButton(), enabled);
    }

    bool MainWindow::HandOffInspection(ShellAction action, std::optional<std::wstring> const& path)
    {
        if (!path) return false;
        return action == ShellAction::Open ? OpenPathInShell(*path) : RevealPathInExplorer(*path);
    }

    void MainWindow::ShowInspectionFailure(TextBlock const& status, std::wstring const& text)
    {
        status.Text(text);
    }

    bool MainWindow::RowInspectable(RankedRow const& row)
    {
        return (du_frontend_item_actions(row.id, row.kindKey.c_str(), row.aggregate, false) & 1) != 0;
    }

    void MainWindow::UpdateAggregateControls()
    {
        // The bridge opens a group only in Ranked Items; File Types hides it.
        bool expanded = m_aggregatePage.pages > 0 && !m_fileTypeMode;
        AggregateBar().Visibility(expanded ? Visibility::Visible : Visibility::Collapsed);
        // Treemap's right column opens and closes with the group.
        if (TreemapActive() && AggregateListShown() != (RightPane().Visibility() == Visibility::Visible))
        {
            ApplyWorkspaceLayout();
        }
        // Members come in the group's own ranked order.
        SortSelector().Visibility(m_fileTypeMode || expanded ? Visibility::Collapsed : Visibility::Visible);
        if (!expanded) return;
        // On the first or last page focus does not pass to the other page
        // button, where a repeated key would page back.
        SetCommandEnabled(AggregatePreviousButton(), m_aggregatePage.page > 0);
        SetCommandEnabled(AggregateNextButton(), m_aggregatePage.page + 1 < m_aggregatePage.pages);
        std::wstring text = m_aggregatePage.state == L"loading"
            ? ps::Text("aggregate.loading")
            : m_aggregatePage.state == L"failed"
                ? ps::Text("aggregate.failed")
                : ps::Format("aggregate.page", {
                    { L"page", ps::FormatInteger(m_aggregatePage.page + 1) },
                    { L"pages", ps::FormatInteger(m_aggregatePage.pages) } });
        AggregatePageText().Text(text);
        ToolTipService::SetToolTip(AggregatePageText(), box_value(hstring(text)));
    }

    void MainWindow::CloseAggregateList()
    {
        // Treemap's member list collapses; keep keyboard focus on the map.
        if (AggregateListShown()) VisualizationCanvas().Focus(FocusState::Programmatic);
        if (m_session) du_frontend_aggregate_page(m_session, 0, -1);
    }

    void MainWindow::UpdateCapacityPresentation()
    {
        // The volume presentation accompanies the Sunburst, as on the other
        // clients; the Treemap workspace keeps its accepted layout.
        bool visible = m_capacity && m_capacity->capacityBytes > 0 && !TreemapActive();
        if (visible == m_capacityPresented && (!visible || m_capacity == m_presentedCapacity)) return;
        m_capacityPresented = visible;
        m_presentedCapacity = visible ? m_capacity : std::nullopt;
        CapacityPanel().Visibility(visible ? Visibility::Visible : Visibility::Collapsed);
        if (!visible) return;
        auto const& capacity = *m_capacity;
        uint64_t const parts[] = { capacity.accountedBytes, capacity.unfinishedBytes,
            capacity.unaccountedBytes, capacity.freeBytes };
        auto columns = CapacityBar().ColumnDefinitions();
        for (uint32_t index = 0; index < 4; ++index)
        {
            // Proportional widths, normalized so star values stay small.
            double share = static_cast<double>(parts[index]) / static_cast<double>(capacity.capacityBytes);
            columns.GetAt(index).Width(parts[index] == 0
                ? GridLengthHelper::FromPixels(0)
                : GridLengthHelper::FromValueAndType(share * 1000.0, GridUnitType::Star));
        }
        CapacityAccountedValue().Text(FormatBytes(capacity.accountedBytes));
        CapacityUnfinishedValue().Text(FormatBytes(capacity.unfinishedBytes));
        CapacityUnaccountedValue().Text(FormatBytes(capacity.unaccountedBytes));
        CapacityFreeValue().Text(FormatBytes(capacity.freeBytes));
        CapacityOverlapText().Visibility(capacity.allocationExceedsUsed ? Visibility::Visible : Visibility::Collapsed);
        std::wstring description = ps::Format("capacity.accessible-description", {
            { L"accounted", FormatBytes(capacity.accountedBytes) },
            { L"unfinished", FormatBytes(capacity.unfinishedBytes) },
            { L"unaccounted", FormatBytes(capacity.unaccountedBytes) },
            { L"free", FormatBytes(capacity.freeBytes) } });
        if (capacity.allocationExceedsUsed)
        {
            description = ps::Format("list.join-sentence", {
                { L"first", description }, { L"second", ps::Text("capacity.overlap-explanation") } });
        }
        Automation::AutomationProperties::SetName(CapacityTitle(), hstring(description));
        ToolTipService::SetToolTip(CapacityBar(), box_value(hstring(description)));
        LayoutCapacityLegend();
    }

    void MainWindow::LayoutCapacityLegend()
    {
        // One row when the four entries fit at their natural width, else two.
        auto legend = CapacityLegend();
        double available = CapacityPanel().ActualWidth();
        if (available <= 0) return;
        double needed = legend.ColumnSpacing() * (legend.Children().Size() - 1);
        for (auto const& child : legend.Children())
        {
            child.Measure({ std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity() });
            needed += child.DesiredSize().Width;
        }
        bool wrap = needed > available;
        int32_t index = 0;
        for (auto const& child : legend.Children())
        {
            auto element = child.as<FrameworkElement>();
            Grid::SetColumn(element, wrap ? index % 2 : index);
            Grid::SetRow(element, wrap ? index / 2 : 0);
            ++index;
        }
    }

    void MainWindow::LayoutResultCommands()
    {
        // simplified: a measured reflow like LayoutCapacityLegend rather than a
        // CommandBar overflow menu, so each command keeps its control, handler,
        // state and tab order. Rows share column widths, so a row can hold
        // fewer commands than its own widths would allow; the window's minimum
        // width holds the widest command (WindowNeed).
        auto bar = ResultCommandBar();
        auto padding = bar.Padding();
        double available = ResultCommandFrame().ActualWidth() - padding.Left - padding.Right;
        if (available <= 0) return;
        // The metric with, in the administrator window, its Running elevated indicator.
        auto badge = MetricGroup();
        auto natural = [](UIElement const& element) {
            element.Measure({ std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity() });
            return static_cast<double>(element.DesiredSize().Width);
        };
        std::vector<FrameworkElement> commands;
        std::vector<double> widths;
        for (auto const& child : bar.Children())
        {
            if (child == badge || child.Visibility() != Visibility::Visible) continue;
            commands.push_back(child.as<FrameworkElement>());
            widths.push_back(natural(child));
        }
        if (commands.empty()) return;
        size_t count = commands.size();
        double spacing = bar.ColumnSpacing();
        double badgeWidth = natural(badge);
        // One row: the commands, an empty star column and the metric.
        double oneRow = badgeWidth + spacing * static_cast<double>(count + 1);
        for (double width : widths) oneRow += width;
        bool wrap = oneRow > available;
        // Otherwise the most commands per row that fit, the metric last.
        size_t perRow = count;
        for (; wrap && perRow > 1; --perRow)
        {
            std::vector<double> columns(perRow, 0.0);
            for (size_t index = 0; index < count; ++index)
            {
                columns[index % perRow] = (std::max)(columns[index % perRow], widths[index]);
            }
            double needed = spacing * static_cast<double>(perRow - 1);
            for (double column : columns) needed += column;
            if ((std::max)(needed, badgeWidth) <= available) break;
        }
        uint32_t columnCount = static_cast<uint32_t>(wrap ? perRow : count + 2);
        uint32_t starColumn = wrap ? columnCount : columnCount - 2;
        auto columns = bar.ColumnDefinitions();
        bool same = columns.Size() == columnCount;
        for (uint32_t index = 0; same && index < columnCount; ++index)
        {
            same = columns.GetAt(index).Width().GridUnitType ==
                (index == starColumn ? GridUnitType::Star : GridUnitType::Auto);
        }
        if (!same)
        {
            columns.Clear();
            for (uint32_t index = 0; index < columnCount; ++index)
            {
                ColumnDefinition definition;
                definition.Width(index == starColumn
                    ? GridLengthHelper::FromValueAndType(1, GridUnitType::Star)
                    : GridLengthHelper::Auto());
                columns.Append(definition);
            }
        }
        uint32_t rowCount = wrap ? static_cast<uint32_t>((count + perRow - 1) / perRow) + 1 : 1;
        auto rows = bar.RowDefinitions();
        while (rows.Size() > rowCount) rows.RemoveAtEnd();
        while (rows.Size() < rowCount)
        {
            RowDefinition definition;
            definition.Height(GridLengthHelper::Auto());
            rows.Append(definition);
        }
        for (size_t index = 0; index < count; ++index)
        {
            Grid::SetColumn(commands[index], static_cast<int32_t>(wrap ? index % perRow : index));
            Grid::SetRow(commands[index], static_cast<int32_t>(wrap ? index / perRow : 0));
        }
        Grid::SetColumn(badge, wrap ? 0 : static_cast<int32_t>(count + 1));
        Grid::SetColumnSpan(badge, wrap ? static_cast<int32_t>(perRow) : 1);
        Grid::SetRow(badge, static_cast<int32_t>(rowCount - 1));
        // A command's width can change the window's need.
        RequestWindowMinimum();
    }

    // The right column's star rows and column gave its panes no minimum: in
    // a short or narrow window Gathered Items left its list no room and cut
    // Run, and in the narrow Treemap column the action picker broke a word
    // too long for it. Each pane now keeps its controls and one
    // list row, and the column the width its selectors, buttons, rows and the
    // picker's longest word need; the window keeps them (WindowNeed).
    void MainWindow::ApplyRightColumnSizes()
    {
        // One list row: the shown list's first realized row, or the theme's
        // least row height before one is realized.
        auto rowHeight = [](ListViewBase const& list) {
            if (auto row = list.ContainerFromIndex(0).try_as<FrameworkElement>(); row && row.ActualHeight() > 0) return row.ActualHeight();
            return unbox_value_or<double>(Application::Current().Resources().TryLookup(box_value(L"ListViewItemMinHeight")), 0.0);
        };
        constexpr float unbounded = std::numeric_limits<float>::infinity();
        // A pane's height less its list's: its margin, border, padding and
        // row spacing (the grid spaces empty rows too), and its other rows'
        // controls as last measured, at their natural heights.
        auto fixedHeight = [](Border const& pane) {
            auto grid = pane.Child().as<Grid>();
            auto margin = pane.Margin();
            auto border = pane.BorderThickness();
            auto padding = grid.Padding();
            uint32_t rows = grid.RowDefinitions().Size();
            double height = margin.Top + margin.Bottom + border.Top + border.Bottom + padding.Top + padding.Bottom +
                grid.RowSpacing() * (rows > 0 ? rows - 1 : 0);
            for (auto const& child : grid.Children())
            {
                // Both panes keep their lists in their third row.
                if (child.Visibility() != Visibility::Visible || Grid::GetRow(child.as<FrameworkElement>()) == 2) continue;
                height += child.DesiredSize().Height;
            }
            return height;
        };
        auto sides = [](Border const& pane) {
            auto border = pane.BorderThickness();
            return border.Left + border.Right;
        };
        bool ranked = RightPane().Visibility() == Visibility::Visible;
        bool gathered = GatheredPane().Visibility() == Visibility::Visible;
        double width = 0;
        if (ranked && RankedHeader().Visibility() == Visibility::Visible)
        {
            // StackWhenNarrow puts Sort below the mode selector.
            ModeSelector().Measure({ unbounded, unbounded });
            SortSelector().Measure({ unbounded, unbounded });
            auto margin = RankedHeader().Margin();
            width = (std::max)(static_cast<double>(ModeSelector().DesiredSize().Width),
                RankedHeader().ColumnSpacing() + SortSelector().DesiredSize().Width) +
                margin.Left + margin.Right + sides(RightPane());
        }
        if (ranked && AggregateBar().Visibility() == Visibility::Visible)
        {
            // The Treemap hides the Ranked header, so an open member page's
            // bar is the column's only header: without Gathered Items the
            // column fell to its star share and cut the bar's buttons (about
            // 105 DIPs at 480). The bar keeps its close
            // and page buttons; the page text between them trims.
            auto margin = AggregateBar().Margin();
            double buttons = AggregateBar().ColumnSpacing() * 3 + margin.Left + margin.Right + sides(RightPane());
            for (auto const& button : { AggregateCloseButton(), AggregatePreviousButton(), AggregateNextButton() })
            {
                if (button.Visibility() != Visibility::Visible) continue;
                button.Measure({ unbounded, unbounded });
                buttons += button.DesiredSize().Width;
            }
            width = (std::max)(width, buttons);
            // Below the buttons, the page text keeps its widest word.
            width = (std::max)(width, margin.Left + margin.Right + sides(RightPane()) + LeastWidth(AggregatePageText()));
        }
        if (gathered)
        {
            // Stacked, the header's second row holds Clear and the actions'
            // Run and Cancel, after the empty first column's spacing.
            double clear = GatheredHeader().ColumnSpacing() + GatheredClearButton().DesiredSize().Width;
            double run = GatheredActions().ColumnSpacing() * 2 + GatheredRunButton().DesiredSize().Width +
                (GatheredCancelButton().Visibility() == Visibility::Visible ? GatheredCancelButton().DesiredSize().Width : 0.0);
            // A label wraps between words; a word wider than the picker's text
            // area broke inside the word, so the area keeps its longest word.
            auto picker = GatheredActionSelector();
            double needed = (std::max)({ clear, run, picker.MinWidth() });
            auto presenter = FindTemplatePart(picker, L"ContentPresenter");
            // The picker's padding and drop-down glyph column around its
            // text, from its template: the presenter's margin (the picker's
            // Padding) and the width of the glyph's column. A reading of the
            // picker's width less its presenter's followed the width this
            // sets: open, it never settled and WinUI ended the app
            // (0xC000027B, "Element not found"), and closed it
            // could still change with the column.
            auto columns = presenter ? VisualTreeHelper::GetParent(presenter).try_as<Grid>() : nullptr;
            if (columns && columns.ColumnDefinitions().Size() > 1 &&
                columns.ColumnDefinitions().GetAt(1).Width().GridUnitType == GridUnitType::Pixel)
            {
                auto margin = presenter.Margin();
                double chrome = margin.Left + margin.Right + columns.ColumnDefinitions().GetAt(1).Width().Value;
                TextBlock probe;
                probe.FontFamily(picker.FontFamily());
                probe.FontSize(picker.FontSize());
                probe.Language(picker.Language());
                double longest = 0;
                for (auto const& label : { GatheredMoveText(), GatheredRecycleText(), GatheredDeleteText() })
                {
                    std::wstring text = label.Text().c_str();
                    for (size_t start = 0; start < text.size();)
                    {
                        size_t end = start;
                        while (end < text.size() && !std::iswspace(text[end])) ++end;
                        if (end > start)
                        {
                            probe.Text(text.substr(start, end - start));
                            probe.Measure({ unbounded, unbounded });
                            longest = (std::max)(longest, static_cast<double>(probe.DesiredSize().Width));
                        }
                        start = end + 1;
                    }
                }
                needed = (std::max)(needed, chrome + std::ceil(longest));
            }
            auto padding = GatheredPane().Child().as<Grid>().Padding();
            width = (std::max)(width, needed + padding.Left + padding.Right + sides(GatheredPane()));
        }
        auto rankedList = FileTypeList().Visibility() == Visibility::Visible ? FileTypeList() : RankedList();
        double rankedHeight = ranked ? fixedHeight(RightPane()) + rowHeight(rankedList) : 0.0;
        double gatheredHeight = gathered ? fixedHeight(GatheredPane()) + rowHeight(GatheredList()) : 0.0;
        width = std::ceil(width);
        m_rightColumnMinWidth = width;
        // The grid gives a star row or column its MinHeight or MinWidth
        // without taking it from the other star, which overran the window, so
        // one whose share is short of its minimum gets the minimum as a fixed
        // size and the other star the rest. Shares: the chart 3, the right
        // column 1 in the Treemap and 2 in the Sunburst; Ranked Items 3 above
        // Gathered Items 2, or either alone.
        auto applyColumn = [](ColumnDefinition const& definition, GridLength const& length) {
            auto current = definition.Width();
            if (current.GridUnitType != length.GridUnitType || std::abs(current.Value - length.Value) > 0.5) definition.Width(length);
        };
        auto applyRow = [](RowDefinition const& definition, GridLength const& length) {
            auto current = definition.Height();
            if (current.GridUnitType != length.GridUnitType || std::abs(current.Value - length.Value) > 0.5) definition.Height(length);
        };
        auto star = [](double value) { return GridLengthHelper::FromValueAndType(value, GridUnitType::Star); };
        bool rightColumn = RightColumn().Visibility() == Visibility::Visible;
        double share = TreemapActive() ? 1.0 : 2.0;
        double chartShare = ChartColumn().Width().Value;
        double available = WorkspaceLayout().ActualWidth() - RightPaneSpacerColumn().Width().Value;
        bool narrow = available * share / (chartShare + share) < width;
        // Likewise a share that leaves the chart card short of its need: the
        // column takes the rest, which cut the Treemap's type page text.
        bool chartShort = !narrow && available * chartShare / (chartShare + share) < m_chartCardMinWidth;
        applyColumn(RightPaneColumn(), !rightColumn ? GridLengthHelper::FromPixels(0)
            : narrow ? GridLengthHelper::FromPixels(width)
            : chartShort ? GridLengthHelper::FromPixels((std::max)(width, std::floor(available - m_chartCardMinWidth))) : star(share));
        double height = RightColumn().ActualHeight();
        bool both = ranked && gathered;
        bool rankedShort = both && height * 3.0 / 5.0 < rankedHeight;
        bool gatheredShort = both && !rankedShort && height * 2.0 / 5.0 < gatheredHeight;
        applyRow(RightPaneRow(), !ranked ? GridLengthHelper::FromPixels(0)
            : rankedShort ? GridLengthHelper::FromPixels(rankedHeight) : star(3));
        applyRow(GatheredRow(), !gathered ? GridLengthHelper::FromPixels(0)
            : gatheredShort ? GridLengthHelper::FromPixels(gatheredHeight) : star(ranked ? 2 : 1));
        bool changed = std::abs(m_rankedMinHeight - rankedHeight) > 0.5 || std::abs(m_gatheredMinHeight - gatheredHeight) > 0.5;
        m_rankedMinHeight = rankedHeight;
        m_gatheredMinHeight = gatheredHeight;
        if (changed) ApplyWorkspaceMinimums();
    }

    bool MainWindow::Elevated()
    {
        static bool const elevated = ProcessIsElevated();
        return elevated;
    }

    bool MainWindow::RevealPathInExplorer(std::wstring const& path)
    {
        std::wstring shellPath = path;
        std::replace(shellPath.begin(), shellPath.end(), L'/', L'\\');
        shellPath = ExplorerPath(shellPath);
        // Still MAX_PATH or longer: only the Shell's own parse reaches it.
        bool tooLongForCommandLine = shellPath.size() >= MAX_PATH;
        DWORD fileAttributes = GetFileAttributesW(shellPath.c_str());
        bool isDirectory = fileAttributes != INVALID_FILE_ATTRIBUTES &&
            (fileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
        auto openDirectory = [&shellPath, isDirectory, tooLongForCommandLine]() {
            if (!isDirectory || tooLongForCommandLine) return false;
            auto result = reinterpret_cast<INT_PTR>(ShellExecuteW(
                nullptr, L"open", shellPath.c_str(), nullptr, nullptr, SW_SHOWNORMAL));
            return result > 32;
        };
        auto selectFile = [&shellPath, isDirectory, tooLongForCommandLine]() {
            if (isDirectory || tooLongForCommandLine) return false;
            std::wstring parameters = L"/select,\"" + shellPath + L"\"";
            auto result = reinterpret_cast<INT_PTR>(ShellExecuteW(
                nullptr, L"open", L"explorer.exe", parameters.c_str(),
                nullptr, SW_SHOWNORMAL));
            return result > 32;
        };
        if (!isDirectory && !tooLongForCommandLine)
        {
            // Explorer's PIDL selection API can report success without
            // presenting a filesystem leaf in the Windows 11 tabbed shell.
            // The documented command-line selection path reliably opens the
            // parent and selects the exact existing file.
            return selectFile();
        }

        PIDLIST_ABSOLUTE item{};
        SFGAOF attributes{};
        if (FAILED(SHParseDisplayName(
                shellPath.c_str(), nullptr, &item, 0, &attributes)) || !item)
        {
            return selectFile() || openDirectory();
        }

        PIDLIST_ABSOLUTE folder = ILCloneFull(item);
        PCUITEMID_CHILD child = ILFindLastID(item);
        if (!folder || !child || !ILRemoveLastID(folder))
        {
            CoTaskMemFree(folder);
            CoTaskMemFree(item);
            return selectFile() || openDirectory();
        }

        HRESULT result = SHOpenFolderAndSelectItems(folder, 1, &child, 0);
        if (FAILED(result) && isDirectory)
        {
            // Some Shell-backed directories cannot be selected reliably in
            // their parent. Reveal still succeeds by opening that directory.
            result = SHOpenFolderAndSelectItems(item, 0, nullptr, 0);
        }
        CoTaskMemFree(folder);
        CoTaskMemFree(item);
        return SUCCEEDED(result) || selectFile() || openDirectory();
    }

    bool MainWindow::OpenPathInShell(std::wstring const& path)
    {
        std::wstring shellPath = path;
        std::replace(shellPath.begin(), shellPath.end(), L'/', L'\\');
        shellPath = ExplorerPath(shellPath);
        if (shellPath.size() < MAX_PATH)
        {
            if (GetFileAttributesW(shellPath.c_str()) == INVALID_FILE_ATTRIBUTES) return false;
            auto result = reinterpret_cast<INT_PTR>(ShellExecuteW(
                nullptr, nullptr, shellPath.c_str(), nullptr, nullptr, SW_SHOWNORMAL));
            return result > 32;
        }
        // Still MAX_PATH or longer: only the Shell's own parse reaches it, so
        // the item opens by its ID list, as Reveal selects it.
        PIDLIST_ABSOLUTE item{};
        if (FAILED(SHParseDisplayName(shellPath.c_str(), nullptr, &item, 0, nullptr)) || !item) return false;
        SHELLEXECUTEINFOW execute{ sizeof(execute) };
        execute.fMask = SEE_MASK_IDLIST;
        execute.lpIDList = item;
        execute.nShow = SW_SHOWNORMAL;
        bool launched = ShellExecuteExW(&execute) != FALSE;
        CoTaskMemFree(item);
        return launched;
    }

    std::wstring MainWindow::ShellFailureText(ShellAction action, std::wstring const& path)
    {
        bool open = action == ShellAction::Open;
        std::wstring shellPath = path;
        std::replace(shellPath.begin(), shellPath.end(), L'/', L'\\');
        // simplified: a failed launch of an existing item whose path stays
        // MAX_PATH or longer, even in its 8.3 form, is put down to that length,
        // whatever the shell's own error (such as a handler that refuses a long
        // path); naming the shell's error would need its code passed up here.
        if (ExplorerPath(shellPath).size() >= MAX_PATH &&
            GetFileAttributesW(ExtendedPath(shellPath).c_str()) != INVALID_FILE_ATTRIBUTES)
        {
            return ps::Format(open ? "inspection.open-failed" : "inspection.reveal-failed", { { L"detail",
                ps::Format("inspection.path-too-long", { { L"limit", ps::FormatInteger(MAX_PATH - 1) } }) } });
        }
        return ps::Text(open ? "inspection.open-launch-failed" : "inspection.reveal-unavailable");
    }

    std::wstring MainWindow::ItemName(diskit::renderer::Item const& item)
    {
        return item.kind == L"fileTypeGroup" || GroupedRoot(item) ? ps::FileType(item.name) : item.name;
    }

    bool MainWindow::UpdateVisualization(diskit::json::Value const& entries)
    {
        std::vector<diskit::renderer::Item> nextItems;
        nextItems.reserve(entries.Size());
        for (auto entry : entries)
        {
            diskit::renderer::Item item;
            item.id = entry["id"].Integer<uint32_t>();
            auto parent = entry["parent"];
            item.hasParent = parent.IsNumber();
            if (item.hasParent) item.parent = parent.Integer<uint32_t>();
            item.depth = entry["depth"].Integer<uint32_t>();
            item.branch = entry["branch"].Integer<int32_t>();
            item.bytes = entry["bytes"].Integer<uint64_t>();
            item.name = entry["nameMessage"].IsObject()
                ? ps::Message(entry["nameMessage"], ps::Text("item.kind.other")) : entry["name"].String();
            item.kind = entry["kind"].String();
            item.hiddenDepth = entry["hiddenDepth"].Integer<uint32_t>();
            item.aggregateMembers = entry["aggregateMembers"].Integer<uint32_t>();
            item.aggregate = entry["aggregate"].Boolean();
            item.incomplete = entry["incomplete"].Boolean();
            if (entry["relativeParentPath"].IsString()) item.relativeParentPath = entry["relativeParentPath"].String();
            nextItems.push_back(std::move(item));
        }
        bool changed = !m_visualizationInitialized ||
            nextItems.size() != m_visualizationItems.size() ||
            !std::equal(nextItems.begin(), nextItems.end(), m_visualizationItems.begin(),
                [](auto const& lhs, auto const& rhs) {
                    return lhs.id == rhs.id &&
                        lhs.hasParent == rhs.hasParent &&
                        lhs.parent == rhs.parent &&
                        lhs.depth == rhs.depth &&
                        lhs.branch == rhs.branch &&
                        lhs.bytes == rhs.bytes &&
                        lhs.name == rhs.name &&
                        lhs.kind == rhs.kind &&
                        lhs.hiddenDepth == rhs.hiddenDepth &&
                        lhs.aggregateMembers == rhs.aggregateMembers &&
                        lhs.aggregate == rhs.aggregate &&
                        lhs.incomplete == rhs.incomplete &&
                        lhs.relativeParentPath == rhs.relativeParentPath;
                });
        if (!changed) return false;
        m_visualizationItems = std::move(nextItems);
        m_visualizationInitialized = true;
        auto hovered = std::find_if(m_visualizationItems.begin(), m_visualizationItems.end(),
            [this](auto const& item) { return item.id == m_hoveredNode; });
        if (hovered == m_visualizationItems.end())
        {
            if (m_hoveredNode != UINT32_MAX) UpdateRankedHover(m_hoveredNode, false);
            m_hoveredNode = UINT32_MAX;
            if (!m_calloutArea) VisualizationCallout().Visibility(Visibility::Collapsed);
        }
        if (m_visualizationItems.size() > 1)
        {
            auto current = std::find_if(m_visualizationItems.begin() + 1, m_visualizationItems.end(),
                [this](auto const& item) { return item.id == m_currentVisualizationNode; });
            if (current == m_visualizationItems.end()) m_currentVisualizationNode = m_visualizationItems[1].id;
        }
        else m_currentVisualizationNode = UINT32_MAX;
        return true;
    }

    // Resize preview: while the canvas keeps changing size, the previous frame
    // is scaled uniformly and centred, and geometry-based hits and details
    // pause. The shared layout and native labels are recomputed once, 180 ms
    // after the last size change; new data or a mode change draws at once.
    void MainWindow::VisualizationSizeChanged()
    {
        auto canvas = VisualizationCanvas();
        // A draw settling its own layout handles the final size itself.
        if (m_settlingVisualization) return;
        float width = static_cast<float>(canvas.ActualWidth());
        float height = static_cast<float>(canvas.ActualHeight());
        bool drawn = m_layoutWidth > 0 && m_layoutHeight > 0 && (m_treemapDrawn || !m_renderedRegions.empty());
        if (!m_resizePreview && std::abs(width - m_layoutWidth) < 0.5f && std::abs(height - m_layoutHeight) < 0.5f)
        {
            return;
        }
        if (!drawn || width <= 0 || height <= 0)
        {
            DrawVisualization();
            return;
        }
        if (!m_resizePreview)
        {
            m_resizePreview = true;
            SetHoveredVisualizationNode(UINT32_MAX, false);
        }
        // Scale the composed frame itself: a XAML transform would make every
        // painted shape render again on each size change.
        float scale = std::min(width / m_layoutWidth, height / m_layoutHeight);
        using namespace winrt::Windows::Foundation::Numerics;
        Hosting::ElementCompositionPreview::GetElementVisual(canvas).TransformMatrix(
            make_float4x4_scale(scale, scale, 1.0f) *
            make_float4x4_translation((width - m_layoutWidth * scale) / 2.0f,
                (height - m_layoutHeight * scale) / 2.0f, 0.0f));
        if (!m_resizeTimer)
        {
            m_resizeTimer = DispatcherQueue().CreateTimer();
            m_resizeTimer.Interval(std::chrono::milliseconds(180));
            m_resizeTimer.IsRepeating(false);
            m_resizeTimer.Tick([weak = get_weak()](auto&&, auto&&) {
                auto window = weak.get();
                if (window && window->m_resizePreview) window->DrawVisualization();
            });
        }
        m_resizeTimer.Stop();
        m_resizeTimer.Start();
    }

    // The hidden-depth disclosure for the presented items. Returns whether its
    // visibility changed, which changes the map's row height.
    void MainWindow::UpdatePresentedHiddenDepth()
    {
        m_presentedHiddenDepth.clear();
        if (m_visualizationItems.size() <= 1) return;
        if (TreemapActive())
        {
            for (auto const& item : m_visualizationItems)
            {
                if (item.hiddenDepth > 0) m_presentedHiddenDepth.emplace(item.id, item.hiddenDepth);
            }
            return;
        }
        auto regions = m_productSunburst.Regions();
        auto depths = m_productSunburst.HiddenDepths();
        for (size_t index = 0; index < regions.size() && index < depths.size(); ++index)
        {
            if (depths[index] > 0) m_presentedHiddenDepth.emplace(regions[index].id, static_cast<uint32_t>(depths[index]));
        }
    }

    uint32_t MainWindow::PresentedHiddenDepth(uint32_t id) const
    {
        auto found = m_presentedHiddenDepth.find(id);
        return found == m_presentedHiddenDepth.end() ? 0 : found->second;
    }

    bool MainWindow::PresentHiddenDepth()
    {
        uint32_t hiddenRegionCount = static_cast<uint32_t>(m_presentedHiddenDepth.size());
        uint32_t maximumHiddenDepth = 0;
        for (auto const& [id, depth] : m_presentedHiddenDepth)
        {
            (void)id;
            maximumHiddenDepth = std::max(maximumHiddenDepth, depth);
        }
        auto visibility = hiddenRegionCount > 0 ? Visibility::Visible : Visibility::Collapsed;
        bool changed = HiddenDepthIndicator().Visibility() != visibility;
        if (hiddenRegionCount > 0)
        {
            std::wstring hiddenText = ps::Format("chart.hidden-depth", {
                { L"boundaries", ps::Count("chart.boundary-count", hiddenRegionCount) },
                { L"levels", ps::Count("chart.up-to-levels", maximumHiddenDepth) } });
            HiddenDepthText().Text(hiddenText);
            Automation::AutomationProperties::SetName(
                HiddenDepthIndicator(), ps::Format("chart.hidden-depth-accessible", { { L"detail", hiddenText } }));
        }
        else
        {
            Automation::AutomationProperties::SetName(HiddenDepthIndicator(), L"");
        }
        HiddenDepthIndicator().Visibility(visibility);
        return changed;
    }

    void MainWindow::DrawVisualization()
    {
        DISKIT_BENCHMARK_SPAN("visualization.draw");
        auto canvas = VisualizationCanvas();
        bool treemap = TreemapActive();
        // The Sunburst projection decides which levels stay undrawn.
        float sizedWidth = static_cast<float>(canvas.ActualWidth());
        float sizedHeight = static_cast<float>(canvas.ActualHeight());
        if (treemap) m_productSunburst.Clear();
        else m_productSunburst.Build(m_visualizationItems, sizedWidth, sizedHeight);
        UpdatePresentedHiddenDepth();
        // The disclosure shares the row below the map: settle its layout first,
        // so the map draws once, at its final size.
        if (PresentHiddenDepth())
        {
            m_settlingVisualization = true;
            if (auto content = Content()) content.UpdateLayout();
            m_settlingVisualization = false;
        }
        // A settled frame replaces any resize preview.
        if (m_resizeTimer) m_resizeTimer.Stop();
        if (std::exchange(m_resizePreview, false))
        {
            Hosting::ElementCompositionPreview::GetElementVisual(canvas).TransformMatrix(
                winrt::Windows::Foundation::Numerics::float4x4::identity());
        }
        m_renderedRegions.clear();
        m_renderedIndex.clear();
        float width = static_cast<float>(canvas.ActualWidth());
        float height = static_cast<float>(canvas.ActualHeight());
        m_layoutWidth = width;
        m_layoutHeight = height;
        m_chartColors.clear();
        if (!treemap && (width != sizedWidth || height != sizedHeight))
        {
            m_productSunburst.Build(m_visualizationItems, width, height);
            UpdatePresentedHiddenDepth();
        }
        // Keyboard order is rebuilt from the regions this draw paints.
        m_visualizationOrder.clear();
        m_productTreemap.Clear();
        m_treemapDrawn = false;
        m_treemapFills.clear();
        m_treemapBorders.clear();
        m_labelLayouts.clear();
        m_emphasisMarks.clear();
        m_paintedTypeMatches.clear();
        m_paintedEmphasis.reset();
        // New geometry invalidates map details anchored to the old layout;
        // a tree row's callout stays.
        if (!m_calloutArea)
        {
            VisualizationCallout().Visibility(Visibility::Collapsed);
            m_chartDetailsNode = UINT32_MAX;
        }
#ifdef DISKIT_WORKSPACE_BENCHMARK
        m_benchmarkLayoutWidth = width;
        m_benchmarkLayoutHeight = height;
#endif
        // Restyling during the draw paints once, at the end.
        m_mapPaintDeferred = true;
        struct ResumePainting
        {
            bool& deferred;
            ~ResumePainting() { deferred = false; }
        } resumePainting{ m_mapPaintDeferred };
        if (m_visualizationItems.size() <= 1 || width <= 0 || height <= 0)
        {
            UpdateTreemapSelection();
            VisualizationSummary().Text(ps::Text("chart.empty"));
            if (!m_calloutArea) VisualizationCallout().Visibility(Visibility::Collapsed);
            UpdateVisualizationAutomation();
            UpdateSunburstCenter();
            m_mapPaintDeferred = false;
            PaintMap();
            return;
        }

        // simplified: every region of the shared projection is drawn, with no
        // native shape cap; the scanner's 10,000-item presentation limit bounds
        // the work. Fills are batched per colour; strokes stay per region.
        uint32_t drawn = 0;
        if (treemap) DrawTreemap(width, height);
        auto sunburstRegions = m_productSunburst.Regions();
        auto hiddenDepths = m_productSunburst.HiddenDepths();
        for (auto const& region : sunburstRegions) m_chartColors.emplace(region.id, region.color);
        auto* factory = m_mapSurface ? m_mapSurface->Factory() : nullptr;
        for (size_t index = 0; index < sunburstRegions.size(); ++index)
        {
            auto const& region = sunburstRegions[index];
            // The shared hit accepts any positive sweep, so each such arc is
            // drawn at its true sweep, however thin; its separator stroke
            // keeps it visible.
            if ((!region.arc && (region.bounds.width < 0.5f || region.bounds.height < 0.5f)) ||
                (region.arc && !(region.sweepDegrees > 0.0f))) continue;
            RenderedRegion rendered{ region.id, region.color, region, nullptr,
                // The shared projection's undrawn deeper levels.
                index < hiddenDepths.size() && hiddenDepths[index] > 0 };
            if (region.arc && factory)
            {
                float centerX = region.bounds.x + region.bounds.width * 0.5f;
                float centerY = region.bounds.y + region.bounds.height * 0.5f;
                auto point = [centerX, centerY](float radius, float degrees) {
                    float radians = degrees * 3.14159265358979323846f / 180.0f;
                    return D2D1::Point2F(centerX + radius * std::cos(radians), centerY + radius * std::sin(radians));
                };
                float end = region.startDegrees + region.sweepDegrees;
                bool splitFullCircle = diskit::renderer::Layout::RequiresSplitFullCircle(region.sweepDegrees);
                auto arcSize = !splitFullCircle && region.sweepDegrees > 180.0f
                    ? D2D1_ARC_SIZE_LARGE : D2D1_ARC_SIZE_SMALL;
                winrt::com_ptr<ID2D1PathGeometry> geometry;
                winrt::com_ptr<ID2D1GeometrySink> sink;
                check_hresult(factory->CreatePathGeometry(geometry.put()));
                check_hresult(geometry->Open(sink.put()));
                sink->BeginFigure(point(region.outerRadius, region.startDegrees), D2D1_FIGURE_BEGIN_FILLED);
                auto arc = [&](float radius, float degrees, D2D1_SWEEP_DIRECTION direction, D2D1_ARC_SIZE size) {
                    sink->AddArc(D2D1::ArcSegment(point(radius, degrees), D2D1::SizeF(radius, radius), 0.0f, direction, size));
                };
                arc(region.outerRadius, splitFullCircle ? region.startDegrees + 180.0f : end,
                    D2D1_SWEEP_DIRECTION_CLOCKWISE, arcSize);
                if (splitFullCircle) arc(region.outerRadius, end, D2D1_SWEEP_DIRECTION_CLOCKWISE, D2D1_ARC_SIZE_SMALL);
                sink->AddLine(point(region.innerRadius, end));
                arc(region.innerRadius, splitFullCircle ? region.startDegrees + 180.0f : region.startDegrees,
                    D2D1_SWEEP_DIRECTION_COUNTER_CLOCKWISE, arcSize);
                if (splitFullCircle)
                {
                    arc(region.innerRadius, region.startDegrees, D2D1_SWEEP_DIRECTION_COUNTER_CLOCKWISE, D2D1_ARC_SIZE_SMALL);
                }
                sink->EndFigure(D2D1_FIGURE_END_CLOSED);
                check_hresult(sink->Close());
                rendered.geometry = geometry;
            }
            m_renderedIndex.emplace(region.id, m_renderedRegions.size());
            m_renderedRegions.push_back(std::move(rendered));
            ++drawn;
        }
        // Keyboard stops, in presented order: exactly the painted regions that
        // hits accept (Treemap: interactive leaf blocks and bordered containers;
        // its paint-only tiny blocks are neither hit nor focused).
        {
            std::unordered_set<uint32_t> stops;
            if (treemap)
            {
                auto regions = m_productTreemap.Regions();
                for (uint32_t index : m_treemapBorders) stops.insert(regions[index].id);
                for (auto const& region : regions)
                {
                    if (!region.container && region.interactive && m_renderedIndex.contains(region.id)) stops.insert(region.id);
                }
            }
            else
            {
                for (auto const& entry : m_renderedIndex) stops.insert(entry.first);
            }
            // The Treemap's view folder, which has no region of its own, is
            // an item, the first one; the Sunburst's is its centre, and
            // nothing acts on the type overview's root.
            auto const& view = m_visualizationItems.front();
            if (treemap && !(GroupedRoot(view) && m_groupType.empty())) m_visualizationOrder.push_back(view.id);
            for (size_t index = 1; index < m_visualizationItems.size(); ++index)
            {
                uint32_t id = m_visualizationItems[index].id;
                if (stops.contains(id)) m_visualizationOrder.push_back(id);
            }
        }
        if (!treemap)
        {
            VisualizationSummary().Text(ps::Format("chart.summary", {
                { L"chart", ps::Text("chart.mode.sunburst") },
                { L"regions", ps::Count("chart.region-count", sunburstRegions.size()) },
                { L"shapes", ps::Count("chart.shape-count", drawn) } }));
        }
        UpdateVisualizationAutomation();
        UpdateSunburstCenter();
        m_mapPaintDeferred = false;
        PaintMap();
    }

    void MainWindow::UpdateVisualizationAutomation()
    {
        auto canvas = VisualizationCanvas();
        // The Results list's Smaller Objects group reads as its chart group.
        uint32_t currentNode = ChartNode(m_currentVisualizationNode);
        auto current = std::find_if(m_visualizationItems.begin(), m_visualizationItems.end(),
            [currentNode](auto const& item) { return item.id == currentNode; });
        if (current == m_visualizationItems.end() || m_visualizationItems.size() <= 1)
        {
            Automation::AutomationProperties::SetName(canvas, ps::Text("chart.accessible-name"));
            Automation::AutomationProperties::SetHelpText(canvas, ps::Text("chart.keyboard-help"));
            UpdateVisualizationItemStatus();
            Automation::AutomationProperties::SetPositionInSet(canvas, 0);
            Automation::AutomationProperties::SetSizeOfSet(canvas, 0);
            return;
        }

        // Position among the items the chart drew, as keyboard traversal visits them.
        size_t position = static_cast<size_t>(std::distance(m_visualizationItems.begin(), current));
        size_t count = m_visualizationItems.size() - 1;
        auto drawn = std::find(m_visualizationOrder.begin(), m_visualizationOrder.end(), current->id);
        if (drawn != m_visualizationOrder.end())
        {
            position = static_cast<size_t>(std::distance(m_visualizationOrder.begin(), drawn)) + 1;
            count = m_visualizationOrder.size();
        }
        // An item selected outside the chart (Results or the tree) that the
        // chart does not draw has no place in its keyboard order, so it is
        // announced as not shown, with no position. A view folder
        // outside that order keeps its place before the first drawn item.
        bool undrawn = drawn == m_visualizationOrder.end() && current != m_visualizationItems.begin();
        if (undrawn) position = count = 0;
        uint32_t hiddenDepth = PresentedHiddenDepth(current->id);
        std::wstring name = ps::Format("chart.region-accessible", {
            { L"chart", ps::Text("chart.accessible-name") }, { L"name", ItemName(*current) } });
        std::wstring detail = ps::Format(undrawn ? "chart.region-help-undrawn" : "chart.region-help", {
            { L"kind", ps::Kind(current->kind) }, { L"size", FormatBytes(current->bytes) },
            { L"depth", ps::FormatInteger(current->depth) },
            { L"position", ps::FormatInteger(position) }, { L"count", ps::FormatInteger(count) } });
        std::vector<std::wstring> notes;
        if (current->incomplete) notes.push_back(ps::Text("item.status.partial"));
        if (hiddenDepth > 0) notes.push_back(ps::Count("chart.hides-levels", hiddenDepth));
        for (auto const& note : notes)
        {
            detail = ps::Format("chart.region-note", { { L"detail", detail }, { L"note", note } });
        }
        // Treemap type emphasis discloses the shared coverage, including partial.
        if (auto match = TypeMatchText(current->id); !match.empty())
        {
            detail = ps::Format("chart.region-sentence", { { L"detail", detail }, { L"sentence", match } });
        }
        Automation::AutomationProperties::SetName(canvas, hstring(name));
        Automation::AutomationProperties::SetHelpText(
            canvas, ps::Format("chart.region-keyboard-help", { { L"detail", detail } }));
        UpdateVisualizationItemStatus();
        Automation::AutomationProperties::SetPositionInSet(canvas, static_cast<int32_t>(position));
        Automation::AutomationProperties::SetSizeOfSet(canvas, static_cast<int32_t>(count));
    }

    // The item status alone follows the hovered item, so a hover change sets
    // only it; the other fields follow the current item and the drawn order.
    // It names the hovered item whatever is current, drawn or not.
    void MainWindow::UpdateVisualizationItemStatus()
    {
        auto canvas = VisualizationCanvas();
        auto hovered = std::find_if(m_visualizationItems.begin(), m_visualizationItems.end(),
            [this](auto const& item) { return item.id == m_hoveredNode; });
        if (hovered != m_visualizationItems.end())
        {
            Automation::AutomationProperties::SetItemStatus(canvas,
                ps::Format("chart.linked-highlight", { { L"name", ItemName(*hovered) } }));
            return;
        }
        uint32_t currentNode = ChartNode(m_currentVisualizationNode);
        bool current = std::any_of(m_visualizationItems.begin(), m_visualizationItems.end(),
            [currentNode](auto const& item) { return item.id == currentNode; });
        if (!current || m_visualizationItems.size() <= 1)
        {
            Automation::AutomationProperties::SetItemStatus(canvas, ps::Text("chart.no-item"));
            return;
        }
        // The chart emphasises only the selected type ("No lightening").
        if (EmphasizedTypeBranch())
        {
            Automation::AutomationProperties::SetItemStatus(canvas,
                ps::Format("chart.types-displayed", { { L"types", ps::FileType(m_selectedFileType) } }));
            return;
        }
        Automation::AutomationProperties::SetItemStatus(canvas, ps::Text(
            currentNode == ChartNode(m_selectedNode) ? "chart.selected-item" : "chart.current-item"));
    }

    void MainWindow::UpdateRankedHover(uint32_t id, bool hovered)
    {
        // In Treemap the workspace tree replaces Ranked Items.
        if (TreemapActive())
        {
            UpdateTreeHover(id, hovered);
            return;
        }
        auto iterator = RankedRowFor(m_rankedRows, id);
        if (iterator == m_rankedRows.end()) return;
        uint32_t index = static_cast<uint32_t>(std::distance(m_rankedRows.cbegin(), iterator));
        if (index >= RankedList().Items().Size()) return;
        auto item = RankedList().Items().GetAt(index).try_as<ListViewItem>();
        if (!item) return;
        auto content = item.Content().try_as<Grid>();
        if (!content) return;
        PaintLinkedRow(content, hovered);
        Automation::AutomationProperties::SetItemStatus(item, RankedRowStatus(m_rankedRows[index].id, hovered));
    }

    // A row linked to the chart's hovered item takes the accent fill, with the
    // theme's on-accent colour on every text: dark or grey text was hard to
    // read there. The tree's percent bar takes the text colour, so
    // it stays apart from the fill and leaves its text as readable. Unlinked,
    // each gets its style's or its row's own colour back.
    void MainWindow::PaintLinkedRow(Panel const& content, bool linked)
    {
        if (!linked && content.Background() == m_transparentBrush) return;
        content.Background(linked ? ThemeBrushProbe().Background() : m_transparentBrush);
        auto paint = [this, linked](auto&& self, Panel const& panel) -> void {
            for (auto const& child : panel.Children())
            {
                if (auto nested = child.try_as<Panel>())
                {
                    self(self, nested);
                }
                else if (auto text = child.try_as<TextBlock>())
                {
                    if (linked) text.Foreground(ThemeOnAccentBrushProbe().Background());
                    else text.ClearValue(TextBlock::ForegroundProperty());
                }
                else if (auto bar = child.try_as<Shapes::Rectangle>())
                {
                    if (linked) bar.Fill(ThemeTextBrushProbe().Foreground());
                    else bar.ClearValue(Shapes::Shape::FillProperty());
                }
            }
        };
        paint(paint, content);
    }

    void MainWindow::SetHoveredVisualizationNode(
        uint32_t id,
        bool showCallout,
        float x,
        float y,
        bool highlightRankedRow)
    {
        DISKIT_BENCHMARK_SPAN("chart.hover");
        // The Results list's Smaller Objects row highlights its chart group.
        id = ChartNode(id);
        auto item = std::find_if(m_visualizationItems.begin(), m_visualizationItems.end(),
            [id](auto const& candidate) { return candidate.id == id; });
        if (item == m_visualizationItems.end()) id = UINT32_MAX;

        uint32_t previous = m_hoveredNode;
        if (previous != id)
        {
            if (m_rankedHoverPainted) UpdateRankedHover(previous, false);
            m_hoveredNode = id;
            m_rankedHoverPainted = highlightRankedRow && id != UINT32_MAX;
            if (m_rankedHoverPainted) UpdateRankedHover(m_hoveredNode, true);
            PaintMapFocus();
            UpdateVisualizationItemStatus();
        }
        else
        {
            bool shouldPaintRanked = highlightRankedRow && id != UINT32_MAX;
            if (m_rankedHoverPainted != shouldPaintRanked)
            {
                UpdateRankedHover(id, shouldPaintRanked);
                m_rankedHoverPainted = shouldPaintRanked;
            }
        }

        if (!showCallout || id == UINT32_MAX)
        {
            // A tree row's callout is not the chart's to close.
            if (m_calloutArea) return;
            VisualizationCallout().Visibility(Visibility::Collapsed);
            m_chartDetailsNode = UINT32_MAX;
            return;
        }
        // Treemap workspace details carry the retained full path.
        if (TreemapActive() && m_treeWorkspace->Enabled())
        {
            ShowChartDetails(id, x, y);
            return;
        }

        item = std::find_if(m_visualizationItems.begin(), m_visualizationItems.end(),
            [id](auto const& candidate) { return candidate.id == id; });
        if (item == m_visualizationItems.end()) return;
        // The same item keeps the details it shows; only the place moves. A
        // draw, which any change of the items brings, closes them first.
        if (id == m_chartDetailsNode && !m_calloutArea &&
            VisualizationCallout().Visibility() == Visibility::Visible)
        {
            PlaceChartDetails(x, y);
            return;
        }
        m_calloutArea = nullptr;
        m_chartDetailsNode = id;
        VisualizationCallout().Width(std::numeric_limits<double>::quiet_NaN());
        CalloutPath().Text(VisualizationItemPath(*item));
        CalloutPath().Visibility(Visibility::Visible);
        CalloutName().Text(ItemName(*item));
        // The grouped root is the file-type group in view.
        CalloutDetail().Text(ps::Format("chart.callout-detail", {
            { L"kind", ps::Kind(GroupedRoot(*item) ? L"fileTypeGroup" : item->kind) }, { L"size", FormatBytes(item->bytes) } }));
        std::wstring context;
        if (item->aggregateMembers > 0)
        {
            context = ps::Count("chart.combined-items", item->aggregateMembers);
        }
        auto append = [&context](std::wstring part) {
            context = context.empty() ? part
                : ps::Format("list.join-bullet", { { L"first", context }, { L"second", part } });
        };
        if (uint32_t hidden = PresentedHiddenDepth(item->id); hidden > 0)
        {
            append(ps::Count("chart.hides-levels", hidden));
        }
        if (item->incomplete)
        {
            append(ps::Text("item.status.partial"));
        }
        CalloutContext().Text(context);
        CalloutContext().Visibility(context.empty() ? Visibility::Collapsed : Visibility::Visible);
        Automation::AutomationProperties::SetName(
            VisualizationCallout(), ps::Format("chart.details-for", { { L"name", ItemName(*item) } }));
        // Measured as the Treemap details are: wrapped detail, the context line
        // and the text size all change the height.
        PlaceChartDetails(x, y);
    }

    void MainWindow::HoverVisualizationAt(winrt::Windows::Foundation::Point point)
    {
        uint32_t id = HitVisualization(point.X, point.Y);
        // The Sunburst center is the folder in view ("Show its details").
        if (id == UINT32_MAX && !TreemapActive() && !m_resizePreview && !m_mapPaintFailed &&
            !m_visualizationItems.empty())
        {
            if (auto center = m_productSunburst.Center();
                center && std::hypot(point.X - center->x, point.Y - center->y) <= center->radius)
            {
                id = m_visualizationItems.front().id;
            }
        }
        if (id != UINT32_MAX && id == m_hoveredNode)
        {
            // The same item: a shown callout follows the pointer, and a
            // waiting one opens where the pointer is.
            if (!m_calloutArea && VisualizationCallout().Visibility() == Visibility::Visible)
            {
                SetHoveredVisualizationNode(id, true, point.X, point.Y);
            }
            else if (!m_hoverPendingTree && m_hoverPendingNode == id) m_hoverPendingPoint = point;
            return;
        }
        SetHoveredVisualizationNode(id, false, point.X, point.Y);
        if (id != UINT32_MAX) StartHoverDelay(false, id, point);
    }

    void MainWindow::StartHoverDelay(bool tree, uint32_t id, winrt::Windows::Foundation::Point point)
    {
        m_hoverPendingTree = tree;
        m_hoverPendingNode = id;
        m_hoverPendingPoint = point;
        if (!m_hoverTimer)
        {
            // One short delay for chart and tree callouts: 400 ms, the
            // Windows default mouse hover time (D14 decision).
            m_hoverTimer = DispatcherQueue().CreateTimer();
            m_hoverTimer.Interval(std::chrono::milliseconds(400));
            m_hoverTimer.IsRepeating(false);
            m_hoverTimer.Tick([weak = get_weak()](auto&&, auto&&) {
                auto self = weak.get();
                if (!self) return;
                uint32_t node = std::exchange(self->m_hoverPendingNode, UINT32_MAX);
                auto at = self->m_hoverPendingPoint;
                if (node == UINT32_MAX) return;
                if (self->m_hoverPendingTree)
                {
                    if (self->m_treeHoverNode == node) self->ShowTreeDetails(node, at);
                }
                else if (self->m_hoveredNode == node)
                {
                    self->SetHoveredVisualizationNode(node, true, at.X, at.Y);
                }
            });
        }
        m_hoverTimer.Stop();
        m_hoverTimer.Start();
    }

    void MainWindow::CancelHoverDelay()
    {
        m_hoverPendingNode = UINT32_MAX;
        if (m_hoverTimer) m_hoverTimer.Stop();
    }

    // A Sunburst item's full path: the folder in view, then the chart's own
    // ancestry. Groups disclose that they have no path; a type-grouped file
    // carries its folder relative to the folder in view.
    std::wstring MainWindow::VisualizationItemPath(diskit::renderer::Item const& item) const
    {
        if (m_visualizationItems.empty()) return {};
        uint32_t center = m_visualizationItems.front().id;
        if (item.id == center) return m_rankedFocusedPath;
        if (item.kind == L"fileTypeGroup") return ps::Text("workspace.detail-type");
        if (item.aggregate) return ps::Text("workspace.detail-aggregate");
        std::wstring relative;
        if (item.relativeParentPath)
        {
            relative = *item.relativeParentPath;
            std::replace(relative.begin(), relative.end(), L'/', L'\\');
            if (!relative.empty()) relative += L'\\';
            relative += item.name;
        }
        // A type-grouped file's chart parent is its group, so it skips the walk.
        for (auto const* step = item.relativeParentPath ? nullptr : &item; step && step->id != center;)
        {
            if (step->aggregate || step->kind == L"fileTypeGroup" || !step->hasParent)
            {
                relative.clear();
                break;
            }
            relative = relative.empty() ? step->name : step->name + L"\\" + relative;
            auto parent = std::find_if(m_visualizationItems.begin(), m_visualizationItems.end(),
                [step](auto const& candidate) { return candidate.id == step->parent; });
            step = parent == m_visualizationItems.end() ? nullptr : &*parent;
            if (!step) relative.clear();
        }
        if (!relative.empty())
        {
            std::wstring path = m_rankedFocusedPath;
            if (!path.empty() && path.back() != L'\\' && path.back() != L'/') path += L'\\';
            return path + relative;
        }
        return ps::Text("workspace.path-unavailable");
    }

    void MainWindow::UpdateSunburstCenter()
    {
        auto button = SunburstCenterButton();
        auto canvas = VisualizationCanvas();
        double diameter = std::min(canvas.ActualWidth(), canvas.ActualHeight()) * 0.22;
        // The centre shows its name, size and parent where it holds them
        // (SunburstCenterNeed), and only the parent arrow below that, where
        // that one line fits inside the button's padding.
        double need = SunburstCenterNeed(1);
        auto padding = button.Padding();
        TextBlock arrowProbe;
        std::wstring const arrow{ L"\x2191" };
        arrowProbe.Text(arrow);
        arrowProbe.Measure({ std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity() });
        double least = std::hypot(arrowProbe.DesiredSize().Width + padding.Left + padding.Right,
            arrowProbe.DesiredSize().Height + padding.Top + padding.Bottom);
        bool visible = m_visualizationMode == diskit::renderer::Mode::Sunburst &&
            m_visualizationItems.size() > 1 && diameter >= least;
        button.Visibility(visible ? Visibility::Visible : Visibility::Collapsed);
        if (!visible) return;

        // A large chart's centre stops growing at 148 DIPs, or at its need
        // where the text size makes that larger.
        diameter = std::min(std::max(148.0, need), diameter);
        button.Width(diameter);
        button.Height(diameter);
        button.CornerRadius(CornerRadius{ static_cast<float>(diameter * 0.5) });
        button.IsEnabled(true);
        button.IsHitTestVisible(m_canGoParent);
        button.IsTabStop(m_canGoParent);
        bool roomy = diameter >= need;
        // The labels stay inside the circle at any translation's length: the
        // XAML wraps them (the root label at word boundaries) and then trims,
        // and a small circle has room for one line each.
        // simplified: a width fraction and a line count rather than the chord
        // at each line's height, so a full-width line's ends near the top or
        // bottom of the circle are approximate; measuring each line against
        // its chord is the upgrade if a layout shows them clipped.
        for (auto const& label : { SunburstCenterName(), SunburstCenterParent() })
        {
            label.MaxWidth(diameter * 0.8);
            label.MaxLines(diameter >= SunburstCenterNeed(2) ? 2 : 1);
        }
        SunburstCenterName().Visibility(roomy ? Visibility::Visible : Visibility::Collapsed);
        SunburstCenterSize().Visibility(roomy ? Visibility::Visible : Visibility::Collapsed);
        SunburstCenterName().Text(m_centerName);
        SunburstCenterSize().Text(FormatBytes(m_centerBytes));
        SunburstCenterParent().Text(roomy
            ? (m_canGoParent ? ps::Format("navigation.parent-arrow", { { L"label", ps::Text("navigation.parent-short") } }) : ps::Text("chart.current-root"))
            : std::wstring(m_canGoParent ? L"\x2191" : L""));
        SunburstCenterParent().Visibility(
            roomy || m_canGoParent ? Visibility::Visible : Visibility::Collapsed);
        Automation::AutomationProperties::SetName(button, ps::Format(
            m_canGoParent ? "chart.center-parent-accessibility" : "chart.center-root-accessibility",
            { { L"name", m_centerName }, { L"bytes", FormatBytes(m_centerBytes) } }));
    }

    uint32_t MainWindow::HitGroupedCentre(float x, float y) const
    {
        if (TreemapActive() || m_visualizationItems.empty() || !GroupedRoot(m_visualizationItems.front())) return UINT32_MAX;
        auto center = m_productSunburst.Center();
        return center && std::hypot(x - center->x, y - center->y) <= center->radius
            ? m_visualizationItems.front().id : UINT32_MAX;
    }

    void MainWindow::SelectVisualizationItem(float x, float y, bool activate)
    {
        uint32_t node = HitVisualization(x, y);
        if (node == UINT32_MAX) node = HitGroupedCentre(x, y);
        if (node == UINT32_MAX) return;
        bool root = !m_visualizationItems.empty() && node == m_visualizationItems.front().id;
        // Nothing acts on the type overview's root, before the repeat-click
        // deselect and the map's shared click; on an open type
        // page the root is that group, which selects as a group does.
        if (root && GroupedRoot(m_visualizationItems.front()) && m_groupType.empty()) return;
        if (!root) m_currentVisualizationNode = node;
        if (!activate)
        {
            m_gatherClicked = UINT32_MAX;
            // A repeat click on the selected chart item deselects it
            // (reversing D2 for the charts).
            // simplified: the first click of a double-click on the selected
            // item deselects before the open reselects it; defer the clear by
            // the double-click time if the brief flash matters. The Results
            // list's Smaller Objects row stands for the chart's group in its
            // folder, which it outlines.
            if (node == ChartNode(m_selectedNode))
            {
                ClearRankedSelection();
                return;
            }
        }
        // A single map click is the shared workspace pointer command: select
        // without changing the displayed root.
        if (!activate && TreemapActive() && m_treeWorkspace->Enabled())
        {
            m_treeWorkspace->Command(7, node);
            return;
        }
        SelectVisualizationNode(node, activate);
    }

    void MainWindow::GatherClickVisualizationNode(uint32_t node, bool keyboard)
    {
        auto item = std::find_if(m_visualizationItems.begin(), m_visualizationItems.end(),
            [node](auto const& candidate) { return candidate.id == node; });
        if (item == m_visualizationItems.end()) return;
        // Nothing acts on the type overview's root, before the map's shared
        // click selects it (as a plain click does).
        if (GroupedRoot(*item) && m_groupType.empty()) return;
        if (item != m_visualizationItems.begin()) m_currentVisualizationNode = node;
        uint32_t selected = m_selectedNode;
        // Selection follows the click at once; the toggle keeps any later
        // selection.
        if (TreemapActive() && m_treeWorkspace->Enabled()) m_treeWorkspace->Command(2, node);
        else if (GroupedRoot(*item)) return;
        else SelectVisualizationNode(node, false);
        // Groups and the scan root are never gatherable: a Gather click only
        // selects them (D5 decision).
        bool synthetic = item->aggregate || item->kind == L"fileTypeGroup";
        std::string kind = to_string(hstring(item->kind));
        if ((du_frontend_item_actions(node, kind.c_str(), synthetic, false) & 2) != 0)
        {
            // A keyboard Gather click adds or removes the item alone and
            // leaves it selected.
            if (keyboard) RequestGather(node);
            else RequestChartGather(node, kind, synthetic, selected);
        }
    }

    uint32_t MainWindow::ChartNode(uint32_t node) const
    {
        auto chartItem = [this](auto&& match) {
            return std::find_if(m_visualizationItems.begin(), m_visualizationItems.end(), match);
        };
        if (node == UINT32_MAX || chartItem([node](auto const& item) { return item.id == node; }) != m_visualizationItems.end())
        {
            return node;
        }
        // The list's group is the focused folder's; while its member page
        // lists the members, its row is gone and the page names it.
        // simplified: the chart group in the same folder stands for the
        // list's, though the two group by different size thresholds and can
        // hold different members; a shared group identity from the core is
        // the upgrade if they must match.
        std::optional<uint32_t> parent;
        auto row = std::find_if(m_rankedRows.begin(), m_rankedRows.end(),
            [node](auto const& candidate) { return candidate.id == node; });
        if (row != m_rankedRows.end()) { if (row->aggregate) parent = row->parent; }
        else if (MemberPageOpen() && m_aggregatePage.id == node) parent = m_rankedContext.focusedNode;
        if (!parent) return node;
        auto group = chartItem([&parent](auto const& item) {
            return item.aggregate && item.kind == L"aggregate" && item.hasParent && item.parent == *parent;
        });
        return group == m_visualizationItems.end() ? node : group->id;
    }

    std::vector<MainWindow::RankedRow>::const_iterator MainWindow::RankedRowFor(
        std::vector<RankedRow> const& rows, uint32_t node) const
    {
        auto row = std::find_if(rows.begin(), rows.end(),
            [node](auto const& candidate) { return candidate.id == node; });
        if (row != rows.end() || node == UINT32_MAX) return row;
        // simplified: as in ChartNode, the groups match by folder alone.
        auto group = std::find_if(m_visualizationItems.begin(), m_visualizationItems.end(), [node](auto const& item) {
            return item.id == node && item.aggregate && item.kind == L"aggregate" && item.hasParent;
        });
        if (group == m_visualizationItems.end()) return rows.end();
        return std::find_if(rows.begin(), rows.end(),
            [&group](auto const& candidate) { return candidate.aggregate && candidate.parent == group->parent; });
    }

    void MainWindow::SelectVisualizationNode(uint32_t node, bool activate)
    {
        if (!m_session || node == UINT32_MAX) return;
        // The type-grouped chart's root is no item of the scan: the type
        // overview's takes no action, and an open group page's is that group,
        // whose page is open already, so activating it only selects it.
        if (!m_visualizationItems.empty() && node == m_visualizationItems.front().id &&
            GroupedRoot(m_visualizationItems.front()))
        {
            if (m_groupType.empty()) return;
            activate = false;
        }
        if (activate) ++m_chartInspection;
        // Activating the open group leaves its member page open (D6
        // decision); the shared activation only opens it.
        ApplyLocalSelection(node);
        du_frontend_select(m_session, node, activate);
    }

    void MainWindow::MoveVisualizationCurrent(int32_t delta, bool absolute, bool end)
    {
        if (m_visualizationItems.size() <= 1) return;
        // Presented order; Sunburst visits only the levels its projection drew.
        auto const& order = m_visualizationOrder;
        if (order.empty()) return;
        size_t next = 0;
        if (absolute) next = end ? order.size() - 1 : 0;
        else
        {
            auto current = std::find(order.begin(), order.end(), m_currentVisualizationNode);
            size_t offset = current == order.end() ? 0 : static_cast<size_t>(std::distance(order.begin(), current));
            int64_t wrapped = (static_cast<int64_t>(offset) + delta) % static_cast<int64_t>(order.size());
            if (wrapped < 0) wrapped += static_cast<int64_t>(order.size());
            next = static_cast<size_t>(wrapped);
        }
        m_currentVisualizationNode = order[next];
        if (m_session) SelectVisualizationNode(m_currentVisualizationNode, false);
        else DrawVisualization();
        ShowFocusedChartDetails();
    }

    void MainWindow::HandleVisualizationKey(Input::KeyRoutedEventArgs const& event)
    {
        using winrt::Windows::System::VirtualKey;
        switch (event.Key())
        {
        case VirtualKey::Left:
        case VirtualKey::Up:
            MoveVisualizationCurrent(-1, false, false); event.Handled(true); break;
        case VirtualKey::Right:
        case VirtualKey::Down:
            MoveVisualizationCurrent(1, false, false); event.Handled(true); break;
        case VirtualKey::Home:
            MoveVisualizationCurrent(0, true, false); event.Handled(true); break;
        case VirtualKey::End:
            MoveVisualizationCurrent(0, true, true); event.Handled(true); break;
        case VirtualKey::PageUp:
        case VirtualKey::PageDown:
            // Nothing, and the Results page's scroller does not take them
            // from the focused chart.
            event.Handled(true); break;
        case VirtualKey::Escape:
            // An open member page closes before any other Escape meaning
            // (D6 decision).
            if (MemberPageOpen())
            {
                CloseAggregateList();
                event.Handled(true);
            }
            else if (VisualizationCallout().Visibility() == Visibility::Visible)
            {
                if (m_calloutArea) HideTreeDetails();
                else SetHoveredVisualizationNode(UINT32_MAX, false);
                event.Handled(true);
            }
            // With nothing to close and no scan to cancel, Escape deselects;
            // a running scan's Escape reaches the window.
            else if (!CancelButton().IsEnabled() && m_selectedNode != UINT32_MAX)
            {
                ClearRankedSelection();
                event.Handled(true);
            }
            break;
        case VirtualKey::Enter:
            if (m_session && m_currentVisualizationNode != UINT32_MAX)
            {
                SelectVisualizationNode(m_currentVisualizationNode, true);
                event.Handled(true);
            }
            break;
        case VirtualKey::Space:
            // Space acts as a click on the current item: it selects, and
            // Ctrl+Space or Space in Gather Items mode is a keyboard Gather
            // click (D11 decision).
            if (m_session && m_currentVisualizationNode != UINT32_MAX)
            {
                if (GatherInput()) GatherClickVisualizationNode(m_currentVisualizationNode, true);
                else SelectVisualizationNode(m_currentVisualizationNode, false);
                event.Handled(true);
            }
            break;
        default:
            break;
        }
    }
}

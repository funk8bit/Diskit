#include "pch.h"
#include "App.xaml.h"
#include "MainWindow.xaml.h"
#include "ProductStrings.h"
#include "resource.h"
#include <shellapi.h>

using namespace winrt;
using namespace Microsoft::UI::Xaml;

namespace winrt::DiskitWinApp::implementation
{
    App::App()
    {
#if defined _DEBUG && !defined DISABLE_XAML_GENERATED_BREAK_ON_UNHANDLED_EXCEPTION
        UnhandledException([](IInspectable const&, UnhandledExceptionEventArgs const&)
        {
            if (IsDebuggerPresent())
            {
                __debugbreak();
            }
        });
#endif
    }

    // Sets the title bar and taskbar icons at the window's DPI, choosing the
    // matching entries from the embedded multi-resolution icon.
    void App::ApplyWindowIcons()
    {
        UINT const dpi = GetDpiForWindow(m_windowHandle);
        if (dpi == 0 || dpi == m_iconDpi || dpi == m_iconFailedDpi) return;
        auto load = [dpi](int metric) {
            int const size = GetSystemMetricsForDpi(metric, dpi);
            return static_cast<HICON>(LoadImageW(GetModuleHandleW(nullptr),
                MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON, size, size, LR_DEFAULTCOLOR));
        };
        HICON bigIcon = load(SM_CXICON);
        DWORD error = bigIcon ? ERROR_SUCCESS : GetLastError();
        HICON smallIcon = load(SM_CXSMICON);
        if (!smallIcon && error == ERROR_SUCCESS) error = GetLastError();
        if (!bigIcon || !smallIcon)
        {
            if (bigIcon) DestroyIcon(bigIcon);
            if (smallIcon) DestroyIcon(smallIcon);
            // The window keeps the default icon.
            m_iconFailedDpi = dpi;
            wchar_t note[160]{};
            swprintf_s(note, L"diskit: the window icon could not be loaded at %u DPI (error %lu); the window keeps the default icon.\n",
                dpi, error);
            OutputDebugStringW(note);
            return;
        }
        SendMessageW(m_windowHandle, WM_SETICON, ICON_BIG, reinterpret_cast<LPARAM>(bigIcon));
        SendMessageW(m_windowHandle, WM_SETICON, ICON_SMALL, reinterpret_cast<LPARAM>(smallIcon));
        if (m_bigIcon) DestroyIcon(m_bigIcon);
        if (m_smallIcon) DestroyIcon(m_smallIcon);
        m_bigIcon = bigIcon;
        m_smallIcon = smallIcon;
        m_iconDpi = dpi;
    }

    void App::OnLaunched([[maybe_unused]] LaunchActivatedEventArgs const& args)
    {
        // The UI language is fixed before any window text is read.
        std::wstring language;
        {
            int count{};
            PWSTR* values = CommandLineToArgvW(GetCommandLineW(), &count);
            for (int i = 1; values && i + 1 < count; ++i)
            {
                if (std::wstring_view(values[i]) == L"--language") language = values[i + 1];
            }
            if (values) LocalFree(values);
        }
        ps::Initialize(language);
        // Keep Both names created on disk follow the UI language.
        du_frontend_copy_names(winrt::to_string(ps::Text("operation.copy-suffix")).c_str(),
            winrt::to_string(ps::Text("operation.copy-number")).c_str());
        auto implementation = make_self<MainWindow>();
        std::wstring scanPath;
        bool useMFT = false;
        uint32_t maximumMFTReadSize = 4'194'304;
        bool reuseMFTReadBuffer = true;
        bool avoidCommonMFTAttributeCopy = true;
        bool useContiguousMFTDisplayNameDecoding = true;
        bool collectMFTTreeStoreAttribution = false;
        bool useSingleProbeNameInterning = true;
        bool collectMFTEdgeAttribution = false;
#ifdef DISKIT_PROFILE_DIAGNOSTICS
        std::wstring profileEvidence;
#endif
#ifdef DISKIT_WORKSPACE_BENCHMARK
        std::wstring workspaceBenchmark;
#endif
        int count{};
        PWSTR* values = CommandLineToArgvW(GetCommandLineW(), &count);
        if (values)
        {
            for (int i = 1; i < count; ++i)
            {
                std::wstring_view value(values[i]);
                if (value == L"--scan" && i + 1 < count)
                {
                    // Each selector sets path and mode together; the last wins.
                    scanPath = values[++i];
                    useMFT = false;
                }
                else if (value == L"--mft-scan" && i + 1 < count)
                {
                    scanPath = values[++i];
                    useMFT = true;
                }
#ifdef DISKIT_PROFILE_DIAGNOSTICS
                // Developer profiling only: a receipt path and MFT tuning.
                // Shipping builds accept none of these switches.
                else if (value == L"--profile-evidence" && i + 1 < count)
                {
                    profileEvidence = values[++i];
                }
                else if (value == L"--mft-read-size" && i + 1 < count)
                {
                    wchar_t* end{};
                    unsigned long parsed = wcstoul(values[++i], &end, 10);
                    if (end && *end == L'\0' &&
                        (parsed == 1'048'576 || parsed == 4'194'304))
                    {
                        maximumMFTReadSize = static_cast<uint32_t>(parsed);
                    }
                    else
                    {
                        LocalFree(values);
                        throw hresult_invalid_argument(
                            L"--mft-read-size must be 1048576 or 4194304");
                    }
                }
                else if (value == L"--mft-reuse-read-buffer")
                {
                    reuseMFTReadBuffer = true;
                }
                else if (value == L"--mft-no-reuse-read-buffer")
                {
                    reuseMFTReadBuffer = false;
                }
                else if (value == L"--mft-avoid-common-attribute-copy")
                {
                    avoidCommonMFTAttributeCopy = true;
                }
                else if (value == L"--mft-preserve-common-attribute-copy")
                {
                    avoidCommonMFTAttributeCopy = false;
                }
                else if (value == L"--mft-contiguous-display-name-decoding")
                {
                    useContiguousMFTDisplayNameDecoding = true;
                }
                else if (value == L"--mft-generic-display-name-decoding")
                {
                    useContiguousMFTDisplayNameDecoding = false;
                }
                else if (value == L"--mft-edge-attribution")
                {
                    collectMFTEdgeAttribution = true;
                }
                else if (value == L"--mft-store-attribution")
                {
                    collectMFTTreeStoreAttribution = true;
                }
                else if (value == L"--mft-single-probe-name-interning")
                {
                    useSingleProbeNameInterning = true;
                }
                else if (value == L"--mft-separate-name-interning-probes")
                {
                    useSingleProbeNameInterning = false;
                }
#endif
#ifdef DISKIT_WORKSPACE_BENCHMARK
                else if (value == L"--workspace-benchmark" && i + 1 < count)
                {
                    workspaceBenchmark = values[++i];
                }
#endif
                else if (value == L"--language" && i + 1 < count) ++i;
            }
            LocalFree(values);
        }
        implementation->ConfigureFlowDirection(ps::RightToLeft());
#ifdef DISKIT_PROFILE_DIAGNOSTICS
        implementation->ConfigureProfileEvidence(profileEvidence);
#endif
        m_window = *implementation;
        m_window.Activate();
        check_hresult(m_window.as<::IWindowNative>()->get_WindowHandle(&m_windowHandle));
        ApplyWindowIcons();
        // The window's icons follow its DPI; XamlRoot reports monitor scale
        // changes. Its minimum size follows its content (MainWindow::WindowNeed).
        auto content = m_window.Content().as<FrameworkElement>();
        auto followScale = [this](XamlRoot const& root) {
            root.Changed([this](auto&&, auto&&) { ApplyWindowIcons(); });
        };
        if (auto root = content.XamlRoot()) followScale(root);
        else content.Loaded([content, followScale](auto&&, auto&&) {
            followScale(content.XamlRoot());
        });
#ifdef DISKIT_WORKSPACE_BENCHMARK
        // The benchmark starts its own timed scan once the window presents.
        if (!workspaceBenchmark.empty())
        {
            implementation->ConfigureWorkspaceBenchmark(workspaceBenchmark, scanPath);
            scanPath.clear();
        }
#endif
        if (!scanPath.empty())
        {
            implementation->StartScan(
                scanPath,
                useMFT,
                maximumMFTReadSize,
                reuseMFTReadBuffer,
                avoidCommonMFTAttributeCopy,
                useContiguousMFTDisplayNameDecoding,
                collectMFTTreeStoreAttribution,
                useSingleProbeNameInterning,
                collectMFTEdgeAttribution);
        }
    }
}

#pragma once

#include "App.xaml.g.h"

namespace winrt::DiskitWinApp::implementation
{
    struct App : AppT<App>
    {
        App();
        void OnLaunched(Microsoft::UI::Xaml::LaunchActivatedEventArgs const&);

    private:
        void ApplyWindowIcons();

        winrt::Microsoft::UI::Xaml::Window m_window{ nullptr };
        HWND m_windowHandle{};
        UINT m_iconDpi{};
        // The DPI whose icons failed to load: not retried, nor reported
        // again, until the DPI changes.
        UINT m_iconFailedDpi{};
        HICON m_bigIcon{};
        HICON m_smallIcon{};
    };
}

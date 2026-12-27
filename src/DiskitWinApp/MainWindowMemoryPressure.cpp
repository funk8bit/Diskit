// Native memory-pressure delivery. Windows reports low physical memory
// through a memory resource notification; the shared session then evicts its
// reproducible scanner caches. The current scan and its presentation stay.
#include "pch.h"
#include "MainWindow.xaml.h"

#include <cwchar>

namespace winrt::DiskitWinApp::implementation
{
    void MainWindow::StartMemoryPressureMonitor()
    {
        StopMemoryPressureMonitor();
        uint64_t generation = ++m_memoryPressureGeneration;
        try
        {
            auto monitor = std::make_unique<MemoryPressureMonitor>();
            monitor->signal = CreateMemoryResourceNotification(LowMemoryResourceNotification);
            if (!monitor->signal)
            {
                MemoryPressureMonitorFailed(generation, L"CreateMemoryResourceNotification",
                    HRESULT_FROM_WIN32(GetLastError()));
                return;
            }
            monitor->stop = CreateEventW(nullptr, TRUE, FALSE, nullptr);
            if (!monitor->stop)
            {
                MemoryPressureMonitorFailed(generation, L"CreateEventW", HRESULT_FROM_WIN32(GetLastError()));
                return;
            }
            HANDLE stop = monitor->stop;
            HANDLE signal = monitor->signal;
            monitor->thread = std::thread([stop, signal, generation,
                                              dispatcher = DispatcherQueue(), weak = get_weak()] {
                // Only a requested stop ends the watch quietly; a failed wait
                // or query is reported to the window.
                auto fail = [&](wchar_t const* operation, HRESULT failure) {
                    try
                    {
                        dispatcher.TryEnqueue([weak, generation, operation, failure] {
                            if (auto window = weak.get()) window->MemoryPressureMonitorFailed(generation, operation, failure);
                        });
                    }
                    catch (...)
                    {
                        // simplified: a failure that cannot even be posted (out
                        // of memory) reaches only the debugger, and the source
                        // keeps reading as watched; the upgrade path is a
                        // report allocated before the thread starts.
                        OutputDebugStringW(L"diskit: memory-pressure monitoring stopped, and its failure could not be posted.\n");
                    }
                };
                try
                {
                    HANDLE handles[] = { stop, signal };
                    for (;;)
                    {
                        DWORD woke = WaitForMultipleObjects(2, handles, FALSE, INFINITE);
                        if (woke == WAIT_OBJECT_0) return;
                        // Events are never abandoned and an infinite wait never
                        // times out, so anything else is WAIT_FAILED.
                        if (woke != WAIT_OBJECT_0 + 1)
                        {
                            return fail(L"WaitForMultipleObjects", HRESULT_FROM_WIN32(GetLastError()));
                        }
                        dispatcher.TryEnqueue([weak] {
                            if (auto window = weak.get()) window->ForwardMemoryPressure();
                        });
                        // The notification stays signaled while memory is low:
                        // forward once per episode, then wait for it to clear.
                        BOOL low = TRUE;
                        while (low)
                        {
                            DWORD waited = WaitForSingleObject(stop, 1000);
                            if (waited == WAIT_OBJECT_0) return;
                            if (waited != WAIT_TIMEOUT)
                            {
                                return fail(L"WaitForSingleObject", HRESULT_FROM_WIN32(GetLastError()));
                            }
                            if (!QueryMemoryResourceNotification(signal, &low))
                            {
                                return fail(L"QueryMemoryResourceNotification", HRESULT_FROM_WIN32(GetLastError()));
                            }
                        }
                    }
                }
                catch (...)
                {
                    fail(L"Forwarding memory pressure", CaughtFailure());
                }
            });
            m_memoryPressure = std::move(monitor);
        }
        catch (...)
        {
            // The monitor's handles close with it; no thread runs.
            MemoryPressureMonitorFailed(generation, L"Starting the monitor thread", CaughtFailure());
        }
    }

    void MainWindow::StopMemoryPressureMonitor()
    {
        m_memoryPressure.reset();
    }

    // simplified: monitoring is not retried. A failed create, wait or query
    // on valid handles means exhausted resources or a defect, and an
    // automatic retry could spin; the ceiling is a window that releases no
    // caches under memory pressure until diskit restarts, and the upgrade
    // path is a bounded restart with backoff.
    void MainWindow::MemoryPressureMonitorFailed(uint64_t generation, wchar_t const* operation, HRESULT failure)
    {
        // A replaced monitor's failure no longer describes this window.
        if (generation != m_memoryPressureGeneration) return;
        m_memoryPressure.reset();
        wchar_t code[11]{};
        swprintf_s(code, L"0x%08X", static_cast<uint32_t>(failure));
        // strings-check: not presented (the debugger only)
        std::wstring message = L"Memory-pressure monitoring stopped: " + std::wstring(operation) +
            L" failed with " + code + L" (" + std::wstring(hresult_error(failure).message()) +
            L"). Low memory no longer releases shared caches; restart diskit to monitor again.";
        OutputDebugStringW((L"diskit: " + message + L"\n").c_str());
        // strings-check: end
    }

    void MainWindow::ForwardMemoryPressure()
    {
        if (!m_session) return;
        // Windows signals only near exhaustion, so this is the critical level:
        // query and layout caches and the tree snapshot cache are released.
        du_frontend_memory_pressure(m_session, true);
    }
}

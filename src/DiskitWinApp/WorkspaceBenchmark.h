#pragma once

// Opt-in Windows workspace benchmark build only. Shipping and contract
// builds compile every span to nothing; the benchmark build accumulates
// UI-thread durations of named production operations.
#ifdef DISKIT_WORKSPACE_BENCHMARK
#include <windows.h>

#include <cstdint>
#include <map>
#include <string>
#include <vector>

namespace diskit::benchmark
{
    struct Accumulator
    {
        uint64_t count{};
        double total{};
        double maximum{};
        std::vector<double> samples;
    };

    inline double Now() noexcept
    {
        static double const frequency = [] {
            LARGE_INTEGER value{};
            QueryPerformanceFrequency(&value);
            return static_cast<double>(value.QuadPart);
        }();
        LARGE_INTEGER value{};
        QueryPerformanceCounter(&value);
        return static_cast<double>(value.QuadPart) * 1000.0 / frequency;
    }

    inline std::map<std::string, Accumulator>& Spans()
    {
        static std::map<std::string, Accumulator> spans;
        return spans;
    }

    // Start of the current sample, for latencies measured across threads.
    inline double& SampleStart()
    {
        static double start{};
        return start;
    }

    inline void Record(char const* name, double milliseconds)
    {
        auto& span = Spans()[name];
        ++span.count;
        span.total += milliseconds;
        if (milliseconds > span.maximum) span.maximum = milliseconds;
        // Bounded raw samples; totals and counts stay exact beyond the bound.
        if (span.samples.size() < 100'000) span.samples.push_back(milliseconds);
    }

    // The UI thread runs every span, so nested spans need no synchronization.
    class Scope
    {
    public:
        explicit Scope(char const* name) noexcept : m_name(name), m_start(Now()) {}
        ~Scope() { Record(m_name, Now() - m_start); }
        Scope(Scope const&) = delete;
        Scope& operator=(Scope const&) = delete;

    private:
        char const* m_name;
        double m_start;
    };
}

#define DISKIT_BENCHMARK_JOIN2(a, b) a##b
#define DISKIT_BENCHMARK_JOIN(a, b) DISKIT_BENCHMARK_JOIN2(a, b)
#define DISKIT_BENCHMARK_SPAN(name) \
    ::diskit::benchmark::Scope DISKIT_BENCHMARK_JOIN(diskitBenchmarkSpan, __LINE__){ name }
#else
#define DISKIT_BENCHMARK_SPAN(name) ((void)0)
#endif

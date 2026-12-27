#pragma once

#include <d2d1_1.h>
#include <dwrite.h>

#include <cstdint>
#include <functional>
#include <vector>

#include <winrt/Microsoft.UI.Composition.h>
#include <winrt/Microsoft.UI.Dispatching.h>
#include <winrt/Microsoft.UI.Xaml.h>

namespace diskit::paint
{
    // Map painting layers: Direct2D draws into composition drawing surfaces
    // hosted as one element's child visual. Maps present thousands of blocks,
    // and one XAML element per block cost layout, rendering and memory for
    // each block on every draw and restyle. Geometry, colours and hits stay
    // the shared core's; this only paints them.
    class MapSurface final
    {
    public:
        using Paint = std::function<void(ID2D1DeviceContext*)>;

        MapSurface(winrt::Microsoft::UI::Xaml::UIElement const& host, uint32_t layers);
        ~MapSurface();
        MapSurface(MapSurface const&) = delete;
        MapSurface& operator=(MapSurface const&) = delete;

        // Size in DIPs at the given rasterization scale. Returns whether the
        // surfaces changed size, which discards their contents.
        bool Resize(float width, float height, float scale);
        // Clears one layer and paints it, once more on a replacement when the
        // device was lost. Returns the failure when the device, its surfaces
        // or the drawing failed (the layer keeps its previous pixels); paint's
        // exceptions propagate.
        HRESULT Draw(uint32_t layer, Paint const& paint);
        ID2D1Factory1* Factory() const noexcept { return m_factory.get(); }
        IDWriteFactory* Text() const noexcept { return m_text.get(); }
        float Width() const noexcept { return m_width; }
        float Height() const noexcept { return m_height; }
        float Scale() const noexcept { return m_scale; }

        // Raised (asynchronously) after the rendering device was replaced:
        // every layer must be painted again.
        std::function<void()> Lost;

    private:
        bool Ready() const noexcept;
        HRESULT EnsureDevice();
        HRESULT ReplaceDevice();
        HRESULT DrawLayer(uint32_t layer, Paint const& paint);
        void NotifyLost();

        winrt::Microsoft::UI::Xaml::UIElement m_host{ nullptr };
        winrt::Microsoft::UI::Dispatching::DispatcherQueue m_dispatcher{ nullptr };
        winrt::Microsoft::UI::Composition::Compositor m_compositor{ nullptr };
        winrt::Microsoft::UI::Composition::ContainerVisual m_container{ nullptr };
        winrt::Microsoft::UI::Composition::CompositionGraphicsDevice m_graphics{ nullptr };
        winrt::event_token m_replacedToken{};
        std::vector<winrt::Microsoft::UI::Composition::SpriteVisual> m_visuals;
        std::vector<winrt::Microsoft::UI::Composition::CompositionDrawingSurface> m_surfaces;
        winrt::com_ptr<ID2D1Factory1> m_factory;
        winrt::com_ptr<IDWriteFactory> m_text;
        winrt::com_ptr<ID2D1Device> m_device;
        float m_width{ 0 };
        float m_height{ 0 };
        float m_scale{ 1 };
        int32_t m_pixelWidth{ 1 };
        int32_t m_pixelHeight{ 1 };
        bool m_lostPending{ false };
        std::shared_ptr<bool> m_alive{ std::make_shared<bool>(true) };
    };
}

#include "pch.h"
#include "MapSurface.h"

#include <d3d11.h>
#include <dxgi.h>

#include <winrt/Microsoft.Graphics.DirectX.h>
#include <winrt/Microsoft.UI.Composition.Interop.h>
#include <winrt/Microsoft.UI.Xaml.Hosting.h>

#include <cmath>

using namespace winrt;
namespace Composition = winrt::Microsoft::UI::Composition;

namespace diskit::paint
{
    namespace
    {
        bool DeviceLost(HRESULT result) noexcept
        {
            return result == DXGI_ERROR_DEVICE_REMOVED || result == DXGI_ERROR_DEVICE_RESET ||
                result == D2DERR_RECREATE_TARGET;
        }
    }

    MapSurface::MapSurface(Microsoft::UI::Xaml::UIElement const& host, uint32_t layers) : m_host(host)
    {
        m_dispatcher = Microsoft::UI::Dispatching::DispatcherQueue::GetForCurrentThread();
        D2D1_FACTORY_OPTIONS options{};
        check_hresult(D2D1CreateFactory(D2D1_FACTORY_TYPE_MULTI_THREADED, __uuidof(ID2D1Factory1),
            &options, m_factory.put_void()));
        check_hresult(DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory),
            reinterpret_cast<::IUnknown**>(m_text.put())));
        m_compositor = Microsoft::UI::Xaml::Hosting::ElementCompositionPreview::GetElementVisual(host).Compositor();
        m_container = m_compositor.CreateContainerVisual();
        for (uint32_t layer = 0; layer < layers; ++layer)
        {
            auto visual = m_compositor.CreateSpriteVisual();
            m_container.Children().InsertAtTop(visual);
            m_visuals.push_back(visual);
        }
        Microsoft::UI::Xaml::Hosting::ElementCompositionPreview::SetElementChildVisual(host, m_container);
    }

    MapSurface::~MapSurface()
    {
        *m_alive = false;
        try
        {
            if (m_graphics) m_graphics.RenderingDeviceReplaced(m_replacedToken);
            Microsoft::UI::Xaml::Hosting::ElementCompositionPreview::SetElementChildVisual(m_host, nullptr);
        }
        catch (...)
        {
        }
    }

    bool MapSurface::Ready() const noexcept
    {
        return m_device && m_graphics && m_replacedToken && m_surfaces.size() == m_visuals.size();
    }

    // The device, graphics device, replacement handler and every layer surface
    // are committed together, only when all were created; a failure commits
    // none of them and is returned.
    HRESULT MapSurface::EnsureDevice()
    {
        if (Ready()) return S_OK;
        com_ptr<ID3D11Device> direct3D;
        HRESULT result = S_OK;
        for (auto driver : { D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_WARP })
        {
            result = D3D11CreateDevice(nullptr, driver, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                nullptr, 0, D3D11_SDK_VERSION, direct3D.put(), nullptr, nullptr);
            if (SUCCEEDED(result)) break;
        }
        if (FAILED(result)) return result;
        com_ptr<ID2D1Device> device;
        result = m_factory->CreateDevice(direct3D.as<IDXGIDevice>().get(), device.put());
        if (FAILED(result)) return result;
        if (m_graphics)
        {
            // Surfaces survive; their contents are lost and repainted.
            result = m_graphics.as<Composition::ICompositionGraphicsDeviceInterop>()->SetRenderingDevice(device.get());
            if (SUCCEEDED(result)) m_device = device;
            return result;
        }
        try
        {
            Composition::ICompositionGraphicsDevice created{ nullptr };
            check_hresult(m_compositor.as<Composition::ICompositorInterop>()->CreateGraphicsDevice(device.get(), &created));
            auto graphics = created.as<Composition::CompositionGraphicsDevice>();
            std::vector<Composition::CompositionDrawingSurface> surfaces;
            for (auto const& visual : m_visuals)
            {
                auto surface = graphics.CreateDrawingSurface(
                    { static_cast<float>(m_pixelWidth), static_cast<float>(m_pixelHeight) },
                    Microsoft::Graphics::DirectX::DirectXPixelFormat::B8G8R8A8UIntNormalized,
                    Microsoft::Graphics::DirectX::DirectXAlphaMode::Premultiplied);
                auto brush = m_compositor.CreateSurfaceBrush(surface);
                brush.Stretch(Composition::CompositionStretch::Fill);
                // A failure after this leaves brushes of uncommitted, empty
                // surfaces; the next success replaces every one.
                visual.Brush(brush);
                visual.Size({ m_width, m_height });
                surfaces.push_back(surface);
            }
            m_replacedToken = graphics.RenderingDeviceReplaced([this, alive = m_alive](auto&&, auto&&) {
                if (!*alive) return;
                NotifyLost();
            });
            m_graphics = graphics;
            m_surfaces = std::move(surfaces);
            m_device = device;
            return S_OK;
        }
        catch (...)
        {
            return to_hresult();
        }
    }

    // Returns the replacement's failure, which leaves no device for the next
    // draw to use. Every layer's pixels went with the lost device: Lost asks
    // for them again.
    HRESULT MapSurface::ReplaceDevice()
    {
        m_device = nullptr;
        HRESULT replaced = EnsureDevice();
        NotifyLost();
        return replaced;
    }

    void MapSurface::NotifyLost()
    {
        if (m_lostPending || !m_dispatcher) return;
        m_lostPending = true;
        // A queue that refuses is shutting down; a later loss tries again.
        if (!m_dispatcher.TryEnqueue([this, alive = m_alive] {
            if (!*alive) return;
            m_lostPending = false;
            if (Lost) Lost();
        })) m_lostPending = false;
    }

    bool MapSurface::Resize(float width, float height, float scale)
    {
        if (!(scale > 0)) scale = 1;
        int32_t pixelWidth = std::max(1, static_cast<int32_t>(std::ceil(std::max(0.0f, width) * scale)));
        int32_t pixelHeight = std::max(1, static_cast<int32_t>(std::ceil(std::max(0.0f, height) * scale)));
        m_width = width;
        m_height = height;
        m_scale = scale;
        for (auto const& visual : m_visuals) visual.Size({ std::max(0.0f, width), std::max(0.0f, height) });
        if (pixelWidth == m_pixelWidth && pixelHeight == m_pixelHeight) return false;
        m_pixelWidth = pixelWidth;
        m_pixelHeight = pixelHeight;
        for (auto const& surface : m_surfaces) surface.Resize({ pixelWidth, pixelHeight });
        return true;
    }

    // A layer whose device was lost is drawn again, once, on the replacement;
    // a second loss is returned and leaves no device, so a lasting
    // loss stays within the caller's recovery budget.
    HRESULT MapSurface::Draw(uint32_t layer, Paint const& paint)
    {
        HRESULT result = DrawLayer(layer, paint);
        if (!DeviceLost(result)) return result;
        if (HRESULT replaced = ReplaceDevice(); FAILED(replaced)) return replaced;
        result = DrawLayer(layer, paint);
        if (DeviceLost(result)) m_device = nullptr;
        return result;
    }

    HRESULT MapSurface::DrawLayer(uint32_t layer, Paint const& paint)
    {
        if (HRESULT ready = EnsureDevice(); FAILED(ready)) return ready;
        if (layer >= m_surfaces.size()) return E_BOUNDS;
        auto interop = m_surfaces[layer].as<Composition::ICompositionDrawingSurfaceInterop>();
        com_ptr<ID2D1DeviceContext> context;
        POINT offset{};
        HRESULT result = interop->BeginDraw(nullptr, __uuidof(ID2D1DeviceContext), context.put_void(), &offset);
        if (FAILED(result)) return result;
        float dpi = 96.0f * m_scale;
        context->SetDpi(dpi, dpi);
        // The update object is a shared atlas: draw only inside this surface.
        context->SetTransform(D2D1::Matrix3x2F::Translation(offset.x / m_scale, offset.y / m_scale));
        context->PushAxisAlignedClip(D2D1::RectF(0, 0, m_pixelWidth / m_scale, m_pixelHeight / m_scale),
            D2D1_ANTIALIAS_MODE_ALIASED);
        context->Clear(D2D1::ColorF(0, 0, 0, 0));
        context->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
        try
        {
            paint(context.get());
        }
        catch (...)
        {
            context->PopAxisAlignedClip();
            interop->EndDraw();
            throw;
        }
        context->PopAxisAlignedClip();
        return interop->EndDraw();
    }
}

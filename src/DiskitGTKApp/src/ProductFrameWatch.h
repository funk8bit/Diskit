#pragma once
#include <gtk/gtk.h>
#include <functional>
#include <utility>
#include <vector>

// Frame-synchronized native work that runs only while something may still
// change. arm() installs a tick callback; each frame runs `frame`, and the
// callback is removed once `frame` reports no change for `quiet` consecutive
// frames, so an idle window lets its frame clock stop.
class DiskitFrameWatch final {
public:
    DiskitFrameWatch(GtkWidget *widget, std::function<bool()> frame, int quiet = 3)
        : widget_(GTK_WIDGET(g_object_ref(widget))), frame_(std::move(frame)), quiet_(quiet) {}
    ~DiskitFrameWatch()
    {
        for (auto [object, handler] : handlers_) {
            g_signal_handler_disconnect(object, handler);
            g_object_unref(object);
        }
        if (tick_ != 0) gtk_widget_remove_tick_callback(widget_, tick_);
        g_object_unref(widget_);
    }
    DiskitFrameWatch(const DiskitFrameWatch &) = delete;
    DiskitFrameWatch &operator=(const DiskitFrameWatch &) = delete;

    void arm()
    {
        remaining_ = quiet_;
        if (tick_ == 0) tick_ = gtk_widget_add_tick_callback(widget_, tick, this, nullptr);
    }
    // Arms on every emission of `signal` for as long as the watch lives.
    void armOn(gpointer object, const char *signal)
    {
        const gulong handler = g_signal_connect_swapped(object, signal,
            G_CALLBACK(+[](DiskitFrameWatch *self) { self->arm(); }), this);
        handlers_.emplace_back(G_OBJECT(g_object_ref(object)), handler);
    }

private:
    static gboolean tick(GtkWidget *, GdkFrameClock *, gpointer data)
    {
        auto *self = static_cast<DiskitFrameWatch *>(data);
        if (self->frame_()) self->remaining_ = self->quiet_;
        else if (--self->remaining_ <= 0) {
            self->tick_ = 0;
            return G_SOURCE_REMOVE;
        }
        return G_SOURCE_CONTINUE;
    }
    GtkWidget *widget_;
    std::function<bool()> frame_;
    int quiet_;
    int remaining_ = 0;
    guint tick_ = 0;
    std::vector<std::pair<GObject *, gulong>> handlers_;
};

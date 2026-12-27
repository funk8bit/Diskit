#include "ProductNeedBin.h"

#include <algorithm>

namespace {

struct DiskitNeedBin {
    GtkWidget parentInstance;
    GtkWidget *child;
    std::function<int(GtkOrientation)> *need;
};

struct DiskitNeedBinClass {
    GtkWidgetClass parentClass;
};

G_DEFINE_TYPE(DiskitNeedBin, diskit_need_bin, GTK_TYPE_WIDGET)

void diskit_need_bin_measure(GtkWidget *widget, GtkOrientation orientation, int forSize,
    int *minimum, int *natural, int *, int *)
{
    auto *self = reinterpret_cast<DiskitNeedBin *>(widget);
    *minimum = *natural = 0;
    if (!self->child || !gtk_widget_should_layout(self->child)) return;
    gtk_widget_measure(self->child, orientation, forSize, minimum, natural, nullptr, nullptr);
    if (self->need && *self->need) *minimum = std::max(*minimum, (*self->need)(orientation));
    *natural = std::max(*natural, *minimum);
}

void diskit_need_bin_size_allocate(GtkWidget *widget, int width, int height, int baseline)
{
    auto *self = reinterpret_cast<DiskitNeedBin *>(widget);
    if (self->child && gtk_widget_should_layout(self->child)) gtk_widget_allocate(self->child, width, height, baseline, nullptr);
}

// The child's expand flags, as it would state them unwrapped: a wrapped list
// that expands still takes the free height.
void diskit_need_bin_compute_expand(GtkWidget *widget, gboolean *hexpand, gboolean *vexpand)
{
    auto *self = reinterpret_cast<DiskitNeedBin *>(widget);
    *hexpand = self->child && gtk_widget_compute_expand(self->child, GTK_ORIENTATION_HORIZONTAL);
    *vexpand = self->child && gtk_widget_compute_expand(self->child, GTK_ORIENTATION_VERTICAL);
}

void diskit_need_bin_dispose(GObject *object)
{
    auto *self = reinterpret_cast<DiskitNeedBin *>(object);
    g_clear_pointer(&self->child, gtk_widget_unparent);
    G_OBJECT_CLASS(diskit_need_bin_parent_class)->dispose(object);
}

void diskit_need_bin_finalize(GObject *object)
{
    delete reinterpret_cast<DiskitNeedBin *>(object)->need;
    G_OBJECT_CLASS(diskit_need_bin_parent_class)->finalize(object);
}

void diskit_need_bin_class_init(DiskitNeedBinClass *needClass)
{
    G_OBJECT_CLASS(needClass)->dispose = diskit_need_bin_dispose;
    G_OBJECT_CLASS(needClass)->finalize = diskit_need_bin_finalize;
    GTK_WIDGET_CLASS(needClass)->measure = diskit_need_bin_measure;
    GTK_WIDGET_CLASS(needClass)->size_allocate = diskit_need_bin_size_allocate;
    GTK_WIDGET_CLASS(needClass)->compute_expand = diskit_need_bin_compute_expand;
}

void diskit_need_bin_init(DiskitNeedBin *) {}

int shownChildHeight(GtkWidget *list)
{
    for (auto *child = gtk_widget_get_first_child(list); child; child = gtk_widget_get_next_sibling(child)) {
        if (!gtk_widget_get_visible(child)) continue;
        int minimum = 0;
        gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, -1, &minimum, nullptr, nullptr, nullptr);
        return minimum;
    }
    return 0;
}

} // namespace

GtkWidget *diskit_need_bin_new(GtkWidget *child, std::function<int(GtkOrientation)> need)
{
    auto *self = reinterpret_cast<DiskitNeedBin *>(g_object_new(diskit_need_bin_get_type(), nullptr));
    self->need = new std::function<int(GtkOrientation)>(std::move(need));
    self->child = child;
    gtk_widget_set_parent(child, GTK_WIDGET(self));
    return GTK_WIDGET(self);
}

int diskit_first_row_height(GtkWidget *list)
{
    if (!GTK_IS_COLUMN_VIEW(list)) return shownChildHeight(list);
    // The column view's children are its header and its list of rows.
    int need = 0;
    for (auto *child = gtk_widget_get_first_child(list); child; child = gtk_widget_get_next_sibling(child)) {
        if (!gtk_widget_get_visible(child)) continue;
        if (GTK_IS_LIST_VIEW(child)) {
            need += shownChildHeight(child);
        } else {
            int minimum = 0;
            gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, -1, &minimum, nullptr, nullptr, nullptr);
            need += minimum;
        }
    }
    return need;
}

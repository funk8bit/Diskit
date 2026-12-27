#pragma once
#include <gtk/gtk.h>

// Removes a widget from whichever container holds it, so an owner's last
// reference finalizes the subtree while the owner still exists.
inline void diskit_detach_widget(GtkWidget *widget)
{
    auto *parent = gtk_widget_get_parent(widget);
    if (parent == nullptr) return;
    if (GTK_IS_BOX(parent)) gtk_box_remove(GTK_BOX(parent), widget);
    else if (GTK_IS_STACK(parent)) gtk_stack_remove(GTK_STACK(parent), widget);
    else if (GTK_IS_PANED(parent)) {
        if (gtk_paned_get_start_child(GTK_PANED(parent)) == widget) gtk_paned_set_start_child(GTK_PANED(parent), nullptr);
        else gtk_paned_set_end_child(GTK_PANED(parent), nullptr);
    } else g_critical("diskit_detach_widget: unsupported parent %s", G_OBJECT_TYPE_NAME(parent));
}

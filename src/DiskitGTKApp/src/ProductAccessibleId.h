#pragma once
#include <gtk/gtk.h>
#include <string>

// A floating button whose accessible ID (AT-SPI AccessibleId) is `id`, so
// assistive technology and automation can find it whatever its label says.
// GTK exports a GtkBuilder object ID as that property and has no other public
// way to set one, so the button comes from a one-object builder description.
inline GtkWidget *diskit_identified_button(const char *id, const char *label)
{
    // strings-check: not presented (GtkBuilder markup)
    const auto description = std::string("<interface><object class=\"GtkButton\" id=\"") + id + "\"/></interface>";
    // strings-check: end
    auto *builder = gtk_builder_new_from_string(description.c_str(), -1);
    auto *button = GTK_WIDGET(g_object_ref_sink(gtk_builder_get_object(builder, id)));
    g_object_unref(builder);
    // Hand it over like gtk_button_new(): the container's reference owns it.
    g_object_force_floating(G_OBJECT(button));
    if (label) gtk_button_set_label(GTK_BUTTON(button), label);
    return button;
}

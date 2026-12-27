#ifndef DISKIT_PRODUCT_APPLICATION_H
#define DISKIT_PRODUCT_APPLICATION_H

#include <gtk/gtk.h>

#include <string>

struct DiskitProductOptions {
    bool initialTreemap = false;
    std::string scanPath;
};

inline constexpr const char *diskitApplicationId =
    "io.github.funk8bit.Diskit";
inline constexpr const char *diskitResourcePrefix =
    "/io/github/funk8bit/Diskit";

void diskit_product_activate(GtkApplication *application, gpointer userData);
void diskit_product_shutdown(GtkApplication *application, gpointer userData);

#endif

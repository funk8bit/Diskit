#include "ProductApplication.h"

#include "DiskitFrontendBridge.h"
#include "ProductStrings.h"

#include <cstring>

namespace {

bool consumeArgument(int &argc, char **argv, int index)
{
    for (int remaining = index; remaining + 1 < argc; ++remaining) {
        argv[remaining] = argv[remaining + 1];
    }
    --argc;
    return true;
}

} // namespace

int main(int argc, char **argv)
{
    DiskitProductOptions options;

    for (int index = 1; index < argc;) {
        if (std::strncmp(argv[index], "--scan-path=", 12) == 0) {
            options.scanPath = argv[index] + 12;
            consumeArgument(argc, argv, index);
        } else if (std::strcmp(argv[index], "--start-treemap") == 0) {
            options.initialTreemap = true;
            consumeArgument(argc, argv, index);
        } else {
            ++index;
        }
    }

    diskit_init_localization();
    // Keep Both names created on disk follow the UI language.
    du_frontend_copy_names(T_("operation.copy-suffix"), T_("operation.copy-number"));

    GtkApplication *application = gtk_application_new(
        diskitApplicationId,
        G_APPLICATION_NON_UNIQUE
    );
    g_signal_connect(
        application,
        "activate",
        G_CALLBACK(diskit_product_activate),
        &options
    );
    g_signal_connect(
        application,
        "shutdown",
        G_CALLBACK(diskit_product_shutdown),
        nullptr
    );
    const int status = g_application_run(G_APPLICATION(application), argc, argv);
    g_object_unref(application);
    return status;
}

#ifndef DISKIT_FRONTEND_BRIDGE_TEST_SUPPORT_H
#define DISKIT_FRONTEND_BRIDGE_TEST_SUPPORT_H
/* Compile and call the shipping declarations, rather than redeclaring a test ABI. */
#ifdef _WIN32
#include "../../../../../DiskitWinApp/DiskitFrontendBridge.h"
#else
#include "../../../../../DiskitGTKApp/include/DiskitFrontendBridge.h"
#endif
#include "DiskitProduct.h"
#endif

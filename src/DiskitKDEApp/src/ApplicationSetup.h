#pragma once

#include <QGuiApplication>
#include <QLocale>
#include <QIcon>

inline void initializeApplicationIcon() {
    const QIcon themed = QIcon::fromTheme(QStringLiteral("diskit-kde"));
    if (!themed.isNull()) {
        QGuiApplication::setWindowIcon(themed);
        return;
    }
    QIcon fallback;
    for (const int size : {16, 24, 32, 48, 64, 96, 128, 256, 512}) {
        QPixmap pixels(QStringLiteral(":/diskit/icons/%1.png").arg(size));
        fallback.addPixmap(pixels);
        // Supply explicit high-DPI entries so a previously cached small 2x
        // pixmap cannot take priority over a larger, nominally 1x source.
        pixels.setDevicePixelRatio(2);
        fallback.addPixmap(pixels);
    }
    QGuiApplication::setWindowIcon(fallback);
}

// The private session and SSH do not necessarily supply Qt's translated
// layout-direction marker. Derive the native window direction from its locale
// after installing the application catalog, without changing host preferences.
inline void initializeApplicationDirection() {
    QGuiApplication::setLayoutDirection(QLocale().textDirection());
}

#include "Session.h"
#include "ApplicationSetup.h"
#include "Strings.h"
#include "Chart.h"
#include <QApplication>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QIcon>
#include <cstdio>
#include "NativeActions.h"
#include "DiskitFrontendBridge.h"

int main(int argc, char **argv) {
    qInstallMessageHandler([](QtMsgType, const QMessageLogContext &, const QString &message) {
        std::fprintf(stderr, "%s\n", message.toUtf8().constData());
    });
    QApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("diskit-kde"));
    app.setDesktopFileName(QStringLiteral("diskit-kde"));
    initializeApplicationIcon();
    Session session;
    bindNativeActions(session);
    Strings strings;
    app.setApplicationDisplayName(strings.text(QStringLiteral("desktop.name-kde")));
    // Keep Both names created on disk follow the UI language.
    du_frontend_copy_names(strings.text(QStringLiteral("operation.copy-suffix")).toUtf8().constData(),
                           strings.text(QStringLiteral("operation.copy-number")).toUtf8().constData());
    initializeApplicationDirection();
    qmlRegisterType<Chart>("Diskit.Native", 1, 0, "HierarchyChart");
    QQmlApplicationEngine engine;
    engine.rootContext()->setContextProperty(QStringLiteral("session"), &session);
    engine.rootContext()->setContextProperty(QStringLiteral("strings"), &strings);
    engine.loadFromModule(QStringLiteral("Diskit.KDE"), QStringLiteral("Main"));
    if (engine.rootObjects().isEmpty()) return 1;
    const auto arguments = app.arguments();
    const auto scanIndex = arguments.indexOf(QStringLiteral("--scan"));
    if (scanIndex >= 0) {
        if (scanIndex + 1 >= arguments.size()) return 2;
        session.start(QUrl::fromLocalFile(arguments.at(scanIndex + 1)));
    }
    return app.exec();
}

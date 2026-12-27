#include "NativeActions.h"
#include "Session.h"
#include <KIO/OpenUrlJob>
#include <KIO/OpenFileManagerWindowJob>
#include <QDBusConnection>
#include <QDBusConnectionInterface>

// Whether the session bus can show items in a file manager. KIO 6.33's
// OpenFileManagerWindowJob never reports a result when it cannot: with no
// session bus its D-Bus call never finishes, and a folder fallback that ends
// within its start is missed (the job connects to the fallback after starting
// it). simplified: a service that is listed but fails its call still reaches
// KIO's fallback, so a fallback ending at once then still goes unreported;
// the upgrade path is a KIO whose fallback reports, or a timeout of Diskit's.
static bool fileManagerService() {
    const auto bus = QDBusConnection::sessionBus();
    if (!bus.isConnected()) return false;
    const auto name = QStringLiteral("org.freedesktop.FileManager1");
    return bus.interface()->isServiceRegistered(name).value() || bus.interface()->activatableServiceNames().value().contains(name);
}

void bindNativeActions(Session &session) {
    QObject::connect(&session, &Session::inspectionReady, &session, [&session](const QUrl &url, bool reveal, qulonglong request) {
        KJob *job;
        // Without a file manager service, Diskit runs KIO's own folder
        // fallback, which reports even when it ends at once; its failure is a
        // launch failure without a cause, as KIO's job reports it.
        const bool fallback = reveal && !fileManagerService();
        if (fallback) job = new KIO::OpenUrlJob(url.adjusted(QUrl::RemoveFilename), QStringLiteral("inode/directory"), &session);
        else if (reveal) {
            auto *show = new KIO::OpenFileManagerWindowJob(&session);
            show->setHighlightUrls({url});
            job = show;
        } else job = new KIO::OpenUrlJob(url, &session);
        QObject::connect(job, &KJob::result, &session, [&session, request, fallback](KJob *result) {
            if (!result->error()) return;
            if (fallback) qWarning("Reveal's folder fallback failed: %s", qUtf8Printable(result->errorString()));
            session.nativeActionFailed(request, fallback ? QString() : result->errorText());
        });
        job->start();
    });
}

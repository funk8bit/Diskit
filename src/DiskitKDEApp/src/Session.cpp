#include <gio/gunixmounts.h>
#include "Session.h"
#include "FolderDialog.h"
#include "SnapshotJSON.h"
#include "DiskitFrontendBridge.h"
#include "DiskitProduct.h"
#include <QFile>
#include <QThread>
#include <sys/stat.h>
#include <algorithm>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <system_error>
#include <thread>
#include <utility>
#include <QStorageInfo>
#include <QSet>
#include <QDBusConnection>
#include <QDBusError>
#include <QDBusMessage>
#include <QDBusPendingCallWatcher>
#include <QDir>
#include <QGuiApplication>
#include <QAccessible>
#include <QMimeDatabase>
#include <QIcon>

// A bounded transport mailbox, not a refresh policy. The bridge owns scheduling.
struct Session::Delivery : std::enable_shared_from_this<Delivery> {
    Session *owner;
    std::mutex mutex;
    // A double buffer: the bridge writes the latest message into
    // `latest`, in place; the main thread swaps it with `reading`, which it
    // alone reads, so each keeps its capacity for the next message.
    QByteArray latest;
    QByteArray reading;
    bool queued = false;
};

// Carries one volume query's result to its Session. The worker may outlive
// the Session or be superseded by a newer refresh; either detaches it.
struct Session::VolumeRelay {
    std::mutex mutex;
    std::condition_variable answered;
    Session *owner = nullptr;
    std::optional<QList<VolumeFacts>> facts;
    bool accepted = false; // GUI thread only.
    void detach() { std::lock_guard lock(mutex); owner = nullptr; }
};

// Carries one scan-root check to its Session, as VolumeRelay does
// for volume queries. The overview retires its answer; the Session's end
// detaches it.
struct Session::RootRelay {
    std::mutex mutex;
    std::condition_variable answered;
    Session *owner = nullptr;
    std::optional<RootStatus> status;
    QString path; // GUI thread only.
    bool accepted = false; // Applied, or retired by the overview. GUI thread only.
    void detach() { std::lock_guard lock(mutex); owner = nullptr; }
};

// A local root answers well within this, so start() reports the outcome as
// before; a hung mount holds the GUI thread no longer than this, and the scan
// starts (or the rejection shows) when the check answers.
static constexpr std::chrono::milliseconds rootCheckWait{250};

// A normal query answers well within this. Waiting for it presents the
// overview once instead of Home alone, then a reflow under the user's focus;
// a slow mount holds the GUI thread no longer than this.
static constexpr std::chrono::milliseconds volumeQueryWait{250};

// Long enough for kio-fuse to ask for a share's password. A share that never
// answers holds nothing meanwhile: a later request replaces it.
static constexpr std::chrono::milliseconds shareMountTimeout{std::chrono::minutes{5}};

void Session::launchDetached(std::function<void()> work) { std::thread(std::move(work)).detach(); }
QDBusPendingCall Session::mountShare(const QUrl &share) {
    auto call = QDBusMessage::createMethodCall(QStringLiteral("org.kde.KIOFuse"), QStringLiteral("/org/kde/KIOFuse"),
        QStringLiteral("org.kde.KIOFuse.VFS"), QStringLiteral("mountUrl"));
    call << share.toString();
    return QDBusConnection::sessionBus().asyncCall(call, int(shareMountTimeout.count()));
}
bool Session::volumesPending() const { return m_volumeRelay && !m_volumeRelay->accepted; }

Session::Session(QObject *parent) : QObject(parent) {
    registerNativeDialogs();
    connect(this, &Session::snapshotChanged, this, &Session::refreshTreeItemActions);
    connect(&m_treeWorkspace, &TreeWorkspace::stateChanged, this, &Session::refreshTreeItemActions);
    connect(&m_treeWorkspace, &TreeWorkspace::stateChanged, this, &Session::refreshItemDetails);
    m_detailsTimer.setSingleShot(true);
    m_detailsTimer.setInterval(80);
    connect(&m_detailsTimer, &QTimer::timeout, this, [this] {
        if (!m_detailsInput.isEmpty() && m_session)
            du_frontend_tree_item_details(m_session, m_detailsInput.value("node").toUInt(),
                m_detailsInput.value("generation").toULongLong(), m_detailsRequest,
                &Session::detailsReceived, m_delivery.get());
    });
    m_gatherClick.setSingleShot(true);
    connect(&m_gatherClick, &QTimer::timeout, this, &Session::finishGatherClick);
    m_deselectClick.setSingleShot(true);
    connect(&m_deselectClick, &QTimer::timeout, this, [this] { if (selection() == m_deselectNode) deselect(); });
    replaceSession();
    refreshVolumes();
    QDBusConnection::systemBus().connect(QStringLiteral("org.freedesktop.LowMemoryMonitor"),
        QStringLiteral("/org/freedesktop/LowMemoryMonitor"), QStringLiteral("org.freedesktop.LowMemoryMonitor"),
        QStringLiteral("LowMemoryWarning"), this, SLOT(memoryWarning(uchar)));
    QDBusConnection::sessionBus().connect(QStringLiteral("org.freedesktop.portal.Desktop"),
        QStringLiteral("/org/freedesktop/portal/desktop"), QStringLiteral("org.freedesktop.portal.MemoryMonitor"),
        QStringLiteral("LowMemoryWarning"), this, SLOT(memoryWarning(uchar)));
}
Session::~Session() {
    if (m_volumeRelay) m_volumeRelay->detach();
    if (m_rootRelay) m_rootRelay->detach();
    // destroy synchronizes with in-flight callbacks before Delivery is released.
    du_frontend_destroy(std::exchange(m_session, nullptr));
}

void Session::replaceSession() {
    m_detailsTimer.stop();
    ++m_detailsRequest;
    m_detailsNode.clear();
    m_detailsInput.clear();
    m_itemDetails.clear();
    emit itemDetailsChanged();
    ++m_treeItemRequest;
    m_treeItemInput.clear();
    m_treeItemActions.clear();
    emit treeItemActionsChanged();
    m_gatherClick.stop();
    m_deselectClick.stop();
    m_lastGatherNode.reset();
    m_activationClock.invalidate();
    ++m_inspectionRequest;
    m_inspectionNode.reset();
    clearActionError();
    auto *previous = std::exchange(m_session, nullptr);
    const auto previousDelivery = m_delivery; // Keep old callback context alive through shutdown.
    m_delivery = std::make_shared<Delivery>();
    m_delivery->owner = this;
    m_snapshot.clear();
    m_treeWorkspace.resetSession();
    m_treemapTypes.reset();
    // Retain application preferences through the shared reset while replacing
    // the scanner and native mailbox. The bridge consumes/stops the old handle.
    m_session = du_frontend_create_replacing(previous, &Session::receive, m_delivery.get());
    if (m_treeWorkspace.enabled()) du_frontend_tree_workspace(m_session, true);
}

void Session::receive(void *context, const uint8_t *bytes, size_t count) {
    auto *delivery = static_cast<Delivery *>(context);
    if (!delivery || !bytes) return;
    std::lock_guard lock(delivery->mutex);
    delivery->latest.assign(QByteArrayView(bytes, qsizetype(count)));
    if (delivery->queued) return;
    delivery->queued = true;
    auto *owner = delivery->owner;
    const auto retained = delivery->shared_from_this();
    QMetaObject::invokeMethod(owner, [owner, retained] {
        if (owner->m_delivery != retained) return; // Drop messages from a replaced scan session.
        {
            std::lock_guard guard(retained->mutex);
            retained->latest.swap(retained->reading);
            retained->queued = false;
        }
        auto snapshot = decodeSnapshotJSON(retained->reading);
        if (snapshot.isEmpty()) return;
        owner->m_snapshot = std::move(snapshot);
        owner->m_treeWorkspace.acceptSnapshot(owner->m_snapshot.value(QStringLiteral("treeWorkspace")).toMap());
        owner->m_treemapTypes.accept(owner->m_snapshot.value(QStringLiteral("treemapTypes")).toMap(),
            owner->m_treeWorkspace.state());
        emit owner->snapshotChanged();
        du_frontend_snapshot_presented(owner->m_session);
    }, Qt::QueuedConnection);
}

bool Session::dropFolders(const QList<QUrl> &folders, bool followLinks, bool crossVolumes) {
    if (operationRunning()) return false;
    if (folders.size() != 1) {
        m_actionError = {{"key", "drop.multiple"}};
        emit actionErrorChanged();
        return false;
    }
    return start(folders.first(), followLinks, crossVolumes);
}

Session::RootStatus Session::scannableRoot(const QString &path) {
    // Match GTK's no-follow root authorization; traversal options apply inside
    // the authorized directory, not to a symbolic-link root.
    const auto encoded = QFile::encodeName(path);
    struct stat status;
    if (::lstat(encoded.constData(), &status) != 0) return {false, errno};
    return {S_ISDIR(status.st_mode), 0};
}

void Session::rejectRoot(const QString &path, int error) {
    // Only an existing non-directory, a symbolic link or a non-local URL other
    // than an smb:// share is invalid input; a failed metadata check names the
    // path and its reason.
    if (error == 0) {
        m_actionError = {{"key", "drop.invalid"}};
    } else {
        const char *key = error == EACCES || error == EPERM ? "root.permission-denied"
            : error == ENOENT || error == ENOTDIR ? "root.missing" : "root.unreadable";
        m_actionError = {{"key", QString::fromLatin1(key)}, {"arguments", QVariantMap{{"path", path},
            {"reason", QString::fromLocal8Bit(std::system_category().message(error).c_str())}}}};
    }
    emit actionErrorChanged();
}

bool Session::start(const QUrl &folder, bool followLinks, bool crossVolumes) {
    Q_ASSERT(QThread::currentThread() == thread());
    if (operationRunning()) return false;
    const bool share = folder.scheme() == QLatin1String("smb");
    if (!folder.isLocalFile() && !share) {
        rejectRoot();
        return false;
    }
    // simplified: one root check per Session until its worker answers, so a
    // mount that never answers refuses later requests until it does. Upgrade:
    // a small per-Session cap, letting a retired check keep its worker.
    if (m_rootRelay) {
        m_actionError = {{"key", "root.check-pending"}, {"arguments", QVariantMap{{"path", m_rootRelay->path}}}};
        emit actionErrorChanged();
        return false;
    }
    // A later request replaces a share still mounting; its answer is dropped.
    delete std::exchange(m_shareMountReply, nullptr);
    if (share) {
        // kio-fuse gives the share a local folder, then checked and scanned
        // as any other. Without kio-fuse, say how to mount the share.
        const auto path = folder.toDisplayString();
        auto *reply = new QDBusPendingCallWatcher(mountShare(folder), this);
        m_shareMountReply = reply;
        connect(reply, &QDBusPendingCallWatcher::finished, this, [this, reply, path, followLinks, crossVolumes] {
            // A replaced or retired request was deleted and never answers here.
            reply->deleteLater();
            m_shareMountReply = nullptr;
            if (!reply->isError()) {
                start(QUrl::fromLocalFile(reply->reply().arguments().value(0).toString()), followLinks, crossVolumes);
                return;
            }
            // No kio-fuse: the session bus has no such service, or there is no bus.
            const auto error = reply->error();
            if (error.type() == QDBusError::ServiceUnknown || error.type() == QDBusError::Disconnected)
                m_actionError = {{"key", "root.share-needs-kio-fuse"}, {"arguments", QVariantMap{{"path", path}}}};
            else
                m_actionError = {{"key", "root.unreadable"},
                    {"arguments", QVariantMap{{"path", path}, {"reason", error.message()}}}};
            emit actionErrorChanged();
        });
        return true;
    }
    auto relay = std::make_shared<RootRelay>();
    relay->owner = this;
    relay->path = folder.toLocalFile();
    m_rootRelay = relay;
    // A detached worker: a check blocked on a hung mount holds only itself,
    // never the GUI thread or application exit.
    try {
        launchDetached([relay, folder, followLinks, crossVolumes] {
            const auto status = scannableRoot(folder.toLocalFile());
            std::lock_guard lock(relay->mutex);
            if (!relay->owner) return;
            relay->status = status;
            relay->answered.notify_all();
            QMetaObject::invokeMethod(relay->owner, [owner = relay->owner, relay, folder, followLinks, crossVolumes, status] {
                // Answered: its worker no longer holds the Session's one check.
                if (owner->m_rootRelay != relay) return;
                owner->m_rootRelay.reset();
                if (relay->accepted) return;
                relay->accepted = true;
                if (status.scannable) owner->beginScan(folder, followLinks, crossVolumes);
                else owner->rejectRoot(relay->path, status.error);
            }, Qt::QueuedConnection);
        });
    } catch (const std::system_error &failure) {
        m_rootRelay.reset();
        m_actionError = {{"key", "root.check-unavailable"}, {"arguments", QVariantMap{{"path", relay->path},
            {"reason", QString::fromLocal8Bit(failure.code().message().c_str())}}}};
        emit actionErrorChanged();
        return false;
    }
    std::optional<RootStatus> answered;
    {
        std::unique_lock lock(relay->mutex);
        if (relay->answered.wait_for(lock, rootCheckWait, [&] { return relay->status.has_value(); }))
            answered = relay->status;
    }
    // Still checking: the scan starts, or the rejection shows, when it answers.
    if (!answered) return true;
    relay->accepted = true;
    m_rootRelay.reset();
    if (!answered->scannable) {
        rejectRoot(relay->path, answered->error);
        return false;
    }
    return beginScan(folder, followLinks, crossVolumes);
}

bool Session::beginScan(const QUrl &folder, bool followLinks, bool crossVolumes) {
    // A Gathered operation may have started while a slow check ran.
    if (operationRunning()) return false;
    // Fresh native delivery context prevents already-queued old-scan publications.
    replaceSession();
    m_folder = folder;
    m_followLinks = followLinks;
    m_crossVolumes = crossVolumes;
    emit snapshotChanged();
    const auto path = QFile::encodeName(folder.toLocalFile());
    du_frontend_start(m_session, path.constData(), followLinks, crossVolumes);
    return true;
}
void Session::cancel() { du_frontend_cancel(m_session); }
void Session::announceSelection(QObject *item) {
    // Qt's Linux accessibility bridge exports Selection events, but does not
    // forward the generic selected-state change emitted by QML AttachedAccessible.
    // The selected value itself remains bound to the shared snapshot in QML.
    if (!item || !QAccessible::isActive()) return;
    auto *accessible = QAccessible::queryAccessibleInterface(item);
    if (!accessible || !accessible->parent()) return;
    QAccessibleEvent event(item, QAccessible::Selection);
    QAccessible::updateAccessibility(&event);
}
void Session::rescan() {
    if (!m_snapshot.value(QStringLiteral("capabilities")).toMap().value(QStringLiteral("canRescan")).toBool()) return;
    // An open folder is read again into the results shown; at the top, the
    // scan starts anew.
    if (!du_frontend_rescan_folder(m_session, m_followLinks, m_crossVolumes)) start(m_folder, m_followLinks, m_crossVolumes);
}
void Session::select(quint32 node, bool activate) {
    m_deselectClick.stop();
    if (activate) m_treeWorkspace.cancelPending();
    else if (m_treeWorkspace.state().value("selected") != QVariant(node))
        m_treeWorkspace.cancelReveal();
    if (node != m_inspectionNode) m_inspectionNode.reset();
    du_frontend_select(m_session, node, activate);
}
void Session::navigate(quint32 node) { m_treeWorkspace.cancelPending(); m_inspectionNode.reset(); du_frontend_navigate(m_session, node); }
void Session::back() { m_treeWorkspace.cancelPending(); m_inspectionNode.reset(); du_frontend_back(m_session); }
void Session::forward() { m_treeWorkspace.cancelPending(); m_inspectionNode.reset(); du_frontend_forward(m_session); }
void Session::parentFolder() { m_treeWorkspace.cancelPending(); m_inspectionNode.reset(); du_frontend_parent(m_session); }
void Session::sort(bool ascending) { du_frontend_sort(m_session, ascending); }
void Session::fileTypeMode(bool enabled) { m_treeWorkspace.cancelReveal(); du_frontend_file_type_mode(m_session, enabled); }
void Session::fileTypeGroup(const QString &type, int page) {
    m_treeWorkspace.cancelReveal();
    const auto encoded = type.toUtf8();
    du_frontend_file_type_group(m_session, encoded.constData(), page);
}
void Session::aggregatePage(quint32 node, int page) { m_treeWorkspace.cancelReveal(); du_frontend_aggregate_page(m_session, node, page); }

void Session::enableTreeWorkspace(bool enabled) {
    if (enabled == m_treeWorkspace.enabled()) return;
    m_treeWorkspace.setEnabled(enabled);
    m_treemapTypes.setEnabled(enabled);
    du_frontend_tree_workspace(m_session, enabled);
    emit snapshotChanged();
}
bool Session::emphasizeType(const QString &type) {
    if (m_treemapTypes.state.isEmpty()) return false;
    const auto encoded = type.toUtf8();
    return du_frontend_treemap_emphasis(m_session, encoded.constData(),
        m_treemapTypes.state.value("generation").toULongLong());
}
bool Session::clearTypeEmphasis() {
    if (m_treemapTypes.state.isEmpty()) return false;
    return du_frontend_treemap_emphasis(m_session, nullptr,
        m_treemapTypes.state.value("generation").toULongLong());
}
QVariantMap Session::typeAppearance(const QString &type) const {
    if (const auto *cached = m_typeAppearances.object(type)) return *cached;
    // Extension-only lookup: no scanned file, content, thumbnail or stat access.
    const auto mime = type == "no type" ? QMimeType()
        : QMimeDatabase().mimeTypeForFile("type." + type, QMimeDatabase::MatchExtension);
    auto icon = mime.iconName();
    if (icon.isEmpty() || !QIcon::hasThemeIcon(icon)) icon = mime.genericIconName();
    if (icon.isEmpty() || !QIcon::hasThemeIcon(icon)) icon = "application-octet-stream";
    const QVariantMap result{{"icon", icon}, {"description", mime.isValid() && !mime.isDefault() ? mime.comment() : QString()}};
    m_typeAppearances.insert(type, new QVariantMap(result));
    return result;
}
bool Session::treeCommand(int command, quint32 node, bool ascending) {
    if (!m_treeWorkspace.enabled() || m_treeWorkspace.state().isEmpty()) return false;
    const bool accepted = du_frontend_tree_command(m_session, command, node, ascending,
        m_treeWorkspace.state().value("generation").toULongLong());
    if (!accepted) return false;
    if (command == 2 || command == 3) m_deselectClick.stop();
    if (command == 0) {
        m_treeWorkspace.cancelChildren(node);
        m_treeWorkspace.cancelReveal();
    } else if (command == 2 || command == 3 || command == 7) {
        // Command 7 on the selected node keeps it, so its reveal
        // and a pending Open or Reveal of it stay current.
        const bool selected = m_treeWorkspace.state().value("selected") == QVariant(node);
        if (command == 3 || !selected) m_treeWorkspace.cancelReveal();
        if (command == 3 || (command == 7 && !selected) || (command == 2 && node != m_inspectionNode))
            m_inspectionNode.reset();
    } else if (command >= 4) m_treeWorkspace.cancelPending();
    return true;
}
bool Session::treeExpand(quint32 node, bool expanded) { return treeCommand(expanded ? 1 : 0, node); }
bool Session::treeSelect(quint32 node) { return treeCommand(2, node); }
bool Session::treeSort(const QString &field, bool ascending) {
    if (field == "name") return treeCommand(4, 0, ascending);
    if (field == "size") return treeCommand(5, 0, ascending);
    if (field == "percentOfParent") return treeCommand(6, 0, ascending);
    return false;
}
bool Session::treeChildren(quint32 parent, bool next) { return treeQuery(parent, next, false); }
bool Session::treeReveal(bool automatically) { return treeQuery(0, false, true, automatically); }
bool Session::treeQuery(quint32 parent, bool next, bool reveal, bool automatically) {
    if (!m_treeWorkspace.enabled() || m_treeWorkspace.state().isEmpty()) return false;
    const auto request = ++m_treeRequest;
    const auto generation = m_treeWorkspace.state().value("generation").toULongLong();
    const bool accepted = automatically
        ? du_frontend_tree_reveal_selection(m_session, generation, request, &Session::treeReceived, m_delivery.get())
        : du_frontend_tree_query(m_session, parent, next, reveal, generation, request,
                                &Session::treeReceived, m_delivery.get());
    // The callback only queues Qt delivery; registering after acceptance avoids
    // cancelling a valid request when a later command is rejected by the core.
    if (accepted) m_treeWorkspace.track(request, parent, reveal);
    return accepted;
}
void Session::treeReceived(void *context, const uint8_t *bytes, size_t count) {
    auto *delivery = static_cast<Delivery *>(context);
    if (!delivery || !bytes) return;
    auto *owner = delivery->owner;
    const auto retained = delivery->shared_from_this();
    const QByteArray json(reinterpret_cast<const char *>(bytes), qsizetype(count));
    QMetaObject::invokeMethod(owner, [owner, retained, json] {
        if (owner->m_delivery != retained) return;
        owner->m_treeWorkspace.acceptReply(decodeSnapshotJSON(json));
    }, Qt::QueuedConnection);
}

void Session::refreshTreeItemActions() {
    const auto state = m_treeWorkspace.state();
    QVariantMap input;
    if (m_treeWorkspace.enabled() && state.contains(QStringLiteral("selected"))) {
        for (const auto &key : {QStringLiteral("scan"), QStringLiteral("root"), QStringLiteral("revision"),
                                QStringLiteral("generation"), QStringLiteral("selected")})
            input.insert(key, state.value(key));
        const auto gathered = m_snapshot.value(QStringLiteral("gathered")).toMap();
        // Only collection membership and its operation lock affect these
        // controls; progress/outcome text must not issue another retained query.
        QVariantList members;
        for (const auto &item : gathered.value(QStringLiteral("items")).toList())
            members.append(item.toMap().value(QStringLiteral("id")));
        input.insert(QStringLiteral("items"), members);
        input.insert(QStringLiteral("running"), gathered.value(QStringLiteral("running")));
    }
    if (input == m_treeItemInput) return;
    m_treeItemInput = input;
    ++m_treeItemRequest;
    m_treeItemActions.clear();
    emit treeItemActionsChanged();
    if (input.isEmpty() || !m_session) return;
    du_frontend_tree_item_actions(m_session, input.value(QStringLiteral("selected")).toUInt(),
        input.value(QStringLiteral("generation")).toULongLong(), m_treeItemRequest, &Session::treeItemReceived,
        m_delivery.get());
}

void Session::treeItemReceived(void *context, const uint8_t *bytes, size_t count) {
    auto *delivery = static_cast<Delivery *>(context);
    if (!delivery || !bytes) return;
    auto *owner = delivery->owner;
    const auto retained = delivery->shared_from_this();
    const QByteArray json(reinterpret_cast<const char *>(bytes), qsizetype(count));
    QMetaObject::invokeMethod(owner, [owner, retained, json] {
        if (owner->m_delivery != retained) return;
        const auto reply = decodeSnapshotJSON(json);
        if (reply.value(QStringLiteral("request")).toULongLong() != owner->m_treeItemRequest
            || !owner->m_treeWorkspace.enabled()
            || reply.value(QStringLiteral("node")) != owner->m_treeItemInput.value(QStringLiteral("selected"))) return;
        const auto scope = reply.value(QStringLiteral("workspace")).toMap();
        for (const auto &key : {QStringLiteral("scan"), QStringLiteral("root"), QStringLiteral("revision"),
                                QStringLiteral("generation")})
            if (scope.value(key) != owner->m_treeItemInput.value(key)) return;
        owner->m_treeItemActions = reply;
        emit owner->treeItemActionsChanged();
    }, Qt::QueuedConnection);
}

void Session::requestItemDetails(const QVariant &node) {
    m_detailsNode = node;
    refreshItemDetails();
}

void Session::refreshItemDetails() {
    const auto state = m_treeWorkspace.state();
    QVariantMap input;
    if (m_treeWorkspace.enabled() && !state.isEmpty() && m_detailsNode.isValid() && !m_detailsNode.isNull()) {
        for (const auto &key : {QStringLiteral("scan"), QStringLiteral("root"), QStringLiteral("revision"),
                                QStringLiteral("generation")})
            input.insert(key, state.value(key));
        input.insert(QStringLiteral("node"), m_detailsNode.toUInt());
    }
    if (input == m_detailsInput) return;
    m_detailsInput = input;
    ++m_detailsRequest;
    m_detailsTimer.stop();
    m_itemDetails.clear();
    emit itemDetailsChanged();
    // Coalesce pointer motion without exporting whole paths for every tree row.
    if (!input.isEmpty()) m_detailsTimer.start();
}

void Session::detailsReceived(void *context, const uint8_t *bytes, size_t count) {
    auto *delivery = static_cast<Delivery *>(context);
    if (!delivery || !bytes) return;
    auto *owner = delivery->owner;
    const auto retained = delivery->shared_from_this();
    const QByteArray json(reinterpret_cast<const char *>(bytes), qsizetype(count));
    QMetaObject::invokeMethod(owner, [owner, retained, json] {
        if (owner->m_delivery != retained) return;
        const auto reply = decodeSnapshotJSON(json);
        if (reply.value(QStringLiteral("request")).toULongLong() != owner->m_detailsRequest
            || !owner->m_treeWorkspace.enabled()
            || reply.value(QStringLiteral("node")).toUInt()
                != owner->m_detailsInput.value(QStringLiteral("node")).toUInt()) return;
        const auto scope = reply.value(QStringLiteral("workspace")).toMap();
        for (const auto &key : {QStringLiteral("scan"), QStringLiteral("root"), QStringLiteral("revision"),
                                QStringLiteral("generation")})
            if (scope.value(key) != owner->m_detailsInput.value(key)) return;
        owner->m_itemDetails = reply;
        emit owner->itemDetailsChanged();
    }, Qt::QueuedConnection);
}

uint Session::actions(quint32 node) const {
    if (m_treeItemActions.contains(QStringLiteral("node"))
        && m_treeItemActions.value(QStringLiteral("node")).toUInt() == node)
        return m_treeItemActions.value(QStringLiteral("flags")).toUInt();
    const auto gathered = m_snapshot.value(QStringLiteral("gathered")).toMap();
    for (const auto &key : {QStringLiteral("visualization"), QStringLiteral("list")}) {
        for (const auto &value : m_snapshot.value(key).toList()) {
            const auto item = value.toMap();
            if (item.value(QStringLiteral("id")).toUInt() != node) continue;
            const auto kind = item.value(QStringLiteral("kind")).toString().toUtf8();
            const auto covered = gathered.value(QStringLiteral("covered")).toList();
            bool directlyGathered = false;
            for (const auto &entry : gathered.value(QStringLiteral("items")).toList())
                directlyGathered |= entry.toMap().value(QStringLiteral("id")).toUInt() == node;
            return du_frontend_item_actions_with_coverage(node, kind.constData(),
                item.value(QStringLiteral("aggregate")).toBool(), gathered.value(QStringLiteral("running")).toBool(),
                directlyGathered, covered.contains(QVariant(node)));
        }
    }
    return 0;
}
void Session::gatherMode(bool enabled) { du_frontend_gather_mode(m_session, enabled); }
void Session::gatherToggle(quint32 node) {
    // An explicit menu/keyboard command supersedes an older click on this item.
    if (m_clickNode == node) m_gatherClick.stop();
    if (!(actions(node) & DU_ITEM_GATHER)) return;
    select(node);
    du_frontend_gather_toggle(m_session, node);
}
void Session::gatherRemove(quint32 node) {
    // A later explicit removal supersedes this item's pending native click.
    // Keep an unrelated pending click, which still represents a separate input.
    if (m_clickNode == node) m_gatherClick.stop();
    du_frontend_gather_remove(m_session, node);
}
void Session::gatherClear() {
    m_gatherClick.stop();
    du_frontend_gather_clear(m_session);
}
void Session::gatherRun(const QString &action, const QUrl &destination) {
    if (action == QStringLiteral("move") && !destination.isLocalFile()) {
        m_actionError = {{"key", "operation.choose-destination"}};
        emit actionErrorChanged();
        return;
    }
    clearActionError();
    // Run supersedes older collection input, just as the shared run epoch
    // invalidates preparation already in flight. A native click must not
    // arrive as new input after a quick cancellation or completed operation.
    m_gatherClick.stop();
    // Nor may an Open or Reveal on its way: its launch failure would replace
    // the cleared error during the run.
    m_inspectionNode.reset();
    const auto encoded = action.toUtf8();
    const auto path = QFile::encodeName(destination.toLocalFile());
    du_frontend_gather_run(m_session, encoded.constData(), path.isEmpty() ? nullptr : path.constData());
}
bool Session::operationRunning() const { return du_frontend_gather_running(m_session); }
void Session::gatherCancel() { du_frontend_gather_cancel(m_session); }
void Session::gatherDecide(qulonglong prompt, const QString &choice, bool applyAll) {
    const auto encoded = choice.toUtf8();
    du_frontend_gather_decide(m_session, prompt, encoded.constData(), applyAll);
}
void Session::click(quint32 node, bool gather, int doubleClickInterval, bool pointer, bool chart, bool tree) {
    if (pointer && qobject_cast<QGuiApplication *>(QCoreApplication::instance()))
        gather |= QGuiApplication::keyboardModifiers().testFlag(Qt::ControlModifier);
    // Only native click-count arbitration lives here; collection rules stay shared.
    if (node == m_activatedNode && m_activationClock.isValid()
        && m_activationClock.elapsed() < doubleClickInterval) {
        // Activation already selected the item. Re-selecting here advances the
        // shared navigation context and can cancel activation still in flight.
        return; // Ignore the release click following the native double-click event.
    }
    m_deselectClick.stop();
    if (m_gatherClick.isActive()) {
        m_gatherClick.stop();
        if (m_clickNode == node) {
            select(node);
            return; // Two pending toggles on one item cancel each other.
        }
        finishGatherClick();
    }
    const auto selected = selection();
    if (!gather && chart) {
        m_lastGatherNode.reset();
        // On a chart, a plain repeat click on the selected item deselects it,
        // the view folder and groups included (reversing D2 there).
        if (selected == node) {
            deselect();
            return;
        }
    }
    // A repeat click on a list or tree row waits out the double-click interval,
    // so opening the row never shows it unselected first.
    const bool repeat = pointer && !gather && selected == node;
    if (!gather && m_treeWorkspace.enabled()) treeCommand(7, node);
    else select(node);
    if (repeat) {
        m_deselectNode = node;
        m_deselectClick.start(qMax(1, doubleClickInterval));
    }
    if (gather) {
        // A newly clicked retained row may not have its async action reply yet.
        // Only use its known kind for click arbitration; the shared command
        // resolves full ancestry/coverage and identity before changing collection.
        bool treeCandidate = false;
        if (m_treeWorkspace.enabled()) for (int i = 0; i < m_treeRows.rowCount(); ++i) {
            const auto row = m_treeRows.row(i);
            if (row.value(QStringLiteral("pager")).toBool() || row.value(QStringLiteral("placeholder")).toBool()
                || row.value(QStringLiteral("id")).toUInt() != node) continue;
            const auto kind = row.value(QStringLiteral("kind")).toString().toUtf8();
            treeCandidate = du_frontend_item_actions(node, kind.constData(), false, operationRunning()) & DU_ITEM_GATHER;
            break;
        }
        if ((actions(node) & DU_ITEM_GATHER) || treeCandidate) {
            // On a chart, a Gather click that adds its item gathers a
            // gatherable, ungathered selection with it, but never one the
            // latest Gather click made, whose own toggle may still be on its
            // way; one that removes its item deselects it once the toggle
            // runs. A tree row's pointer click takes the selection
            // the same way and keeps a removed row selected.
            const auto items = m_snapshot.value(QStringLiteral("gathered")).toMap().value(QStringLiteral("items")).toList();
            const auto direct = [&items](quint32 id) {
                return std::any_of(items.begin(), items.end(), [id](const QVariant &item) {
                    return item.toMap().value(QStringLiteral("id")).toUInt() == id; });
            };
            const bool removes = direct(node);
            m_clickDeselects = chart && removes;
            m_clickCompanion.reset();
            if ((chart || tree) && !removes && selected && *selected != node && selected != m_lastGatherNode
                && (actions(*selected) & DU_ITEM_GATHER) && !direct(*selected))
                m_clickCompanion = selected;
            m_lastGatherNode = node;
            m_clickNode = node;
            m_gatherClick.start(qMax(1, doubleClickInterval));
        }
    }
}
// Runs a pending Gather click's toggle: the selection that joined it first,
// then its item; an item it removes is deselected, unless another has been
// selected since. Eligibility was checked when the click arrived.
// Its target may no longer be displayed after navigation; shared validation
// still owns identity, coverage and operation guards. Preserve newer selection.
void Session::finishGatherClick() {
    const auto companion = std::exchange(m_clickCompanion, std::nullopt);
    const bool deselects = std::exchange(m_clickDeselects, false);
    if (companion) du_frontend_gather_toggle_preserving_selection(m_session, *companion);
    du_frontend_gather_toggle_preserving_selection(m_session, m_clickNode);
    if (deselects && selection() == m_clickNode) deselect();
}
std::optional<quint32> Session::selection() const {
    const auto value = m_snapshot.value(QStringLiteral("selectedNode"));
    if (!value.isValid() || value.isNull()) return std::nullopt;
    return value.toUInt();
}
void Session::deselect() {
    // The Treemap clears through the shared tree command, so the tree follows.
    if (treeCommand(3)) return;
    m_inspectionNode.reset();
    du_frontend_clear_selection(m_session);
}
void Session::activate(quint32 node, bool doubleClick) {
    // Only activation of the clicked item resolves its double-click arbitration.
    // Keyboard/menu activation elsewhere must preserve the earlier Gather input.
    if (m_clickNode == node) m_gatherClick.stop();
    // Only a pointer double-click has a trailing release click to suppress.
    // Keyboard, accessibility and menu activation must leave fresh clicks usable.
    if (doubleClick) {
        m_activatedNode = node;
        m_activationClock.start();
    } else {
        m_activationClock.invalidate();
    }
    select(node, true);
}
bool Session::canOpenView(quint32 node) const {
    if (m_treeItemActions.contains(QStringLiteral("node"))
        && m_treeItemActions.value(QStringLiteral("node")).toUInt() == node)
        return m_treeItemActions.value(QStringLiteral("openView")).toBool();
    for (const auto &key : {QStringLiteral("visualization"), QStringLiteral("list")}) {
        for (const auto &value : m_snapshot.value(key).toList()) {
            const auto item = value.toMap();
            if (item.value(QStringLiteral("id")).toUInt() != node) continue;
            const auto kind = item.value(QStringLiteral("kind")).toString().toUtf8();
            const auto parent = item.value(QStringLiteral("parent"));
            return du_frontend_can_open_view(node, parent.toUInt(), parent.isValid() && !parent.isNull(),
                kind.constData(), m_snapshot.value(QStringLiteral("focusedNode")).toUInt(),
                item.value(QStringLiteral("aggregate")).toBool());
        }
    }
    return false;
}
QString Session::itemPath(quint32 node) const {
    // The folder in view: the scan folder plus the breadcrumb names below it.
    QString focused = m_folder.toLocalFile();
    while (focused.size() > 1 && focused.endsWith('/')) focused.chop(1);
    if (focused.isEmpty()) return {};
    const auto join = [](const QString &base, const QString &name) {
        return name.isEmpty() ? base : base + (base.endsWith('/') ? "" : "/") + name;
    };
    const auto breadcrumbs = m_snapshot.value(QStringLiteral("breadcrumbs")).toList();
    for (qsizetype i = 1; i < breadcrumbs.size(); ++i)
        focused = join(focused, breadcrumbs.at(i).toMap().value(QStringLiteral("name")).toString());
    const auto find = [](const QVariantList &items, quint32 id) {
        for (const auto &value : items)
            if (value.toMap().value(QStringLiteral("id")).toUInt() == id) return value.toMap();
        return QVariantMap();
    };
    const auto pathless = [](const QVariantMap &item) {
        return item.value(QStringLiteral("aggregate")).toBool()
            || item.value(QStringLiteral("kind")).toString() == "fileTypeGroup";
    };
    const auto focusedNode = m_snapshot.value(QStringLiteral("focusedNode")).toUInt();
    const auto visualization = m_snapshot.value(QStringLiteral("visualization")).toList();
    auto item = find(visualization, node);
    if (!item.isEmpty()) {
        if (node == focusedNode) return focused;
        // A type-grouped file's chart parent is its group; it carries its folder.
        if (item.contains(QStringLiteral("relativeParentPath")) && !pathless(item))
            return join(join(focused, item.value(QStringLiteral("relativeParentPath")).toString()),
                        item.value(QStringLiteral("name")).toString());
        QStringList names;
        for (auto step = item; ;) {
            const auto parent = step.value(QStringLiteral("parent"));
            if (pathless(step) || !parent.isValid() || parent.isNull()) return {};
            names.prepend(step.value(QStringLiteral("name")).toString());
            if (parent.toUInt() == focusedNode) return join(focused, names.join('/'));
            step = find(visualization, parent.toUInt());
            if (step.isEmpty()) return {};
        }
    }
    item = find(m_snapshot.value(QStringLiteral("list")).toList(), node);
    if (item.isEmpty() || pathless(item)) return {};
    return join(join(focused, item.value(QStringLiteral("relativeParentPath")).toString()),
                item.value(QStringLiteral("name")).toString());
}
void Session::openView(quint32 node) {
    if (canOpenView(node)) activate(node);
}
void Session::clearActionError() {
    if (m_actionError.isEmpty()) return;
    m_actionError.clear();
    emit actionErrorChanged();
}
void Session::nativeActionFailed(qulonglong request, const QString &detail) {
    // KIO may complete after another inspection or scan replaces its context,
    // or after a selection change, a navigation or a Gather run ended the Open
    // or Reveal on its way (m_inspectionNode).
    if (request != m_inspectionRequest || !m_inspectionNode) return;
    // A failed Reveal shows the Reveal text with KIO's detail, or the Reveal
    // launch text when KIO gives none (OpenFileManagerWindowJob sets only its
    // error code when the file manager and folder fallback fail); a failed
    // Open shows the Open launch text WinUI shows, its cause in the log.
    if (!m_reveal) qWarning("Open failed: %s", qUtf8Printable(detail));
    m_actionError = !m_reveal ? QVariantMap{{"key", "inspection.open-launch-failed"}}
        : detail.isEmpty() ? QVariantMap{{"key", "inspection.reveal-launch-failed"}}
        : QVariantMap{{"key", "inspection.reveal-failed"}, {"arguments", QVariantMap{{"detail", detail}}}};
    emit actionErrorChanged();
}
void Session::inspect(quint32 node, bool reveal) {
    if (!(actions(node) & DU_ITEM_INSPECT)) return;
    clearActionError();
    m_inspectionNode = node;
    m_reveal = reveal;
    du_frontend_inspect(m_session, node, ++m_inspectionRequest, &Session::inspected, m_delivery.get());
}
void Session::inspected(void *context, const uint8_t *bytes, size_t count) {
    auto *delivery = static_cast<Delivery *>(context);
    if (!delivery || !bytes) return;
    auto *owner = delivery->owner;
    const auto retained = delivery->shared_from_this();
    const QByteArray json(reinterpret_cast<const char *>(bytes), qsizetype(count));
    QMetaObject::invokeMethod(owner, [owner, retained, json] {
        if (owner->m_delivery != retained) return;
        const auto result = decodeSnapshotJSON(json);
        if (result.value("request").toULongLong() != owner->m_inspectionRequest
            || result.value("node").toUInt() != owner->m_inspectionNode) return;
        auto error = result.value("errorMessage").toMap();
        // A refused Open or Reveal names its action, with the refusal's own
        // cause (its nested detail) as the detail, as WinUI's tree shows it.
        if (!error.isEmpty())
            error = {{"key", owner->m_reveal ? "inspection.reveal-failed" : "inspection.open-failed"},
                {"messages", QVariantMap{{"detail", error.value("messages").toMap().value("detail", QVariant(error))}}}};
        owner->m_actionError = error;
        emit owner->actionErrorChanged();
        const auto path = result.value("path").toString();
        if (!path.isEmpty() && owner->m_actionError.isEmpty())
            emit owner->inspectionReady(QUrl::fromLocalFile(path), owner->m_reveal, owner->m_inspectionRequest);
    }, Qt::QueuedConnection);
}
QList<Session::VolumeFacts> Session::mountedVolumes(const QString &home) {
    QList<VolumeFacts> facts;
    QSet<QString> seen;
    seen.insert(home);
    auto mounted = QStorageInfo::mountedVolumes();
    mounted.prepend(QStorageInfo(QDir::homePath()));
    mounted.prepend(QStorageInfo::root());
    for (const auto &volume : mounted) {
        const auto path = volume.rootPath();
        if (!volume.isValid() || !volume.isReady() || seen.contains(path)) continue;
        const auto encoded = QFile::encodeName(path);
#if GLIB_CHECK_VERSION(2, 84, 0)
        auto *mount = g_unix_mount_entry_at(encoded.constData(), nullptr);
        const bool internal = !mount || g_unix_mount_entry_is_system_internal(mount);
        if (mount) g_unix_mount_entry_free(mount);
#else
        auto *mount = g_unix_mount_at(encoded.constData(), nullptr);
        const bool internal = !mount || g_unix_mount_is_system_internal(mount);
        if (mount) g_unix_mount_free(mount);
#endif
        if (!du_frontend_mount_visible(encoded.constData(), internal)) continue;
        seen.insert(path);
        facts.append({path, volume.displayName().isEmpty() ? path : volume.displayName(),
            volume.fileSystemType(), volume.bytesTotal(), volume.bytesFree(), volume.bytesAvailable(),
            volume.isReadOnly()});
    }
    return facts;
}
static QVariantMap homeVolume(const QString &home) {
    return {{"home", true}, {"root", home}, {"path", QUrl::fromLocalFile(home)}};
}
void Session::refreshVolumes() {
    // Home is a scan destination in its own right, even when it shares the
    // system filesystem. QStorageInfo::rootPath() would collapse it to a mount.
    const auto home = QDir::homePath();
    // simplified: one volume query per Session at a time, so a mount that
    // never answers leaves the overview at Home, with the pending notice,
    // until it does. A refresh meanwhile becomes one follow-up query, started
    // when it answers. Upgrade: a small per-Session cap.
    if (volumesPending()) {
        m_volumesStale = true;
        m_volumes = {homeVolume(home)};
        emit volumesChanged();
        return;
    }
    if (m_volumeRelay) m_volumeRelay->detach();
    auto relay = std::make_shared<VolumeRelay>();
    relay->owner = this;
    m_volumeRelay = relay;
    // A detached worker: a query blocked on a hung mount holds only itself,
    // never the GUI thread or application exit.
    try {
        launchDetached([relay, home] {
            auto facts = mountedVolumes(home);
            std::lock_guard lock(relay->mutex);
            if (!relay->owner) return;
            relay->facts = facts;
            relay->answered.notify_all();
            QMetaObject::invokeMethod(relay->owner, [owner = relay->owner, relay, home, facts] {
                if (owner->m_volumeRelay != relay || relay->accepted) return;
                relay->accepted = true;
                // A refresh requested meanwhile supersedes this answer.
                if (std::exchange(owner->m_volumesStale, false)) owner->refreshVolumes();
                else owner->acceptVolumes(home, facts);
            }, Qt::QueuedConnection);
        });
    } catch (const std::system_error &failure) {
        m_volumeRelay.reset();
        m_volumes = {homeVolume(home)};
        m_actionError = {{"key", "overview.volumes-unavailable"},
            {"arguments", QVariantMap{{"reason", QString::fromLocal8Bit(failure.code().message().c_str())}}}};
        emit actionErrorChanged();
        emit volumesChanged();
        return;
    }
    std::optional<QList<VolumeFacts>> answered;
    {
        std::unique_lock lock(relay->mutex);
        if (relay->answered.wait_for(lock, volumeQueryWait, [&] { return relay->facts.has_value(); }))
            answered = relay->facts;
    }
    if (answered) {
        relay->accepted = true;
        acceptVolumes(home, *answered);
        return;
    }
    // Home is listed now; mounted volumes follow when their query returns.
    m_volumes = {homeVolume(home)};
    emit volumesChanged();
}
void Session::acceptVolumes(const QString &home, const QList<VolumeFacts> &facts) {
    QVariantList volumes{homeVolume(home)};
    for (const auto &volume : facts) {
        QVariantMap overview;
        du_frontend_volume_overview(volume.total, volume.free, volume.available,
            volume.fileSystemType.constData(), [](void *context, const uint8_t *bytes, size_t count) {
                *static_cast<QVariantMap *>(context) = decodeSnapshotJSON(
                    QByteArray(reinterpret_cast<const char *>(bytes), qsizetype(count)));
            }, &overview);
        overview.insert("path", QUrl::fromLocalFile(volume.root));
        overview.insert("name", volume.name);
        overview.insert("root", volume.root);
        overview.insert("format", QString::fromUtf8(volume.fileSystemType));
        overview.insert("readOnly", volume.readOnly);
        volumes.append(overview);
    }
    m_volumes = volumes;
    emit volumesChanged();
}
bool Session::scanActive() const {
    const auto state = m_snapshot.value(QStringLiteral("state")).toString();
    return state == QLatin1String("scanning") || state == QLatin1String("cancelling");
}
void Session::showVolumes() {
    if (operationRunning() || scanActive()) return;
    // A root check still pending no longer starts a scan or shows a
    // rejection, but keeps the Session's one check until it answers.
    if (m_rootRelay) m_rootRelay->accepted = true;
    // A share still mounting no longer starts a scan or shows a rejection.
    delete std::exchange(m_shareMountReply, nullptr);
    m_folder = QUrl();
    replaceSession();
    refreshVolumes();
    emit snapshotChanged();
}
void Session::memoryWarning(uchar level) {
    if (level > 0) du_frontend_memory_pressure(m_session, level == 255);
}

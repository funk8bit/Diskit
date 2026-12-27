#pragma once
#include <QDBusPendingCall>
#include <QObject>
#include <QUrl>
#include <QVariantMap>
#include <QTimer>
#include <QElapsedTimer>
#include <functional>
#include <memory>
#include <optional>
#include "TreeWorkspace.h"
#include "TreeRows.h"
#include "TreemapTypes.h"
#include <QCache>

class Session final : public QObject {
    Q_OBJECT
    Q_PROPERTY(QVariantMap snapshot READ snapshot NOTIFY snapshotChanged)
    Q_PROPERTY(QVariantMap actionError READ actionError NOTIFY actionErrorChanged)
    Q_PROPERTY(bool overview READ overview NOTIFY snapshotChanged)
    Q_PROPERTY(bool scanActive READ scanActive NOTIFY snapshotChanged)
    Q_PROPERTY(QUrl scanFolder READ scanFolder NOTIFY snapshotChanged)
    Q_PROPERTY(QVariantList volumes READ volumes NOTIFY volumesChanged)
    Q_PROPERTY(bool volumesPending READ volumesPending NOTIFY volumesChanged)
    Q_PROPERTY(TreeWorkspace *treeWorkspace READ treeWorkspace CONSTANT)
    Q_PROPERTY(TreeRows *treeRows READ treeRows CONSTANT)
    Q_PROPERTY(QVariantMap treemapTypes READ treemapTypes NOTIFY snapshotChanged)
    Q_PROPERTY(QVariantMap itemDetails READ itemDetails NOTIFY itemDetailsChanged)
    Q_PROPERTY(QVariantMap treeItemActions READ treeItemActions NOTIFY treeItemActionsChanged)
public:
    // One mounted volume as statfs reports it. A hung network mount can block
    // that call, so the query runs off the GUI thread; Home needs no query.
    struct VolumeFacts {
        QString root;
        QString name;
        QByteArray fileSystemType;
        qint64 total = -1, free = -1, available = -1;
        bool readOnly = false;
    };
    // Lists the mounted volumes to offer beside Home. Runs on a worker thread.
    static QList<VolumeFacts> mountedVolumes(const QString &home);
    // Whether a scan root may be scanned: a local directory, not a symbolic
    // link. Runs on a worker thread, so a hung mount cannot hold the window.
    // A failed metadata check keeps its errno.
    struct RootStatus {
        bool scannable = false;
        int error = 0; // errno of the failed metadata check; 0 when it succeeded.
    };
    static RootStatus scannableRoot(const QString &path);
    // Starts each root-check and volume-query worker, detached. Throws
    // std::system_error, as std::thread does, when no thread can start.
    static void launchDetached(std::function<void()> work);
    // Asks kio-fuse for an smb:// share's local folder, mounting the share
    // first; the reply carries the folder or kio-fuse's error. Answers on
    // the GUI thread, which it never blocks.
    static QDBusPendingCall mountShare(const QUrl &share);
    // Whether the current volume query's answer has not been presented yet.
    bool volumesPending() const;
    explicit Session(QObject *parent = nullptr);
    ~Session() override;
    QVariantMap snapshot() const { return m_snapshot; }
    QVariantMap actionError() const { return m_actionError; }
    bool overview() const { return m_folder.isEmpty(); }
    // Scanning or cancelling, as last presented. Volumes waits for the end,
    // as the shared rescan eligibility does.
    bool scanActive() const;
    QUrl scanFolder() const {
        auto folder = m_folder;
        // Native choosers distinguish a directory URL from a file selection.
        if (!folder.isEmpty() && !folder.path().endsWith('/'))
            folder.setPath(folder.path() + '/');
        return folder;
    }
    QVariantList volumes() const { return m_volumes; }
    TreeWorkspace *treeWorkspace() { return &m_treeWorkspace; }
    TreeRows *treeRows() { return &m_treeRows; }
    QVariantMap treemapTypes() const { return m_treemapTypes.state; }
    QVariantMap itemDetails() const { return m_itemDetails; }
    Q_INVOKABLE void requestItemDetails(const QVariant &node);
    QVariantMap treeItemActions() const { return m_treeItemActions; }
    Q_INVOKABLE bool emphasizeType(const QString &type);
    Q_INVOKABLE bool clearTypeEmphasis();
    Q_INVOKABLE QVariantMap typeAppearance(const QString &type) const;
    Q_INVOKABLE void enableTreeWorkspace(bool enabled);
    Q_INVOKABLE bool treeExpand(quint32 node, bool expanded);
    Q_INVOKABLE bool treeSelect(quint32 node);
    Q_INVOKABLE bool treeSort(const QString &field, bool ascending);
    Q_INVOKABLE bool treeChildren(quint32 parent, bool next = false);
    Q_INVOKABLE bool treeReveal(bool automatically = false);
    Q_INVOKABLE void refreshVolumes();
    Q_INVOKABLE void showVolumes();
    Q_INVOKABLE bool start(const QUrl &folder, bool followLinks = false, bool crossVolumes = false);
    Q_INVOKABLE bool dropFolders(const QList<QUrl> &folders, bool followLinks = false, bool crossVolumes = false);
    Q_INVOKABLE void cancel();
    Q_INVOKABLE void rescan();
    Q_INVOKABLE void select(quint32 node, bool activate = false);
    Q_INVOKABLE void navigate(quint32 node);
    Q_INVOKABLE void back();
    Q_INVOKABLE void forward();
    Q_INVOKABLE void parentFolder();
    Q_INVOKABLE void sort(bool ascending);
    Q_INVOKABLE void fileTypeMode(bool enabled);
    Q_INVOKABLE void fileTypeGroup(const QString &type, int page);
    Q_INVOKABLE void aggregatePage(quint32 node, int page);
    Q_INVOKABLE uint actions(quint32 node) const;
    Q_INVOKABLE void gatherMode(bool enabled);
    Q_INVOKABLE void gatherToggle(quint32 node);
    Q_INVOKABLE void gatherRemove(quint32 node);
    Q_INVOKABLE void gatherClear();
    Q_INVOKABLE void gatherRun(const QString &action, const QUrl &destination = {});
    Q_INVOKABLE void gatherCancel();
    Q_INVOKABLE bool operationRunning() const;
    Q_INVOKABLE void gatherDecide(qulonglong prompt, const QString &choice, bool applyAll);
    // A keyboard click (Space) passes pointer = false: only a pointer click
    // reads the held Gather modifier; keys state their Gather input. A chart's
    // pointer click passes chart = true: a plain repeat click on
    // the selected item deselects it; a Gather click that adds its item
    // gathers a gatherable, ungathered selection with it, never the latest
    // Gather click's item; one that removes its item deselects it when the
    // toggle runs. A tree row's pointer click passes `tree`: one that adds its
    // row takes the selection the same way, and one that removes it keeps it
    // selected. Any other plain pointer click on the
    // selected row unselects it after the double-click interval, unless a
    // double-click opens it or other input selects first.
    Q_INVOKABLE void click(quint32 node, bool gather, int doubleClickInterval, bool pointer = true, bool chart = false,
                           bool tree = false);
    // A mouse Back or Forward press drops a pending Gather click's toggle, or
    // a pending unselecting row click.
    Q_INVOKABLE void cancelGatherClick() { m_gatherClick.stop(); m_deselectClick.stop(); }
    // Clears the shared selection; in the Treemap through the tree workspace.
    Q_INVOKABLE void deselect();
    Q_INVOKABLE void activate(quint32 node, bool doubleClick = false);
    Q_INVOKABLE bool canOpenView(quint32 node) const;
    // The item's full path from the scan folder, the breadcrumbs and the chart
    // or list ancestry; empty for groups and items without one (D14).
    Q_INVOKABLE QString itemPath(quint32 node) const;
    Q_INVOKABLE void openView(quint32 node);
    Q_INVOKABLE void inspect(quint32 node, bool reveal);
    Q_INVOKABLE void clearActionError();
    Q_INVOKABLE void announceSelection(QObject *item);
    void nativeActionFailed(qulonglong request, const QString &detail);
signals:
    void snapshotChanged();
    void treeItemActionsChanged();
    void itemDetailsChanged();
    void actionErrorChanged();
    void inspectionReady(const QUrl &path, bool reveal, qulonglong request);
    void volumesChanged();
public slots:
    void memoryWarning(uchar level);
private:
    struct Delivery;
    struct VolumeRelay;
    struct RootRelay;
    bool beginScan(const QUrl &folder, bool followLinks, bool crossVolumes);
    // drop.invalid without an error, else the failed check's path and reason.
    void rejectRoot(const QString &path = {}, int error = 0);
    void replaceSession();
    void acceptVolumes(const QString &home, const QList<VolumeFacts> &facts);
    static void receive(void *context, const uint8_t *bytes, size_t count);
    static void inspected(void *context, const uint8_t *bytes, size_t count);
    static void treeReceived(void *context, const uint8_t *bytes, size_t count);
    static void treeItemReceived(void *context, const uint8_t *bytes, size_t count);
    void refreshTreeItemActions();
    void refreshItemDetails();
    static void detailsReceived(void *context, const uint8_t *bytes, size_t count);
    bool treeCommand(int command, quint32 node = 0, bool ascending = false);
    bool treeQuery(quint32 parent, bool next, bool reveal, bool automatically = false);
    void *m_session = nullptr;
    std::shared_ptr<Delivery> m_delivery;
    QVariantMap m_snapshot;
    QUrl m_folder;
    bool m_followLinks = false;
    bool m_crossVolumes = false;
    QTimer m_gatherClick;
    quint32 m_clickNode = 0;
    // A plain click on the selected list or tree row, unselecting it.
    QTimer m_deselectClick;
    quint32 m_deselectNode = 0;
    // A chart Gather click's companion selection and removal deselect, and the
    // latest Gather click's item, until a plain chart click.
    std::optional<quint32> m_clickCompanion;
    bool m_clickDeselects = false;
    std::optional<quint32> m_lastGatherNode;
    // The shared selection, the scan root being node 0.
    std::optional<quint32> selection() const;
    void finishGatherClick();
    quint32 m_activatedNode = 0;
    QElapsedTimer m_activationClock;
    qulonglong m_inspectionRequest = 0;
    // The item of the Open or Reveal on its way, from its request through its
    // native launch; a selection change, navigation or Gather run clears it,
    // ending the Open or Reveal and any later report of its failure.
    std::optional<quint32> m_inspectionNode;
    bool m_reveal = false;
    QVariantMap m_actionError;
    QVariantList m_volumes;
    std::shared_ptr<VolumeRelay> m_volumeRelay;
    bool m_volumesStale = false; // A refresh arrived while the query was pending.
    std::shared_ptr<RootRelay> m_rootRelay;
    QDBusPendingCallWatcher *m_shareMountReply = nullptr;
    TreeWorkspace m_treeWorkspace;
    TreeRows m_treeRows{this};
    qulonglong m_treeRequest = 0;
    TreemapTypes m_treemapTypes;
    QVariant m_detailsNode;
    QVariantMap m_detailsInput;
    QVariantMap m_itemDetails;
    qulonglong m_detailsRequest = 0;
    QTimer m_detailsTimer;
    QVariantMap m_treeItemActions;
    QVariantMap m_treeItemInput;
    qulonglong m_treeItemRequest = 0;
    mutable QCache<QString, QVariantMap> m_typeAppearances{128};
};

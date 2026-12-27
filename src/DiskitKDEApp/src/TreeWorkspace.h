#pragma once
#include <QObject>
#include <QHash>
#include <QVariantMap>

// UI-thread delivery state only. Shared TreeWorkspaceState owns expansion,
// ordering, selection and query acceptance. This adapter guards the additional
// Qt event-queue hop; it never sorts rows or retains/accumulates child pages.
class TreeWorkspace final : public QObject {
    Q_OBJECT
    Q_PROPERTY(QVariantMap state READ state NOTIFY stateChanged)
public:
    explicit TreeWorkspace(QObject *parent = nullptr) : QObject(parent) {}
    QVariantMap state() const { return m_state; }
    bool enabled() const { return m_enabled; }
    void setEnabled(bool enabled);
    void resetSession();
    void acceptSnapshot(const QVariantMap &state);
    void acceptReply(const QVariantMap &reply);
    void track(qulonglong request, quint32 parent, bool reveal);
    void cancelPending();
    void cancelReveal();
    void cancelChildren(quint32 parent);
signals:
    void stateChanged();
    // Consumers must discard materialized pages when this signal fires.
    void pagesInvalidated();
    void childrenReady(quint32 parent, const QVariantMap &reply);
    void revealReady(quint32 selected, const QVariantMap &reply);
private:
    struct Pending {
        quint32 parent;
        bool reveal;
        QVariantMap context;
    };
    bool applyState(const QVariantMap &state);
    bool m_enabled = false;
    qulonglong m_version = 0;
    qulonglong m_generationFloor = 0;
    QVariantMap m_state;
    QHash<qulonglong, Pending> m_pending;
};

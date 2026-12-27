#pragma once
#include <QAbstractListModel>
#include <QHash>
#include <QSet>
#include <QVariantMap>

class Session;

// Materialized native rows, not a second tree/query policy. One replaceable
// shared page per visible expanded parent, plus the latest revealed path.
// Order, fractions, expansion and selection are all supplied by the core.
class TreeRows final : public QAbstractListModel {
    Q_OBJECT
    Q_PROPERTY(int selectedRow READ selectedRow NOTIFY presentationChanged)
    Q_PROPERTY(QVariantList selectionAncestry READ selectionAncestry NOTIFY selectionAncestryChanged)
    Q_PROPERTY(bool active READ active WRITE setActive NOTIFY activeChanged)
    // The latest accepted reveal reply's error message (a catalog message map;
    // empty without an error) for the current selection and context. Only
    // retryReveal(), a selection change or a context change requests that
    // reveal again.
    Q_PROPERTY(QVariantMap revealError READ revealError NOTIFY revealErrorChanged)
public:
    explicit TreeRows(Session *session);
    int rowCount(const QModelIndex &parent = {}) const override;
    QVariant data(const QModelIndex &index, int role) const override;
    QHash<int, QByteArray> roleNames() const override;
    int selectedRow() const;
    QVariantList selectionAncestry() const;
    bool active() const { return m_active; }
    void setActive(bool active);
    QVariantMap revealError() const { return m_revealError; }
    Q_INVOKABLE QVariantMap row(int index) const;
    Q_INVOKABLE bool page(quint32 parent, bool next);
    Q_INVOKABLE bool retryReveal();
signals:
    void presentationChanged();
    void activeChanged();
    void selectionAncestryChanged();
    void revealErrorChanged();
private:
    struct Page {
        QVariantMap parent;
        QVariantList rows;
        bool next = false;
        bool later = false;
        bool loading = false;
        QVariantMap error; // the failure's catalog message
    };
    void invalidate();
    void synchronize();
    void rebuild();
    void schedule();
    void fetchVisible();
    void setRevealError(const QVariantMap &error);
    Session *m_session;
    QHash<quint32, Page> m_pages;
    QVariantList m_path;
    QVariantMap m_revealError;
    QVariantMap m_root;
    QVariantMap m_scope;
    QVariant m_selection;
    QList<QVariantMap> m_rows;
    QSet<quint32> m_visibleParents;
    bool m_scheduled = false;
    bool m_revealNeeded = false;
    bool m_active = false;
};

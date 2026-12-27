#include "TreeRows.h"
#include "Session.h"
#include <QTimer>
#include <algorithm>

TreeRows::TreeRows(Session *session) : QAbstractListModel(session), m_session(session) {
    auto *tree = session->treeWorkspace();
    connect(tree, &TreeWorkspace::pagesInvalidated, this, &TreeRows::invalidate);
    connect(tree, &TreeWorkspace::stateChanged, this, &TreeRows::synchronize);
    connect(tree, &TreeWorkspace::childrenReady, this, [this](quint32 parent, const QVariantMap &reply) {
        auto found = m_pages.find(parent);
        if (found == m_pages.end()) return; // collapsed/evicted while in flight
        // Neither a page nor a failure: the running scan has moved past this
        // result. The page stays loading, never loaded and empty, until the
        // scan's next result reloads the tree.
        if (reply.value(QStringLiteral("errorMessage")).toMap().isEmpty()
            && reply.value(QStringLiteral("parent")).toMap().isEmpty()) return;
        found->loading = false;
        // People read the failure's message; the bridge's English `error` is diagnostic.
        found->error = reply.value(QStringLiteral("errorMessage")).toMap();
        if (found->error.isEmpty()) {
            found->parent = reply.value(QStringLiteral("parent")).toMap();
            found->rows = reply.value(QStringLiteral("rows")).toList();
            found->next = reply.value(QStringLiteral("hasNext")).toBool();
            if (parent == m_session->treeWorkspace()->state().value(QStringLiteral("root")).toUInt())
                m_root = found->parent;
        }
        rebuild();
        schedule();
    });
    connect(tree, &TreeWorkspace::revealReady, this, [this](quint32, const QVariantMap &reply) {
        if (!m_active) return;
        // A failed reveal keeps the previous path and waits for Retry, a
        // selection change or a context change; it never re-requests itself.
        setRevealError(reply.value(QStringLiteral("errorMessage")).toMap());
        if (!m_revealError.isEmpty()) return;
        m_path = reply.value(QStringLiteral("rows")).toList();
        emit selectionAncestryChanged();
        if (!m_path.isEmpty()) m_root = m_path.first().toMap();
        rebuild();
        schedule();
    });
}

QVariantList TreeRows::selectionAncestry() const {
    QVariantList ids;
    for (const auto &row : m_path) ids.append(row.toMap().value(QStringLiteral("id")));
    return ids;
}

void TreeRows::setActive(bool active) {
    if (m_active == active) return;
    m_active = active;
    invalidate();
    emit activeChanged();
}

int TreeRows::rowCount(const QModelIndex &parent) const { return parent.isValid() ? 0 : m_rows.size(); }
QVariant TreeRows::data(const QModelIndex &index, int role) const {
    return index.isValid() && role == Qt::UserRole ? row(index.row()) : QVariant();
}
QHash<int, QByteArray> TreeRows::roleNames() const { return {{Qt::UserRole, "entry"}}; }
QVariantMap TreeRows::row(int index) const {
    return index >= 0 && index < m_rows.size() ? m_rows[index] : QVariantMap{};
}
int TreeRows::selectedRow() const {
    for (int i = 0; i < m_rows.size(); ++i)
        if (m_rows[i].value(QStringLiteral("selected")).toBool()) return i;
    return -1;
}

void TreeRows::invalidate() {
    const auto state = m_session->treeWorkspace()->state();
    // Sort-only invalidation does not change root metadata. Revision, scope,
    // disable and replacement do; never keep stale metrics across those.
    for (const auto &key : {QStringLiteral("scan"), QStringLiteral("root"), QStringLiteral("revision")})
        if (state.value(key) != m_scope.value(key)) m_root.clear();
    m_scope = state;
    m_pages.clear();
    m_path.clear();
    emit selectionAncestryChanged();
    setRevealError({});
    m_revealNeeded = state.contains(QStringLiteral("selected"));
    m_selection = state.value(QStringLiteral("selected"));
    rebuild();
    schedule();
}

void TreeRows::synchronize() {
    const auto state = m_session->treeWorkspace()->state();
    if (m_selection != state.value(QStringLiteral("selected"))) {
        m_selection = state.value(QStringLiteral("selected"));
        m_path.clear();
        emit selectionAncestryChanged();
        setRevealError({});
        m_revealNeeded = state.contains(QStringLiteral("selected"));
    }
    rebuild();
    schedule();
}

void TreeRows::rebuild() {
    const auto state = m_session->treeWorkspace()->state();
    QList<QVariantMap> rows;
    QSet<quint32> visibleParents;
    if (m_active && !state.isEmpty()) {
        const auto expanded = state.value(QStringLiteral("expanded")).toList();
        QHash<quint32, QVariantMap> pathChildren;
        for (int i = 1; i < m_path.size(); ++i) {
            const auto child = m_path[i].toMap();
            pathChildren.insert(child.value(QStringLiteral("parent")).toUInt(), child);
        }
        auto root = m_root;
        if (root.isEmpty()) {
            // Collapsed roots may have no loaded page (e.g. after revision or
            // chart switch). Show an honest metadata placeholder, not zeros.
            root = {{QStringLiteral("id"), state.value(QStringLiteral("root"))},
                    {QStringLiteral("kind"), QStringLiteral("directory")},
                    {QStringLiteral("hasChildren"), true}, {QStringLiteral("placeholder"), true}};
        }
        struct PendingRow { QVariantMap value; int depth; bool outsidePage; };
        QList<PendingRow> stack{{root, 0, false}};
        QSet<quint32> visited;
        while (!stack.isEmpty()) {
            auto pending = stack.takeLast();
            auto item = pending.value;
            if (item.value(QStringLiteral("pager")).toBool()) { rows.append(item); continue; }
            const auto id = item.value(QStringLiteral("id")).toUInt();
            if (visited.contains(id)) continue;
            visited.insert(id);
            const bool open = expanded.contains(id);
            item[QStringLiteral("depth")] = pending.depth;
            item[QStringLiteral("expanded")] = open;
            item[QStringLiteral("outsidePage")] = pending.outsidePage;
            item[QStringLiteral("selected")] = state.contains(QStringLiteral("selected"))
                && state.value(QStringLiteral("selected")).toUInt() == id;
            rows.append(item);
            if (!open || !item.value(QStringLiteral("hasChildren")).toBool()) continue;
            visibleParents.insert(id);
            const auto pageIt = m_pages.constFind(id);
            QVariantList children;
            if (pageIt != m_pages.cend()) {
                children = pageIt->rows;
                if (pageIt->next || pageIt->later || pageIt->loading || !pageIt->error.isEmpty()) {
                    stack.append({{{QStringLiteral("pager"), true}, {QStringLiteral("id"), id},
                        {QStringLiteral("depth"), pending.depth + 1},
                        {QStringLiteral("hasNext"), pageIt->next}, {QStringLiteral("later"), pageIt->later},
                        {QStringLiteral("loading"), pageIt->loading},
                        {QStringLiteral("failed"), !pageIt->error.isEmpty()},
                        {QStringLiteral("errorMessage"), pageIt->error}}, 0, false});
                }
            }
            const auto pathChild = pathChildren.value(id);
            if (!pathChild.isEmpty()) {
                const bool present = std::any_of(children.cbegin(), children.cend(), [&](const QVariant &value) {
                    return value.toMap().value(QStringLiteral("id")) == pathChild.value(QStringLiteral("id"));
                });
                // Keep server sibling order intact. The exceptional revealed
                // path is explicitly disclosed after the page, never sorted in.
                if (!present) stack.append({pathChild, pending.depth + 1, true});
            }
            for (auto it = children.crbegin(); it != children.crend(); ++it)
                stack.append({it->toMap(), pending.depth + 1, false});
        }
    }
    m_visibleParents = visibleParents;
    m_pages.removeIf([&](const auto &entry) { return !visibleParents.contains(entry.key()); });
    if (rows == m_rows) return;
    // Preserve delegates/focus for selection and loading changes. Structural
    // changes replace only the differing interval, not the entire list.
    const auto sameIdentity = [](const QVariantMap &a, const QVariantMap &b) {
        return a.value(QStringLiteral("id")) == b.value(QStringLiteral("id"))
            && a.value(QStringLiteral("pager")).toBool() == b.value(QStringLiteral("pager")).toBool();
    };
    int prefix = 0;
    while (prefix < rows.size() && prefix < m_rows.size() && sameIdentity(rows[prefix], m_rows[prefix])) ++prefix;
    int suffix = 0;
    while (suffix < rows.size() - prefix && suffix < m_rows.size() - prefix
           && sameIdentity(rows[rows.size() - 1 - suffix], m_rows[m_rows.size() - 1 - suffix])) ++suffix;
    const int removed = m_rows.size() - prefix - suffix;
    if (removed) {
        beginRemoveRows({}, prefix, prefix + removed - 1);
        m_rows.remove(prefix, removed);
        endRemoveRows();
    }
    const int added = rows.size() - prefix - suffix;
    if (added) {
        beginInsertRows({}, prefix, prefix + added - 1);
        for (int i = 0; i < added; ++i) m_rows.insert(prefix + i, rows[prefix + i]);
        endInsertRows();
    }
    for (int i = 0; i < rows.size(); ++i) {
        if (m_rows[i] == rows[i]) continue;
        m_rows[i] = rows[i];
        emit dataChanged(index(i), index(i), {Qt::UserRole});
    }
    emit presentationChanged();
}

void TreeRows::schedule() {
    if (m_scheduled) return;
    m_scheduled = true;
    QTimer::singleShot(0, this, [this] { m_scheduled = false; fetchVisible(); });
}
void TreeRows::fetchVisible() {
    if (!m_active) return;
    if (m_revealNeeded) {
        m_revealNeeded = false;
        m_session->treeReveal(true);
    }
    const auto parents = m_visibleParents;
    for (auto parent : parents) if (!m_pages.contains(parent)) page(parent, false);
}
void TreeRows::setRevealError(const QVariantMap &error) {
    if (m_revealError == error) return;
    m_revealError = error;
    emit revealErrorChanged();
}
bool TreeRows::retryReveal() {
    // Explicit Retry only; the shared automatic-reveal guard still applies.
    if (!m_active || m_revealError.isEmpty() || !m_session->treeReveal(true)) return false;
    setRevealError({});
    return true;
}
bool TreeRows::page(quint32 parent, bool next) {
    if (!m_visibleParents.contains(parent)) return false;
    auto found = m_pages.constFind(parent);
    if (found != m_pages.cend() && found->loading) return false;
    if (!m_session->treeChildren(parent, next)) return false;
    auto &page = m_pages[parent];
    page.loading = true;
    page.later = next;
    page.error.clear();
    rebuild();
    return true;
}

#include "TreeWorkspace.h"

namespace {
bool sameContext(const QVariantMap &a, const QVariantMap &b) {
    for (const auto &key : {QStringLiteral("scan"), QStringLiteral("root"), QStringLiteral("revision"),
                            QStringLiteral("generation")})
        if (a.value(key) != b.value(key)) return false;
    return true;
}
}

void TreeWorkspace::setEnabled(bool enabled) {
    if (m_enabled == enabled) return;
    m_enabled = enabled;
    // The bridge increments generation when disabling/re-enabling. An older
    // snapshot already queued before the chart switch cannot revive its scope.
    if (!m_state.isEmpty())
        m_generationFloor = m_state.value(QStringLiteral("generation")).toULongLong() + 1;
    m_state.clear();
    cancelPending();
    emit pagesInvalidated();
    emit stateChanged();
}

void TreeWorkspace::resetSession() {
    m_version = 0;
    m_generationFloor = 0;
    m_state.clear();
    cancelPending();
    emit pagesInvalidated();
    emit stateChanged();
}

void TreeWorkspace::cancelPending() { m_pending.clear(); }
void TreeWorkspace::cancelReveal() {
    m_pending.removeIf([](const auto &entry) { return entry.value().reveal; });
}
void TreeWorkspace::cancelChildren(quint32 parent) {
    m_pending.removeIf([parent](const auto &entry) {
        return !entry.value().reveal && entry.value().parent == parent;
    });
}
void TreeWorkspace::track(qulonglong request, quint32 parent, bool reveal) {
    if (reveal) cancelReveal();
    else cancelChildren(parent);
    m_pending.insert(request, Pending{parent, reveal, m_state});
}

bool TreeWorkspace::applyState(const QVariantMap &state) {
    if (!m_enabled || state.isEmpty() || state.value(QStringLiteral("version")).toULongLong() < m_version
        || state.value(QStringLiteral("generation")).toULongLong() < m_generationFloor) return false;
    const bool contextChanged = !sameContext(m_state, state);
    if (contextChanged) cancelPending();
    else {
        if (state.value(QStringLiteral("selected")) != m_state.value(QStringLiteral("selected"))) cancelReveal();
        const auto expanded = state.value(QStringLiteral("expanded")).toList();
        for (const auto &old : m_state.value(QStringLiteral("expanded")).toList()) {
            if (!expanded.contains(old)) {
                cancelChildren(old.toUInt());
                cancelReveal();
            }
        }
    }
    m_version = state.value(QStringLiteral("version")).toULongLong();
    const bool changed = m_state != state;
    m_state = state;
    if (contextChanged) emit pagesInvalidated();
    if (changed) emit stateChanged();
    return true;
}

void TreeWorkspace::acceptSnapshot(const QVariantMap &state) { applyState(state); }

void TreeWorkspace::acceptReply(const QVariantMap &reply) {
    const auto request = reply.value(QStringLiteral("request")).toULongLong();
    const auto found = m_pending.constFind(request);
    if (!m_enabled || found == m_pending.cend()) return;
    const auto pending = *found;
    m_pending.remove(request);
    const auto state = reply.value(QStringLiteral("workspace")).toMap();
    if (!sameContext(pending.context, state) || !sameContext(m_state, state)
        || pending.reveal != reply.value(QStringLiteral("reveal")).toBool()) return;
    const auto selected = QStringLiteral("selected");
    if (pending.reveal && (state.value(selected) != pending.context.value(selected)
                          || m_state.value(selected) != pending.context.value(selected))) return;
    // A page may have been completed before a newer selection/expansion
    // snapshot. Its rows are still current for the same context and request;
    // only its older workspace metadata must be ignored.
    if (state.value(QStringLiteral("version")).toULongLong() >= m_version && !applyState(state)) return;
    if (pending.reveal) emit revealReady(state.value(selected).toUInt(), reply);
    else emit childrenReady(pending.parent, reply);
}

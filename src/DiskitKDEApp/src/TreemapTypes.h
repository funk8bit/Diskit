#pragma once
#include <QVariantMap>

// Presentation mailbox for the extra native event queue. The shared model owns
// scope, classification and emphasis decisions; never reconstruct those here.
class TreemapTypes final {
public:
    QVariantMap state;
    void reset() { state.clear(); m_version = 0; m_generationFloor = 0; }
    void setEnabled(bool enabled) {
        if (enabled == m_enabled) return;
        m_enabled = enabled;
        if (!state.isEmpty()) m_generationFloor = state.value(QStringLiteral("generation")).toULongLong() + 1;
        state.clear();
    }
    void accept(const QVariantMap &incoming, const QVariantMap &workspace) {
        if (!m_enabled || workspace.isEmpty()) { state.clear(); return; }
        // A snapshot without a type summary, such as a cancellation's
        // control-only one, which carries no workspace either, keeps the
        // summary of the workspace TreeWorkspace keeps.
        if (incoming.isEmpty()) { keepFor(workspace); return; }
        for (const auto &key : {QStringLiteral("scan"), QStringLiteral("root"), QStringLiteral("revision")}) {
            if (incoming.value(key) != workspace.value(key)) {
                state.clear();
                return;
            }
        }
        if (incoming.value(QStringLiteral("version")).toULongLong() < m_version
            || incoming.value(QStringLiteral("generation")).toULongLong() < m_generationFloor) {
            keepFor(workspace);
            return;
        }
        m_version = incoming.value(QStringLiteral("version")).toULongLong();
        state = incoming;
        if (state.value(QStringLiteral("phase")).toString() != "ready") state.remove(QStringLiteral("regions"));
    }
private:
    // Keeps the state only for the workspace's context: never retain metadata
    // against a different current projection.
    void keepFor(const QVariantMap &workspace) {
        for (const auto &key : {QStringLiteral("scan"), QStringLiteral("root"), QStringLiteral("revision")})
            if (state.value(key) != workspace.value(key)) state.clear();
    }
    bool m_enabled = false;
    qulonglong m_version = 0;
    qulonglong m_generationFloor = 0;
};

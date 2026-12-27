#pragma once

#include <QObject>
#include <QPointer>
#include <QUrl>

class QDialog;
class KFileWidget;

// The KDE directory chooser uses the public KFileWidget on every supported
// Plasma version. Older platform-theme helpers use a different picker that
// ignores selectFile and does not provide the same input validation.
class FolderDialog : public QObject {
    Q_OBJECT
    Q_PROPERTY(QString title READ title WRITE setTitle NOTIFY titleChanged)
    Q_PROPERTY(QUrl currentFolder READ currentFolder WRITE setCurrentFolder NOTIFY currentFolderChanged)
    Q_PROPERTY(QUrl selectedFolder READ selectedFolder WRITE setSelectedFolder NOTIFY selectedFolderChanged)
    Q_PROPERTY(bool visible READ visible NOTIFY visibleChanged)
public:
    explicit FolderDialog(QObject *parent = nullptr);
    ~FolderDialog() override;
    QString title() const { return m_title; }
    void setTitle(const QString &title);
    QUrl currentFolder() const { return m_currentFolder; }
    void setCurrentFolder(const QUrl &folder);
    QUrl selectedFolder() const { return m_selectedFolder; }
    void setSelectedFolder(const QUrl &folder);
    bool visible() const;
    Q_INVOKABLE void open();
    Q_INVOKABLE void close();
signals:
    void titleChanged();
    void currentFolderChanged();
    void selectedFolderChanged();
    void visibleChanged();
    void accepted();
    void rejected();
private:
    QString m_title;
    QUrl m_currentFolder;
    QUrl m_selectedFolder;
    QPointer<QDialog> m_dialog;
    QPointer<KFileWidget> m_files;
};

void registerNativeDialogs();

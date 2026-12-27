#include "FolderDialog.h"

#include <KFileWidget>
#include <KDirOperator>
#include <KUrlComboBox>
#include <QDialog>
#include <QDir>
#include <QPushButton>
#include <QQmlEngine>
#include <QQuickItem>
#include <QQuickWindow>
#include <QVBoxLayout>
#include <QWindow>

void registerNativeDialogs() {
    static const int type = qmlRegisterType<FolderDialog>("Diskit.Native", 1, 0, "NativeFolderDialog");
    Q_UNUSED(type);
}

FolderDialog::FolderDialog(QObject *parent) : QObject(parent),
    m_currentFolder(QUrl::fromLocalFile(QDir::homePath())) {}
FolderDialog::~FolderDialog() { delete m_dialog.data(); }

void FolderDialog::setTitle(const QString &title) {
    if (m_title == title) return;
    m_title = title;
    if (m_dialog) m_dialog->setWindowTitle(title);
    emit titleChanged();
}
void FolderDialog::setCurrentFolder(const QUrl &folder) {
    if (m_currentFolder == folder) return;
    m_currentFolder = folder;
    if (m_files && folder.isValid()) {
        m_files->setUrl(folder);
        m_files->locationEdit()->clearEditText();
    }
    emit currentFolderChanged();
}
void FolderDialog::setSelectedFolder(const QUrl &folder) {
    // QML may select the same scan root again after native browsing/cancel.
    if (m_files && folder.isValid()) {
        m_files->setUrl(folder);
        m_files->locationEdit()->clearEditText();
    }
    if (m_selectedFolder == folder) return;
    m_selectedFolder = folder;
    emit selectedFolderChanged();
}
bool FolderDialog::visible() const { return m_dialog && m_dialog->isVisible(); }

void FolderDialog::open() {
    if (m_dialog) return;
    auto *dialog = new QDialog;
    auto *files = new KFileWidget(m_currentFolder, dialog);
    m_dialog = dialog;
    m_files = files;
    dialog->setWindowTitle(m_title);
    dialog->setWindowModality(Qt::WindowModal);
    auto *layout = new QVBoxLayout(dialog);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->addWidget(files);
    files->setOperationMode(KFileWidget::Opening);
    files->setMode(KFile::Directory | KFile::ExistingOnly);
    // With the location field empty, Open returns the folder in view: the one
    // entered in the location bar or browsed to after opening, local or not.
    // A path left in the field is resolved against that folder instead, so
    // the start folder /home/user became smb://host/home/user on a share.
    files->locationEdit()->clearEditText();
    files->okButton()->setDefault(true);
    files->okButton()->show();
    files->cancelButton()->show();
    connect(files->okButton(), &QPushButton::clicked, files, &KFileWidget::slotOk);
    connect(files->cancelButton(), &QPushButton::clicked, dialog, &QDialog::reject);
    connect(dialog, &QDialog::rejected, files, &KFileWidget::slotCancel);
    connect(files->dirOperator(), &KDirOperator::urlEntered, this, [this, files](const QUrl &folder) {
        if (m_files != files || m_currentFolder == folder) return;
        m_currentFolder = folder;
        emit currentFolderChanged();
    });
    connect(files, &KFileWidget::accepted, this, [this, dialog, files] {
        if (m_dialog != dialog || !dialog->isVisible()) return;
        // slotOk performs native path validation first. Shared Session and the
        // filesystem adapter still validate the accepted root/destination.
        files->accept();
        // The folder in view carries a trailing slash; return the folder's
        // own URL, as for a typed path.
        const auto selected = files->selectedUrl().adjusted(QUrl::StripTrailingSlash);
        if (m_selectedFolder != selected) {
            m_selectedFolder = selected;
            emit selectedFolderChanged();
        }
        dialog->accept();
        emit accepted();
    });
    connect(dialog, &QDialog::rejected, this, &FolderDialog::rejected);
    connect(dialog, &QDialog::finished, this, [this, dialog] {
        m_dialog = nullptr;
        m_files = nullptr;
        emit visibleChanged();
        dialog->deleteLater();
    });
    // QQuick windows cannot be QWidget parents. Give the native dialog the
    // actual owning window as its transient parent for modality/focus return.
    QWindow *owner = nullptr;
    for (auto *value = parent(); value && !owner; value = value->parent()) {
        owner = qobject_cast<QWindow *>(value);
        if (auto *item = qobject_cast<QQuickItem *>(value)) owner = item->window();
    }
    dialog->winId();
    if (owner) dialog->windowHandle()->setTransientParent(owner);
    dialog->resize(dialog->sizeHint().expandedTo(QSize(640, 480)));
    dialog->open();
    emit visibleChanged();
}

void FolderDialog::close() { if (m_dialog) m_dialog->reject(); }

// agent-kp's approval dialog. Shows the rich text on stdin (built and escaped
// by agent-kp) and prints the answer: once, session or deny. Given a program
// label in $AGENT_KP_PROGRAM (not argv, where Qt takes options like -reverse),
// it also offers "Allow <label> for this session"; without one, only "Allow
// once". No answer, or anything else, means the dialog failed, not that Jona
// denied.
#include <QApplication>
#include <QFile>
#include <QMessageBox>
#include <QPushButton>
#include <cstdio>

int main(int argc, char *argv[])
{
    QApplication app(argc, argv);
    const QString program = qEnvironmentVariable("AGENT_KP_PROGRAM");
    QFile in;
    if (argc != 1 || !in.open(stdin, QIODevice::ReadOnly)) {
        std::fputs("usage: [AGENT_KP_PROGRAM=label] agent-kp-dialog < text.html\n", stderr);
        return 2;
    }

    QMessageBox box(QMessageBox::Warning, "Agent requests a KeePass password",
                    QString::fromUtf8(in.readAll()));
    box.setTextFormat(Qt::RichText);
    auto *once = box.addButton("Allow once", QMessageBox::YesRole);
    QPushButton *session = nullptr;
    if (!program.isEmpty()) {
        // a lone & would mark a shortcut key
        session = box.addButton(
            QString("Allow %1 for this session").arg(QString(program).replace("&", "&&")),
            QMessageBox::AcceptRole);
    }
    auto *deny = box.addButton("Deny", QMessageBox::RejectRole);
    box.setDefaultButton(deny);
    box.setEscapeButton(deny);
    box.exec();

    // closing the window counts as Escape, i.e. Deny
    const auto *clicked = box.clickedButton();
    if (clicked == once)
        std::puts("once");
    else if (session && clicked == session)
        std::puts("session");
    else
        std::puts("deny");
    return 0;
}

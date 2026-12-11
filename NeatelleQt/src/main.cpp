#include "NeatelleBackend.hpp"
#include "NeatelleCore.hpp"
#include "MacWindowHelper.hpp"

#include <QGuiApplication>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickStyle>
#include <QWindow>

#if !defined(__APPLE__)
void applyNativeWindowChrome(QWindow *) {}
#endif

int main(int argc, char *argv[]) {
#if defined(__APPLE__)
    QQuickStyle::setStyle("macOS");
#elif defined(_WIN32)
    QQuickStyle::setStyle("FluentWinUI3");
#else
    QQuickStyle::setStyle("Fusion");
#endif

    QGuiApplication app(argc, argv);
    app.setOrganizationName("SinaMombeiny");
    app.setApplicationName("Neatelle");

    NeatelleCore::initialize();

    NeatelleBackend backend;
    QQmlApplicationEngine engine;
    engine.rootContext()->setContextProperty("backend", &backend);

    QObject::connect(
        &engine,
        &QQmlApplicationEngine::objectCreationFailed,
        &app,
        []() { QCoreApplication::exit(-1); },
        Qt::QueuedConnection
    );

    QObject::connect(&app, &QCoreApplication::aboutToQuit, []() {
        NeatelleCore::save();
        NeatelleCore::shutdown();
    });

    engine.loadFromModule("Neatelle", "Main");

    if (!engine.rootObjects().isEmpty()) {
        if (auto *win = qobject_cast<QWindow *>(engine.rootObjects().first())) {
            applyNativeWindowChrome(win);
        }
    }

    return app.exec();
}

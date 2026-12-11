#include "NeatelleCore.hpp"

namespace NeatelleCore {

static UpdateMessageCallback g_callback = nullptr;

void setUpdateMessageCallback(UpdateMessageCallback callback) {
    g_callback = callback;
}

void checkForUpdates() {
    if (g_callback != nullptr) {
        g_callback("Updates", "Auto-update is currently supported on macOS builds.");
    }
}

bool runInstallerIfNeeded() {
    return false;
}

bool runInstallerIfNeeded(int /*argc*/, char ** /*argv*/) {
    return false;
}

}

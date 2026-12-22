// iOS entry point. There is no launcher and no setup window: the game code is linked into the app
// and the extracted disc sits in the bundle (projects/nsmbw/tools/build_nsmbw_ios.sh), so a tap on
// the icon starts the game.
#undef SDL_MAIN_HANDLED
#include <SDL3/SDL.h>
#include <SDL3/SDL_main.h>

#include "runtime_config.h"

#include <atomic>
#include <cstdio>
#include <filesystem>
#include <system_error>

extern "C" int NsmbwGameMain();
extern "C" void NsmbwIosWaitWhileInactive();

namespace {

std::atomic<bool> g_inactive{false};

// iOS ends an app that uses the GPU in the background, and Dawn treats the refused command buffer
// as a lost device. "Will enter background" is applicationWillResignActive, which comes well before
// the app is really in the background, so stopping there lets the frame in flight finish.
bool SDLCALL WatchLifecycle(void*, SDL_Event* event) {
    if (event->type == SDL_EVENT_WILL_ENTER_BACKGROUND || event->type == SDL_EVENT_DID_ENTER_BACKGROUND) {
        g_inactive = true;
    } else if (event->type == SDL_EVENT_DID_ENTER_FOREGROUND) {
        g_inactive = false;
    }
    return true;
}

} // namespace

// Called once per frame by the game's event hook (nsmbw_product.cpp).
extern "C" void NsmbwIosWaitWhileInactive() {
    while (g_inactive) {
        SDL_PumpEvents(); // runs the UIKit run loop, which delivers the return to the foreground
        SDL_Delay(50);
    }
}

int main(int, char**) {
    // SDL calls this once per connected scene; an external display would boot the game twice.
    static std::atomic_flag running = ATOMIC_FLAG_INIT;
    if (running.test_and_set()) return 0;

    SDL_SetHint(SDL_HINT_ORIENTATIONS, "LandscapeLeft LandscapeRight");
    SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "2"); // dimmed, and the first edge swipe is ours
    if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_GAMEPAD)) {
        std::fprintf(stderr, "[ios] SDL_Init: %s\n", SDL_GetError());
        return 1;
    }
    SDL_AddEventWatch(WatchLifecycle, nullptr);

    // First launch (before anything creates the file): render at the display's own resolution (0 =
    // match the window), no FPS counter. The options menu changes both.
    std::error_code ec;
    if (!std::filesystem::exists(RuntimeConfigFile::ApplicationDataDirectory() / "Config.toml", ec)) {
        RuntimeConfigFile::SetResolutionMultiplier(0.0f);
        RuntimeConfigFile::SetShowFps(false);
    }
    // Packs go here through the Files app; an empty folder shows where.
    std::filesystem::create_directories(RuntimeConfigFile::ApplicationDataDirectory() / "nsmbw_data" / "texture_replacements", ec);
    return NsmbwGameMain();
}

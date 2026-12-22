#include "nsmbw_touch.h"

#if defined(MKW_PLATFORM_IOS)

#include "nsmbw_controls.h"
#include "settings_overlay.h"

#include <SDL3/SDL.h>
#include <imgui.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <initializer_list>
#include <vector>

extern "C" uint32_t g_nsmbwCurrentSceneProfile;

namespace {

using nsmbw_controls::Context;

// Same values as the bindings in nsmbw_controls.cpp: the remote is held sideways.
constexpr uint32_t kLeft = 0x0008, kRight = 0x0004, kUp = 0x0002, kDown = 0x0001;
constexpr uint32_t kPlus = 0x0010, kTwo = 0x0100, kOne = 0x0200, kA = 0x0800, kMinus = 0x1000;
constexpr uint32_t kShake = 1u << 31;
constexpr uint32_t kOptions = 1u << 30;  // ours: opens the options menu, never sent to the game

struct Point { float x, y; };
enum class Icon { None, One, Two, A, Plus, Minus, Menu, Close, Spin };
struct Button { uint32_t bit; Icon icon; Point at; float r; };  // units: screen heights
struct Layout { Point stick; float stickR; std::vector<Button> buttons; };

float g_aspect = 16.0f / 9.0f;
float g_insetLeft = 0, g_insetRight = 0;  // notch / Dynamic Island, in screen heights
uint32_t g_bits = 0;
SDL_FingerID g_stickFinger = 0;
bool g_optionsHeld = false;

Layout MakeLayout(Context context) {
    const float left = g_insetLeft, right = g_aspect - g_insetRight;
    Layout l;
    l.stick = {left + 0.25f, 0.72f};
    l.stickR = 0.17f;
    if (settings_overlay::InputBlocked()) { // the options menu is open: only a way out, in its corner
        l.buttons = {{kOptions, Icon::Close, {g_aspect - 0.115f, 0.105f}, 0.042f}};
        return l;
    }
    // The system buttons sit in the top middle, the one edge where neither the course HUD (lives and
    // coins left, score and time right) nor the world map's boxes are.
    // The title (a menu inside the stage scene, profile 5) has its logo there and free corners.
    const float mid = context == Context::Menu && g_nsmbwCurrentSceneProfile == 5u ? right - 0.21f : g_aspect * 0.5f;
    l.buttons = {
        {kTwo, Icon::Two, {right - 0.15f, 0.74f}, 0.105f},
        {kOne, Icon::One, {right - 0.38f, 0.84f}, 0.095f},
        {kA, Icon::A, {right - 0.38f, 0.62f}, 0.06f},
        {kMinus, Icon::Minus, {mid - 0.14f, 0.075f}, 0.045f},
        {kOptions, Icon::Menu, {mid, 0.075f}, 0.045f},
        {kPlus, Icon::Plus, {mid + 0.14f, 0.075f}, 0.045f},
    };
    if (context == Context::Gameplay) l.buttons.push_back({kShake, Icon::Spin, {right - 0.16f, 0.49f}, 0.08f});
    return l;
}

template <class F>
void ForEachFinger(F&& f) {
    int devices = 0;
    SDL_TouchID* ids = SDL_GetTouchDevices(&devices);
    for (int d = 0; ids && d < devices; ++d) {
        int count = 0;
        SDL_Finger** fingers = SDL_GetTouchFingers(ids[d], &count);
        for (int i = 0; fingers && i < count; ++i) {
            f(fingers[i]->id, Point{fingers[i]->x * g_aspect, fingers[i]->y});
        }
        SDL_free(fingers);
    }
    SDL_free(ids);
}

float Distance(Point a, Point b) { return std::hypot(a.x - b.x, a.y - b.y); }

bool Active() { return !SDL_HasGamepad(); }

uint32_t StickBits(Point finger, const Layout& l) {
    const float dx = finger.x - l.stick.x, dy = finger.y - l.stick.y;
    if (std::hypot(dx, dy) < l.stickR * 0.22f) return 0;
    // Eight directions, with left and right wider than the diagonals: running must not turn into
    // a crouch because the thumb sits a little low.
    uint32_t bits = 0;
    if (std::fabs(dx) > std::fabs(dy) * 0.55f) bits |= dx < 0 ? kLeft : kRight;
    if (std::fabs(dy) > std::fabs(dx) * 0.85f) bits |= dy < 0 ? kUp : kDown;
    return bits;
}

uint32_t Sample(const Layout& l) {
    uint32_t bits = 0;
    bool stickSeen = false;
    ForEachFinger([&](SDL_FingerID id, Point p) {
        // The thumb keeps the stick when it slides off it.
        if (id == g_stickFinger || (g_stickFinger == 0 && Distance(p, l.stick) < l.stickR * 1.45f)) {
            g_stickFinger = id;
            stickSeen = true;
            bits |= StickBits(p, l);
            return;
        }
        // Hit areas are larger than the drawn circles and overlap, so one thumb between 1 and 2
        // holds run and jumps.
        for (const Button& b : l.buttons) {
            if (Distance(p, b.at) < b.r * 1.35f) bits |= b.bit;
        }
    });
    if (!stickSeen) g_stickFinger = 0;
    return bits;
}

void SendKey(SDL_Scancode code, SDL_Keycode key, bool down) {
    SDL_Event e{};
    e.type = down ? SDL_EVENT_KEY_DOWN : SDL_EVENT_KEY_UP;
    e.key.scancode = code;
    e.key.key = key;
    e.key.down = down;
    e.key.timestamp = SDL_GetTicksNS();
    SDL_PushEvent(&e);
}

// Line icons in units of the button's radius, so they stay sharp at any size and need no font.
void DrawIcon(ImDrawList* list, Icon icon, ImVec2 c, float r, ImU32 color) {
    const float w = std::max(1.5f, r * 0.13f);
    auto at = [&](float x, float y) { return ImVec2(c.x + x * r, c.y + y * r); };
    auto line = [&](std::initializer_list<ImVec2> points) {
        for (const ImVec2& p : points) list->PathLineTo(p);
        list->PathStroke(color, 0, w);
        list->AddCircleFilled(*points.begin(), w * 0.5f, color, 12);
        list->AddCircleFilled(*(points.end() - 1), w * 0.5f, color, 12);
    };
    switch (icon) {
    case Icon::None: break;
    case Icon::One: line({at(-0.20f, -0.24f), at(0.04f, -0.44f), at(0.04f, 0.44f)}); break;
    case Icon::Two:
        list->PathArcTo(at(0, -0.17f), r * 0.27f, 3.30f, 6.90f, 24);
        list->PathLineTo(at(-0.27f, 0.42f));
        list->PathLineTo(at(0.29f, 0.42f));
        list->PathStroke(color, 0, w);
        break;
    case Icon::A:
        line({at(-0.34f, 0.42f), at(0, -0.44f), at(0.34f, 0.42f)});
        line({at(-0.21f, 0.13f), at(0.21f, 0.13f)});
        break;
    case Icon::Plus: line({at(0, -0.42f), at(0, 0.42f)}); [[fallthrough]];
    case Icon::Minus: line({at(-0.42f, 0), at(0.42f, 0)}); break;
    case Icon::Menu:
        for (float y : {-0.28f, 0.0f, 0.28f}) line({at(-0.38f, y), at(0.38f, y)});
        break;
    case Icon::Close:
        line({at(-0.30f, -0.30f), at(0.30f, 0.30f)});
        line({at(-0.30f, 0.30f), at(0.30f, -0.30f)});
        break;
    case Icon::Spin:
        list->PathArcTo(c, r * 0.42f, -0.9f, 4.1f, 32);
        list->PathStroke(color, 0, w);
        list->AddTriangleFilled(at(0.02f, -0.36f), at(0.47f, -0.50f), at(0.40f, -0.06f), color);
        break;
    }
}

} // namespace

extern "C" uint32_t NsmbwTouchBits() { return g_bits & ~kOptions; }

extern "C" float NsmbwTouchTilt() {
    static SDL_Sensor* sensor = [] {
        SDL_InitSubSystem(SDL_INIT_SENSOR);
        SDL_Sensor* found = nullptr;
        int count = 0;
        SDL_SensorID* ids = SDL_GetSensors(&count);
        for (int i = 0; ids && i < count && !found; ++i) {
            if (SDL_GetSensorTypeForID(ids[i]) == SDL_SENSOR_ACCEL) found = SDL_OpenSensor(ids[i]);
        }
        SDL_free(ids);
        return found;
    }();
    float a[3]{};
    if (!sensor || !Active() || !SDL_GetSensorData(sensor, a, 3)) return 0.0f;
    // Axes are the portrait device's. In landscape gravity runs along x, and turning the phone
    // like a steering wheel moves it into y.
    const bool flipped = SDL_GetCurrentDisplayOrientation(SDL_GetPrimaryDisplay()) ==
                         SDL_ORIENTATION_LANDSCAPE_FLIPPED;
    const float inPlane = std::hypot(a[0], a[1]);
    if (inPlane < 3.0f) return 0.0f;  // lying nearly flat: the angle would be noise
    const float degrees = std::asin(std::clamp(a[1] / inPlane, -1.0f, 1.0f)) * 57.29578f * (flipped ? 1.0f : -1.0f);
    constexpr float kDead = 5.0f, kFull = 35.0f;
    const float size = std::clamp((std::fabs(degrees) - kDead) / (kFull - kDead), 0.0f, 1.0f);
    return std::copysign(size, degrees);
}

extern "C" bool NsmbwTouchOwnsPoint(float x, float y) {
    if (!Active()) return false;
    const ImVec2 size = ImGui::GetIO().DisplaySize;
    if (size.y <= 0) return false;
    const Layout l = MakeLayout(nsmbw_controls::CurrentContext());
    const Point p{x / size.y, y / size.y};
    if (Distance(p, l.stick) < l.stickR * 1.45f) return true;
    return std::any_of(l.buttons.begin(), l.buttons.end(),
                       [&](const Button& b) { return Distance(p, b.at) < b.r * 1.35f; });
}

extern "C" void NsmbwTouchDraw() {
    const ImVec2 size = ImGui::GetIO().DisplaySize;
    if (size.y <= 0 || !Active()) { g_bits = 0; return; }
    g_aspect = size.x / size.y;
    if (SDL_Window* window = SDL_GetKeyboardFocus()) {
        int w = 0, h = 0;
        SDL_Rect safe{};
        if (SDL_GetWindowSize(window, &w, &h) && h > 0 && SDL_GetWindowSafeArea(window, &safe)) {
            g_insetLeft = float(safe.x) / float(h);
            g_insetRight = float(w - safe.x - safe.w) / float(h);
        }
    }

    const Layout l = MakeLayout(nsmbw_controls::CurrentContext());
    const uint32_t bits = Sample(l);
    const bool options = (bits & kOptions) != 0;
    if (options != g_optionsHeld) {
        g_optionsHeld = options;
        SendKey(SDL_SCANCODE_F10, SDLK_F10, options);
    }
    const bool blocked = settings_overlay::InputBlocked();
    g_bits = blocked ? 0 : bits;

    ImDrawList* list = blocked ? ImGui::GetForegroundDrawList() : ImGui::GetBackgroundDrawList();
    const float u = size.y;
    auto circle = [&](Point at, float r, bool down, Icon icon) {
        const ImVec2 c(at.x * u, at.y * u);
        const float px = r * u * (down ? 0.94f : 1.0f);
        list->AddCircleFilled(c, px, down ? IM_COL32(255, 255, 255, 110) : IM_COL32(12, 18, 30, 80), 64);
        list->AddCircle(c, px, IM_COL32(255, 255, 255, down ? 235 : 130), 64, std::max(1.0f, u * 0.0035f));
        DrawIcon(list, icon, c, px, IM_COL32(255, 255, 255, down ? 255 : 215));
    };
    for (const Button& b : l.buttons) {
        circle(b.at, b.r, (bits & b.bit) != 0, b.icon);
    }
    if (blocked) return;
    circle(l.stick, l.stickR, false, Icon::None);
    const Point knob{l.stick.x + float(int((bits & kRight) != 0) - int((bits & kLeft) != 0)) * l.stickR * 0.45f,
                     l.stick.y + float(int((bits & kDown) != 0) - int((bits & kUp) != 0)) * l.stickR * 0.45f};
    circle(knob, l.stickR * 0.42f, (bits & 0xF) != 0, Icon::None);
}

#endif  // MKW_PLATFORM_IOS

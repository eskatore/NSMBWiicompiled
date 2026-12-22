#pragma once
// On-screen controls for iPhone and iPad. Drawn and read only while a touch screen is present and
// no gamepad is connected. nsmbw_controls.cpp adds the bits to player 1, next to keyboard and pad.
#include <cstdint>

extern "C" uint32_t NsmbwTouchBits();
extern "C" float NsmbwTouchTilt();
// Inside a live ImGui frame (settings_overlay.cpp).
extern "C" void NsmbwTouchDraw();
// True when a window point lies on a control, so the tap must not also click a game menu.
extern "C" bool NsmbwTouchOwnsPoint(float x, float y);

// The in-game menu: GameMenu.swift builds it, the gamepad's menu button at the top centre opens it (DmGamepad.m). It holds the controller layout and the launcher
// settings the running game takes at once (front_ios.m dm_setting_live); the other settings stay on the settings screen before the game starts.
#pragma once
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif
void *dm_game_menu(void);   // GameMenu.swift: a retained UIMenu, rebuilt each time it opens
int dm_pad_layout(void);   // DmGamepad.m: 0 = 2D, 1 = 3D, 2 = Tap (DM_GAME_PAD_LAYOUT's numbers), 3 = custom (the button layout editor's)
bool dm_pad_layout_offered(int layout);   // Tap only in handheld mode; custom always
void dm_pad_layout_set(int layout);   // releases every touch first, and is saved for the next start; picking custom first builds it from the current layout
void dm_pad_editor_open(void);   // opens the button layout editor over the game (DmGamepad.m); game input pauses while it is open
bool dm_pad_swap_ab(void);   // the A and B face keys send each other's button (touch gamepad; the labels follow)
void dm_pad_swap_ab_set(bool on);
bool dm_pad_stick_float(void);   // the left stick centres where the finger lands instead of at its home
void dm_pad_stick_float_set(bool on);
void dm_gamepad_touch_feedback(bool on);   // DM_TOUCH_HAPTICS
bool dm_setting_live(const char *env, const char *value);   // front_ios.m: value NULL asks whether the running game takes env at once; otherwise applies it
#ifdef __cplusplus
}
#endif

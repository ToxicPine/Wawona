#pragma once
#include <linux/input-event-codes.h>
#include <string.h>

static const char *const button_names[] = {
	[BTN_LEFT] = "BTN_LEFT", [BTN_RIGHT] = "BTN_RIGHT", [BTN_MIDDLE] = "BTN_MIDDLE",
	[BTN_SIDE] = "BTN_SIDE", [BTN_EXTRA] = "BTN_EXTRA", [BTN_FORWARD] = "BTN_FORWARD",
	[BTN_BACK] = "BTN_BACK", [BTN_TASK] = "BTN_TASK",
};

static inline const char *libevdev_event_code_get_name(unsigned type, unsigned code) {
	return type == EV_KEY && code <= BTN_TASK ? button_names[code] : NULL;
}

static inline int libevdev_event_code_from_name(unsigned type, const char *name) {
	for (int i = BTN_LEFT; type == EV_KEY && i <= BTN_TASK; ++i) {
		if (button_names[i] && strcmp(name, button_names[i]) == 0) {
			return i;
		}
	}
	return -1;
}

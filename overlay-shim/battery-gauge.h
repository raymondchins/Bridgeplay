#ifndef NP_BATTERY_GAUGE_H
#define NP_BATTERY_GAUGE_H

#include <math.h>
#include <stdbool.h>

static inline int sb_battery_percent(int battery)
{
	return battery < 0 ? 0 : battery > 100 ? 100 : battery;
}

static inline bool sb_battery_fill(double track_w, int percent, double *fill_w, double *radius)
{
	*fill_w = track_w * percent / 100.0;
	if (*fill_w <= 0)
		return false;
	*radius = fmin(2.0, *fill_w / 2.0);
	return true;
}

#endif

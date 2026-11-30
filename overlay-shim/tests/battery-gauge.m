#include "../battery-gauge.h"
#include "check.h"

int main(void)
{
	const struct {
		int reading, percent;
		double width, radius;
	} cases[] = {
		{ -5, 0, 0, 0 },
		{ 0, 0, 0, 0 },
		{ 1, 1, 3, 1.5 },
		{ 2, 2, 6, 2 },
		{ 20, 20, 60, 2 },
		{ 80, 80, 240, 2 },
		{ 100, 100, 300, 2 },
		{ 120, 100, 300, 2 },
	};
	for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
		int percent = sb_battery_percent(cases[i].reading);
		CHECK(percent == cases[i].percent, "%d%% clamped to %d%%", cases[i].reading, percent);
		double width, radius;
		bool draw = sb_battery_fill(300, percent, &width, &radius);
		CHECK(draw == (cases[i].width > 0) && width == cases[i].width,
		      "%d%% produced width %g and draw=%d", percent, width, draw);
		CHECK(!draw || radius == cases[i].radius, "%d%% produced radius %g", percent, radius);
	}
	double width, radius;
	CHECK(!sb_battery_fill(0, 100, &width, &radius), "zero-width track drew a fill");
	CHECK(!sb_battery_fill(-1, 100, &width, &radius), "negative-width track drew a fill");
	puts("battery gauge geometry passed");
	return 0;
}

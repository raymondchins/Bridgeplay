#import <CoreGraphics/CoreGraphics.h>

#import "check.h"

static CGContextRef test_bitmap_create(void *data, size_t width, size_t height, size_t bits,
                                       size_t stride, CGColorSpaceRef space, uint32_t info);

// Intercept bitmap allocation between measurement and painting in this test only.
#define CGBitmapContextCreate test_bitmap_create
#include "../overlay_shim.m"
#undef CGBitmapContextCreate

static BOOL switch_on_allocation;

static CGContextRef test_bitmap_create(void *data, size_t width, size_t height, size_t bits,
                                       size_t stride, CGColorSpaceRef space, uint32_t info)
{
	if (switch_on_allocation) {
		switch_on_allocation = NO;
		atomic_store(&ph_level, ph_fps);
	}
	return CGBitmapContextCreate(data, width, height, bits, stride, space, info);
}

int main(void)
{
	@autoreleasepool {
		const struct ph_sample sample = { .fps = 60, .ft_avg = 16.7 };
		CGSize expected_size, actual_size;
		atomic_store(&ph_level, ph_detailed);
		CGImageRef expected = ph_render(&sample, atomic_load(&ph_level), 2, &expected_size);
		CHECK(expected != NULL, "could not render the reference Detailed card");

		switch_on_allocation = YES;
		CGImageRef actual = ph_render(&sample, atomic_load(&ph_level), 2, &actual_size);
		CHECK(actual != NULL, "could not render while switching to FPS");
		CHECK(!switch_on_allocation && atomic_load(&ph_level) == ph_fps,
		      "the level did not switch during bitmap allocation");
		CHECK(CGSizeEqualToSize(expected_size, actual_size), "the card dimensions changed");

		// Compare the whole bitmap, including the rounded corners and Detailed rows.
		CFDataRef expected_pixels = CGDataProviderCopyData(CGImageGetDataProvider(expected));
		CFDataRef actual_pixels = CGDataProviderCopyData(CGImageGetDataProvider(actual));
		BOOL matches = expected_pixels != NULL && actual_pixels != NULL && CFEqual(expected_pixels, actual_pixels);
		if (actual_pixels != NULL)
			CFRelease(actual_pixels);
		if (expected_pixels != NULL)
			CFRelease(expected_pixels);
		CGImageRelease(actual);
		CGImageRelease(expected);
		CHECK(matches, "switching to FPS changed the Detailed card pixels");
	}
	puts("Detailed card retained its content and corners after switching to FPS during allocation");
	return 0;
}

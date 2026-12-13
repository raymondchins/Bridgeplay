// Run out of process under Rosetta so the ARM app never loads WineCX's Intel plugins.
#include <dlfcn.h>
#include <limits.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	// Only the installed runner may supply libraries to this helper.
	struct passwd *user = getpwuid(getuid());
	const char *builds[] = {"winecx-11.17", "winecx-11.23", NULL};
	char lib[PATH_MAX], gst_path[PATH_MAX], plugins[PATH_MAX], resolved[PATH_MAX], expected[PATH_MAX];
	if (argc != 2 || !user || !getenv("GST_REGISTRY_1_0"))
		return 2;
	const char **build = builds;
	for (; *build; ++build) {
		if (snprintf(lib, sizeof(lib), "%s/Library/Application Support/bridgeplay/runners/crossover-%s/CrossOver/lib",
		             user->pw_dir, *build) >= PATH_MAX ||
		    snprintf(gst_path, sizeof(gst_path), "%s/libgstreamer-1.0.0.dylib", lib) >= PATH_MAX)
			return 2;
		if (!strcmp(argv[1], gst_path))
			break;
	}
	if (!*build || !realpath(gst_path, resolved) || strcmp(resolved, gst_path) ||
	    snprintf(plugins, sizeof(plugins), "%s/wine/x86_64-unix/../../gstreamer-1.0", lib) >= PATH_MAX ||
	    snprintf(expected, sizeof(expected), "%s/gstreamer-1.0", lib) >= PATH_MAX ||
	    !realpath(plugins, resolved) || strcmp(resolved, expected) ||
	    setenv("GST_PLUGIN_SYSTEM_PATH_1_0", plugins, 1) || setenv("GST_PLUGIN_PATH_1_0", "", 1))
		return 2;
	void *gst = dlopen(gst_path, RTLD_NOW | RTLD_LOCAL);
	if (!gst) {
		fprintf(stderr, "%s\n", dlerror());
		return 1;
	}
	int (*init)(int *, char ***, void **) = dlsym(gst, "gst_init_check");
	void (*fork_set_enabled)(int) = dlsym(gst, "gst_registry_fork_set_enabled");
	if (!init || !fork_set_enabled)
		return 1;
	fork_set_enabled(0);
	return init(NULL, NULL, NULL) ? 0 : 1;
}

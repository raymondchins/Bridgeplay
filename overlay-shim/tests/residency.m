// #5888: a nil allocation in an MTLResidencySet crashes Apple's GPU driver at commit.
// The control run (no shim) shows whether this macOS still has the driver bug; the guarded
// run must survive nil and keep every real allocation.
#import <Metal/Metal.h>
#import <dlfcn.h>
#import <spawn.h>
#import <sys/wait.h>

#import "check.h"

extern char **environ;

static int nil_commit(id<MTLDevice> device)
{
	id<MTLResidencySet> set = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new]
	                                                          error:NULL];
	CHECK(set != nil, "newResidencySetWithDescriptor: came back nil");

	id<MTLBuffer> a = [device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
	id<MTLBuffer> b = [device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
	id<MTLBuffer> c = [device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
	id<MTLAllocation> none = nil;
	id<MTLAllocation> list[] = { nil, a, nil, nil, b, nil };

	[set addAllocation:none];
	[set addAllocations:list count:sizeof(list) / sizeof(list[0])];
	[set addAllocation:c];
	[set commit];

	CHECK(set.allocationCount == 3, "allocationCount %llu, want 3",
	      (unsigned long long)set.allocationCount);
	CHECK([set containsAllocation:a] && [set containsAllocation:b] && [set containsAllocation:c],
	      "a real allocation went missing");

	[set removeAllocation:b];
	[set commit];
	CHECK(set.allocationCount == 2 && ![set containsAllocation:b], "removeAllocation: did not take");
	return 0;
}

int main(int argc, char **argv)
{
	// The control child: no shim, so this macOS's driver decides
	if (argc > 1 && strcmp(argv[1], "control") == 0)
		return nil_commit(MTLCreateSystemDefaultDevice());

	const char *path = getenv("NOTPROTON_OVERLAY_SHIM");
	SKIP_IF(path == NULL, "NOTPROTON_OVERLAY_SHIM names the shim to load");

	pid_t child;
	char *child_argv[] = { argv[0], "control", NULL };
	int status = 0;
	CHECK(posix_spawn(&child, argv[0], NULL, NULL, child_argv, environ) == 0, "spawn failed");
	CHECK(waitpid(child, &status, 0) == child, "waitpid failed");
	const char *control = WIFSIGNALED(status) ? "driver faults on nil" : "driver survives nil";

	id<MTLDevice> device = MTLCreateSystemDefaultDevice();
	SKIP_IF(device == nil, "no Metal device on this machine");

	void *shim = dlopen(path, RTLD_NOW | RTLD_LOCAL);
	CHECK(shim != NULL, "dlopen %s: %s", path, dlerror());
	void (*install)(void) = (void (*)(void))dlsym(shim, "np_overlay_shim_install");
	CHECK(install != NULL, "%s exports no np_overlay_shim_install", path);
	install();

	if (nil_commit(device) != 0)
		return 1;
	printf("%-14s guarded run kept 3 of 3 allocations (control: %s)\n", "residency", control);
	return 0;
}

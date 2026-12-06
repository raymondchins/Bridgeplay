// Residency guard (#5888). D3DMetal 4.0b3 can add a nil allocation to its MTLResidencySet,
// and Apple's GPU driver reads it at commit (SIGSEGV at 0x14 on D3DMetal's QueueWorker).
// That thread has no TEB, so Wine hangs on the fault: the picture freezes, sound keeps going.
// The guard drops nil before it reaches the set. It hooks the public MTLResidencySet add
// selectors on the class the device actually returns, so no private class names are needed.

typedef void (*rs_add_fn)(id, SEL, id);
typedef void (*rs_add_many_fn)(id, SEL, const id *, NSUInteger);

static rs_add_fn next_rs_add;
static rs_add_many_fn next_rs_add_many;
static _Atomic unsigned long rs_dropped;

static void rs_note(const char *selector, unsigned long dropped)
{
	unsigned long total = atomic_fetch_add(&rs_dropped, dropped) + dropped;

	// Every drop up to 16, then only at powers of two, so a game that keeps doing it can't flood the log
	if (total - dropped < 16 || (total & (total - 1)) == 0)
		shim_log("overlay_shim residency guard: dropped %lu nil allocation(s) in %s, %lu so far\n",
		        dropped, selector, total);
}

static void hook_rs_add(id self, SEL cmd, id allocation)
{
	if (allocation == nil) {
		rs_note("addAllocation:", 1);
		return;
	}
	next_rs_add(self, cmd, allocation);
}

static void hook_rs_add_many(id self, SEL cmd, const id *list, NSUInteger count)
{
	NSUInteger i = 0, j, dropped = 0;

	if (list != NULL)
		while (i < count && list[i] != nil)
			i++;
	if (list == NULL || i == count) {
		next_rs_add_many(self, cmd, list, count);
		return;
	}
	// Hand over each run of non-nil items: no copy, no allocation
	for (i = 0; i < count; i = j) {
		while (i < count && list[i] == nil) {
			i++;
			dropped++;
		}
		for (j = i; j < count && list[j] != nil; j++) {}
		if (j > i)
			next_rs_add_many(self, cmd, list + i, j - i);
	}
	rs_note("addAllocations:count:", dropped);
}

static void residency_guard_install(id<MTLDevice> device)
{
	MTLResidencySetDescriptor *descriptor = [MTLResidencySetDescriptor new];
	id<MTLResidencySet> probe = [device newResidencySetWithDescriptor:descriptor error:NULL];
	[descriptor release];
	if (probe == nil) {
		shim_log("overlay_shim residency_guard_install: no residency set from %s\n",
		        class_getName(object_getClass(device)));
		return;
	}

	Class set_class = object_getClass(probe);
	int hooked = interpose(set_class, "addAllocation:", (IMP)hook_rs_add, (IMP *)&next_rs_add);
	hooked += interpose(set_class, "addAllocations:count:", (IMP)hook_rs_add_many,
	                    (IMP *)&next_rs_add_many);
	[probe release];
	shim_log("overlay_shim residency_guard_install: %s hooks=%d\n", class_getName(set_class), hooked);
}

// Render threads that reach the first queue together must hook it once, and a second
// install must never save our own hook as the original (it would call itself forever).
#import "../overlay_shim.m"
#import "check.h"
#import <pthread.h>

@interface RaceQueue : NSObject
@property(atomic) int made;
- (id)commandBuffer;
- (id)commandBufferWithUnretainedReferences;
@end

@implementation RaceQueue
- (id)commandBuffer {
	self.made++;
	return nil;
}
- (id)commandBufferWithUnretainedReferences {
	return nil;
}
@end

enum { THREADS = 16 };
static _Atomic int go;
static RaceQueue *shared_queue;

static void *race(void *unused)
{
	(void)unused;
	while (!atomic_load(&go))
		;
	ensure_queue_hooks(shared_queue);
	return NULL;
}

int main(void)
{
	@autoreleasepool {
		shared_queue = [[RaceQueue alloc] init];
		pthread_t threads[THREADS];
		for (int i = 0; i < THREADS; i++)
			pthread_create(&threads[i], NULL, race, NULL);
		atomic_store(&go, 1);
		for (int i = 0; i < THREADS; i++)
			pthread_join(threads[i], NULL);

		CHECK(queue_class == [RaceQueue class], "queue stage not claimed");
		CHECK(next_command_buffer != NULL && (IMP)next_command_buffer != (IMP)hook_command_buffer,
		      "original commandBuffer is our own hook");
		[shared_queue commandBuffer];
		CHECK(shared_queue.made == 1, "hooked commandBuffer reached the original %d times",
		      shared_queue.made);

		// A second install on the same method keeps the saved original.
		command_buffer_fn saved = next_command_buffer;
		CHECK(interpose([RaceQueue class], "commandBuffer", (IMP)hook_command_buffer,
		                (IMP *)&next_command_buffer) == 0,
		      "second interpose of the same hook was accepted");
		CHECK(next_command_buffer == saved, "second interpose replaced the saved original");
	}
	printf("racing threads hook the queue once\n");
	return 0;
}

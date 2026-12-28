#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <signal.h>
#import <unistd.h>

#import "check.h"

@interface FakeEvent : NSObject
@property NSUInteger type, modifierFlags;
@property unsigned short keyCode;
@end
@implementation FakeEvent
@end

static unsigned int quits, forwards, installs;

static int record_kill(pid_t pid, int signal)
{
	if (pid == getpid() && signal == SIGKILL)
		quits++;
	return 0;
}

static void forward_event(id app, SEL selector, id event)
{
	(void)app;
	(void)selector;
	(void)event;
	forwards++;
}

static void record_install(dispatch_queue_t queue, dispatch_block_t block)
{
	(void)queue;
	(void)block;
	installs++;
}

static int interpose(Class cls, const char *selector, IMP replacement, IMP *original)
{
	(void)cls;
	(void)selector;
	(void)replacement;
	(void)original;
	return 0;
}

static int sidebar_send_event(id event) { (void)event; return 0; }
static int sidebar_wanted(void) { return 0; }
static void cursor_install(void) {}

#define kill record_kill
#define dispatch_async record_install
#define shim_log(...) fprintf(stderr, __VA_ARGS__)
#include "../quitkey.m"
#undef shim_log
#undef dispatch_async
#undef kill

int main(void)
{
	@autoreleasepool {
		const NSUInteger command = 1UL << 20;
		const struct {
			const char *label;
			NSUInteger type;
			unsigned short key;
			NSUInteger modifiers;
			BOOL quits;
		} events[] = {
			{"Command-Q key-down", 10, 12, command, YES},
			{"Command-Q key-up", 11, 12, command, NO},
			{"Command with a different key", 10, 13, command, NO},
			{"Q without Command", 10, 12, 0, NO},
			{"Command-Shift-Q", 10, 12, command | (1UL << 17), NO},
			{"Command-Option-Q", 10, 12, command | (1UL << 19), NO},
			{"Command-Control-Q", 10, 12, command | (1UL << 18), NO},
			{"Command-Q with Caps Lock", 10, 12, command | (1UL << 16), YES},
		};
		const struct {
			const char *value;
			BOOL enabled;
		} settings[] = {{"1", YES}, {"0", NO}, {NULL, YES}, {"", YES}};
		FakeEvent *event = [[FakeEvent new] autorelease];
		next_send_event = forward_event;
		for (size_t i = 0; i < sizeof(settings) / sizeof(settings[0]); i++) {
			const char *value = settings[i].value;
			const char *label = value ? (*value ? value : "empty") : "unset";
			int rc = value ? setenv("BRIDGEPLAY_COMMAND_Q", value, 1) :
			                 unsetenv("BRIDGEPLAY_COMMAND_Q");
			CHECK(rc == 0, "setting BRIDGEPLAY_COMMAND_Q to %s failed", label);
			BOOL enabled = settings[i].enabled;
			CHECK(unsetenv("NOTPROTON_COMMAND_Q") == 0, "clearing legacy option failed");
			installs = 0;
			quitkey_init();
			CHECK(installs == (unsigned)enabled, "BRIDGEPLAY_COMMAND_Q=%s: unexpected install count", label);

			for (size_t j = 0; j < sizeof(events) / sizeof(events[0]); j++) {
				event.type = events[j].type;
				event.keyCode = events[j].key;
				event.modifierFlags = events[j].modifiers;
				quits = forwards = 0;
				hook_send_event(nil, @selector(sendEvent:), event);
				BOOL should_quit = enabled && events[j].quits;
				CHECK(quits == (unsigned)should_quit && forwards == (unsigned)!should_quit,
				      "BRIDGEPLAY_COMMAND_Q=%s, %s: expected %s (quits=%u, forwards=%u)",
				      label, events[j].label, should_quit ? "quit" : "forward", quits, forwards);
			}
			quits = forwards = 0;
			hook_send_event(nil, @selector(sendEvent:), nil);
			CHECK(quits == 0 && forwards == 1, "BRIDGEPLAY_COMMAND_Q=%s: expected nil event to forward", label);
			CHECK(setenv("NOTPROTON_COMMAND_Q", enabled ? "0" : "1", 1) == 0, "setting legacy option failed");
			quitkey_init();
			CHECK(quit_enabled == !enabled, "legacy option should override BRIDGEPLAY_COMMAND_Q=%s", label);
		}
	}
	puts("Command-Q handling passed");
	return 0;
}

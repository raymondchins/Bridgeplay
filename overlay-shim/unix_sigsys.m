#if defined(__x86_64__)
#include <signal.h>
#include <stdint.h>
#include <sys/ucontext.h>

// Intercepts SIGSYS on x86_64 when a Windows module calls __wine_unix_call_dispatcher
// with a raw Linux syscall (e.g. sys_uname 0x3f). Without this, Wine's sigsys_handler
// assumes a Windows NT syscall and overwrites the active Unix syscall_frame on rsp.

struct unix_linux_utsname {
	char sysname[65];
	char nodename[65];
	char release[65];
	char version[65];
	char machine[65];
	char domainname[65];
};

static void (*orig_unix_sigsys)(int, siginfo_t *, void *) = NULL;

static void unix_sigsys_handler(int sig, siginfo_t *info, void *uctx_void)
{
	ucontext_t *uc = (ucontext_t *)uctx_void;
	uint64_t rsp = uc->uc_mcontext->__ss.__rsp;
	if (rsp >= 0x100000000ULL) {
		uint64_t rax = uc->uc_mcontext->__ss.__rax;
		if (rax == 0x3f) {
			uint64_t rdi = uc->uc_mcontext->__ss.__rdi;
			if (rdi >= 0x10000ULL) {
				struct unix_linux_utsname *u =
				    (struct unix_linux_utsname *)(uintptr_t)rdi;
				memset(u, 0, sizeof(*u));
				strlcpy(u->sysname, "Linux", sizeof(u->sysname));
				strlcpy(u->nodename, "steamdeck", sizeof(u->nodename));
				strlcpy(u->release, "6.1.52-valve16-1-neptune-61",
				        sizeof(u->release));
				strlcpy(u->version, "#1 SMP PREEMPT_DYNAMIC", sizeof(u->version));
				strlcpy(u->machine, "x86_64", sizeof(u->machine));
			}
			uc->uc_mcontext->__ss.__rax = 0;
			return;
		}
		uc->uc_mcontext->__ss.__rax = (uint64_t)(int64_t)-38; // -ENOSYS
		return;
	}
	if (orig_unix_sigsys != NULL)
		orig_unix_sigsys(sig, info, uctx_void);
}

static int unix_sigsys_sigaction(int sig, const struct sigaction *act, struct sigaction *oact)
{
	if (sig == SIGSYS && act != NULL && (act->sa_flags & SA_SIGINFO) != 0 &&
	    act->sa_sigaction != NULL && act->sa_sigaction != unix_sigsys_handler) {
		orig_unix_sigsys = act->sa_sigaction;
		struct sigaction copy = *act;
		copy.sa_sigaction = unix_sigsys_handler;
		return sigaction(sig, &copy, oact);
	}
	return sigaction(sig, act, oact);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
	const void *replacement;
	const void *original;
} unix_sigsys_interposes[] = {
	{ (const void *)unix_sigsys_sigaction, (const void *)sigaction },
};
#endif

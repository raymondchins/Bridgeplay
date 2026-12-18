#if defined(__x86_64__)
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ucontext.h>

// Intercepts SIGSYS on x86_64 when NOTPROTON_UNIX_SIGSYS=1 and a Windows module
// calls __wine_unix_call_dispatcher with a raw Linux syscall (e.g. sys_uname 0x3f).
// Without this, Wine's sigsys_handler assumes a Windows NT syscall and overwrites
// the active Unix syscall_frame on rsp.

struct unix_linux_utsname {
	char sysname[65];
	char nodename[65];
	char release[65];
	char version[65];
	char machine[65];
	char domainname[65];
};

typedef void (*unix_sigsys_fn)(int, siginfo_t *, void *);
static unix_sigsys_fn orig_unix_sigsys = NULL;

static int unix_sigsys_enabled(void)
{
	const char *v = getenv("NOTPROTON_UNIX_SIGSYS");
	return v != NULL && strcmp(v, "1") == 0;
}

static void unix_sigsys_handler(int sig, siginfo_t *info, void *uctx_void)
{
	ucontext_t *uc = (ucontext_t *)uctx_void;
	uint64_t rsp = uc->uc_mcontext->__ss.__rsp;
	if (rsp >= 0x100000000ULL) {
		uint64_t rax = uc->uc_mcontext->__ss.__rax;
		if (rax == 0x3f) {
			uint64_t rdi = uc->uc_mcontext->__ss.__rdi;
			if (rdi < 0x10000ULL) {
				uc->uc_mcontext->__ss.__rax = (uint64_t)(int64_t)-14; // -EFAULT
				return;
			}
			struct unix_linux_utsname *u =
			    (struct unix_linux_utsname *)(uintptr_t)rdi;
			memset(u, 0, sizeof(*u));
			strlcpy(u->sysname, "Linux", sizeof(u->sysname));
			strlcpy(u->nodename, "steamdeck", sizeof(u->nodename));
			strlcpy(u->release, "6.1.52-valve16-1-neptune-61",
			        sizeof(u->release));
			strlcpy(u->version, "#1 SMP PREEMPT_DYNAMIC", sizeof(u->version));
			strlcpy(u->machine, "x86_64", sizeof(u->machine));
			uc->uc_mcontext->__ss.__rax = 0;
			return;
		}
		uc->uc_mcontext->__ss.__rax = (uint64_t)(int64_t)-38; // -ENOSYS
		return;
	}
	unix_sigsys_fn orig = __atomic_load_n(&orig_unix_sigsys, __ATOMIC_ACQUIRE);
	if (orig != NULL)
		orig(sig, info, uctx_void);
}

static int unix_sigsys_sigaction(int sig, const struct sigaction *act, struct sigaction *oact)
{
	if (sig == SIGSYS && unix_sigsys_enabled()) {
		unix_sigsys_fn prev = __atomic_load_n(&orig_unix_sigsys, __ATOMIC_ACQUIRE);
		int rc;
		if (act != NULL && (act->sa_flags & SA_SIGINFO) != 0 &&
		    act->sa_sigaction != NULL && act->sa_sigaction != unix_sigsys_handler) {
			struct sigaction copy = *act;
			copy.sa_sigaction = unix_sigsys_handler;
			rc = sigaction(sig, &copy, oact);
			if (rc == 0)
				__atomic_store_n(&orig_unix_sigsys, act->sa_sigaction,
				                 __ATOMIC_RELEASE);
		} else {
			rc = sigaction(sig, act, oact);
		}
		if (rc == 0 && oact != NULL && (oact->sa_flags & SA_SIGINFO) != 0 &&
		    oact->sa_sigaction == unix_sigsys_handler && prev != NULL)
			oact->sa_sigaction = prev;
		return rc;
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

#if defined(__x86_64__)
#include <mach/mach.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ucontext.h>
#include <unistd.h>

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

static size_t append_str(char *dst, size_t off, size_t cap, const char *s)
{
	while (*s != '\0' && off + 1 < cap)
		dst[off++] = *s++;
	return off;
}

static size_t append_hex(char *dst, size_t off, size_t cap, uint64_t val)
{
	static const char hex[] = "0123456789abcdef";
	char tmp[16];
	int n = 0;
	if (val == 0) {
		tmp[n++] = '0';
	} else {
		while (val != 0 && n < 16) {
			tmp[n++] = hex[val & 0xf];
			val >>= 4;
		}
	}
	off = append_str(dst, off, cap, "0x");
	while (n > 0 && off + 1 < cap)
		dst[off++] = tmp[--n];
	return off;
}

static void log_sigsys_guard(uint64_t rip, uint64_t rsp, uint64_t stack_limit,
                             uint64_t stack_base, uint64_t rax, const char *action)
{
	char buf[256];
	size_t n = 0;
	n = append_str(buf, n, sizeof(buf), "unix-sigsys: ");
	n = append_str(buf, n, sizeof(buf), action);
	n = append_str(buf, n, sizeof(buf), " rip=");
	n = append_hex(buf, n, sizeof(buf), rip);
	n = append_str(buf, n, sizeof(buf), " rsp=");
	n = append_hex(buf, n, sizeof(buf), rsp);
	n = append_str(buf, n, sizeof(buf), " teb=[");
	n = append_hex(buf, n, sizeof(buf), stack_limit);
	n = append_str(buf, n, sizeof(buf), "..");
	n = append_hex(buf, n, sizeof(buf), stack_base);
	n = append_str(buf, n, sizeof(buf), "] rax=");
	n = append_hex(buf, n, sizeof(buf), rax);
	n = append_str(buf, n, sizeof(buf), "\n");
	(void)write(STDERR_FILENO, buf, n);
}

static int read_mem(uint64_t addr, void *out, size_t len)
{
	vm_size_t out_size = 0;
	if (addr < 0x10000ULL)
		return 0;
	kern_return_t kr = vm_read_overwrite(mach_task_self(),
	                                     (vm_address_t)addr,
	                                     (vm_size_t)len,
	                                     (vm_address_t)out,
	                                     &out_size);
	return kr == KERN_SUCCESS && out_size == len;
}

static int write_mem(uint64_t addr, const void *data, size_t len)
{
	if (addr < 0x10000ULL)
		return 0;
	kern_return_t kr = vm_write(mach_task_self(),
	                            (vm_address_t)addr,
	                            (vm_offset_t)data,
	                            (mach_msg_type_number_t)len);
	return kr == KERN_SUCCESS;
}

// Reads the Windows TEB stack bounds (StackBase at +0x08, StackLimit at +0x10)
// via %gs:0x30 on Wine x86_64. Returns 0 if %gs:0x30 is unset or unreadable.
static int read_teb_stack(uint64_t *stack_limit, uint64_t *stack_base)
{
	uint64_t teb = 0;
	// On macOS, %gs:0x30 points to the Wine TEB only on Windows/Wine threads.
	__asm__ volatile(
	    "movq %%gs:0x30, %0\n"
	    : "=r"(teb)
	    :
	    : "memory");
	if (teb < 0x10000ULL)
		return 0;
	uint64_t base = 0;
	uint64_t limit = 0;
	if (!read_mem(teb + 0x08ULL, &base, sizeof(base)) ||
	    !read_mem(teb + 0x10ULL, &limit, sizeof(limit)))
		return 0;
	if (limit == 0 || base == 0 || limit >= base)
		return 0;
	*stack_limit = limit;
	*stack_base = base;
	return 1;
}

static void unix_sigsys_handler(int sig, siginfo_t *info, void *uctx_void)
{
	ucontext_t *uc = (ucontext_t *)uctx_void;
	uint64_t rip = uc->uc_mcontext->__ss.__rip;
	uint64_t rsp = uc->uc_mcontext->__ss.__rsp;
	uint64_t rax = uc->uc_mcontext->__ss.__rax;
	uint64_t stack_limit = 0;
	uint64_t stack_base = 0;
	int have_teb = read_teb_stack(&stack_limit, &stack_base);
	int on_win_stack = have_teb && rsp >= stack_limit && rsp < stack_base;

	if (rsp >= 0x100000000ULL && !on_win_stack) {
		if (rax == 0x3f) {
			uint64_t rdi = uc->uc_mcontext->__ss.__rdi;
			struct unix_linux_utsname u;
			memset(&u, 0, sizeof(u));
			// Neutral Linux values so games do not take Steam Deck-only paths.
			strlcpy(u.sysname, "Linux", sizeof(u.sysname));
			strlcpy(u.nodename, "localhost", sizeof(u.nodename));
			strlcpy(u.release, "6.6.0", sizeof(u.release));
			strlcpy(u.version, "#1 SMP PREEMPT_DYNAMIC", sizeof(u.version));
			strlcpy(u.machine, "x86_64", sizeof(u.machine));
			if (!write_mem(rdi, &u, sizeof(u))) {
				log_sigsys_guard(rip, rsp, stack_limit, stack_base, rax, "uname-efault");
				uc->uc_mcontext->__ss.__rax = (uint64_t)(int64_t)-14; // -EFAULT
				return;
			}
			log_sigsys_guard(rip, rsp, stack_limit, stack_base, rax, "uname");
			uc->uc_mcontext->__ss.__rax = 0;
			return;
		}
		log_sigsys_guard(rip, rsp, stack_limit, stack_base, rax, "enosys");
		uc->uc_mcontext->__ss.__rax = (uint64_t)(int64_t)-38; // -ENOSYS
		return;
	}
	unix_sigsys_fn orig = __atomic_load_n(&orig_unix_sigsys, __ATOMIC_ACQUIRE);
	if (orig != NULL)
		orig(sig, info, uctx_void);
}

#ifndef UNIX_SIGSYS_NO_INTERPOSE
static int unix_sigsys_enabled(void)
{
	const char *v = getenv("NOTPROTON_UNIX_SIGSYS");
	return v != NULL && strcmp(v, "1") == 0;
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
#endif

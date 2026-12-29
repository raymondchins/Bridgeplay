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
                             uint64_t stack_base, uint64_t frame, uint64_t rax,
                             const char *teb_src, const char *action)
{
	char buf[320];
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
	n = append_str(buf, n, sizeof(buf), "] src=");
	n = append_str(buf, n, sizeof(buf), teb_src);
	n = append_str(buf, n, sizeof(buf), " frame=");
	n = append_hex(buf, n, sizeof(buf), frame);
	n = append_str(buf, n, sizeof(buf), " rax=");
	n = append_hex(buf, n, sizeof(buf), rax);
	n = append_str(buf, n, sizeof(buf), "\n");
	(void)write(STDERR_FILENO, buf, n);
}

static int read_mem(uint64_t addr, void *out, size_t len)
{
	vm_size_t out_size = 0;
	if (addr < 0x10000ULL || len > UINT64_MAX - addr)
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
	if (addr < 0x10000ULL || len > UINT64_MAX - addr)
		return 0;
	kern_return_t kr = vm_write(mach_task_self(),
	                            (vm_address_t)addr,
	                            (vm_offset_t)data,
	                            (mach_msg_type_number_t)len);
	return kr == KERN_SUCCESS;
}

static int read_valid_teb_stack(uint64_t teb, uint64_t *stack_limit, uint64_t *stack_base,
                                uint64_t *syscall_frame)
{
	if (teb < 0x10000ULL)
		return 0;
	uint64_t self = 0;
	uint64_t base = 0;
	uint64_t limit = 0;
	if (!read_mem(teb + 0x30ULL, &self, sizeof(self)) || self != teb)
		return 0;
	if (!read_mem(teb + 0x08ULL, &base, sizeof(base)) ||
	    !read_mem(teb + 0x10ULL, &limit, sizeof(limit)))
		return 0;
	if (limit == 0 || base == 0 || limit >= base)
		return 0;
	*stack_limit = limit;
	*stack_base = base;
	if (syscall_frame != NULL) {
		uint64_t frame = 0;
		if (!read_mem(teb + 0x378ULL, &frame, sizeof(frame)))
			frame = 0;
		*syscall_frame = frame;
	}
	return 1;
}

// During a Unix call, ___wine_unix_call_dispatcher switches %gs to macOS's
// pthread TSD base, so %gs:0x30 is no longer the Windows TEB. Wine's own
// sigsys_handler reads the TEB from the base of its 64 KiB signal stack.
static int read_teb_stack(uint64_t *stack_limit, uint64_t *stack_base,
                          uint64_t *syscall_frame, const char **teb_src)
{
	uint64_t sig_rsp = 0;
	__asm__ volatile("movq %%rsp, %0" : "=r"(sig_rsp));
	uint64_t alt_teb = 0;
	if (read_mem(sig_rsp & ~0xffffULL, &alt_teb, sizeof(alt_teb)) &&
	    read_valid_teb_stack(alt_teb, stack_limit, stack_base, syscall_frame)) {
		if (teb_src != NULL)
			*teb_src = "alt";
		return 1;
	}
	uint64_t teb = 0;
	// On macOS, %gs:0x30 points to the Wine TEB on Windows-mode threads.
	__asm__ volatile(
	    "movq %%gs:0x30, %0\n"
	    : "=r"(teb)
	    :
	    : "memory");
	if (read_valid_teb_stack(teb, stack_limit, stack_base, syscall_frame)) {
		if (teb_src != NULL)
			*teb_src = "gs";
		return 1;
	}
	if (teb_src != NULL)
		*teb_src = "none";
	return 0;
}

static int is_syscall_sigsys(const siginfo_t *info, uint64_t rip)
{
	// On Rosetta 2, a raw syscall trap inside Wine's Unix call path delivers
	// si_code=0 with si_pid==getpid(), so reject only non-zero si_code,
	// foreign senders, or non-syscall instructions (not 0f 05).
	if (info != NULL && (info->si_code != 0 ||
	                     (info->si_pid != 0 && info->si_pid != getpid())))
		return 0;
	uint8_t insn[2] = { 0, 0 };
	if (rip < 0x10002ULL || !read_mem(rip - 2, insn, sizeof(insn)))
		return 0;
	return insn[0] == 0x0f && insn[1] == 0x05;
}

static void unix_sigsys_handler(int sig, siginfo_t *info, void *uctx_void)
{
	ucontext_t *uc = (ucontext_t *)uctx_void;
	uint64_t rip = uc->uc_mcontext->__ss.__rip;
	uint64_t rsp = uc->uc_mcontext->__ss.__rsp;
	uint64_t rax = uc->uc_mcontext->__ss.__rax;
	uint64_t stack_limit = 0;
	uint64_t stack_base = 0;
	uint64_t syscall_frame = 0;
	const char *teb_src = "none";
	int have_teb = read_teb_stack(&stack_limit, &stack_base, &syscall_frame, &teb_src);
	int on_win_stack = have_teb && rsp >= stack_limit && rsp < stack_base;

	if (rsp >= 0x100000000ULL && !on_win_stack && is_syscall_sigsys(info, rip)) {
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
				log_sigsys_guard(rip, rsp, stack_limit, stack_base, syscall_frame,
				                 rax, teb_src, "uname-efault");
				uc->uc_mcontext->__ss.__rax = (uint64_t)(int64_t)-14; // -EFAULT
				return;
			}
			log_sigsys_guard(rip, rsp, stack_limit, stack_base, syscall_frame,
			                 rax, teb_src, "uname");
			uc->uc_mcontext->__ss.__rax = 0;
			return;
		}
		log_sigsys_guard(rip, rsp, stack_limit, stack_base, syscall_frame,
		                 rax, teb_src, "enosys");
		uc->uc_mcontext->__ss.__rax = (uint64_t)(int64_t)-38; // -ENOSYS
		return;
	}
	unix_sigsys_fn orig = __atomic_load_n(&orig_unix_sigsys, __ATOMIC_ACQUIRE);
	if (orig != NULL)
		orig(sig, info, uctx_void);
}

#ifndef UNIX_SIGSYS_NO_INTERPOSE
#include <pthread.h>

static pthread_mutex_t unix_sigsys_lock = PTHREAD_MUTEX_INITIALIZER;

static int unix_sigsys_enabled(void)
{
	const char *v = getenv("NOTPROTON_UNIX_SIGSYS");
	return v != NULL && strcmp(v, "1") == 0;
}

static int unix_sigsys_sigaction(int sig, const struct sigaction *act, struct sigaction *oact)
{
	if (sig == SIGSYS && unix_sigsys_enabled()) {
		pthread_mutex_lock(&unix_sigsys_lock);
		unix_sigsys_fn prev = __atomic_load_n(&orig_unix_sigsys, __ATOMIC_ACQUIRE);
		int rc;
		if (act != NULL && (act->sa_flags & SA_SIGINFO) != 0 &&
		    act->sa_sigaction != NULL && act->sa_sigaction != unix_sigsys_handler &&
		    (uintptr_t)act->sa_sigaction != (uintptr_t)SIG_IGN) {
			struct sigaction copy = *act;
			unix_sigsys_fn next = act->sa_sigaction;
			copy.sa_sigaction = unix_sigsys_handler;
			// Publish before installing so a SIGSYS arriving during registration
			// cannot observe orig_unix_sigsys == NULL.
			__atomic_store_n(&orig_unix_sigsys, next, __ATOMIC_RELEASE);
			rc = sigaction(sig, &copy, oact);
			if (rc != 0)
				__atomic_store_n(&orig_unix_sigsys, prev, __ATOMIC_RELEASE);
		} else {
			int is_self = act != NULL && (act->sa_flags & SA_SIGINFO) != 0 &&
			              act->sa_sigaction == unix_sigsys_handler;
			rc = sigaction(sig, act, oact);
			if (rc == 0 && act != NULL && !is_self)
				__atomic_store_n(&orig_unix_sigsys, NULL, __ATOMIC_RELEASE);
		}
		if (rc == 0 && oact != NULL && (oact->sa_flags & SA_SIGINFO) != 0 &&
		    oact->sa_sigaction == unix_sigsys_handler && prev != NULL)
			oact->sa_sigaction = prev;
		pthread_mutex_unlock(&unix_sigsys_lock);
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

#import <crt_externs.h>
#import <signal.h>
#import <spawn.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/ucontext.h>
#import <sys/wait.h>
#import <unistd.h>

#import "check.h"

#if !defined(__x86_64__)
int main(void)
{
	printf("skipped: x86_64 only\n");
	return 3;
}
#else

#define UNIX_SIGSYS_NO_INTERPOSE
#import "../unix_sigsys.m"

struct test_linux_utsname {
	char sysname[65];
	char nodename[65];
	char release[65];
	char version[65];
	char machine[65];
	char domainname[65];
};

static int called_a = 0;
static int called_b = 0;

static void handler_a(int sig, siginfo_t *info, void *uc)
{
	(void)sig;
	(void)info;
	(void)uc;
	called_a++;
}

static void handler_b(int sig, siginfo_t *info, void *uc)
{
	(void)sig;
	(void)info;
	(void)uc;
	called_b++;
}

static int test_low_rsp_forwards(void)
{
	called_a = 0;
	__atomic_store_n(&orig_unix_sigsys, handler_a, __ATOMIC_RELEASE);

	ucontext_t uc;
	_STRUCT_MCONTEXT64 mctx;
	memset(&uc, 0, sizeof(uc));
	memset(&mctx, 0, sizeof(mctx));
	uc.uc_mcontext = &mctx;
	mctx.__ss.__rsp = 0x00100000ULL;
	mctx.__ss.__rax = 0x3f;
	mctx.__ss.__rdi = 0;

	unix_sigsys_handler(SIGSYS, NULL, &uc);
	CHECK(called_a == 1, "expected low-rsp SIGSYS to forward to orig handler");
	printf("low-rsp    forwarded SIGSYS to Wine handler\n");
	return 0;
}

static int test_altstack_teb_forwards_high_rsp(void)
{
	called_a = 0;
	__atomic_store_n(&orig_unix_sigsys, handler_a, __ATOMIC_RELEASE);

	// Simulate Wine's 64 KiB aligned signal stack with a TEB pointer at base.
	uint8_t *alt = NULL;
	uint8_t *fake_teb = NULL;
	CHECK(posix_memalign((void **)&alt, 0x10000, 0x10000) == 0, "posix_memalign alt failed");
	CHECK(posix_memalign((void **)&fake_teb, 0x1000, 0x1000) == 0, "posix_memalign teb failed");
	memset(alt, 0, 0x10000);
	memset(fake_teb, 0, 0x1000);

	uint64_t teb_addr = (uint64_t)(uintptr_t)fake_teb;
	uint64_t win_limit = 0x200000000ULL;
	uint64_t win_base = 0x200100000ULL;
	memcpy(fake_teb + 0x08, &win_base, sizeof(win_base));
	memcpy(fake_teb + 0x10, &win_limit, sizeof(win_limit));
	memcpy(fake_teb + 0x30, &teb_addr, sizeof(teb_addr));
	memcpy(alt, &teb_addr, sizeof(teb_addr));

	uint64_t fake_sig_rsp = (uint64_t)(uintptr_t)(alt + 0x8000);
	ucontext_t uc;
	_STRUCT_MCONTEXT64 mctx;
	memset(&uc, 0, sizeof(uc));
	memset(&mctx, 0, sizeof(mctx));
	uc.uc_mcontext = &mctx;
	mctx.__ss.__rsp = 0x200080000ULL;
	mctx.__ss.__rax = 0x3f;
	mctx.__ss.__rdi = 0;

	// Run unix_sigsys_handler on the simulated 64 KiB aligned signal stack.
	void (*fn)(int, siginfo_t *, void *) = unix_sigsys_handler;
	__asm__ volatile(
	    "movq %%rsp, -8(%0)\n"
	    "leaq -16(%0), %%rsp\n"
	    "callq *%1\n"
	    "movq 8(%%rsp), %%rsp\n"
	    :
	    : "r"(fake_sig_rsp), "r"(fn), "D"(SIGSYS), "S"((siginfo_t *)NULL), "d"(&uc)
	    : "rax", "rcx", "r8", "r9", "r10", "r11", "memory", "cc");
	free(fake_teb);
	free(alt);
	CHECK(called_a == 1, "expected altstack TEB high-rsp within [limit,base) to forward");
	printf("alt-teb    forwarded high-rsp SIGSYS inside TEB bounds\n");
	return 0;
}

static int test_user_origin_sigsys_forwards(void)
{
	called_a = 0;
	__atomic_store_n(&orig_unix_sigsys, handler_a, __ATOMIC_RELEASE);

	// User-origin SIGSYS (non-zero si_code or non-syscall insn) must forward with rax intact.
	uint8_t fake_insn[2] = { 0x0f, 0x05 };
	siginfo_t info;
	memset(&info, 0, sizeof(info));
	info.si_signo = SIGSYS;
	info.si_code = 1;

	ucontext_t uc;
	_STRUCT_MCONTEXT64 mctx;
	memset(&uc, 0, sizeof(uc));
	memset(&mctx, 0, sizeof(mctx));
	uc.uc_mcontext = &mctx;
	mctx.__ss.__rip = (uint64_t)(uintptr_t)(fake_insn + 2);
	mctx.__ss.__rsp = 0x300000000ULL;
	mctx.__ss.__rax = 42;

	unix_sigsys_handler(SIGSYS, &info, &uc);
	CHECK(called_a == 1, "expected non-zero si_code SIGSYS to forward");
	CHECK(mctx.__ss.__rax == 42, "expected rax preserved (42), got %llu",
	      (unsigned long long)mctx.__ss.__rax);

	called_a = 0;
	uint8_t nop_insn[2] = { 0x90, 0x90 };
	info.si_code = 0;
	mctx.__ss.__rip = (uint64_t)(uintptr_t)(nop_insn + 2);
	unix_sigsys_handler(SIGSYS, &info, &uc);
	CHECK(called_a == 1, "expected non-syscall SIGSYS to forward");
	CHECK(mctx.__ss.__rax == 42, "expected rax preserved (42) on non-syscall");
	printf("user-sig   forwarded non-zero si_code / non-syscall SIGSYS with rax intact\n");
	return 0;
}

static int run_child(const char *mode)
{
	struct sigaction sa_a;
	memset(&sa_a, 0, sizeof(sa_a));
	sa_a.sa_flags = SA_SIGINFO;
	sa_a.sa_sigaction = handler_a;
	CHECK(sigaction(SIGSYS, &sa_a, NULL) == 0, "sigaction(handler_a) failed");

	struct sigaction cur;
	memset(&cur, 0, sizeof(cur));
	CHECK(sigaction(SIGSYS, NULL, &cur) == 0, "sigaction(query) failed");

	if (strcmp(mode, "off") == 0) {
		CHECK(cur.sa_sigaction == handler_a,
		      "expected unwrapped handler_a when disabled");
		long ret = 0;
		__asm__ volatile(
		    "movq $0x99, %%rax\n"
		    "syscall\n"
		    "movq %%rax, %0\n"
		    : "=r"(ret)
		    :
		    : "rax", "rcx", "r11", "memory");
		(void)ret;
		CHECK(called_a == 1, "expected SIGSYS to reach handler_a when disabled");
		printf("off        SIGSYS reached app handler directly\n");
		return 0;
	}

	CHECK(cur.sa_sigaction == handler_a,
	      "expected query oact.sa_sigaction == handler_a");

	struct sigaction sa_b;
	struct sigaction prev;
	memset(&sa_b, 0, sizeof(sa_b));
	memset(&prev, 0, sizeof(prev));
	sa_b.sa_flags = SA_SIGINFO;
	sa_b.sa_sigaction = handler_b;
	CHECK(sigaction(SIGSYS, &sa_b, &prev) == 0, "sigaction(handler_b) failed");
	CHECK(prev.sa_sigaction == handler_a,
	      "expected oact.sa_sigaction == handler_a on replace");

	// Exercise the wrapper via raw x86_64 syscalls on the normal (>= 4 GB) stack.
	memset(&cur, 0, sizeof(cur));
	CHECK(sigaction(SIGSYS, NULL, &cur) == 0, "sigaction(query b) failed");
	CHECK(cur.sa_sigaction == handler_b,
	      "expected query oact.sa_sigaction == handler_b");

	struct test_linux_utsname uts;
	memset(&uts, 0xaa, sizeof(uts));
	long ret = -1;
	__asm__ volatile(
	    "movq $0x3f, %%rax\n"
	    "movq %1, %%rdi\n"
	    "syscall\n"
	    "movq %%rax, %0\n"
	    : "=r"(ret)
	    : "r"(&uts)
	    : "rax", "rdi", "rcx", "r11", "memory");
	CHECK(ret == 0, "expected emulated sys_uname return 0, got %ld", ret);
	CHECK(strcmp(uts.sysname, "Linux") == 0, "expected sysname=Linux, got %s", uts.sysname);
	CHECK(strcmp(uts.nodename, "localhost") == 0,
	      "expected nodename=localhost, got %s", uts.nodename);
	CHECK(strcmp(uts.release, "6.6.0") == 0, "expected release=6.6.0, got %s", uts.release);
	CHECK(strcmp(uts.machine, "x86_64") == 0, "expected machine=x86_64, got %s", uts.machine);
	CHECK(called_b == 0, "expected handler_b not called for high-stack sys_uname");

	long efault_null = 0;
	__asm__ volatile(
	    "movq $0x3f, %%rax\n"
	    "xorq %%rdi, %%rdi\n"
	    "syscall\n"
	    "movq %%rax, %0\n"
	    : "=r"(efault_null)
	    :
	    : "rax", "rdi", "rcx", "r11", "memory");
	CHECK(efault_null == -14, "expected -EFAULT (-14) for null utsname, got %ld", efault_null);
	CHECK(called_b == 0, "expected handler_b not called for null sys_uname");

	long efault_bad = 0;
	uint64_t bad_addr = 0xdeadbeef0000ULL;
	__asm__ volatile(
	    "movq $0x3f, %%rax\n"
	    "movq %1, %%rdi\n"
	    "syscall\n"
	    "movq %%rax, %0\n"
	    : "=r"(efault_bad)
	    : "r"(bad_addr)
	    : "rax", "rdi", "rcx", "r11", "memory");
	CHECK(efault_bad == -14, "expected -EFAULT (-14) for unmapped utsname, got %ld", efault_bad);
	CHECK(called_b == 0, "expected handler_b not called for unmapped sys_uname");

	long enosys = 0;
	__asm__ volatile(
	    "movq $0x99, %%rax\n"
	    "syscall\n"
	    "movq %%rax, %0\n"
	    : "=r"(enosys)
	    :
	    : "rax", "rcx", "r11", "memory");
	CHECK(enosys == -38, "expected -ENOSYS (-38) for other syscall, got %ld", enosys);
	CHECK(called_b == 0, "expected handler_b not called for high-stack syscall");

	// Reuse the same sigaction struct for act and oact.
	struct sigaction sa_c = sa_b;
	sa_c.sa_sigaction = handler_a;
	CHECK(sigaction(SIGSYS, &sa_c, &sa_c) == 0, "sigaction(act==oact) failed");
	CHECK(sa_c.sa_sigaction == handler_b,
	      "expected oact.sa_sigaction == handler_b when act==oact");

	// Restoring SIG_DFL returns previous handler in oact.
	struct sigaction sa_dfl;
	memset(&sa_dfl, 0, sizeof(sa_dfl));
	sa_dfl.sa_handler = SIG_DFL;
	memset(&prev, 0, sizeof(prev));
	CHECK(sigaction(SIGSYS, &sa_dfl, &prev) == 0, "sigaction(SIG_DFL) failed");
	CHECK(prev.sa_sigaction == handler_a,
	      "expected oact.sa_sigaction == handler_a on SIG_DFL");
	CHECK(sigaction(SIGSYS, NULL, &cur) == 0, "sigaction(query dfl) failed");
	CHECK(cur.sa_handler == SIG_DFL, "expected SIG_DFL after reset");

	// SIG_IGN must not be wrapped even if SA_SIGINFO is set.
	struct sigaction sa_ign;
	memset(&sa_ign, 0, sizeof(sa_ign));
	sa_ign.sa_flags = SA_SIGINFO;
	sa_ign.sa_handler = SIG_IGN;
	CHECK(sigaction(SIGSYS, &sa_ign, NULL) == 0, "sigaction(SIG_IGN) failed");
	CHECK(sigaction(SIGSYS, NULL, &cur) == 0, "sigaction(query ign) failed");
	CHECK(cur.sa_handler == SIG_IGN, "expected SIG_IGN unwrapped");

	printf("on         oact preserved, act==oact, SIG_DFL/SIG_IGN reset, sys_uname -> Linux/localhost/0, bad rdi -> -14, other -> -38\n");
	return 0;
}

static int spawn_mode(const char *exe, const char *shim, const char *env_val, const char *mode)
{
	if (env_val != NULL)
		setenv("NOTPROTON_UNIX_SIGSYS", env_val, 1);
	else
		unsetenv("NOTPROTON_UNIX_SIGSYS");
	setenv("DYLD_INSERT_LIBRARIES", shim, 1);

	pid_t pid = 0;
	char *argv[] = { (char *)exe, (char *)"--child", (char *)mode, NULL };
	int rc = posix_spawn(&pid, exe, NULL, NULL, argv, *_NSGetEnviron());
	CHECK(rc == 0, "posix_spawn(%s) failed: %d", mode, rc);

	int status = 0;
	CHECK(waitpid(pid, &status, 0) == pid, "waitpid failed");
	CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0,
	      "child(%s, env=%s) exited with status %d", mode, env_val ? env_val : "<unset>",
	      WIFEXITED(status) ? WEXITSTATUS(status) : -1);
	return 0;
}

int main(int argc, char **argv)
{
	if (argc == 3 && strcmp(argv[1], "--child") == 0)
		return run_child(argv[2]);

	if (test_low_rsp_forwards() != 0)
		return 1;
	if (test_altstack_teb_forwards_high_rsp() != 0)
		return 1;
	if (test_user_origin_sigsys_forwards() != 0)
		return 1;

	const char *shim = getenv("NOTPROTON_OVERLAY_SHIM");
	CHECK(shim != NULL && shim[0] != '\0', "NOTPROTON_OVERLAY_SHIM is not set");

	if (spawn_mode(argv[0], shim, NULL, "off") != 0)
		return 1;
	if (spawn_mode(argv[0], shim, "0", "off") != 0)
		return 1;
	if (spawn_mode(argv[0], shim, "1", "on") != 0)
		return 1;
	return 0;
}
#endif

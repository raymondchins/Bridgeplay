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
		printf("off        sigaction(SIGSYS) left handler unwrapped\n");
		return 0;
	}

	// Enabled: query returns handler_a (not the internal wrapper), and installing
	// handler_b returns handler_a in oact.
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

	// Fetch the actual installed wrapper via a second sigaction(NULL, &cur) bypass:
	// since our interpose restores orig_unix_sigsys in oact, invoke via raise? No,
	// we can test forwarding and high-stack emulation through a raw syscall or
	// by verifying the wrapper behavior via a second sigaction? Wait: sigaction(NULL)
	// returns handler_b because unix_sigsys_sigaction restores prev!
	// So test the wrapper directly by triggering SIGSYS with a real x86_64 syscall?
	// Wait: on macOS, syscall(0x3f) on the normal stack (>= 0x100000000) triggers SIGSYS!
	// Even better: check query returns handler_b, and test uname via a real
	// high-stack syscall with rax=0x3f!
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
	CHECK(strcmp(uts.machine, "x86_64") == 0, "expected machine=x86_64, got %s", uts.machine);
	CHECK(called_b == 0, "expected handler_b not called for high-stack sys_uname");

	long efault = 0;
	__asm__ volatile(
	    "movq $0x3f, %%rax\n"
	    "xorq %%rdi, %%rdi\n"
	    "syscall\n"
	    "movq %%rax, %0\n"
	    : "=r"(efault)
	    :
	    : "rax", "rdi", "rcx", "r11", "memory");
	CHECK(efault == -14, "expected -EFAULT (-14) for null utsname, got %ld", efault);
	CHECK(called_b == 0, "expected handler_b not called for null sys_uname");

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

	printf("on         oact preserved, sys_uname -> Linux/0, other -> -38\n");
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

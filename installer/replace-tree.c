#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    if (argc == 4 && (strcmp(argv[1], "publish") == 0 || strcmp(argv[1], "restore") == 0)) {
        if (renamex_np(argv[2], argv[3], RENAME_EXCL) == 0 ||
            (errno == EEXIST && strcmp(argv[1], "publish") == 0 && renamex_np(argv[2], argv[3], RENAME_SWAP) == 0))
            return 0;
        if (errno == ENOTSUP && strcmp(argv[1], "publish") == 0) {
            // No atomic exchange on this volume: move the old tree beside the source first.
            // A retry publishes the source if we stop in between.
            char previous[4096];
            const char *slash = strrchr(argv[2], '/');
            if (slash && snprintf(previous, sizeof previous, "%.*s/previous", (int)(slash - argv[2]), argv[2]) <
                    (int)sizeof previous &&
                renamex_np(argv[3], previous, RENAME_EXCL) == 0 && renamex_np(argv[2], argv[3], RENAME_EXCL) == 0)
                return 0;
        }
        perror("publish");
        return 1;
    }

    if (argc < 4 || strcmp(argv[1], "lock") != 0)
        return 2;

    int fd = open(argv[2], O_CREAT | O_RDONLY | O_NOFOLLOW | O_NONBLOCK, 0644);
    struct stat info;
    if (fd < 0 || fstat(fd, &info) != 0 || !S_ISREG(info.st_mode) ||
        info.st_nlink != 1 || flock(fd, LOCK_EX | LOCK_NB) != 0) {
        fprintf(stderr, "Cannot lock %s\n", argv[2]);
        return 1;
    }
    if (info.st_uid == geteuid() && fchmod(fd, 0644) != 0) {
        perror("fchmod");
        return 1;
    }
    // Keep the lock in the shell and its children, even if the shell is killed during a copy.
    execv(argv[3], argv + 3);
    perror("execv");
    return 1;
}

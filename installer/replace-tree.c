#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    if (argc == 4 && strcmp(argv[1], "clone") == 0)
        return clonefile(argv[2], argv[3], 0) == 0 ? 0 : 1;

    if (argc == 4 && (strcmp(argv[1], "publish") == 0 || strcmp(argv[1], "restore") == 0)) {
        if (renamex_np(argv[2], argv[3], RENAME_EXCL) == 0 ||
            (errno == EEXIST && strcmp(argv[1], "publish") == 0 && renamex_np(argv[2], argv[3], RENAME_SWAP) == 0))
            return 0;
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
    // The shell inherits the descriptor, including across a kill during a copy.
    execv(argv[3], argv + 3);
    perror("execv");
    return 1;
}

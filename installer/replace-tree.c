// Bridgeplay's tree replacement for Install.command. TreeReplacement.swift is the same
// protocol for the native installer, so either installer recovers the other's transaction.
//
//   replace-tree begin   T                      recover T, then create it (0700) for staging T/new
//   replace-tree commit  T TARGET KEEP|-        journal, publish T/new at TARGET, discard T
//   replace-tree recover T                      finish or drop T from its journal alone
//   replace-tree restore FROM TO                exclusive rename that never replaces TO
//   replace-tree lock    FILE COMMAND...        hold FILE's lock in COMMAND and its children
//   replace-tree idle    PID                    check a BridgeplayApp or Autoupdate process
//
// T, TARGET and KEEP are siblings. TARGET and KEEP are names, not paths. The caller holds the
// target's lock and verifies T/new before commit. See TreeReplacement.swift for the contract.
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <inttypes.h>
#include <libgen.h>
#include <libproc.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

enum { ABSENT = 0, FOUND = 1 };

struct txn {
    int parent, dir;
    char parent_path[PATH_MAX], name[NAME_MAX + 1];
};

struct journal {
    char target[NAME_MAX + 1], keep[NAME_MAX + 1];
    uint64_t new_ino, old_ino;
};

static int fail(const char *what)
{
    fprintf(stderr, "replace-tree: %s: %s\n", what, errno ? strerror(errno) : "refused");
    return -1;
}

static int valid_name(const char *name)
{
    return name[0] && strchr(name, '/') == NULL && strcmp(name, ".") != 0 && strcmp(name, "..") != 0 &&
           strlen(name) <= NAME_MAX;
}

// FOUND with the inode of a real directory, ABSENT, or -1 for a link, a file or an error.
static int dir_at(int dirfd, const char *name, uint64_t *ino)
{
    struct stat info;
    if (fstatat(dirfd, name, &info, AT_SYMLINK_NOFOLLOW) != 0)
        return errno == ENOENT ? ABSENT : fail(name);
    if (!S_ISDIR(info.st_mode)) {
        errno = 0;
        return fail(name);
    }
    *ino = info.st_ino;
    return FOUND;
}

static int open_txn(const char *path, struct txn *t)
{
    char copy[PATH_MAX], copy2[PATH_MAX];
    if (strlen(path) >= sizeof copy) return fail(path);
    strcpy(copy, path);
    strcpy(copy2, path);
    if (!realpath(dirname(copy), t->parent_path)) return fail(path);
    strcpy(t->name, basename(copy2));
    if (!valid_name(t->name)) { errno = 0; return fail(path); }
    t->parent = open(t->parent_path, O_RDONLY | O_DIRECTORY);
    t->dir = -1;
    return t->parent < 0 ? fail(t->parent_path) : 0;
}

// Opens T without following a link. ABSENT, FOUND, or -1 when T is not this user's private folder.
static int open_dir(struct txn *t)
{
    struct stat info;
    if (fstatat(t->parent, t->name, &info, AT_SYMLINK_NOFOLLOW) != 0)
        return errno == ENOENT ? ABSENT : fail(t->name);
    errno = 0;
    if (!S_ISDIR(info.st_mode) || info.st_uid != geteuid() || (info.st_mode & 077)) return fail(t->name);
    t->dir = openat(t->parent, t->name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    return t->dir < 0 ? fail(t->name) : FOUND;
}

// Mark intent before rename so a later deletion is respected even if we die at publication.
static int publish_fallback(int dir, int parent, const char *target)
{
    uint64_t ino;
    if (mkdirat(dir, "publishing", 0700) != 0 &&
        (errno != EEXIST || dir_at(dir, "publishing", &ino) != FOUND)) return -1;
    fsync(dir);
    return renameatx_np(dir, "new", parent, target, RENAME_EXCL);
}

// Puts FROM at TO. Without RENAME_SWAP (HFS+), TO goes to ASIDE first; the journal finishes it.
static int place(int from_dir, const char *from, int to_dir, const char *to, int aside_dir, const char *aside,
                 int to_exists)
{
    if (!to_exists) return renameatx_np(from_dir, from, to_dir, to, RENAME_EXCL);
    if (renameatx_np(from_dir, from, to_dir, to, RENAME_SWAP) == 0) return 0;
    if (errno != ENOTSUP) return -1;
    if (renameatx_np(to_dir, to, aside_dir, aside, RENAME_EXCL) != 0) return -1;
    if (strcmp(aside, "old") == 0) return publish_fallback(from_dir, to_dir, to);
    return renameatx_np(from_dir, from, to_dir, to, RENAME_EXCL);
}

// T is named for its target, .TARGET.replace-UID, so a journal can only act on that target.
static int owns(const struct txn *t, const char *target)
{
    char expected[NAME_MAX + 2];
    int len = snprintf(expected, sizeof expected, ".%s.replace-%u", target, (unsigned)geteuid());
    return len > 0 && (size_t)len < sizeof expected && strcmp(expected, t->name) == 0;
}

static int read_journal(struct txn *t, struct journal *j)
{
    int fd = openat(t->dir, "journal", O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return errno == ENOENT ? ABSENT : fail("journal");
    struct stat info;
    if (fstat(fd, &info) != 0 || !S_ISREG(info.st_mode)) {
        close(fd);
        errno = EINVAL;
        return fail("journal");
    }
    char buf[2048];
    ssize_t n = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (n <= 0) { errno = 0; return fail("journal"); }
    buf[n] = 0;
    char again[2048];
    char version;
    if (sscanf(buf, "bridgeplay-replace %c\ntarget %255[^\n]\nkeep %255[^\n]\nnew %" SCNu64 "\nold %" SCNu64 "\n",
               &version, j->target, j->keep, &j->new_ino, &j->old_ino) != 5 ||
        (version != '1' && version != '2') ||
        !valid_name(j->target) || (strcmp(j->keep, "-") != 0 && !valid_name(j->keep)) || j->new_ino == 0 ||
        !owns(t, j->target)) {
        errno = 0;
        return fail("malformed journal");
    }
    // The whole record, nothing more, so a damaged or appended journal is refused.
    snprintf(again, sizeof again, "bridgeplay-replace %c\ntarget %s\nkeep %s\nnew %" PRIu64 "\nold %" PRIu64 "\n",
             version, j->target, j->keep, j->new_ino, j->old_ino);
    if (n != info.st_size || (size_t)n != strlen(again) || memcmp(again, buf, (size_t)n) != 0) { errno = 0; return fail("malformed journal"); }
    return FOUND;
}

// Everything is this user's and every folder is writable, so it can all be removed.
static int discardable(const char *path)
{
    char *paths[] = {(char *)path, NULL};
    FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (!fts) return 0;
    int ok = 1;
    for (FTSENT *e; ok && (e = fts_read(fts));) {
        if (e->fts_info == FTS_DP) continue;
        if (e->fts_info == FTS_ERR || e->fts_info == FTS_DNR || e->fts_info == FTS_NS) ok = 0;
        else if (e->fts_statp->st_uid != geteuid()) ok = 0;
        else if (e->fts_info == FTS_D && access(e->fts_accpath, W_OK) != 0) ok = 0;
    }
    fts_close(fts);
    return ok;
}

static int remove_tree(const char *path)
{
    char *paths[] = {(char *)path, NULL};
    FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (!fts) return -1;
    int rc = 0;
    for (FTSENT *e; (e = fts_read(fts));) {
        if (e->fts_info == FTS_D) continue;
        if ((e->fts_info == FTS_DP ? rmdir(e->fts_accpath) : unlink(e->fts_accpath)) != 0) rc = -1;
    }
    fts_close(fts);
    return rc;
}

// The journal goes first, so a T left half-removed reads as unfinished staging next time.
static int discard(struct txn *t)
{
    if (unlinkat(t->dir, "journal", 0) != 0 && errno != ENOENT) return fail("journal");
    fsync(t->dir);
    close(t->dir);
    t->dir = -1;
    char path[PATH_MAX];
    snprintf(path, sizeof path, "%s/%s", t->parent_path, t->name);
    if (discardable(path) && remove_tree(path) == 0) return 0;
    // Someone else's files are inside. Keep them under a name nothing reads again.
    char kept[NAME_MAX + 1];
    snprintf(kept, sizeof kept, "%.200s.kept-%08x", t->name, arc4random());
    return renameatx_np(t->parent, t->name, t->parent, kept, RENAME_EXCL) == 0 ? 0 : fail("keep aside");
}

// Best effort: the target already holds the new tree, so a failure here only loses the backup.
static void keep_old(struct txn *t, const struct journal *j)
{
    uint64_t ino = 0, kept = 0;
    const char *source = NULL;
    if (strcmp(j->keep, "-") == 0 || j->old_ino == 0) return;
    int k = dir_at(t->parent, j->keep, &kept);
    if (k < 0 || (k == FOUND && kept == j->old_ino)) return;
    if (dir_at(t->dir, "new", &ino) == FOUND && ino == j->old_ino) source = "new";
    else if (dir_at(t->dir, "old", &ino) == FOUND && ino == j->old_ino) source = "old";
    if (!source || place(t->dir, source, t->parent, j->keep, t->dir, "older", k == FOUND) != 0)
        fprintf(stderr, "replace-tree: the previous copy was not kept\n");
}

// Finishes a journaled transaction and discards T. Prints committed or abandoned.
static int roll(struct txn *t, const struct journal *j)
{
    uint64_t live = 0, staged = 0, aside = 0;
    int target = dir_at(t->parent, j->target, &live);
    if (target < 0) return -1;
    int new_state = dir_at(t->dir, "new", &staged), old_state = dir_at(t->dir, "old", &aside);
    if (new_state < 0 || old_state < 0) return -1;
    int has_new = new_state == FOUND && staged == j->new_ino;
    int has_old = j->old_ino != 0 && old_state == FOUND && aside == j->old_ino;
    int committed = 0;
    if (target == FOUND && live == j->new_ino) {
        committed = 1;
    } else if ((target == ABSENT && j->old_ino == 0) ||
               (target == FOUND && live == j->old_ino && strcmp(j->target, "Steam.app") != 0)) {
        if (has_new) {
            if (place(t->dir, "new", t->parent, j->target, t->dir, "old", target == FOUND) != 0)
                return fail(j->target);
            committed = 1;
        }
    } else if (target == ABSENT && has_old) {
        // Stopped between the two renames of the fallback. Without T/old the target was
        // removed on purpose, so nothing comes back.
        if (has_new) {
            if (publish_fallback(t->dir, t->parent, j->target) != 0) return fail(j->target);
            committed = 1;
        } else {
            uint64_t ino;
            int state = dir_at(t->dir, "publishing", &ino);
            if (state < 0) return -1;
            if (state == ABSENT && renameatx_np(t->dir, "old", t->parent, j->target, RENAME_EXCL) != 0)
                return fail(j->target);
        }
    }
    // Otherwise someone replaced the target since: leave it and drop this transaction.
    if (committed) keep_old(t, j);
    if (discard(t) != 0) return -1;
    puts(committed ? "committed" : "abandoned");
    return 0;
}

static int recover(struct txn *t)
{
    int state = open_dir(t);
    if (state <= 0) {
        if (state == ABSENT) puts("none");
        return state;
    }
    struct journal j;
    state = read_journal(t, &j);
    if (state < 0) return -1;
    if (state == ABSENT) {
        if (discard(t) != 0) return -1;
        puts("none");
        return 0;
    }
    return roll(t, &j);
}

static int commit(struct txn *t, const char *target, const char *keep)
{
    struct journal j = {0};
    if (!valid_name(target) || (strcmp(keep, "-") != 0 && !valid_name(keep)) || !owns(t, target)) {
        errno = 0;
        return fail("name");
    }
    if (open_dir(t) != FOUND) { errno = 0; return fail(t->name); }
    uint64_t ino = 0;
    if (dir_at(t->dir, "new", &j.new_ino) != FOUND) { errno = 0; return fail("new"); }
    int live = dir_at(t->parent, target, &ino);
    if (live < 0) return -1;
    // Steam is first-install only, even if it appeared while ditto was running.
    if (live == FOUND && strcmp(target, "Steam.app") == 0) {
        if (discard(t) != 0) return -1;
        puts("abandoned");
        return 0;
    }
    j.old_ino = live == FOUND ? ino : 0;
    if (strcmp(keep, "-") != 0 && dir_at(t->parent, keep, &ino) < 0) return -1;
    strcpy(j.target, target);
    strcpy(j.keep, keep);

    char text[1024];
    // Version 1 readers ignore the publication marker and can undo a later deletion.
    int len = snprintf(text, sizeof text, "bridgeplay-replace %d\ntarget %s\nkeep %s\nnew %" PRIu64 "\nold %" PRIu64 "\n",
                       j.old_ino ? 2 : 1, j.target, j.keep, j.new_ino, j.old_ino);
    unlinkat(t->dir, "journal.tmp", 0);
    int fd = openat(t->dir, "journal.tmp", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0 || write(fd, text, (size_t)len) != len || fsync(fd) != 0) return fail("journal");
    close(fd);
    if (renameatx_np(t->dir, "journal.tmp", t->dir, "journal", RENAME_EXCL) != 0) return fail("journal");
    fsync(t->dir);
    return roll(t, &j);
}

static int begin(struct txn *t)
{
    if (recover(t) != 0) return -1;
    if (t->dir >= 0) close(t->dir);
    t->dir = -1;
    return mkdirat(t->parent, t->name, 0700) == 0 ? 0 : fail(t->name);
}

static int run_txn(int argc, char **argv)
{
    struct txn t;
    if (open_txn(argv[2], &t) != 0) return 1;
    int rc;
    if (strcmp(argv[1], "begin") == 0 && argc == 3) rc = begin(&t);
    else if (strcmp(argv[1], "recover") == 0 && argc == 3) rc = recover(&t);
    else if (strcmp(argv[1], "commit") == 0 && argc == 5) rc = commit(&t, argv[3], argv[4]);
    else return 2;
    return rc == 0 ? 0 : 1;
}

// Exited, or running from an app that has since been replaced.
static int gone(pid_t pid)
{
    char path[PROC_PIDPATHINFO_MAXSIZE];
    return proc_pidpath(pid, path, sizeof path) <= 0;
}

// Match InstallerService.blocksInstall. ps flattens argv and loses empty arguments.
static int idle(pid_t pid)
{
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (pid <= 0) return 1;
    if (proc_pidpath(pid, path, sizeof path) <= 0) return 0;
    const char *name = strrchr(path, '/');
    if (name && !strcmp(name, "/Autoupdate"))
        return strstr(path, "/Bridgeplay.app/") || strstr(path, "/com.bridgeplay.Bridgeplay/");
    if (!name || strcmp(name, "/BridgeplayApp")) return 1;

    int mib[] = { CTL_KERN, KERN_PROCARGS2, pid };
    size_t size = 0;
    if (sysctl(mib, 3, NULL, &size, NULL, 0) || size <= sizeof(int)) return !gone(pid);
    char *buf = malloc(size);
    if (!buf) return 1;
    int blocked = 1;
    if (!sysctl(mib, 3, buf, &size, NULL, 0) && size > sizeof(int) && *(int *)buf == 2) {
        // Executable path, padding, argv[0], then the sole argument.
        char *end = buf + size, *p = buf + sizeof(int);
        while (p < end && *p) p++;
        while (p < end && !*p) p++;
        while (p < end && *p) p++;
        static const char flag[] = "--background-check";
        if (p < end && (size_t)(end - p - 1) >= sizeof flag && !memcmp(p + 1, flag, sizeof flag))
            blocked = 0;
    }
    free(buf);
    return blocked && !gone(pid);
}

int main(int argc, char **argv)
{
    if (argc == 3 && !strcmp(argv[1], "idle")) return idle(atoi(argv[2]));
    if (argc >= 3 && (strcmp(argv[1], "begin") == 0 || strcmp(argv[1], "recover") == 0 ||
                      strcmp(argv[1], "commit") == 0))
        return run_txn(argc, argv);

    if (argc == 4 && strcmp(argv[1], "restore") == 0) {
        if (renamex_np(argv[2], argv[3], RENAME_EXCL) == 0) return 0;
        perror("restore");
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

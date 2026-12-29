// What install.sh needs from macOS and no command offers. Built by it each time, never shipped.
//
//   swap A B           exchanges two folders in one step: no moment has none or half of one
//   place A B          moves A to B, only if nothing is at B
//   running APP [FILE] the process numbers of this user's programs that run from inside APP, or from APP/FILE.
//                      Follows an app that was moved while it ran, so an old program is never taken for a new one.
//   quit PID           asks an app to quit, as its own menu does
#import <AppKit/AppKit.h>
#include <libproc.h>
#include <sys/stdio.h>

static int running(const char *app, const char *file) {
    char home[PATH_MAX], path[PROC_PIDPATHINFO_MAXSIZE];
    if (!realpath(app, home)) return errno == ENOENT ? 0 : 1;
    strlcat(home, "/", sizeof home);
    size_t inside = strlen(home);
    if (file) strlcat(home, file, sizeof home);
    int bytes = proc_listpids(PROC_UID_ONLY, getuid(), NULL, 0);
    if (bytes <= 0) return 1;
    bytes += 1024 * (int)sizeof(pid_t); // more may start meanwhile
    pid_t *all = calloc(1, bytes);
    bytes = proc_listpids(PROC_UID_ONLY, getuid(), all, bytes);
    if (bytes <= 0) return 1;
    for (int i = 0; i < bytes / (int)sizeof(pid_t); i++) {
        if (all[i] == 0 || proc_pidpath(all[i], path, sizeof path) <= 0) continue;
        if (file ? strcmp(path, home) == 0 : strncmp(path, home, inside) == 0) printf("%d\n", all[i]);
    }
    return 0;
}

int main(int n, char **a) {
    if (n == 4 && strcmp(a[1], "swap") == 0) {
        if (renamex_np(a[2], a[3], RENAME_SWAP) == 0) return 0;
    } else if (n == 4 && strcmp(a[1], "place") == 0) {
        if (renamex_np(a[2], a[3], RENAME_EXCL) == 0) return 0;
    } else if ((n == 3 || n == 4) && strcmp(a[1], "running") == 0) {
        if (running(a[2], n == 4 ? a[3] : NULL) == 0) return 0;
    } else if (n == 3 && strcmp(a[1], "quit") == 0) {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:atoi(a[2])];
        return !app || [app terminate] ? 0 : 1;
    } else {
        errno = EINVAL;
    }
    perror("install-tool");
    return 1;
}

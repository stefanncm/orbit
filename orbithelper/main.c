// Orbit - Copyright (C) 2026 stefanncm
// Licensed under the GNU General Public License v3.0 or later. See LICENSE.

// orbithelper: does a userspace reboot for the Orbit settings page.
// Installed setuid root; only accepts the single argument "userspace".
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/wait.h>
#include <mach-o/dyld.h>

extern char **environ;

static int run(const char *path, char *const argv[]) {
    if (access(path, X_OK) != 0) return -1;
    pid_t pid;
    if (posix_spawn(&pid, path, NULL, NULL, argv, environ) != 0) return -1;
    int st = 0;
    waitpid(pid, &st, 0);
    return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}

int main(int argc, char *argv[]) {
    if (argc != 2 || strcmp(argv[1], "userspace") != 0) return 2;
    setgid(0);
    setuid(0);
    if (getuid() != 0) { fprintf(stderr, "not root\n"); return 3; }

    // jbroot = everything before /usr/libexec/orbithelper in our own path
    char self[1024]; uint32_t len = sizeof(self);
    if (_NSGetExecutablePath(self, &len) != 0) return 4;
    char root[1024] = "";
    char *cut = strstr(self, "/usr/libexec/orbithelper");
    if (cut) { size_t n = (size_t)(cut - self); memcpy(root, self, n); root[n] = 0; }

    char path[1200];
    snprintf(path, sizeof(path), "%s/usr/bin/launchctl", root);
    char *a1[] = { path, "reboot", "userspace", NULL };
    if (run(path, a1) == 0) return 0;

    snprintf(path, sizeof(path), "%s/basebin/jbctl", root);
    char *a2[] = { path, "reboot_userspace", NULL };
    if (run(path, a2) == 0) return 0;

    char *a3[] = { "/bin/launchctl", "reboot", "userspace", NULL };
    if (run("/bin/launchctl", a3) == 0) return 0;
    return 5;
}

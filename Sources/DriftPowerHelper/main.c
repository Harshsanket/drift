// SPDX-License-Identifier: GPL-3.0-only
// The selector is defined in Apple's XNU IOPMLibDefs.h. This private API
// changes a shared kernel flag, so the independent lease process MUST undo it.
#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <unistd.h>
#include <signal.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>

static volatile sig_atomic_t stopping = 0;
static void stop_signal(int signal_number) { (void)signal_number; stopping = 1; }
static kern_return_t set_lid_sleep(io_connect_t connection, int disabled) {
    uint64_t input = disabled ? 1 : 0;
    uint32_t count = 0;
    return IOConnectCallScalarMethod(connection, 12, &input, 1, NULL, &count);
}
int main(int argc, char **argv) {
    int restore_only = argc == 2 && strcmp(argv[1], "--restore") == 0;
    if (!restore_only && (argc != 2 || strcmp(argv[1], "--lease") != 0 || isatty(STDIN_FILENO))) return 64;
    signal(SIGTERM, stop_signal);
    signal(SIGINT, stop_signal);
    signal(SIGHUP, stop_signal);
    signal(SIGPIPE, SIG_IGN);
    // Only one Drift lease may own the shared flag for this login user.
    char path[128];
    snprintf(path, sizeof(path), "/private/tmp/com.harshsanket.drift.power.%u.lock", getuid());
    int lock = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    struct stat entry;
    if (lock < 0 || fstat(lock, &entry) || !S_ISREG(entry.st_mode) ||
        entry.st_uid != getuid() || entry.st_nlink != 1 || flock(lock, LOCK_EX | LOCK_NB)) return 73;
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
    if (!service) return 69;
    io_connect_t connection = IO_OBJECT_NULL;
    kern_return_t result = IOServiceOpen(service, mach_task_self(), 0, &connection);
    IOObjectRelease(service);
    if (result != KERN_SUCCESS) return 77;
    if (restore_only) {
        result = set_lid_sleep(connection, 0);
        IOServiceClose(connection);
        return result == KERN_SUCCESS ? 0 : 74;
    }
    result = set_lid_sleep(connection, 1);
    if (result != KERN_SUCCESS) {
        fprintf(stderr, "Closed-lid protection failed: 0x%x\n", result);
        IOServiceClose(connection);
        return 77;
    }
    puts("READY"); fflush(stdout);
    pid_t parent = getppid();
    while (!stopping && getppid() == parent && parent != 1) {
        struct pollfd input = { .fd = STDIN_FILENO, .events = POLLIN };
        int ready = poll(&input, 1, 15000);
        if (ready <= 0 || (input.revents & (POLLHUP | POLLERR | POLLNVAL))) break;
        if (input.revents & POLLIN) {
            char bytes[64]; ssize_t count = read(STDIN_FILENO, bytes, sizeof(bytes));
            if (count <= 0) break;
            int valid = 1;
            for (ssize_t i = 0; i < count; ++i) if (bytes[i] != 'K') valid = 0;
            if (!valid || set_lid_sleep(connection, 1) != KERN_SUCCESS) break;
        }
    }
    // EOF, missed heartbeats, parent crash and normal signals all restore sleep.
    result = set_lid_sleep(connection, 0);
    IOServiceClose(connection);
    close(lock);
    if (result != KERN_SUCCESS) { fprintf(stderr, "Lid sleep restore failed: 0x%x\n", result); return 74; }
    puts("RESTORED"); fflush(stdout);
    return 0;
}

/* The actual output helper of the product monitor. No credential substitution. */
#include "output-helper.h"
#include "RemozioCommandOutputRelay.h"
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <poll.h>
#include <signal.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <sysexits.h>
#include <time.h>
#include <unistd.h>

enum { budget_ms = 10000 };

/* The kernel's record of the process. A saved user of 0 would let it become Root again. */
static bool has_only_user(pid_t pid, uid_t uid, gid_t gid) {
    struct proc_bsdinfo info;
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info) &&
        info.pbi_uid == uid && info.pbi_ruid == uid && info.pbi_svuid == uid &&
        info.pbi_gid == gid && info.pbi_rgid == gid && info.pbi_svgid == gid;
}
static int groups_of(pid_t pid, gid_t groups[NGROUPS]) {
    struct kinfo_proc info; size_t size = sizeof(info);
    int name[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    if (sysctl(name, 4, &info, &size, NULL, 0) || size != sizeof(info) || info.kp_proc.p_pid != pid) return -1;
    int count = info.kp_eproc.e_ucred.cr_ngroups;
    if (count < 1 || count > NGROUPS) return -1;
    memcpy(groups, info.kp_eproc.e_ucred.cr_groups, (size_t)count * sizeof(gid_t));
    return count;
}
static bool has_only_group(pid_t pid, gid_t gid) {
    gid_t groups[NGROUPS];
    return groups_of(pid, groups) == 1 && groups[0] == gid;
}
/* Input, output and the channel to Root. */
static bool has_only_its_descriptors(pid_t pid) {
    struct proc_fdinfo items[64]; unsigned found = 0;
    int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, items, sizeof(items));
    if (bytes <= 0 || bytes >= (int)sizeof(items) || bytes % sizeof(*items)) return false;
    for (size_t i = 0; i < (size_t)bytes / sizeof(*items); ++i) {
        int descriptor = items[i].proc_fd;
        if (descriptor != 0 && descriptor != 1 && descriptor != 3) return false;
        found |= 1U << descriptor;
    }
    return found == (1U << 0 | 1U << 1 | 1U << 3);
}
/* True when exactly these bytes arrive. With a count of 0, the stream must end without a byte. */
static bool arrives(int descriptor, const char *expected, size_t count) {
    char bytes[16]; size_t used = 0;
    if (count >= sizeof(bytes)) return false;
    while (used < count || !count) {
        struct pollfd item = {.fd = descriptor, .events = POLLIN};
        int ready = poll(&item, 1, budget_ms);
        if (ready < 0 && errno == EINTR) continue;
        if (ready != 1) return false;
        ssize_t received = read(descriptor, bytes + used, count ? count - used : 1);
        if (received < 0 && errno == EINTR) continue;
        if (received <= 0) return !count && !received;
        if (!count) return false;
        used += (size_t)received;
    }
    return !memcmp(bytes, expected, count);
}
static bool ends_with(pid_t *pid, int code) {
    for (unsigned turn = 0; turn < budget_ms; ++turn) {
        int status; pid_t ended = waitpid(*pid, &status, WNOHANG);
        if (ended == *pid) { *pid = -1; return WIFEXITED(status) && WEXITSTATUS(status) == code; }
        if (ended < 0 && errno != EINTR) return false;
        usleep(1000);
    }
    return false;
}
static void close_one(int *descriptor) { if (*descriptor >= 0) { close(*descriptor); *descriptor = -1; } }

int output_helper_control(const char *path, uid_t uid, gid_t gid, bool refused) {
    int output[2] = {-1, -1}, inherited = -1, source = -1, channel = -1, stage = output_helper_passed;
    pid_t pid = -1; remozio_output_relay_caller_t caller;
    if (pipe(output) || fcntl(output[0], F_SETFD, FD_CLOEXEC) || fcntl(output[1], F_SETFD, FD_CLOEXEC) ||
        /* Without close-on-exec, so an ordinary start of a program would pass it on. */
        (inherited = fcntl(output[0], F_DUPFD, 200)) < 0 ||
        remozio_output_relay_observe(getpid(), &caller)) { stage = output_helper_setup; goto cleanup; }
    if (remozio_output_relay_spawn(path, output[1], uid, gid, &caller, &pid, &source, &channel) ||
        fcntl(source, F_SETNOSIGPIPE, 1)) { stage = output_helper_start; goto cleanup; }
    close_one(&output[1]);
    if (refused) {
        if (!ends_with(&pid, EX_NOPERM)) stage = output_helper_exit;
        else if (!arrives(output[0], "", 0)) stage = output_helper_end_of_output;
        goto cleanup;
    }
    /* The first output proves that the helper finished its preparation and copies. */
    if (write(source, "first", 5) != 5 || !arrives(output[0], "first", 5)) { stage = output_helper_first_output; goto cleanup; }
    if (!has_only_user(pid, uid, gid)) { stage = output_helper_user; goto cleanup; }
    if (!has_only_group(pid, gid)) { stage = output_helper_groups; goto cleanup; }
    if (!has_only_its_descriptors(pid)) { stage = output_helper_descriptors; goto cleanup; }
    if (write(source, "last", 4) != 4 || write(channel, "", 1) != 1 || !arrives(channel, "", 1) ||
        !arrives(output[0], "last", 4)) { stage = output_helper_report; goto cleanup; }
    close_one(&source);
    if (!ends_with(&pid, EX_OK)) { stage = output_helper_exit; goto cleanup; }
    if (!arrives(output[0], "", 0)) stage = output_helper_end_of_output;
cleanup:
    /* This process is the parent and did not reap it yet, so the number still names the helper. */
    if (pid > 0) {
        int status; pid_t ended; kill(pid, SIGKILL);
        do { ended = waitpid(pid, &status, 0); } while (ended < 0 && errno == EINTR);
        if (ended != pid) stage = output_helper_cleanup;
    }
    close_one(&output[0]); close_one(&output[1]); close_one(&inherited); close_one(&source); close_one(&channel);
    return stage;
}

bool output_helper_observations_work(void) {
    gid_t groups[NGROUPS];
    int count = groups_of(getpid(), groups);
    /* This process has more descriptors than the helper may have: its errors go to 2. */
    return has_only_user(getpid(), getuid(), getgid()) && !has_only_user(getpid(), getuid() + 1, getgid()) &&
        !has_only_user(getpid(), getuid(), getgid() + 1) && count >= 1 && groups[0] == getegid() &&
        !has_only_group(getpid(), getegid() + 1) && !has_only_its_descriptors(getpid());
}

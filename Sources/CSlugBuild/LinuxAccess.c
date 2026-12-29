#ifdef __linux__
#define _GNU_SOURCE
#include "SlugBuild.h"
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <unistd.h>

// A rootless user namespace can turn several distinct named users into
// the same unmapped ID. Keep the ACL bytes entirely in the host namespace.
// The only operation accepts an open original and an unnamed replacement.
static int copy_access(int source, int stage) {
    struct stat from, to;
    int flags = fcntl(stage, F_GETFL);
    if (flags < 0 || (flags & O_TMPFILE) != O_TMPFILE || (flags & O_ACCMODE) != O_RDWR ||
        fstat(source, &from) || fstat(stage, &to) || !S_ISREG(from.st_mode) || !S_ISREG(to.st_mode) ||
        from.st_nlink != 1 || to.st_nlink != 0 || from.st_dev != to.st_dev ||
        from.st_uid != geteuid() || to.st_uid != from.st_uid || from.st_gid != to.st_gid ||
        !(from.st_mode & S_IWUSR) || ((from.st_mode | to.st_mode) & (S_ISUID | S_ISGID))) return -1;

    const char *key = "system.posix_acl_access";
    unsigned char acl[65536], installed[65536];
    ssize_t size = fgetxattr(source, key, acl, sizeof acl);
    if (size <= 0 || fsetxattr(stage, key, acl, (size_t)size, 0) ||
        fgetxattr(stage, key, installed, sizeof installed) != size ||
        memcmp(acl, installed, (size_t)size)) return -1;
    return 0;
}

enum { worker_socket = 3 };
typedef union {
    struct cmsghdr alignment;
    unsigned char bytes[CMSG_SPACE(2 * sizeof(int))];
} FilePair;

// Only the serial publication path uses this socket. No paths, user IDs
// or permissions can be supplied by a command from the Mac.
int slug_request_access_acl(int source, int stage) {
    int files[] = {source, stage};
    char status = 0;
    struct iovec data = {&status, 1};
    FilePair control = {0};
    struct msghdr message = {.msg_iov = &data, .msg_iovlen = 1,
        .msg_control = control.bytes, .msg_controllen = sizeof control.bytes};
    struct cmsghdr *rights = CMSG_FIRSTHDR(&message);
    rights->cmsg_level = SOL_SOCKET;
    rights->cmsg_type = SCM_RIGHTS;
    rights->cmsg_len = CMSG_LEN(sizeof files);
    memcpy(CMSG_DATA(rights), files, sizeof files);
    if (TEMP_FAILURE_RETRY(sendmsg(worker_socket, &message, MSG_NOSIGNAL)) != 1 ||
        TEMP_FAILURE_RETRY(recv(worker_socket, &status, 1, 0)) != 1 || status != 1) return -1;
    return 0;
}

static void serve(int socket) {
    for (;;) {
        int files[2];
        char status;
        struct iovec data = {&status, 1};
        FilePair control;
        struct msghdr message = {.msg_iov = &data, .msg_iovlen = 1,
            .msg_control = control.bytes, .msg_controllen = sizeof control.bytes};
        if (TEMP_FAILURE_RETRY(recvmsg(socket, &message, MSG_CMSG_CLOEXEC)) != 1) return;
        struct cmsghdr *rights = CMSG_FIRSTHDR(&message);
        if ((message.msg_flags & (MSG_TRUNC | MSG_CTRUNC)) || !rights ||
            rights->cmsg_level != SOL_SOCKET || rights->cmsg_type != SCM_RIGHTS ||
            rights->cmsg_len != CMSG_LEN(sizeof files)) return;
        memcpy(files, CMSG_DATA(rights), sizeof files);
        status = copy_access(files[0], files[1]) == 0;
        close(files[0]);
        close(files[1]);
        if (TEMP_FAILURE_RETRY(send(socket, &status, 1, MSG_NOSIGNAL)) != 1) return;
    }
}

// One local socket pair per worker. No listener, filesystem socket or daemon.
int slug_launch_podman(char **args) {
    int pair[2];
    if (!geteuid() || socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, pair)) return 1;
    pid_t worker = fork();
    if (worker < 0) return 1;
    if (worker == 0) {
        close(pair[0]);
        if (dup2(pair[1], worker_socket) < 0 || fcntl(worker_socket, F_SETFD, 0) < 0) _exit(1);
        args[0] = "/usr/bin/podman";
        execv(args[0], args);
        _exit(1);
    }
    close(pair[1]);
    close(STDIN_FILENO);
    close(STDOUT_FILENO);
    serve(pair[0]);
    close(pair[0]);
    int status;
    if (TEMP_FAILURE_RETRY(waitpid(worker, &status, 0)) != worker || !WIFEXITED(status)) return 1;
    return WEXITSTATUS(status);
}
#endif

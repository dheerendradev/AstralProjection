// Probe for the App Sandbox hosting question: from inside whatever sandbox its signature grants, it spawns a Python child, tries to apply a
// Seatbelt profile to a child, and opens a loopback listener. build_and_run.sh signs it with each entitlements file and prints one line per attempt.
#include <errno.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>

extern char **environ;
extern int sandbox_init(const char *profile, uint64_t flags, char **errorbuf);

static int spawn_wait(const char *path, char *const argv[]) {
    pid_t pid;
    int rc = posix_spawn(&pid, path, NULL, NULL, argv, environ);
    if (rc != 0) {
        printf("spawn_errno=%d (%s)\n", rc, strerror(rc));
        return -1;
    }
    int status = 0;
    waitpid(pid, &status, 0);
    printf("exit_status=%d\n", WIFEXITED(status) ? WEXITSTATUS(status) : -WTERMSIG(status));
    return 0;
}

static void listen_loopback(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = 0};
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
    if (bind(fd, (struct sockaddr *)&address, sizeof address) != 0) {
        printf("bind_errno=%d (%s)\n", errno, strerror(errno));
        return;
    }
    if (listen(fd, 1) != 0) {
        printf("listen_errno=%d (%s)\n", errno, strerror(errno));
        return;
    }
    printf("listen=ok\n");
}

static void connect_loopback(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(port)};
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
    if (connect(fd, (struct sockaddr *)&address, sizeof address) != 0) {
        printf("connect_errno=%d (%s)\n", errno, strerror(errno));
        return;
    }
    printf("connect=ok\n");
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    if (argc >= 2 && strcmp(argv[1], "--apply") == 0) {
        char *error = NULL;
        int rc = sandbox_init("(version 1)(allow default)(deny file-write* (subpath \"/private/tmp\"))", 0, &error);
        printf("sandbox_init rc=%d error=%s\n", rc, error ? error : "none");
        return rc == 0 ? 0 : 3;
    }
    if (argc >= 5 && strcmp(argv[1], "--child") == 0) {
        char *child_args[] = {argv[2], argv[3], argv[4], NULL};
        printf("[e] spawn helper %s with its own entitlements\n", argv[2]);
        return spawn_wait(argv[2], child_args) == 0 ? 0 : 4;
    }
    if (argc < 3) {
        fprintf(stderr, "usage: probe <python> <loopback-port>\n");
        return 2;
    }
    char *python_args[] = {argv[1], "-c", "import sys; print('python', sys.version_info[:2])", NULL};
    printf("[a] spawn python %s\n", argv[1]);
    spawn_wait(argv[1], python_args);

    char *exec_args[] = {"sandbox-exec", "-p", "(version 1)(allow default)", "/usr/bin/true", NULL};
    printf("[b1] sandbox-exec on a child\n");
    spawn_wait("/usr/bin/sandbox-exec", exec_args);

    char *self_args[] = {argv[0], "--apply", NULL};
    printf("[b2] sandbox_init inside a child\n");
    spawn_wait(argv[0], self_args);

    printf("[c] listen on loopback\n");
    listen_loopback();
    printf("[d] connect to a loopback fixture\n");
    connect_loopback(atoi(argv[2]));
    return 0;
}

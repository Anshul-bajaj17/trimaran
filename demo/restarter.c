/*
 * restarter <program> [arguments...]
 *
 * The restart-only side of both demos: one service, restarted if it dies.
 * It starts the program and waits for its process to end. Whenever it ends,
 * for any reason, the program is started again at once with the same
 * arguments, as a new process with a new state. Nothing else is watched: a
 * program that hangs, or that answers wrongly, has not ended, and is left as
 * it is. That is what "restart-only" means in the comparison.
 *
 * The program's standard output and error are the restarter's. Each start
 * and each end is said there, on a line of its own:
 *   restarter: started <program> pid=<n> (start <k>)
 *   restarter: <program> pid=<n> ended: signal <s> | status <s>
 *
 * SIGTERM or SIGINT ends it: the program is sent SIGTERM, waited for up to
 * three seconds and then killed, and the restarter ends with status 0. It
 * ends with status 1 if the program cannot be started.
 *
 * It is started as root by the demos' scripts (demo/lander/single_guidance.sh,
 * demo/pump/single_dose.sh). The services give up root themselves.
 *
 * The three signals it acts on are blocked and taken with sigwait(), so none
 * can come between a look at the program and the wait for the next signal.
 * The program is started with no signal blocked.
 */
#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/wait.h>

extern char **environ;

static void say_end(const char *prog, pid_t pid, int st)
{
    if (WIFSIGNALED(st)) {
        printf("restarter: %s pid=%d ended: signal %d\n", prog, (int)pid, WTERMSIG(st));
    } else {
        printf("restarter: %s pid=%d ended: status %d\n", prog, (int)pid, WIFEXITED(st) ? WEXITSTATUS(st) : -1);
    }
}

/* The restarter is asked to stop: the program gets SIGTERM, up to three seconds, then SIGKILL. */
static void stop_child(const char *prog, pid_t pid)
{
    int st;

    (void)kill(pid, SIGTERM);
    for (int i = 0; i < 300; i++) {
        pid_t r = waitpid(pid, &st, WNOHANG);
        struct timespec ts = { 0, 10 * 1000 * 1000 };

        if (r == pid) {
            say_end(prog, pid, st);
            return;
        }
        if (r == -1 && errno != EINTR) {
            return;
        }
        (void)nanosleep(&ts, NULL);
    }
    (void)kill(pid, SIGKILL);
    if (waitpid(pid, &st, 0) == pid) {
        say_end(prog, pid, st);
    }
}

static void on_child(int sig)
{
    (void)sig; /* never runs: SIGCHLD is blocked and taken with sigwait(); the restarter installs a handler so that SIGCHLD is not left at its default action */
}

int main(int argc, char **argv)
{
    sigset_t wanted, none;
    posix_spawnattr_t attr;
    struct sigaction sa;
    unsigned long starts = 0;

    if (argc < 2) {
        fprintf(stderr, "usage: restarter <program> [arguments...]\n");
        return 2;
    }
    (void)setvbuf(stdout, NULL, _IOLBF, 0);
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_child;
    (void)sigemptyset(&sa.sa_mask);
    (void)sigaction(SIGCHLD, &sa, NULL);
    (void)sigemptyset(&wanted);
    (void)sigaddset(&wanted, SIGCHLD);
    (void)sigaddset(&wanted, SIGTERM);
    (void)sigaddset(&wanted, SIGINT);
    (void)sigprocmask(SIG_BLOCK, &wanted, NULL);
    (void)sigemptyset(&none);
    (void)posix_spawnattr_init(&attr);
    (void)posix_spawnattr_setsigmask(&attr, &none);
    (void)posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK);

    for (;;) {
        pid_t pid;
        int rc = posix_spawn(&pid, argv[1], NULL, &attr, &argv[1], environ);

        if (rc != 0) {
            printf("restarter: %s cannot be started: %s\n", argv[1], strerror(rc));
            return 1;
        }
        starts++;
        printf("restarter: started %s pid=%d (start %lu)\n", argv[1], (int)pid, starts);
        for (;;) {
            int st, sig;
            pid_t r = waitpid(pid, &st, WNOHANG);

            if (r == pid) {
                say_end(argv[1], pid, st);
                break; /* and start it again */
            }
            if (r == -1 && errno != EINTR) {
                printf("restarter: waitpid for %s pid=%d: %s\n", argv[1], (int)pid, strerror(errno));
                return 1;
            }
            if (sigwait(&wanted, &sig) != 0) {
                continue;
            }
            if (sig == SIGTERM || sig == SIGINT) {
                stop_child(argv[1], pid);
                return 0;
            }
        }
    }
}

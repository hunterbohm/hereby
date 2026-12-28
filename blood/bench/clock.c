// A clock for checks, put into a program with LD_PRELOAD (Linux): it stands still at $BENCH_NOW (microseconds since 1970)
// but for the time the program sleeps, and whole seconds of that pass at once. With $BENCH_STARTED, `meeting-bot` starting itself again
// (`file`, `brain`, `follow`) or having launchd run its job now, or the nudge that new words start, is written there instead of done, so a check can run each of
// them in its turn.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define NS 1000000000LL
// What has passed: the sleeps of a second or more, which take no time, and the shorter ones, which are for another process to
// get on and stay real. Those are not in the date, or it would differ from run to run.
static long long slept, waited;

static int (*real_gettime)(clockid_t, struct timespec *);
static long long real_ns(clockid_t id) {
    struct timespec at;
    if (!real_gettime) real_gettime = dlsym(RTLD_NEXT, "clock_gettime");
    real_gettime(id, &at);
    return at.tv_sec * NS + at.tv_nsec;
}

int clock_gettime(clockid_t id, struct timespec *at) {
    static long long began;
    const char *now = getenv("BENCH_NOW");
    long long ns = real_ns(id);
    if (id == CLOCK_REALTIME && now) ns = atoll(now) * 1000 + slept;
    // Only the notetaker's own: what it starts has real things to wait for.
    int ours = !strncmp(program_invocation_short_name, "python", 6) || !strcmp(program_invocation_short_name, "hereby-helpers");
    if (id == CLOCK_MONOTONIC && now && ours) { if (!began) began = ns; ns = began + slept + waited; }
    at->tv_sec = ns / NS; at->tv_nsec = ns % NS;
    return 0;
}

int nanosleep(const struct timespec *wait, struct timespec *left) {
    static int (*real)(const struct timespec *, struct timespec *);
    if (!real) real = dlsym(RTLD_NEXT, "nanosleep");
    long long ns = wait->tv_sec * NS + wait->tv_nsec;
    if (ns >= NS) { slept += ns; return 0; }
    waited += ns;
    return real(wait, left);
}
int clock_nanosleep(clockid_t id, int flags, const struct timespec *wait, struct timespec *left) {
    long long ns = wait->tv_sec * NS + wait->tv_nsec;
    if (flags & TIMER_ABSTIME) { struct timespec now; clock_gettime(id, &now); ns -= now.tv_sec * NS + now.tv_nsec; }
    struct timespec part = { ns > 0 ? ns / NS : 0, ns > 0 ? ns % NS : 0 };
    return nanosleep(&part, left) ? errno : 0;
}
// Blood sleeps in parts of half a second, so those pass at once too.
int usleep(useconds_t us) {
    struct timespec part = { 0, us * 1000LL };
    if (us >= 500000) { slept += us * 1000LL; return 0; }
    return nanosleep(&part, 0);
}

// Whether these words start one of those, which is then only noted.
static int noted(char *const words[]) {
    const char *log = getenv("BENCH_STARTED");
    int n = 0;
    while (words[n]) n++;
    if (!log) return 0;
    for (int i = 0; i < n - 1; i++) {
        const char *name = strrchr(words[i], '/') ? strrchr(words[i], '/') + 1 : words[i], *next = words[i + 1];
        int is_job = !strcmp(name, "hereby-job") && !strcmp(next, "run");
        int is_kick = !strcmp(name, "launchctl") && !strcmp(next, "kickstart");
        if (!is_job && !is_kick && strcmp(name, "meeting-bot") && !(i == 1 && !strcmp(name, "bot"))) continue;
        if (!is_job && !is_kick && strcmp(next, "file") && strcmp(next, "brain") && strcmp(next, "follow")) continue;
        char line[256] = "";
        strncat(line, next, 40);
        if (words[i + 2]) { strcat(line, " "); strncat(line, words[i + 2], 200); }
        strcat(line, "\n");
        int fd = open(log, O_WRONLY | O_CREAT | O_APPEND, 0600);
        if (write(fd, line, strlen(line)) < 0) _exit(99);
        close(fd);
        return 1;
    }
    return 0;
}

int execve(const char *path, char *const words[], char *const env[]) {
    static int (*real)(const char *, char *const[], char *const[]);
    if (!real) real = dlsym(RTLD_NEXT, "execve");
    if (noted(words)) _exit(0);
    return real(path, words, env);
}
extern char **environ;
int execv(const char *path, char *const words[]) { return execve(path, words, environ); }
int posix_spawnp(pid_t *pid, const char *path, const posix_spawn_file_actions_t *acts, const posix_spawnattr_t *attrs, char *const words[], char *const env[]) {
    static int (*real)(pid_t *, const char *, const posix_spawn_file_actions_t *, const posix_spawnattr_t *, char *const[], char *const[]);
    if (!real) real = dlsym(RTLD_NEXT, "posix_spawnp");
    char *nothing[] = { "true", 0 };
    return noted(words) ? real(pid, "true", acts, attrs, nothing, env) : real(pid, path, acts, attrs, words, env);
}

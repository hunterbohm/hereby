// What `hermes`, `agent_command`, `kb` and the key tool answer in the timings, read from files as the shell scripts of the checks do, but in one
// program that starts nothing else: a script and its `cat`s took longer than the commands being timed.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static char at[4096];
static const char *file(const char *name, const char *more) { snprintf(at, sizeof at, "%s/%s%s", getenv("FAKE"), name, more); return at; }
static void show(const char *path, FILE *to) {
    char part[65536];
    size_t n;
    FILE *f = fopen(path, "r");
    while (f && (n = fread(part, 1, sizeof part, f))) fwrite(part, 1, n, to);
    if (f) fclose(f);
}
static int number(const char *path) { int n = 0; FILE *f = fopen(path, "r"); if (f) { if (fscanf(f, "%d", &n) != 1) n = 0; fclose(f); } return n; }

int main(int count, char **word) {
    const char *me = strrchr(word[0], '/') ? strrchr(word[0], '/') + 1 : word[0], *second = count > 2 ? word[2] : "", *third = count > 3 ? word[3] : "";
    if (!strcmp(me, "cc-secret")) { show(file("key", ""), stdout); return number(file("key.code", "")); }
    if (!strcmp(me, "kb")) { show(file("kb", ""), stdout); return number(file("kb.code", "")); }
    // It reads its question to the end, as hermes reads the file it is given.
    if (!strcmp(me, "agent")) {
        char part[65536];
        while (read(0, part, sizeof part) > 0) { }
        show(file("said", ""), stdout);
        return number(file("code", ""));
    }
    if (!strcmp(second, "delete")) { show(file("say-", third), stderr); return number(file("code-", third)); }
    if (!strcmp(second, "list")) {
        // The timings of `forget` have an answer for each time it is asked, and those of the briefs one for each meeting.
        if (access(file("list0", ""), F_OK)) { show(file("tagged.", count > 4 ? word[4] : ""), stdout); return 0; }
        char turn[32];
        snprintf(turn, sizeof turn, "%d", number(file("n", "")));
        FILE *f = fopen(file("n", ""), "w");
        fprintf(f, "%d", atoi(turn) + 1); fclose(f);
        show(file("list", turn), stdout);
        strcat(turn, ".code");
        return number(file("list", turn));
    }
    show(file("err", ""), stderr); show(file("out", ""), stdout);
    return number(file("code", ""));
}

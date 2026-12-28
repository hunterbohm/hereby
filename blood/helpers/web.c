// Web requests through the system's own libcurl, which is what the `curl` command runs. It is loaded when the first request
// is made, so a command that makes none does not wait for it, and it needs no headers to build. A finished request's
// connection stays open for the next one to the same place.
#include <dlfcn.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// From curl.h; these numbers never change.
enum {
    WRITEDATA = 10001, URL = 10002, POSTFIELDS = 10015, LOW_SPEED_LIMIT = 19, LOW_SPEED_TIME = 20, HTTPHEADER = 10023, HEADERDATA = 10029,
    CUSTOMREQUEST = 10036, CAINFO = 10065, NOSIGNAL = 99, POSTFIELDSIZE_LARGE = 30120, SOCKOPTFUNCTION = 20148, TIMEOUT_MS = 155,
    CONNECTTIMEOUT_MS = 156, SUPPRESS_CONNECT_HEADERS = 265, FRESH_CONNECT = 74, MAXAGE_CONN = 288, PREREQFUNCTION = 20312, PREREQDATA = 10313, WRITEFUNCTION = 20011, HEADERFUNCTION = 20079,
    ALL = 3, DONE = 1, OUT_OF_MEMORY = 27, CANNOT_START = 2,
};
typedef struct { int msg; void *easy; union { void *whatever; int result; } data; } Message;

static struct {
    int (*global_init)(long);
    void *(*easy_init)(void);
    void (*easy_reset)(void *);
    int (*easy_setopt)(void *, int, ...);
    void *(*slist_append)(void *, const char *);
    void (*slist_free_all)(void *);
    void *(*multi_init)(void);
    int (*multi_add_handle)(void *, void *);
    int (*multi_remove_handle)(void *, void *);
    int (*multi_perform)(void *, int *);
    int (*multi_wait)(void *, void *, unsigned, int, int *);
    Message *(*multi_info_read)(void *, int *);
} curl;
static int is_loaded;
static pthread_once_t once = PTHREAD_ONCE_INIT;

static void load(void) {
    const char *names[] = { "/usr/lib/libcurl.4.dylib", "libcurl.so.4", "libcurl-gnutls.so.4" };
    void *lib = 0;
    for (int i = 0; i < 3 && !lib; i++) lib = dlopen(names[i], RTLD_LAZY | RTLD_LOCAL);
    if (!lib) return;
    is_loaded = 1;
#define GET(name) if (!(*(void **)&curl.name = dlsym(lib, "curl_" #name))) is_loaded = 0
    GET(global_init); GET(easy_init); GET(easy_reset); GET(easy_setopt); GET(slist_append); GET(slist_free_all);
    GET(multi_init); GET(multi_add_handle); GET(multi_remove_handle); GET(multi_perform); GET(multi_wait); GET(multi_info_read);
    if (is_loaded && curl.global_init(ALL)) is_loaded = 0;
}

// One request at a time, with the connections of those before it. Two that go on at once have one each.
typedef struct Web {
    struct Web *next;
    void *multi, *easy, *headers;
    char *body, *got;
    size_t len, taken, room;
    int is_over, result, is_sent;
} Web;
static Web *spare;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

static size_t hear(char *bytes, size_t size, size_t count, void *of) {
    Web *w = of;
    size_t n = size * count;
    if (w->len + n > w->room) {
        size_t room = (w->len + n) * 2;
        char *more = realloc(w->got, room);
        if (!more) return 0;
        w->got = more; w->room = room;
    }
    memcpy(w->got + w->len, bytes, n);
    w->len += n;
    return n;
}

// A program started meanwhile must not hold the connection open.
static int keep(void *of, int fd, int why) { (void)of; (void)why; fcntl(fd, F_SETFD, FD_CLOEXEC); return 0; }

// Called as a request goes out. When a kept connection turns out to be dead, libcurl sends the request again by itself; the
// first may have arrived, and what it asked for (a bot to join, a change to a board) must not happen twice.
static int once_only(void *of, char *a, char *b, int c, int d) {
    Web *w = of;
    (void)a; (void)b; (void)c; (void)d;
    return w->is_sent++ ? 1 : 0;
}

static char *copied(const char *bytes, size_t n) {
    char *out = malloc(n + 1);
    if (out) { memcpy(out, bytes, n); out[n] = 0; }
    return out;
}

static pthread_t aside;
static int is_aside;
static void *load_aside(void *of) { pthread_once(&once, load); return of; }
// Loads libcurl while the caller does something else, like looking up the key for the request it is about to make.
void hereby_web_soon(void) {
    pthread_mutex_lock(&lock);
    if (!is_aside && !pthread_create(&aside, 0, load_aside, 0)) is_aside = 1;
    pthread_mutex_unlock(&lock);
}

// Called as the program ends. One that ends while libcurl is still being loaded, as when there is no live call to ask about, crashes: the TLS
// library is cleaned up under the thread that is starting it.
void hereby_web_finish(void) {
    if (is_aside) { pthread_join(aside, 0); is_aside = 0; }
}

// Starts a request. `headers` holds one a line. All of it may take `timeout_ms`, or with `quiet` that long at a time with
// nothing coming. Gives 0 when there is no libcurl.
uint64_t hereby_web_start(const char *method, size_t method_len, const char *url, size_t url_len, const char *headers, size_t headers_len, const char *body, size_t body_len, uint64_t timeout_ms, int32_t quiet) {
    pthread_once(&once, load);
    if (!is_loaded) return 0;
    pthread_mutex_lock(&lock);
    Web *w = spare;
    if (w) spare = w->next;
    pthread_mutex_unlock(&lock);
    if (!w) {
        if (!(w = calloc(1, sizeof *w))) return 0;
        w->multi = curl.multi_init(); w->easy = curl.easy_init();
        if (!w->multi || !w->easy) return 0;
    }
    w->len = w->taken = 0; w->is_over = w->result = w->is_sent = 0;
    void *e = w->easy;
    char *verb = copied(method, method_len), *to = copied(url, url_len), *lines = copied(headers, headers_len);
    w->body = copied(body, body_len);
    if (!verb || !to || !lines || !w->body) abort();
    for (char *line = lines, *end; (end = strchr(line, '\n')); line = end + 1) { *end = 0; w->headers = curl.slist_append(w->headers, line); }
    curl.easy_setopt(e, URL, to);
    curl.easy_setopt(e, HTTPHEADER, w->headers);
    if (body_len) { curl.easy_setopt(e, POSTFIELDS, w->body); curl.easy_setopt(e, POSTFIELDSIZE_LARGE, (int64_t)body_len); }
    curl.easy_setopt(e, CUSTOMREQUEST, verb);
    curl.easy_setopt(e, NOSIGNAL, 1L);
    curl.easy_setopt(e, SUPPRESS_CONNECT_HEADERS, 1L);
    curl.easy_setopt(e, SOCKOPTFUNCTION, keep);
    curl.easy_setopt(e, WRITEFUNCTION, hear); curl.easy_setopt(e, WRITEDATA, w);
    curl.easy_setopt(e, HEADERFUNCTION, hear); curl.easy_setopt(e, HEADERDATA, w);
    // Servers close a connection that has been idle for longer.
    curl.easy_setopt(e, MAXAGE_CONN, 60L);
    curl.easy_setopt(e, PREREQDATA, w);
    // Without that, as before 7.80, each request has a connection of its own and is never sent again.
    if (curl.easy_setopt(e, PREREQFUNCTION, once_only)) curl.easy_setopt(e, FRESH_CONNECT, 1L);
    const char *trust = getenv("CURL_CA_BUNDLE");
    if (!trust || !*trust) trust = getenv("SSL_CERT_FILE");
    if (trust && *trust) curl.easy_setopt(e, CAINFO, trust);
    if (quiet) {
        curl.easy_setopt(e, CONNECTTIMEOUT_MS, (long)timeout_ms);
        curl.easy_setopt(e, LOW_SPEED_LIMIT, 1L); curl.easy_setopt(e, LOW_SPEED_TIME, (long)((timeout_ms + 999) / 1000));
    } else curl.easy_setopt(e, TIMEOUT_MS, (long)timeout_ms);
    free(verb); free(to); free(lines);
    if (curl.multi_add_handle(w->multi, e)) { w->is_over = 1; w->result = CANNOT_START; }
    return (uint64_t)(uintptr_t)w;
}

// Waits for more of the answer, head first, and puts it in `to`. 0 once it has ended.
uint64_t hereby_web_read(uint64_t of, char *to, size_t room) {
    Web *w = (Web *)(uintptr_t)of;
    while (w->taken == w->len) {
        w->taken = w->len = 0;
        if (w->is_over) return 0;
        int left = 0;
        if (curl.multi_perform(w->multi, &left)) { w->is_over = 1; w->result = OUT_OF_MEMORY; }
        for (Message *m; (m = curl.multi_info_read(w->multi, &left));) if (m->msg == DONE) { w->is_over = 1; w->result = m->data.result; }
        if (!w->len && !w->is_over) curl.multi_wait(w->multi, 0, 0, 1000, &left);
    }
    size_t n = w->len - w->taken < room ? w->len - w->taken : room;
    memcpy(to, w->got + w->taken, n);
    w->taken += n;
    return n;
}

// Ends a request, finished or not, and says how it went: 0, or curl's number for what went wrong.
int32_t hereby_web_end(uint64_t of) {
    Web *w = (Web *)(uintptr_t)of;
    curl.multi_remove_handle(w->multi, w->easy);
    curl.easy_reset(w->easy);
    curl.slist_free_all(w->headers); w->headers = 0;
    free(w->body); w->body = 0;
    int result = w->result;
    pthread_mutex_lock(&lock);
    w->next = spare; spare = w;
    pthread_mutex_unlock(&lock);
    return result;
}

/*
 * xprs-memwatch: when the server takes unusually much memory, write down what
 * fills it, before the limit kills it and nothing is left to look at
 * (the server was killed so once, 2026-12-26 00:14:10, by something that grew
 * within seconds).
 *
 *   xprs-memwatch <unit> <limit MB> <directory for the reports>
 *   xprs-memwatch --now <pid> <directory>
 *
 * WHAT IT NEVER WRITES. The memory holds what people wrote, and may hold the
 * nsec of somebody logged in over SSH, which is never on a disk. A report has
 * sizes, counts and, for a long text, its shape: every letter is an `a`, every
 * capital an `A`, every digit a `9`. Only the short names in front of a colon
 * (`via:`, `"rows":`) are kept, which say what kind of text it is.
 *
 * It asks the kernel once a second for one number. The server stands still
 * while its memory is read, at most HOLD_MS, and a child lets it go on even
 * when this program dies meanwhile.
 *
 * It reads the heap of the Dart VM (x86-64): objects of 16-byte steps, the
 * first word their size (bits 8 to 11, in steps of 16; 0 when larger) and class
 * (bits 12 to 31), the second word of texts and lists their length. The class
 * numbers are the VM's own and move with the SDK: CIDS below are 3.13's.
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum { CID_LIST = 90, CID_TEXT = 94, CID_TEXT2 = 95, CID_BYTES = 117 };

#define HOLD_MS 4000
#define AGAIN_S 600          /* between two reports */
#define KEEP 20              /* reports; then none is written until they are cleared */
#define BIG (64 << 10)
#define TOP 40
#define CHUNK (4u << 20)
#define CLASSES (1u << 20)

typedef struct { uint64_t at, bytes, len; uint32_t cid; } Obj;

static Obj top[TOP];
static int ntop;
static uint64_t count_of[CLASSES], bytes_of[CLASSES];
static uint8_t buf[CHUNK + 16];

static int64_t now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000ll + t.tv_nsec / 1000000;
}

static void keep(Obj o) {
    int i = ntop < TOP ? ntop++ : TOP;
    if (i == TOP) {
        if (top[TOP - 1].bytes >= o.bytes) return;
        i = TOP - 1;
    }
    while (i > 0 && top[i - 1].bytes < o.bytes) { top[i] = top[i - 1]; i--; }
    top[i] = o;
}

/* One region of the heap: walk it object by object, 16 bytes on where what
 * stands there is no object. */
static void walk(int mem, uint64_t from, uint64_t to) {
    uint64_t at = from;
    while (at + 16 <= to) {
        uint64_t want = to - at < CHUNK ? to - at : CHUNK;
        ssize_t n = pread(mem, buf, want, (off_t)at);
        if (n < 16) { at += want; continue; }
        uint64_t i = 0;
        while (i + 16 <= (uint64_t)n) {
            uint64_t tag, second;
            memcpy(&tag, buf + i, 8);
            memcpy(&second, buf + i + 8, 8);
            uint32_t cid = (tag >> 12) & (CLASSES - 1);
            uint64_t size = ((tag >> 8) & 15) * 16;
            if (cid == 0 || cid > 60000) { i += 16; continue; }
            if (size == 0) {
                uint64_t unit = cid == CID_LIST ? 8 : cid == CID_TEXT2 ? 2 : 1;
                if (!(cid == CID_LIST || cid == CID_TEXT || cid == CID_TEXT2 || cid == CID_BYTES) ||
                    (second & 1) || (second >> 1) > (1ull << 32)) { i += 16; continue; }
                uint64_t len = second >> 1;
                size = (16 + len * unit + 15) & ~15ull;
                if (cid == CID_LIST) size = (24 + len * unit + 15) & ~15ull;
                if (len == 0 || at + i + size > to) { i += 16; continue; }
                if (size >= BIG) keep((Obj){ at + i, size, len, cid });
            }
            count_of[cid]++;
            bytes_of[cid] += size;
            i += size;
        }
        at += i;
    }
}

/* The shape of a text, never the text (see the top). */
static void shape(FILE *out, const uint8_t *s, int n, int unit) {
    char c[400];
    int m = 0;
    for (int i = 0; i + unit <= n && m < (int)sizeof c; i += unit)
        c[m++] = unit == 2 && s[i + 1] ? '*' : (char)s[i];
    for (int i = 0; i < m;) {
        int k = i;
        while (k < m && (islower((unsigned char)c[k]) || c[k] == '_')) k++;
        int start = i == 0 || c[i - 1] == ' ' || c[i - 1] == '"';
        int name = start && k > i && k - i <= 10 && k < m &&
                   (c[k] == ':' || (c[k] == '"' && k + 1 < m && c[k + 1] == ':'));
        if (name) { fwrite(c + i, 1, (size_t)(k - i), out); i = k; continue; }
        unsigned char x = (unsigned char)c[i++];
        fputc(islower(x) ? 'a' : isupper(x) ? 'A' : isdigit(x) ? '9' : x == '\n' ? '~'
              : x < 32 || x > 126 ? '*' : x, out);
    }
}

static const char *const words[] = { " via:", " sig:", " m:", "t:message", "t:command", "t:file",
    "\"wire\"", "\"rows\"", "http", "SELECT ", "\n", "{", "<" };
#define WORDS (int)(sizeof words / sizeof *words)

static void text(FILE *out, int mem, const Obj *o) {
    int unit = o->cid == CID_TEXT2 ? 2 : 1;
    ssize_t n = pread(mem, buf, 160 * (size_t)unit, (off_t)(o->at + 16));
    if (n <= 0) return;
    fputs("      begins ", out);
    shape(out, buf, (int)n, unit);
    fputc('\n', out);
    if (unit == 2) return;
    uint64_t found[WORDS] = { 0 }, end = o->at + 16 + o->len;
    for (uint64_t at = o->at + 16; at < end; at += CHUNK) {
        n = pread(mem, buf, end - at < CHUNK ? end - at : CHUNK, (off_t)at);
        for (int w = 0; w < WORDS && n > 0; w++) {
            size_t wl = strlen(words[w]);
            const uint8_t *p = buf, *e = buf + n, *h;
            while (p < e && (h = memmem(p, (size_t)(e - p), words[w], wl))) { found[w]++; p = h + wl; }
        }
    }
    fputs("      holds ", out);
    for (int w = 0; w < WORDS; w++)
        if (found[w]) fprintf(out, " %s x%llu", *words[w] == '\n' ? "line end" : words[w], (unsigned long long)found[w]);
    fputc('\n', out);
}

static long status_kb(int pid, const char *key) {
    char p[64], l[256];
    snprintf(p, sizeof p, "/proc/%d/status", pid);
    FILE *f = fopen(p, "r");
    long v = -1;
    while (f && v < 0 && fgets(l, sizeof l, f))
        if (!strncmp(l, key, strlen(key))) v = strtol(l + strlen(key), 0, 10);
    if (f) fclose(f);
    return v;
}

static const char *class_name(uint32_t c) {
    return c == CID_TEXT ? "text" : c == CID_TEXT2 ? "text (2 bytes)" : c == CID_LIST ? "list"
         : c == CID_BYTES ? "bytes" : c == 1 ? "free" : "";
}

static int report(int pid, const char *dir) {
    char p[512], l[512], when[32];
    time_t t = time(0);
    strftime(when, sizeof when, "%Y-%m-%d_%H-%M-%S", localtime(&t));
    snprintf(p, sizeof p, "/proc/%d/mem", pid);
    int mem = open(p, O_RDONLY | O_CLOEXEC);
    snprintf(p, sizeof p, "/proc/%d/maps", pid);
    FILE *maps = fopen(p, "r");
    if (mem < 0 || !maps) { perror(p); if (mem >= 0) close(mem); if (maps) fclose(maps); return 1; }
    snprintf(p, sizeof p, "%s/%s.txt", dir, when);
    int fd = open(p, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    FILE *out = fd < 0 ? 0 : fdopen(fd, "w");
    if (!out) { perror(p); close(mem); fclose(maps); return 1; }

    ntop = 0;
    memset(count_of, 0, sizeof count_of);
    memset(bytes_of, 0, sizeof bytes_of);
    fprintf(out, "%s pid %d, program memory %ld MB\n", when, pid, status_kb(pid, "RssAnon:") / 1024);
    fflush(out);

    pid_t safety = fork();
    if (safety == 0) { usleep((HOLD_MS + 1000) * 1000); kill(pid, SIGCONT); _exit(0); }
    int64_t start = now_ms();
    int held = safety > 0 && kill(pid, SIGSTOP) == 0;
    while (fgets(l, sizeof l, maps)) {
        unsigned long long a, b;
        char perm[8], rest[400] = "";
        if (sscanf(l, "%llx-%llx %7s %*s %*s %*s %399[^\n]", &a, &b, perm, rest) < 3) continue;
        if (perm[0] != 'r' || perm[1] != 'w' || rest[0] == '/' || !strncmp(rest, "[stack", 6)) continue;
        walk(mem, a, b);
        if (held && now_ms() - start > HOLD_MS) { kill(pid, SIGCONT); held = 0; }
    }
    int64_t walked = now_ms() - start;
    fprintf(out, "\nthe largest single objects\n");
    for (int i = 0; i < ntop; i++) {
        fprintf(out, "  %10llu bytes  class %u %s, length %llu\n", (unsigned long long)top[i].bytes,
                top[i].cid, class_name(top[i].cid), (unsigned long long)top[i].len);
        if (top[i].cid == CID_TEXT || top[i].cid == CID_TEXT2) text(out, mem, &top[i]);
        if (held && now_ms() - start > HOLD_MS) { kill(pid, SIGCONT); held = 0; }
    }
    if (held) kill(pid, SIGCONT);
    int64_t stood = now_ms() - start;
    if (safety > 0) { kill(safety, SIGKILL); waitpid(safety, 0, 0); }

    fprintf(out, "\nthe classes that take most (all their objects)\n");
    for (int k = 0; k < 30; k++) {
        uint32_t best = 0;
        for (uint32_t c = 1; c < CLASSES; c++) if (bytes_of[c] > bytes_of[best]) best = c;
        if (!bytes_of[best]) break;
        fprintf(out, "  %7.1f MB  %9llu objects  class %u %s\n", bytes_of[best] / 1048576.0,
                (unsigned long long)count_of[best], best, class_name(best));
        bytes_of[best] = 0;
    }
    fprintf(out, "\nread in %lld ms; the server stood still for at most %lld ms\n",
            (long long)walked, (long long)(stood < HOLD_MS ? stood : HOLD_MS));
    fclose(out);
    close(mem);
    fclose(maps);
    printf("report written: %s\n", p);
    fflush(stdout);
    return 0;
}

static int reports(const char *dir) {
    int n = 0;
    DIR *d = opendir(dir);
    struct dirent *e;
    while (d && (e = readdir(d))) if (strstr(e->d_name, ".txt")) n++;
    if (d) closedir(d);
    return n;
}

int main(int argc, char **argv) {
    if (argc == 4 && !strcmp(argv[1], "--now")) return report(atoi(argv[2]), argv[3]);
    if (argc != 4) { fprintf(stderr, "usage: xprs-memwatch <unit> <limit MB> <directory>\n"); return 2; }
    char stat[256], procs[256], l[256];
    snprintf(stat, sizeof stat, "/sys/fs/cgroup/system.slice/%s/memory.stat", argv[1]);
    snprintf(procs, sizeof procs, "/sys/fs/cgroup/system.slice/%s/cgroup.procs", argv[1]);
    long long limit = atoll(argv[2]) << 20;
    int64_t last = 0;
    printf("watching %s, a report above %s MB of program memory\n", argv[1], argv[2]);
    fflush(stdout);
    for (;; sleep(1)) {
        FILE *f = fopen(stat, "r");
        long long anon = 0;
        if (!f) continue;               /* the server is down or starting */
        while (fgets(l, sizeof l, f)) if (sscanf(l, "anon %lld", &anon) == 1) break;
        fclose(f);
        if (anon < limit || (last && now_ms() - last < AGAIN_S * 1000ll)) continue;
        if (reports(argv[3]) >= KEEP) continue;
        int pid, big = 0;
        long most = 0;
        f = fopen(procs, "r");
        while (f && fscanf(f, "%d", &pid) == 1) {
            long kb = status_kb(pid, "RssAnon:");
            if (kb > most) { most = kb; big = pid; }
        }
        if (f) fclose(f);
        last = now_ms();
        if (big) report(big, argv[3]);
    }
}

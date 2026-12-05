/* Load a packed cnlp library in a plain C process (no Julia in it) and evaluate every model
 * that can be instantiated from one integer or from nothing: the way C, Python and
 * `cnlp solve` use it. A library that needs anything its bundle lacks fails here.
 *
 *   cc -std=c99 -o smoke smoke.c -ldl && ./smoke path/to/libNAME.so [N [FIRST COUNT]]
 *   ./smoke path/to/libNAME.so count     prints the number of models
 *   (Windows: gcc -std=c99 -o smoke smoke.c, and bin/libNAME.dll)
 *
 * The ABI has no way to free an instance, so a process holds every instance it makes; FIRST
 * and COUNT (models FIRST .. FIRST+COUNT-1, from 0) let a large library be checked in parts,
 * one process each.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#define RTLD_NOW 0
#define RTLD_LOCAL 0
/* LoadLibraryEx with the DLL's own directory searched for its dependencies; and that
 * directory added to the search path, since the bundled Julia runtime loads its libraries
 * (libpcre2-8, ...) by name at startup, which Windows looks for next to the program and on
 * PATH, not next to the runtime */
static void* dlopen(const char* f, int flags) {
    (void)flags; char full[MAX_PATH], dir[MAX_PATH]; char* base = NULL;
    if (!GetFullPathNameA(f, MAX_PATH, full, &base) || !base) return NULL;
    memcpy(dir, full, (size_t)(base - full)); dir[base - full] = 0;
    SetDllDirectoryA(dir);
    return (void*)LoadLibraryExA(full, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
}
static void* dlsym(void* h, const char* s) { return (void*)GetProcAddress((HMODULE)h, s); }
static const char* dlerror(void) { static char b[32]; snprintf(b, sizeof b, "error %lu", GetLastError()); return b; }
#else
#include <dlfcn.h>
#endif
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char** argv) {
    if (argc < 2) { fprintf(stderr, "usage: smoke LIB [N [FIRST COUNT]] | smoke LIB count\n"); return 2; }
    int counting = argc > 2 && !strcmp(argv[2], "count");
    int64_t size = argc > 2 && !counting ? atoll(argv[2]) : 10;
    void* h = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!h) { fprintf(stderr, "cannot load %s: %s\n", argv[1], dlerror()); return 1; }
    int64_t (*ver)(void) = dlsym(h, "cnlp_abi_version");
    int64_t (*nm)(void) = dlsym(h, "cnlp_nmodels");
    int64_t (*mn)(int64_t, uint8_t*, int64_t) = dlsym(h, "cnlp_model_name");
    if (!ver || ver() != 2 || !nm || !mn) { fprintf(stderr, "not a cnlp 0.2 library with a model list\n"); return 1; }
    if (counting) { printf("%lld\n", (long long)nm()); return 0; }
    int64_t first = argc > 3 ? atoll(argv[3]) : 0, last = nm();
    if (argc > 4 && first + atoll(argv[4]) < last) last = first + atoll(argv[4]);
    int failed = 0, evaluated = 0;
    for (int64_t k = first; k < last; k++) {
        char p[128], s[256], a[1024];
        int64_t L = mn(k, (uint8_t*)p, sizeof p - 1); p[L > 0 ? L : 0] = 0;
        #define SYM(name) (snprintf(s, sizeof s, "%s_%s", p, name), dlsym(h, s))
        int64_t (*at)(uint8_t*, int64_t) = SYM("argtype");
        L = at ? at((uint8_t*)a, sizeof a - 1) : -1; a[L > 0 ? L : 0] = 0;
        int64_t (*nw)(int64_t) = SYM("new");
        if (!nw || (L > 0 && (strncmp(a, "int|", 4) || strchr(a, ',')))) { printf("%-24s loads\n", p); continue; }
        int64_t id = nw(L > 0 ? size : 0);
        int64_t n = id > 0 ? ((int64_t (*)(int64_t))SYM("nvar"))(id) : -1;
        int64_t m = id > 0 ? ((int64_t (*)(int64_t))SYM("ncon"))(id) : -1;
        if (n < 0 || m < 0) { printf("%-24s FAILED to instantiate\n", p); failed = 1; continue; }
        double *x = calloc(n + 1, 8), *l = calloc(n + 1, 8), *u = calloc(n + 1, 8), *lc = calloc(m + 1, 8), *uc = calloc(m + 1, 8), f = NAN;
        int64_t st = ((int64_t (*)(int64_t, double*, double*, double*, double*, double*))SYM("meta"))(id, x, l, u, lc, uc);
        int64_t (*ob)(int64_t, const double*, double*) = (int64_t (*)(int64_t, const double*, double*))SYM("obj");
        /* like check-library.jl: x0 projected onto the bounds (some start points lie outside
         * them), then a point near it, then a small point (log(1 + t) can be undefined at x0
         * but defined near the origin); the first where the objective is finite is reported */
        double *x0 = calloc(n + 1, 8);
        for (int64_t i = 0; i < n; i++) { x0[i] = x[i]; x[i] = fmin(fmax(x[i], l[i]), u[i]); }
        const char* pt = "x0";
        if (!st) st |= ob(id, x, &f);
        if (!st && !isfinite(f)) {
            for (int64_t i = 0; i < n; i++) x[i] = fmin(fmax(x0[i] + 0.1 * sin((double)(i + 1)), l[i]), u[i]);
            st |= ob(id, x, &f); pt = "near x0";
        }
        if (!st && !isfinite(f)) {
            for (int64_t i = 0; i < n; i++) x[i] = fmin(fmax(0.01 * sin((double)(i + 1)), l[i]), u[i]);
            st |= ob(id, x, &f); pt = "a small point";
        }
        free(x0);
        if (st || !isfinite(f)) { printf("%-24s FAILED to evaluate\n", p); failed = 1; }
        else { printf("%-24s ok: nvar %lld, ncon %lld, f(%s) = %g\n", p, (long long)n, (long long)m, pt, f); evaluated++; }
        free(x); free(l); free(u); free(lc); free(uc);
    }
    printf("%d evaluated%s\n", evaluated, failed ? ", some FAILED" : "");
    return failed;
}

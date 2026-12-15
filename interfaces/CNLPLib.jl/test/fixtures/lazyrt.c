/*
 * A stand-in for a library that carries its own Julia runtime. The runtime starts
 * on the library's first call and, as Julia's LinearAlgebra.__init__ does there,
 * re-forwards the process's shared libblastrampoline with clear = 1, which drops
 * every library the host had forwarded but the one named.
 */
#include <stdint.h>
#include <dlfcn.h>
#include <string.h>

static int64_t clobbers = 0;

static void start_runtime(void) {
    if (clobbers > 0) return;
    void *lbt = dlopen("libblastrampoline.so.5", RTLD_LAZY | RTLD_NOLOAD);
    if (lbt == 0) return;
    /* lbt_config_t starts with a NULL-ended array of lbt_library_info_t*, each of
       which starts with the library's path */
    char ****(*get_config)(void) = (char ****(*)(void))dlsym(lbt, "lbt_get_config");
    int32_t (*forward)(const char *, int32_t, int32_t, const char *) =
        (int32_t (*)(const char *, int32_t, int32_t, const char *))dlsym(lbt, "lbt_forward");
    if (get_config == 0 || forward == 0) return;
    char ***libs = *get_config();
    if (libs == 0 || libs[0] == 0) return;
    /* copied: clearing frees the configuration the path was read from */
    static char path[4096];
    strncpy(path, *libs[0], sizeof(path) - 1);
    forward(path, 1, 0, 0);
    clobbers += 1;
}

int64_t cnlp_nmodels(void) { start_runtime(); return 0; }
int64_t cnlp_model_name(int64_t k, uint8_t *buf, int64_t cap) { start_runtime(); return -1; }
int64_t lazyrt_clobbers(void) { return clobbers; }

// ColladaConv harness: runs the converter's real command-line entry (ColladaConverter/main.cpp,
// compiled with main renamed to colladaconv_main) on the input as a .dae file:
//   ColladaConv in.dae -base <work> -type <model|anim> -dest <work>/out -overwriteMats
// FUZZ_COLLADA_TYPE selects "model" or "anim".
//
// State between inputs: none. LLVMFuzzerInitialize creates one private root (mkdtemp under
// $TMPDIR); <work> = <root>/w. Every input first deletes <work> recursively, recreates it with an
// empty out/, writes <work>/in.dae and runs the converter, so the files it reads and writes
// (out/in.geo, out/in.scene.xml, out/<material name>.material.xml, out/in.anim) never depend on an
// earlier input. -overwriteMats makes writeMaterials (converter.cpp:1286) write unconditionally
// instead of first probing whether the file already exists.
//
// The harness never chdir()s: -base and -dest are absolute, so the converter reads
// <work>/in.dae and every path it writes is <work>/out/... (_outPath + ..., converter.cpp:899,
// 1215, 1284, 1411). libFuzzer's cwd is untouched, so its crash/timeout artifacts land where the
// fuzzer (or Mayhem) expects them.
//
// Writes outside the work dir: writeMaterials builds its output path from the input's
// <material name=...> attribute unfiltered (converter.cpp:1284), so a name like "../../x" makes
// the converter write anywhere on the filesystem (path traversal, CWE-22, an upstream bug). While
// the converter runs, the fopen/fopen64 wrappers below (libc interposition only; the converter's
// code is unchanged) check every write-mode open whose path starts with <work>/ -- which is every
// converter write -- resolve its directory and abort() with a report when it is outside <work>,
// BEFORE the file is created. Opens whose directory does not exist go to libc unchanged (they fail
// with ENOENT). Any other open (libFuzzer's own corpus/artifact writes, also from its crash
// handler) passes straight through with no allocation and no realpath.
// main() returns 1 on bad input (no exit()), so this is an in-process target.
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <cstdint>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <dlfcn.h>
#include <ftw.h>
#include <limits.h>
#include <sys/stat.h>
#include <unistd.h>

int colladaconv_main(int argc, char **argv);

#ifndef FUZZ_COLLADA_TYPE
#error "define FUZZ_COLLADA_TYPE"
#endif

static char g_work[PATH_MAX];       // realpath of <root>/w
static size_t g_work_len = 0;
static volatile bool g_confine = false;  // true only while colladaconv_main runs

typedef FILE *(*fopen_fn)(const char *, const char *);

static void check_write_target(const char *path, const char *mode) {
    if (!g_confine || !path || !mode || !strpbrk(mode, "wa+")) return;
    // Only the converter's own output paths (all <work>/...); nothing else is touched.
    if (strncmp(path, g_work, g_work_len) != 0 || path[g_work_len] != '/') return;
    std::string p(path);
    std::string dir = p.substr(0, p.find_last_of('/'));
    char resolved[PATH_MAX];
    if (!realpath(dir.c_str(), resolved)) return;  // missing directory: libc's open fails too
    if (strncmp(resolved, g_work, g_work_len) == 0 &&
        (resolved[g_work_len] == '\0' || resolved[g_work_len] == '/'))
        return;
    g_confine = false;
    fprintf(stderr, "==ColladaConv path traversal: write-mode fopen(\"%s\", \"%s\") resolves to "
                    "directory %s, outside the output dir %s\n", path, mode, resolved, g_work);
    abort();
}

extern "C" FILE *fopen(const char *path, const char *mode) {
    static fopen_fn real = (fopen_fn)dlsym(RTLD_NEXT, "fopen");
    check_write_target(path, mode);
    return real(path, mode);
}

extern "C" FILE *fopen64(const char *path, const char *mode) {
    static fopen_fn real = (fopen_fn)dlsym(RTLD_NEXT, "fopen64");
    check_write_target(path, mode);
    return real(path, mode);
}

static int rm_entry(const char *p, const struct stat *, int, struct FTW *) { return remove(p); }

static std::string g_out, g_in;

extern "C" int LLVMFuzzerInitialize(int *, char ***) {
    const char *t = getenv("TMPDIR");
    std::string tmpl = std::string(t && *t ? t : "/tmp") + "/colladaconv-XXXXXX";
    if (!mkdtemp(&tmpl[0])) abort();
    char resolved[PATH_MAX];
    if (!realpath(tmpl.c_str(), resolved)) abort();
    std::string work = std::string(resolved) + "/w";
    if (work.size() >= sizeof g_work) abort();
    memcpy(g_work, work.c_str(), work.size() + 1);
    g_work_len = work.size();
    g_out = work + "/out";
    g_in = work + "/in.dae";
    return 0;
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    nftw(g_work, rm_entry, 16, FTW_DEPTH | FTW_PHYS);
    // The converter only creates subdirectories of -dest (utils.cpp createDirectories), not -dest
    // itself, so create out/ as a user of ColladaConv would; without it every write fails.
    if (mkdir(g_work, 0700) != 0 || mkdir(g_out.c_str(), 0700) != 0) abort();
    FILE *f = fopen(g_in.c_str(), "wb");
    if (!f) abort();
    if (size && fwrite(data, 1, size, f) != size) abort();
    fclose(f);
    std::string work(g_work), out(g_out);
    char a0[] = "ColladaConv", a1[] = "in.dae", a2[] = "-base", a4[] = "-type",
         a5[] = FUZZ_COLLADA_TYPE, a6[] = "-dest", a8[] = "-overwriteMats";
    char *argv[] = { a0, a1, a2, &work[0], a4, a5, a6, &out[0], a8, nullptr };
    g_confine = true;
    colladaconv_main(9, argv);
    g_confine = false;
    return 0;
}

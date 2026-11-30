#!/usr/bin/env bash
# mayhem/build.sh — build Horde3D's fuzz harnesses and its unit-test suite.
#
# Horde3D's CMake build requires an OpenGL backend (FIND_PACKAGE(OpenGL REQUIRED)) even when only the
# headless Null backend is wanted, so this compiles the same source lists by hand with the Null
# backend only (config.h generated from upstream's config.h.in with H3D_USE_NULL, the CMake
# configuration upstream's unit tests use). RAPIDXML_NO_EXCEPTIONS is turned OFF (an upstream CMake
# option): with it ON every malformed XML resource calls abort() by design.
#
# Outputs:
#   /mayhem/load_<type>, /mayhem/colladaconv_<model|anim>   libFuzzer targets (ASan+UBSan, DWARF 3)
#   /mayhem/<target>-standalone                              run-once reproducers
#   mayhem/build/test/H3DUnitTests                           upstream Catch unit tests (normal flags)
# Everything intermediate lives in mayhem/build/ (gitignored by upstream's `build/` rule).
set -euo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
: "${AR:=ar}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"
S="$SRC/Horde3D/Source"
B="$SRC/mayhem/build"
mkdir -p "$B/gen"

# Generated headers (what CMake's configure_file would produce for a Null-only build, no extensions).
sed -e 's|^#cmakedefine H3D_USE_NULL$|#define H3D_USE_NULL|' -e 's|^#cmakedefine .*$||' \
    "$S/Horde3DEngine/config.h.in" > "$B/gen/config.h.tmp"
cmp -s "$B/gen/config.h.tmp" "$B/gen/config.h" || mv "$B/gen/config.h.tmp" "$B/gen/config.h"
rm -f "$B/gen/config.h.tmp"
: > "$B/gen/egExtensions_auto_include.h"
: > "$B/gen/egExtensions_auto_install.h"

ENGINE_SRCS=()
for f in "$S"/Horde3DEngine/*.cpp; do
  case "$(basename "$f")" in
    egRendererBaseGL2.cpp|egRendererBaseGL4.cpp|egRendererBaseGLES3.cpp|utOpenGL.cpp|utOpenGLES3.cpp) ;;
    *) ENGINE_SRCS+=("$f") ;;
  esac
done
DEFS="-DCMAKE -DH3D_STATIC_LIBS"
INCS="-I$B/gen -I$S/Horde3DEngine -I$S/Shared -I$SRC/Horde3D/Bindings/C++ -I$S/Horde3DUtils"

# compile_all <objdir> <flags...> -- <sources...>: one object per source, in parallel.
compile_all() {
  local out="$1"; shift
  local flags=()
  while [ "$1" != "--" ]; do flags+=("$1"); shift; done; shift
  mkdir -p "$out"
  printf '%s\n' "$@" | xargs -P "$MAYHEM_JOBS" -I{} sh -c \
    'o="$0/$(basename "{}" .cpp).o"; exec "$@" -c "{}" -o "$o"' "$out" "$CXX" "${flags[@]}"
}

# 1) Sanitized engine + utils (the fuzzed code), DWARF 3.
FZ="$B/fuzz"
# Two UBSan checks are relaxed for the engine only (ASan and the rest of UBSan stay on and halting):
#  - enum: selecting the Null backend means passing 256 through the H3DRenderDevice::List /
#    RenderBackendType::List enums (egMain.cpp:113, egRenderer.cpp:359) — upstream's own test entry,
#    which trips the check inside h3dInit before any input is read.
#  - alignment: the binary .geo/.anim/texture readers load uint32/float fields straight from the file
#    buffer at unaligned offsets (utEndian.h:87, egTexture.cpp:310), so every real model/animation
#    file reports a misaligned load (benign on x86) and nothing deeper would ever be fuzzed.
ENGINE_RELAX=""
case " $SANITIZER_FLAGS " in *undefined*) ENGINE_RELAX="-fno-sanitize=enum,alignment" ;; esac
# SanCov on the project code itself (not only the harness TU), with or without sanitizers.
COV_FLAGS="-fsanitize=fuzzer-no-link"
FFLAGS=($SANITIZER_FLAGS $COV_FLAGS $ENGINE_RELAX $DEBUG_FLAGS -O1 $DEFS $INCS)
FUZZ_SRCS=(); for f in "${ENGINE_SRCS[@]}"; do [ "$(basename "$f")" = utImage.cpp ] || FUZZ_SRCS+=("$f"); done
compile_all "$FZ/engine" "${FFLAGS[@]}" -- "${FUZZ_SRCS[@]}"
# utImage.cpp is the bundled stb_image 2.15; its JPEG decoder left-shifts negative coefficients
# (utImage.cpp:1610, `dc << j->succ_low`; later stb_image releases multiply instead), which fires on
# ordinary JPEG files. shift-base is relaxed for this one file only.
IMG_RELAX=""
case " $SANITIZER_FLAGS " in *undefined*) IMG_RELAX="-fno-sanitize=shift-base" ;; esac
$CXX "${FFLAGS[@]}" $IMG_RELAX -c "$S/Horde3DEngine/utImage.cpp" -o "$FZ/engine/utImage.o"
rm -f "$FZ/libHorde3D.a"; "$AR" rcs "$FZ/libHorde3D.a" "$FZ"/engine/*.o

$CXX $SANITIZER_FLAGS $DEBUG_FLAGS -c "$SRC/mayhem/lsan_off.cc" -o "$FZ/lsan_off.o"
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$FZ/standalone_main.o"

link_both() {  # link_both <name> <objs/libs...>
  local name="$1"; shift
  $CXX $SANITIZER_FLAGS $DEBUG_FLAGS $LIB_FUZZING_ENGINE "$@" "$FZ/lsan_off.o" -ldl -lpthread -o "$SRC/$name"
  $CXX $SANITIZER_FLAGS $COV_FLAGS $DEBUG_FLAGS "$FZ/standalone_main.o" "$@" "$FZ/lsan_off.o" -ldl -lpthread \
      -o "$SRC/$name-standalone"
}

# Resource types: H3DResTypes::List values (Bindings/C++/Horde3D.h).
for spec in scenegraph:1 geometry:2 animation:3 material:4 shader:6 texture:7 particle:8 pipeline:9; do
  name="${spec%%:*}"; type="${spec##*:}"
  $CXX "${FFLAGS[@]}" -DFUZZ_RES_TYPE="$type" -c "$SRC/mayhem/harnesses/fuzz_resource.cpp" \
      -o "$FZ/fuzz_resource_$name.o"
  link_both "load_$name" "$FZ/fuzz_resource_$name.o" "$FZ/libHorde3D.a"
done

# 2) ColladaConv (standalone converter, no engine), sanitized; its main() renamed for the harness.
CC_SRCS=("$S"/ColladaConverter/converter.cpp "$S"/ColladaConverter/daeMain.cpp \
         "$S"/ColladaConverter/optimizer.cpp "$S"/ColladaConverter/utils.cpp)
CFLAGS_CC=($SANITIZER_FLAGS $COV_FLAGS $DEBUG_FLAGS -O1 -I$S/Shared)
compile_all "$FZ/collada" "${CFLAGS_CC[@]}" -- "${CC_SRCS[@]}"
$CXX "${CFLAGS_CC[@]}" -Dmain=colladaconv_main -c "$S/ColladaConverter/main.cpp" -o "$FZ/collada_main.o"
for t in model anim; do
  $CXX "${CFLAGS_CC[@]}" -DFUZZ_COLLADA_TYPE="\"$t\"" -c "$SRC/mayhem/harnesses/fuzz_colladaconv.cpp" \
      -o "$FZ/fuzz_colladaconv_$t.o"
  link_both "colladaconv_$t" "$FZ/fuzz_colladaconv_$t.o" "$FZ/collada_main.o" "$FZ"/collada/*.o
done

# 3) Upstream unit tests (Horde3D/Tests, Catch) against a separate, normally-built engine + utils.
TS="$B/test"
TFLAGS=(-O1 $COVERAGE_FLAGS $DEFS $INCS -I$SRC/Horde3D/Tests -I$SRC/Horde3D/Source/Horde3DUtils)
compile_all "$TS/engine" "${TFLAGS[@]}" -- "${ENGINE_SRCS[@]}" "$S/Horde3DUtils/main.cpp"
mv -f "$TS/engine/main.o" "$TS/h3dutils.o"
compile_all "$TS/unit" "${TFLAGS[@]}" -- "$SRC"/Horde3D/Tests/unit/*.cpp "$SRC/Horde3D/Tests/main.cpp"
$CXX $COVERAGE_FLAGS "$TS"/unit/*.o "$TS/h3dutils.o" "$TS"/engine/*.o -ldl -lpthread -o "$TS/H3DUnitTests"

ls -l "$SRC"/load_* "$SRC"/colladaconv_* "$TS/H3DUnitTests"

// Horde3D resource-loader harness, built once per resource type (-DFUZZ_RES_TYPE=<H3DResTypes::List>).
//
// Feeds the input to the engine's public C API exactly as an application loading a resource file:
// h3dAddResource(type) + h3dLoadResource(res, data, size). For a SceneGraph resource the node XML is
// only interpreted when the graph is instantiated, so the harness also calls h3dAddNodes.
// The engine runs headless on the Null render backend (device 256, used by upstream's own unit tests).
//
// State kept across inputs: none. The engine is initialised (h3dInit) and torn down (h3dRelease)
// around every input, as upstream's own unit tests do per case (Tests/unit/test_h3dutils.cpp).
// Keeping one engine alive was not safe: TextureResource::release() does not skip the shared static
// defTex3DObject, so a failed volume (depth > 1) texture destroys it and a later input destroys it
// again (assert at egRendererBase.h:153), i.e. a crash that needed two inputs. With a fresh engine per
// input that bug surfaces within the one input that triggers it (at h3dRelease's
// TextureResource::releaseFunc), so every crash reproduces from its own input.
#include <cstdint>
#include <cstddef>
#include <cstdlib>
#include <vector>
#include "Horde3D.h"

#ifndef FUZZ_RES_TYPE
#error "define FUZZ_RES_TYPE"
#endif

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size > 0x7fffffff) return -1;               // h3dLoadResource takes an int size
    int flags = 0;
#if FUZZ_RES_TYPE == 7  // Texture: the load flags are part of the API input; take them from byte 0
    if (size < 1) return -1;
    static const int kFlags[4] = { 0, H3DResFlags::NoTexMipmaps, H3DResFlags::TexCubemap,
                                   H3DResFlags::TexSRGB };
    flags = kFlags[data[0] & 3];
    data++; size--;
#endif
    // The resource data in its own heap buffer, as an application loading a file would pass it
    // (and without the 1-byte offset the texture flags byte would otherwise leave).
    std::vector<char> buf(data, data + size);
    if (!h3dInit((H3DRenderDevice::List)256)) abort();   // Null backend (egRenderer.cpp)
    h3dSetOption(H3DOptions::MaxLogLevel, 0);            // quiet log
    H3DRes res = h3dAddResource((H3DResTypes::List)FUZZ_RES_TYPE, "fuzz", flags);
    if (res == 0) abort();
    bool ok = h3dLoadResource(res, buf.empty() ? nullptr : buf.data(), (int)size);
#if FUZZ_RES_TYPE == 1  // SceneGraph: node attribute parsing happens on instantiation
    if (ok) {
        H3DNode n = h3dAddNodes(H3DRootNode, res);
        if (n != 0) h3dRemoveNode(n);
    }
#else
    (void)ok;
#endif
    h3dRemoveResource(res);
    h3dReleaseUnusedResources();
    h3dRelease();
    return 0;
}

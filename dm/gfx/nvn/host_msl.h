// The host's own Metal shaders (dm/gfx/msl/<name>.metal), compiled into the host when it is built (dm/gfx/tools/host_msl.py). host_msl_lib loads one by name from the
// metallib the build made: no compile at run time, so the Metal performance HUD counts none and no thread waits for the compiler. A library the build could not compile
// (no Metal toolchain) is compiled from its source, through comp when there is one, else the device, with a [RED] line. Libraries are made once per device and name
#pragma once
#import <Metal/Metal.h>

id<MTLLibrary> host_msl_lib(id<MTLDevice> dev, id<MTL4Compiler> comp, const char *name, NSError **e);
// A host library compiled from source the host carries itself (the SMAA present passes, nvn_mtl.m), cached by device and name like host_msl_lib's: compiled once, through
// comp when there is one, else the device. A compile failure is logged and reported in *e; the caller keeps its non-shader path (no [RED] here: the caller decides)
id<MTLLibrary> host_msl_lib_source(id<MTLDevice> dev, id<MTL4Compiler> comp, const char *name, const char *src, NSError **e);

//
//  porting.h
//  scrcpy
//
//  Created by Ethan on 2022/6/2.
//

#ifndef porting_h
#define porting_h

#include <OpenGLES/gltypes.h>
#include <OpenGLES/ES3/gl.h>

typedef GLfloat GLdouble;
typedef double GLclampd;

#include <SDL3/SDL_opengl_glext.h>

// Define NDEBUG will define assert -> (void)0, see assert.h
// This will prevent to_fixed_point_16 crashed
#define NDEBUG  1

// Because conflicted function name with adb, rename it
#define adb_connect(...)    adb_connect__(__VA_ARGS__)

// scrcpy's util/vecdeque.h and util/vector.h call reallocarray() directly.
// glibc and the macOS SDK declare it, but the iOS SDK does not, and clang 16+
// turns the resulting implicit declaration into a hard error. Route every
// call through an overflow-checked inline fallback instead.
#include <stdlib.h>
#include <stdint.h>

static inline void *
sc_porting_reallocarray(void *ptr, size_t nmemb, size_t size) {
    if (nmemb && size > SIZE_MAX / nmemb) {
        return NULL;
    }
    return realloc(ptr, nmemb * size);
}

#define reallocarray sc_porting_reallocarray

#endif /* porting_h */

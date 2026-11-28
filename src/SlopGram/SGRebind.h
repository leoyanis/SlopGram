#import <Foundation/Foundation.h>

// Rewrites calls to system C functions made from images inside the app bundle (the fishhook
// technique): a stock iPhone won't let us patch code, but each image calls system functions
// through a table of pointers we can rewrite. Originals should come from dlsym, so lazy binding
// can never undo a rewrite.

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    const char *name;     // without the leading underscore, e.g. "SecItemAdd"
    void *replacement;
} SGRebinding;

// Applies to every image already loaded and every one loaded later. Can be called more than once.
void SGRebindSymbols(const SGRebinding *rebindings, size_t count);

#ifdef __cplusplus
}
#endif

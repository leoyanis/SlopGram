#import "SGRebind.h"
#import <dlfcn.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#include <string.h>

#define SG_MAX_REBINDINGS 32

static SGRebinding SGAll[SG_MAX_REBINDINGS];
static size_t SGAllCount = 0;
static BOOL SGRegistered = NO;

static void SGRebindSection(const struct section_64 *section, intptr_t slide, const struct nlist_64 *symtab,
                            const char *strtab, const uint32_t *indirect) {
    const uint32_t *indices = indirect + section->reserved1;
    void **slots = (void **)((uintptr_t)slide + section->addr);
    size_t count = section->size / sizeof(void *);

    for (size_t i = 0; i < count; i++) {
        uint32_t index = indices[i];
        if (index & (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS)) continue;
        const char *name = strtab + symtab[index].n_un.n_strx;
        if (name[0] != '_') continue;

        for (size_t r = 0; r < SGAllCount; r++) {
            if (strcmp(name + 1, SGAll[r].name) != 0) continue;
            if (slots[i] == SGAll[r].replacement) break;

            // __DATA_CONST is read-only once dyld is done with it
            vm_address_t page = (vm_address_t)&slots[i] & ~(vm_address_t)(vm_page_size - 1);
            kern_return_t kr = vm_protect(mach_task_self(), page, vm_page_size, false,
                                          VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
            if (kr == KERN_SUCCESS) {
                slots[i] = SGAll[r].replacement;
                if (strcmp(section->segname, "__DATA") != 0) {
                    vm_protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ);
                }
            }
            break;
        }
    }
}

static void SGRebindImage(const struct mach_header *mh, intptr_t slide) {
    // Only Instagram's own images (the app, its frameworks, this tweak), never the system's
    Dl_info info;
    if (!dladdr(mh, &info) || !info.dli_fname || !strstr(info.dli_fname, ".app/")) return;
    if (mh->magic != MH_MAGIC_64) return;
    const struct mach_header_64 *header = (const struct mach_header_64 *)mh;

    const struct segment_command_64 *linkedit = NULL;
    const struct symtab_command *symtabCmd = NULL;
    const struct dysymtab_command *dysymtabCmd = NULL;

    uintptr_t cursor = (uintptr_t)header + sizeof(*header);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmd == LC_SEGMENT_64 && strcmp(((const struct segment_command_64 *)lc)->segname, SEG_LINKEDIT) == 0) {
            linkedit = (const struct segment_command_64 *)lc;
        } else if (lc->cmd == LC_SYMTAB) {
            symtabCmd = (const struct symtab_command *)lc;
        } else if (lc->cmd == LC_DYSYMTAB) {
            dysymtabCmd = (const struct dysymtab_command *)lc;
        }
        cursor += lc->cmdsize;
    }
    if (!linkedit || !symtabCmd || !dysymtabCmd || !dysymtabCmd->nindirectsyms) return;

    uintptr_t base = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
    const struct nlist_64 *symtab = (const struct nlist_64 *)(base + symtabCmd->symoff);
    const char *strtab = (const char *)(base + symtabCmd->stroff);
    const uint32_t *indirect = (const uint32_t *)(base + dysymtabCmd->indirectsymoff);

    cursor = (uintptr_t)header + sizeof(*header);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cursor;
        cursor += lc->cmdsize;
        if (lc->cmd != LC_SEGMENT_64) continue;
        const struct segment_command_64 *segment = (const struct segment_command_64 *)lc;
        // arm64 only: __AUTH_CONST holds signed pointers on arm64e, which Instagram doesn't ship
        if (strcmp(segment->segname, "__DATA") != 0 && strcmp(segment->segname, "__DATA_CONST") != 0) continue;

        const struct section_64 *sections = (const struct section_64 *)(segment + 1);
        for (uint32_t s = 0; s < segment->nsects; s++) {
            uint32_t type = sections[s].flags & SECTION_TYPE;
            if (type == S_LAZY_SYMBOL_POINTERS || type == S_NON_LAZY_SYMBOL_POINTERS) {
                SGRebindSection(&sections[s], slide, symtab, strtab, indirect);
            }
        }
    }
}

void SGRebindSymbols(const SGRebinding *rebindings, size_t count) {
    @synchronized ([NSObject class]) {
        for (size_t i = 0; i < count && SGAllCount < SG_MAX_REBINDINGS; i++) {
            SGAll[SGAllCount++] = rebindings[i];
        }
        if (!SGRegistered) {
            // Also called right away for every image already loaded
            SGRegistered = YES;
            _dyld_register_func_for_add_image(SGRebindImage);
        } else {
            for (uint32_t i = 0; i < _dyld_image_count(); i++) {
                SGRebindImage(_dyld_get_image_header(i), _dyld_get_image_vmaddr_slide(i));
            }
        }
    }
}

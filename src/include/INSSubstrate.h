// insulation-extras | substrate 桥
// 本机 ld 不接受 -undefined dynamic_lookup，dylib 内不能留未定义符号，
// 因此不用 -lsubstrate，全部运行时 dlsym（AGENTS.md 约定）。
#pragma once

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach/vm_region.h>
#include <dlfcn.h>
#include <string.h>
#include <ptrauth.h>

static inline BOOL INSPathIsAppContainer(const char *path) {
    if (!path) return YES;
    if (strstr(path, "/.jbroot-") != NULL) return NO;
    return strstr(path, "/var/containers/Bundle/Application/") != NULL ||
           strstr(path, "/private/var/containers/Bundle/Application/") != NULL ||
           strstr(path, ".app/") != NULL;
}

static inline void *INSTrustedSubstrateSymbol(const char *name) {
    if (!name) return NULL;
    static const char *const candidates[] = {
        "/usr/lib/libellekit.dylib",
        "/usr/lib/libsubstrate.dylib",
        "/usr/lib/libhooker.dylib",
        "/usr/lib/libblackjack.dylib",
        "/usr/lib/TweakInject/ElleKit.dylib",
        NULL
    };
    for (size_t i = 0; candidates[i]; i++) {
        void *handle = dlopen(candidates[i], RTLD_LAZY | RTLD_NOLOAD);
        if (!handle) continue;
        void *symbol = dlsym(handle, name);
        Dl_info info;
        if (symbol && dladdr(symbol, &info) && !INSPathIsAppContainer(info.dli_fname)) return symbol;
    }

    // ElleKit on this device is loaded as libinjector.dylib under an
    // ellekit directory, so do not rely only on fixed filesystem paths.
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *path = _dyld_get_image_name(i);
        if (!path || INSPathIsAppContainer(path)) continue;
        if (!strstr(path, "/ellekit/") && !strstr(path, "libellekit") &&
            !strstr(path, "libinjector") && !strstr(path, "libhooker") &&
            !strstr(path, "libblackjack") && !strstr(path, "systemhook") &&
            !strstr(path, "libsubstrate")) continue;
        void *handle = dlopen(path, RTLD_LAZY | RTLD_NOLOAD);
        void *symbol = handle ? dlsym(handle, name) : NULL;
        Dl_info info;
        if (symbol && dladdr(symbol, &info) && !INSPathIsAppContainer(info.dli_fname)) return symbol;
    }

    // Fallback only if the default resolver's provider is outside an app container.
    void *symbol = dlsym(RTLD_DEFAULT, name);
    Dl_info info;
    if (symbol && dladdr(symbol, &info) && !INSPathIsAppContainer(info.dli_fname)) return symbol;
    return NULL;
}

typedef void (*INSMSHookFunctionFn)(void *symbol, void *replacement, void **result);
typedef void (*INSMSHookMessageExFn)(Class cls, SEL selector, IMP replacement, IMP *result);

static inline INSMSHookFunctionFn INSHookFunctionFn(void) {
    static INSMSHookFunctionFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (INSMSHookFunctionFn)INSTrustedSubstrateSymbol("MSHookFunction"); });
    return fn;
}

static inline INSMSHookMessageExFn INSHookMessageExFn(void) {
    static INSMSHookMessageExFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (INSMSHookMessageExFn)INSTrustedSubstrateSymbol("MSHookMessageEx"); });
    return fn;
}

// 在已加载镜像里找符号：
//   1) MSGetImageByName + MSFindSymbol —— 与 Hello 120Hz 原版同一路径。QuartzCore 里
//      那批 CA:: C++ 符号是「本地符号」，不在 dlsym 的导出表里，也不在镜像自己的
//      LC_SYMTAB 里（共享缓存把它们放在缓存的 localSymbols 表），只有 ellekit/substrate
//      的 MSFindSymbol 能取到。
//   2) dlsym 兜底（普通导出符号）。
//   3) LC_SYMTAB 扫描兜底（非共享缓存镜像）。
typedef void *(*INSMSGetImageFn)(const char *path);
typedef void *(*INSMSFindSymbolFn)(void *image, const char *name);

static inline INSMSGetImageFn INSGetImageFn(void) {
    static INSMSGetImageFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (INSMSGetImageFn)INSTrustedSubstrateSymbol("MSGetImageByName"); });
    return fn;
}

static inline INSMSFindSymbolFn INSFindSymbolFn(void) {
    static INSMSFindSymbolFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (INSMSFindSymbolFn)INSTrustedSubstrateSymbol("MSFindSymbol"); });
    return fn;
}

// MSGetImageByName 也不便宜（要枚举镜像），按路径缓存上一次的结果。
static inline void *INSSubstrateImage(const char *imagePath) {
    static const char *cachedPath = NULL;
    static void *cachedImage = NULL;
    if (!imagePath) return NULL;
    if (cachedPath && strcmp(cachedPath, imagePath) == 0) return cachedImage;
    INSMSGetImageFn getImage = INSGetImageFn();
    if (!getImage) return NULL;
    void *image = getImage(imagePath);
    if (image) { cachedPath = imagePath; cachedImage = image; }
    return image;
}

// 共享缓存里的镜像（QuartzCore 就是）不能直接 header + symoff 取符号表：
// 缓存的 __LINKEDIT 是一段独立映射，偏移要走「文件偏移 0 的虚拟地址」换算，
// 否则读到空洞（SIGSEGV）。__LINKEDIT 段给出 vmaddr 与 fileoff，两者之差就是那个基址：
//   地址 = (slide + linkedit.vmaddr - linkedit.fileoff) + 文件偏移
// 普通 dylib 用同一公式也对（其基址就是镜像加载地址）。
static inline const uint8_t *INSImageFileOffsetBase(const struct mach_header_64 *header, intptr_t slide) {
    const struct load_command *command =
        (const struct load_command *)((const uint8_t *)header + sizeof(struct mach_header_64));
    for (uint32_t c = 0; c < header->ncmds; c++) {
        if (command->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
            if (segment->filesize && strcmp(segment->segname, SEG_LINKEDIT) == 0) {
                return (const uint8_t *)(uintptr_t)(slide + segment->vmaddr - segment->fileoff);
            }
        }
        command = (const struct load_command *)((const uint8_t *)command + command->cmdsize);
    }
    return (const uint8_t *)(uintptr_t)slide;
}

// 扫描前先确认这段地址真的映射着（共享缓存的符号表在别的映射里，
// 一旦算错就是整进程 SIGSEGV，所以必须问内核而不是赌）。
static inline bool INSAddressIsMapped(const void *address, size_t length) {
    if (!address || !length) return false;
    vm_address_t region = (vm_address_t)(uintptr_t)address;
    vm_size_t regionSize = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t result = vm_region_64(mach_task_self(), &region, &regionSize, VM_REGION_BASIC_INFO_64,
                                        (vm_region_info_t)&info, &count, &object);
    if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
    if (result != KERN_SUCCESS) return false;
    if (region > (vm_address_t)(uintptr_t)address) return false;
    return (uint64_t)(region + regionSize) >= (uint64_t)(uintptr_t)address + length;
}

// 遍历一个镜像符号表里的函数符号；只用于诊断，遍历量有上限。
typedef void (*INSSymbolVisitorFn)(const char *imagePath, const char *name, void *address, void *context);

static inline size_t INSScanImageSymbols(const struct mach_header_64 *header, intptr_t slide,
                                         const char *imagePath, uint32_t limit,
                                         INSSymbolVisitorFn visitor, void *context) {
    if (!header || header->magic != MH_MAGIC_64) return 0;
    const struct symtab_command *symtab = NULL;
    const struct load_command *command =
        (const struct load_command *)((const uint8_t *)header + sizeof(struct mach_header_64));
    for (uint32_t c = 0; c < header->ncmds; c++) {
        if (command->cmd == LC_SYMTAB) { symtab = (const struct symtab_command *)command; break; }
        command = (const struct load_command *)((const uint8_t *)command + command->cmdsize);
    }
    if (!symtab || !symtab->nsyms) return 0;
    const uint8_t *base = INSImageFileOffsetBase(header, slide);
    const struct nlist_64 *symbols = (const struct nlist_64 *)(base + symtab->symoff);
    const char *strings = (const char *)(base + symtab->stroff);
    // 两张表各自要整段映射着才敢读（共享缓存的符号表不在镜像 __TEXT 里）。
    if (!INSAddressIsMapped(symbols, (size_t)symtab->nsyms * sizeof(struct nlist_64)) ||
        !INSAddressIsMapped(strings, symtab->strsize)) return 0;
    size_t visited = 0;
    for (uint32_t s = 0; s < symtab->nsyms && visited < limit; s++) {
        if (!(symbols[s].n_type & N_SECT) || (symbols[s].n_type & N_STAB)) continue;
        if (!symbols[s].n_un.n_strx || !symbols[s].n_value) continue;
        if (symbols[s].n_un.n_strx >= symtab->strsize) continue;
        const char *candidate = strings + symbols[s].n_un.n_strx;
        if (!candidate[0]) continue;
        visited++;
        visitor(imagePath, candidate, (void *)(uintptr_t)((intptr_t)symbols[s].n_value + slide), context);
    }
    return visited;
}

static inline void *INSFindImageSymbol(const char *imagePath, const char *symbolName) {
    if (!imagePath || !symbolName) return NULL;

    INSMSFindSymbolFn findSymbol = INSFindSymbolFn();
    if (findSymbol) {
        void *image = INSSubstrateImage(imagePath);
        if (image) {
            void *symbol = findSymbol(image, symbolName);
            if (symbol) return symbol;
        }
    }

    void *handle = dlopen(imagePath, RTLD_LAZY | RTLD_NOLOAD);
    if (!handle) handle = dlopen(imagePath, RTLD_LAZY);
    if (handle) {
        void *symbol = dlsym(handle, symbolName);
        if (symbol) return symbol;
    }

    // Shared-cache images keep local symbols outside the image's own LC_SYMTAB
    // mapping. Reading symoff/stroff from the image header is unsafe on some
    // iOS releases and can fault during dyld initialization. MSFindSymbol is
    // the only supported resolver for those symbols; otherwise degrade cleanly.
    return NULL;
}

static inline BOOL INSAddressIsExecutable(const void *address) {
    if (!address) return NO;
    Dl_info info;
    void *raw = ptrauth_strip((void *)address, ptrauth_key_function_pointer);
    if (!dladdr(raw, &info) || !info.dli_fname) return NO;
    return strstr(info.dli_fname, "QuartzCore.framework/QuartzCore") != NULL;
}

// 注入 C/C++ 函数；substrate 缺失或地址不可执行时静默降级。
static inline BOOL INSHookSymbol(const char *imagePath, const char *symbolName,
                                 void *replacement, void **original) {
    INSMSHookFunctionFn hook = INSHookFunctionFn();
    if (!hook || !replacement) return NO;
    void *symbol = INSFindImageSymbol(imagePath, symbolName);
    if (!INSAddressIsExecutable(symbol)) return NO;
    void *previous = NULL;
    hook(symbol, replacement, &previous);
    if (!INSAddressIsExecutable(previous)) return NO;
    if (original) *original = previous;
    return YES;
}

// ObjC 实例方法。
// 走确定性路径：类自己实现了就 method_setImplementation，只继承的则 class_addMethod
// 覆盖（从父类取原始 IMP），不再依赖 ellekit 的 MSHookMessageEx。
// 原因：MSHookMessageEx 对「不存在的选择器」是添加上去、对继承来的方法要处理父类，
// 这两种情况返回值语义不确定，装上没装上没法判断；method_* 系列是确定的。
static inline BOOL INSHookInstanceMethod(Class cls, SEL selector, IMP replacement, IMP *original) {
    if (!cls || !selector || !replacement) return NO;
    Method own = class_getInstanceMethod(cls, selector);
    if (!own) return NO;  // 类里根本没有这个选择器：不凭空造方法

    // 方法定义在祖先类上时，直接 setImplementation 会污染父类（影响所有子类），
    // 因此只有确认是「本类自己实现的」才原地替换。
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    BOOL ownImplementation = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(list[i]) == selector) { ownImplementation = YES; break; }
    }
    free(list);

    IMP previous = NULL;
    if (ownImplementation) {
        previous = method_setImplementation(own, replacement);
    } else {
        const char *types = method_getTypeEncoding(own);
        previous = class_getMethodImplementation(cls, selector);
        if (!class_addMethod(cls, selector, replacement, types)) return NO;
    }
    if (!previous || previous == replacement) return NO;
    if (original) *original = previous;
    return YES;
}

static inline BOOL INSHookClassMethod(Class cls, SEL selector, IMP replacement, IMP *original) {
    if (!cls || !selector || !replacement) return NO;
    Class meta = object_getClass(cls);
    Method own = class_getClassMethod(cls, selector);
    if (!own) return NO;

    unsigned int count = 0;
    Method *list = class_copyMethodList(meta, &count);
    BOOL ownImplementation = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(list[i]) == selector) { ownImplementation = YES; break; }
    }
    free(list);

    IMP previous = NULL;
    if (ownImplementation) {
        previous = method_setImplementation(own, replacement);
    } else {
        const char *types = method_getTypeEncoding(own);
        previous = class_getMethodImplementation(meta, selector);
        if (!class_addMethod(meta, selector, replacement, types)) return NO;
    }
    if (!previous || previous == replacement) return NO;
    if (original) *original = previous;
    return YES;
}

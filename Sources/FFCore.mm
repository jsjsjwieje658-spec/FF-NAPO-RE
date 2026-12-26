#import "FFCore.h"
#import "FFOffsets.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <string.h>
#include <stdarg.h>

// ============================================================
// IL2CPP function pointers
// ============================================================
fn_il2cpp_domain_get              p_il2cpp_domain_get = NULL;
fn_il2cpp_domain_get_assemblies   p_il2cpp_domain_get_assemblies = NULL;
fn_il2cpp_assembly_get_image      p_il2cpp_assembly_get_image = NULL;
fn_il2cpp_class_from_name         p_il2cpp_class_from_name = NULL;
fn_il2cpp_class_get_field_from_name p_il2cpp_class_get_field_from_name = NULL;
fn_il2cpp_field_static_get_value  p_il2cpp_field_static_get_value = NULL;
fn_il2cpp_class_get_fields        p_il2cpp_class_get_fields = NULL;
fn_il2cpp_field_get_name          p_il2cpp_field_get_name = NULL;
fn_il2cpp_field_get_offset        p_il2cpp_field_get_offset = NULL;
fn_il2cpp_object_get_class        p_il2cpp_object_get_class = NULL;
fn_il2cpp_class_get_parent        p_il2cpp_class_get_parent = NULL;
fn_il2cpp_thread_attach           p_il2cpp_thread_attach = NULL;
fn_il2cpp_image_get_class_count   p_il2cpp_image_get_class_count = NULL;   // #289
fn_il2cpp_image_get_class         p_il2cpp_image_get_class = NULL;
fn_il2cpp_class_get_name          p_il2cpp_class_get_name = NULL;

static void *_il2cpp_handle = NULL;

// ============================================================
// INIT: resolve IL2CPP exports via dlsym
// ============================================================
BOOL FFIl2CppInit(void) {
    if (_il2cpp_handle) return YES;
    
    // Try loading GameAssembly / UnityFramework
    const char *candidates[] = {
        "/usr/lib/libil2cpp.so",           // Android
        "GameAssembly",                     // iOS (in-process)
        "UnityFramework",                   // iOS Unity
        NULL
    };
    
    for (int i = 0; candidates[i]; i++) {
        _il2cpp_handle = dlopen(candidates[i], RTLD_NOW | RTLD_NOLOAD);
        if (!_il2cpp_handle)
            _il2cpp_handle = dlopen(candidates[i], RTLD_NOW);
        if (_il2cpp_handle) break;
    }
    
    // Also try getting handle from already-loaded image
    if (!_il2cpp_handle) {
        uint32_t count = _dyld_image_count();
        for (uint32_t i = 0; i < count; i++) {
            const char *name = _dyld_get_image_name(i);
            if (name && (strstr(name, "GameAssembly") || strstr(name, "UnityFramework") ||
                         strstr(name, "libil2cpp"))) {
                // Get handle from image
                const struct mach_header *hdr = _dyld_get_image_header(i);
                _il2cpp_handle = (void *)hdr;
                break;
            }
        }
    }
    
    if (!_il2cpp_handle) {
        NSLog(@"[FFCore] IL2CPP handle not found!");
        return NO;
    }
    
    // Resolve all function pointers
    #define RESOLVE(name) p_##name = (fn_##name)dlsym(_il2cpp_handle, #name)
    RESOLVE(il2cpp_domain_get);
    RESOLVE(il2cpp_domain_get_assemblies);
    RESOLVE(il2cpp_assembly_get_image);
    RESOLVE(il2cpp_class_from_name);
    RESOLVE(il2cpp_class_get_field_from_name);
    RESOLVE(il2cpp_field_static_get_value);
    RESOLVE(il2cpp_class_get_fields);
    RESOLVE(il2cpp_field_get_name);
    RESOLVE(il2cpp_field_get_offset);
    RESOLVE(il2cpp_object_get_class);
    RESOLVE(il2cpp_class_get_parent);
    RESOLVE(il2cpp_thread_attach);
    RESOLVE(il2cpp_image_get_class_count);   // #289
    RESOLVE(il2cpp_image_get_class);
    RESOLVE(il2cpp_class_get_name);
    #undef RESOLVE
    
    // Verify critical functions
    if (!p_il2cpp_domain_get || !p_il2cpp_class_from_name ||
        !p_il2cpp_field_static_get_value) {
        NSLog(@"[FFCore] Critical IL2CPP functions missing!");
        return NO;
    }
    
    // Attach current thread to IL2CPP domain
    if (p_il2cpp_thread_attach && p_il2cpp_domain_get) {
        void *domain = p_il2cpp_domain_get();
        if (domain) p_il2cpp_thread_attach(domain);
    }
    
    NSLog(@"[FFCore] IL2CPP initialized OK");
    return YES;
}

// ============================================================
// FIND CLASS BY NAME
// ============================================================
void* FFClassByName(const char* className) {
    if (!p_il2cpp_domain_get || !p_il2cpp_domain_get_assemblies ||
        !p_il2cpp_assembly_get_image || !p_il2cpp_class_from_name)
        return NULL;
    
    void *domain = p_il2cpp_domain_get();
    if (!domain) return NULL;
    
    uint32_t count = 0;
    void *assemblies_raw = p_il2cpp_domain_get_assemblies(domain, &count);
    
    for (uint32_t i = 0; i < count; i++) {
        void *image = p_il2cpp_assembly_get_image(((void**)assemblies_raw)[i]);
        if (!image) continue;
        
        // Try with empty namespace first (global)
        void *klass = p_il2cpp_class_from_name(image, "", className);
        if (klass) return klass;
        
        // Try common namespaces
        // #113: FF classes live in COW*/GCommon (dump: UIBaseScene=GCommon,
        // UIInGameScene/GameFacade=COW, Player=COW.GamePlay) — the #112
        // roster chain died silently at FFClassByName("UIBaseScene").
        const char *namespaces[] = {"GCommon", "COW", "COW.GamePlay",
                                    "GameNamespace", "Assembly-CSharp", "", NULL};
        for (int j = 0; namespaces[j]; j++) {
            klass = p_il2cpp_class_from_name(image, namespaces[j], className);
            if (klass) return klass;
        }
    }
    
    return NULL;
}

// ============================================================
// GET STATIC FIELD VALUE
// ============================================================
uint64_t FFGetStaticField(void* klass, const char* fieldName) {
    if (!klass || !p_il2cpp_class_get_field_from_name ||
        !p_il2cpp_field_static_get_value)
        return 0;
    
    void *field = p_il2cpp_class_get_field_from_name(klass, fieldName);
    if (!field) return 0;
    
    uint64_t value = 0;
    p_il2cpp_field_static_get_value(field, &value);
    return value;
}

// ============================================================
// GET INSTANCE FIELD OFFSET
// ============================================================
uint32_t FFGetFieldOffset(void* klass, const char* fieldName) {
    if (!klass || !p_il2cpp_class_get_fields || !p_il2cpp_field_get_name ||
        !p_il2cpp_field_get_offset)
        return 0;
    
    void *iter = NULL;
    void *field;
    while ((field = p_il2cpp_class_get_fields(klass, &iter))) {
        const char *name = p_il2cpp_field_get_name(field);
        if (name && strcmp(name, fieldName) == 0) {
            return p_il2cpp_field_get_offset(field);
        }
    }
    
    // Also check parent classes
    if (p_il2cpp_class_get_parent) {
        void *parent = p_il2cpp_class_get_parent(klass);
        if (parent) return FFGetFieldOffset(parent, fieldName);
    }
    
    return 0;
}

// ============================================================
// READ IL2CPP STRING → NSString
// ============================================================
NSString* FFReadString(uint64_t strPtr) {
    if (!strPtr) return nil;
    
    // IL2CPP String: [klass(8)][monitor(8)][length(4)][chars(UTF-16)]
    int32_t length = *(volatile int32_t *)(strPtr + OFF_STRING_LENGTH);
    if (length <= 0 || length > 1024) return nil;
    
    unichar *chars = (unichar *)(strPtr + OFF_STRING_CHARS);
    return [[NSString alloc] initWithCharacters:chars length:length];
}

// ============================================================
// MODULE BASE
// ============================================================
uint64_t FFGetModuleBase(const char* moduleName) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        if (strstr(name, moduleName)) {
            const struct mach_header *hdr = _dyld_get_image_header(i);
            return (uint64_t)(uintptr_t)hdr;
        }
    }
    return 0;
}

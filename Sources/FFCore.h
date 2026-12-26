#pragma once
#import <Foundation/Foundation.h>
#include <stdint.h>

// ============================================================
// IL2CPP Runtime API — resolve classes/fields lúc runtime
// Không cần pattern scan, chỉ cần class name từ dump.cs
// ============================================================

// IL2CPP function pointers (resolved via dlsym)
typedef void* (*fn_il2cpp_domain_get)(void);
typedef void* (*fn_il2cpp_domain_get_assemblies)(void*, uint32_t*);
typedef void* (*fn_il2cpp_assembly_get_image)(void*);
typedef void* (*fn_il2cpp_class_from_name)(void*, const char*, const char*);
typedef void* (*fn_il2cpp_class_get_field_from_name)(void*, const char*);
typedef void  (*fn_il2cpp_field_static_get_value)(void*, void*);
typedef void* (*fn_il2cpp_class_get_methods)(void*, void**);
typedef const char* (*fn_il2cpp_method_get_name)(void*);
typedef void* (*fn_il2cpp_class_get_fields)(void*, void**);
typedef const char* (*fn_il2cpp_field_get_name)(void*);
typedef uint32_t (*fn_il2cpp_field_get_offset)(void*);
typedef void* (*fn_il2cpp_object_get_class)(void*);
typedef void* (*fn_il2cpp_class_get_parent)(void*);
typedef int (*fn_il2cpp_field_get_type)(void*);
typedef const char* (*fn_il2cpp_type_get_name)(void*);
typedef void (*fn_il2cpp_thread_attach)(void*);
typedef uint32_t (*fn_il2cpp_image_get_class_count)(void*);   // #289 class enumeration (recoil field hunt)
typedef void* (*fn_il2cpp_image_get_class)(void*, uint32_t);
typedef const char* (*fn_il2cpp_class_get_name)(void*);

// Resolved function pointers
extern fn_il2cpp_domain_get              p_il2cpp_domain_get;
extern fn_il2cpp_domain_get_assemblies   p_il2cpp_domain_get_assemblies;
extern fn_il2cpp_assembly_get_image      p_il2cpp_assembly_get_image;
extern fn_il2cpp_class_from_name         p_il2cpp_class_from_name;
extern fn_il2cpp_class_get_field_from_name p_il2cpp_class_get_field_from_name;
extern fn_il2cpp_field_static_get_value  p_il2cpp_field_static_get_value;
extern fn_il2cpp_class_get_fields        p_il2cpp_class_get_fields;
extern fn_il2cpp_field_get_name          p_il2cpp_field_get_name;
extern fn_il2cpp_field_get_offset        p_il2cpp_field_get_offset;
extern fn_il2cpp_object_get_class        p_il2cpp_object_get_class;
extern fn_il2cpp_class_get_parent        p_il2cpp_class_get_parent;
extern fn_il2cpp_thread_attach           p_il2cpp_thread_attach;
extern fn_il2cpp_image_get_class_count   p_il2cpp_image_get_class_count;   // #289
extern fn_il2cpp_image_get_class         p_il2cpp_image_get_class;
extern fn_il2cpp_class_get_name          p_il2cpp_class_get_name;

// Initialize: resolve all function pointers via dlsym
BOOL FFIl2CppInit(void);

// Find class by name across all assemblies
void* FFClassByName(const char* className);
void* FFClassByNameInImage(void* image, const char* className);

// Get static field value (singleton instance etc.)
uint64_t FFGetStaticField(void* klass, const char* fieldName);

// Get instance field offset from class
uint32_t FFGetFieldOffset(void* klass, const char* fieldName);

// ============================================================
// IN-PROCESS MEMORY READ (dylib injected → same process)
// ============================================================
static inline uint64_t FFRead64(uint64_t addr) {
    return *(volatile uint64_t *)addr;
}
static inline uint32_t FFRead32(uint64_t addr) {
    return *(volatile uint32_t *)addr;
}
static inline float FFReadF32(uint64_t addr) {
    return *(volatile float *)addr;
}
static inline BOOL FFReadBOOL(uint64_t addr) {
    return *(volatile uint8_t *)addr != 0;
}
static inline void FFReadBytes(uint64_t addr, void *buf, size_t len) {
    memcpy(buf, (const void *)addr, len);
}

// Read IL2CPP String → NSString
NSString* FFReadString(uint64_t strPtr);

// Pointer chain: base → [off1] → [off2] → ...
static inline uint64_t FFResolveChain(uint64_t base, ...) {
    va_list args;
    va_start(args, base);
    uint64_t addr = base;
    while (1) {
        uint64_t off = va_arg(args, uint64_t);
        if (off == 0) break;
        addr = FFRead64(addr + off);
        if (!addr) break;
    }
    va_end(args);
    return addr;
}

// ============================================================
// MODULE BASE
// ============================================================
uint64_t FFGetModuleBase(const char* moduleName);

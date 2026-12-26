#import "FMSwift.h"
#import <mach/mach.h>
#import <objc/runtime.h>

id swiftIvar(id object, const char *name) {
    Ivar ivar = class_getInstanceVariable([object class], name);
    return ivar ? object_getIvar(object, ivar) : nil;
}

const uint8_t *ivarAddress(id object, const char *name) {
    Ivar ivar = object ? class_getInstanceVariable(object_getClass(object), name) : NULL;
    return ivar ? (const uint8_t *)(__bridge void *)object + ivar_getOffset(ivar) : NULL;
}

// A Swift String's value, from its two words as the Swift ABI fixes them, or nil for a kind this doesn't read. A small one
// keeps up to 15 UTF-8 bytes inline (bit 61 of the second word, count in bits 56-59). A large one points to its storage,
// whose UTF-8 starts 32 bytes in (bit 60 of the first word, count in its low 48 bits), or (bit 62) to the NSString it was
// bridged from.
NSString *swiftString(const uint8_t *value) {
    uint64_t countAndFlags = *(const uint64_t *)value, object = *(const uint64_t *)(value + 8);
    if(object & (1ULL << 61))
        return [[NSString alloc] initWithBytes:value length:MIN((object >> 56) & 0xF, 15) encoding:NSUTF8StringEncoding];
    uintptr_t address = (uintptr_t)(object & 0x0FFFFFFFFFFFFFFFULL);
    if(address < FMLeastValidPointer)
        return nil;
    if(object & (1ULL << 62)) {
        id string = (__bridge id)(void *)address;
        return [string isKindOfClass:[NSString class]] ? [string copy] : nil;
    }
    NSUInteger count = (NSUInteger)(countAndFlags & 0xFFFFFFFFFFFFULL);
    if(!(countAndFlags & (1ULL << 60)) || count > 0x100000)
        return nil;
    return [[NSString alloc] initWithBytes:(const void *)(address + 32) length:count encoding:NSUTF8StringEncoding];
}

static BOOL isSwiftDictionaryStorage(Class cls) {
    for(; cls; cls = class_getSuperclass(cls)) {
        if(strstr(class_getName(cls), "RawDictionaryStorage"))
            return YES;
    }
    return NO;
}

static NSDictionary *readIntKeyedDictionary(const NSInteger *keys, void *const *values, const uint64_t *bitmap,
                                            NSInteger count, int8_t scale) {
    NSMutableDictionary<NSNumber *, id> *dictionary = [NSMutableDictionary dictionaryWithCapacity:count];
    for(NSUInteger bucket = 0; bucket < (1UL << scale) && dictionary.count < (NSUInteger)count; bucket++) {
        id element = (bitmap[bucket / 64] >> (bucket % 64)) & 1 ? (__bridge id)values[bucket] : nil;
        if(element)
            dictionary[@(keys[bucket])] = element;
    }
    return dictionary.count == (NSUInteger)count ? dictionary : nil;
}

// A Swift [Int: SomeClass] is one reference to storage laid out as the Swift ABI fixes it: the count at 16,
// log2 of the bucket count at 32, the keys and values at 48 and 56, and a bitmap of the buckets in use from 64.
id swiftIntKeyedObject(const uint8_t *value, NSInteger index, NSDictionary **neighbors) {
    if(neighbors)
        *neighbors = nil;
    uint64_t reference = *(const uint64_t *)value;
    // Bits 62 and 63 are an NSDictionary it was bridged from, which one built in Swift isn't
    if(reference < FMLeastValidPointer || reference >> 62)
        return nil;
    const uint8_t *storage = (const uint8_t *)(uintptr_t)reference;
    // Hold the storage only for this read, including the retain of the result.
    __attribute__((objc_precise_lifetime)) id owner = (__bridge id)(void *)storage;
    if(!isSwiftDictionaryStorage(object_getClass(owner)))
        return nil;
    NSInteger count = *(const NSInteger *)(storage + 16);
    int8_t scale = *(const int8_t *)(storage + 32);
    if(count <= 0 || scale < 0 || scale > 24 || count > (1L << scale))
        return nil;
    const NSInteger *keys = *(const NSInteger *const *)(storage + 48);
    void *const *values = *(void *const *const *)(storage + 56);
    const uint64_t *bitmap = (const uint64_t *)(storage + 64);
    if(!keys || !values)
        return nil;

    // Check for duplicate keys without boxing every index. Convert the whole map if a key falls outside
    // the bitset or the caller needs adjacent entries.
    uint64_t seen[16] = {0};
    void *match = NULL;
    NSInteger remaining = count;
    for(NSUInteger bucket = 0; bucket < (1UL << scale); bucket++) {
        if(!((bitmap[bucket / 64] >> (bucket % 64)) & 1))
            continue;
        NSInteger key = keys[bucket];
        if((NSUInteger)key >= sizeof(seen) * 8 || (neighbors && (index == key - 1 || index == key + 1))) {
            NSDictionary *dictionary = readIntKeyedDictionary(keys, values, bitmap, count, scale);
            if(neighbors)
                *neighbors = dictionary;
            return dictionary[@(index)];
        }
        uint64_t bit = 1ULL << (key % 64);
        if(!values[bucket] || (seen[key / 64] & bit))
            return nil;
        seen[key / 64] |= bit;
        if(key == index)
            match = values[bucket];
        if(--remaining == 0)
            return (__bridge id)match;
    }
    return nil;
}

// The vtable entry for the Swift method behind an ObjC method: the ObjC method is a thunk that calls it directly, so
// it's whichever of the thunk's calls is also in the vtable
void **swiftMethodEntry(Class cls, SEL selector) {
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    uint8_t *metadata = (uint8_t *)(__bridge void *)cls;
    // Swift class metadata: ObjC class data at 32 (bit 1 set for Swift), class size and address point at 56 and 60,
    // then the class's members (field offsets and the vtable) from 80
    if(!method || !(*(uintptr_t *)(metadata + 32) & 2))
        return NULL;
    uint32_t classSize = *(uint32_t *)(metadata + 56), addressPoint = *(uint32_t *)(metadata + 60);
    void **members = (void **)(metadata + 80);
    NSUInteger memberCount = classSize > addressPoint + 80 ? (classSize - addressPoint - 80) / sizeof(void *) : 0;

    const uint32_t *code = (const uint32_t *)method_getImplementation(method);
    for(int i = 0; i < 16 && code[i] != 0xD65F03C0; i++) { // up to ret
        if((code[i] & 0xFC000000) != 0x94000000) // bl
            continue;
        const uint32_t *target = code + i + ((int32_t)(code[i] << 6) >> 6);
        for(NSUInteger j = 0; j < memberCount; j++) {
            if(members[j] == target)
                return &members[j];
        }
    }
    return NULL;
}

BOOL replaceSwiftMethod(void **entry, void *replacement, void **original) {
    // Class metadata is writable data already; this only makes sure
    if(vm_protect(mach_task_self(), (vm_address_t)entry & ~(vm_address_t)vm_page_mask, vm_page_size, NO, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS)
        return NO;
    *original = *entry;
    *entry = replacement;
    return YES;
}

const void *relativeTarget(const int32_t *field, BOOL indirectable) {
    int32_t offset = *field;
    if(!offset)
        return NULL;
    const uint8_t *target = (const uint8_t *)field + (indirectable ? (offset & ~1) : offset);
    return indirectable && (offset & 1) ? *(const void *const *)target : target;
}

BOOL swiftClassTables(Class cls, const uint32_t **vtable, const uint32_t **overrides) {
    const uint8_t *metadata = (const uint8_t *)(__bridge void *)cls;
    if(!cls || !(*(const uintptr_t *)(metadata + 32) & 2))
        return NO;
    const uint8_t *descriptor = *(const uint8_t *const *)(metadata + 64);
    if(!descriptor)
        return NO;
    uint32_t flags = *(const uint32_t *)descriptor, classFlags = flags >> 16;
    // A class (kind 16) that isn't generic
    if((flags & 0x1F) != 16 || (flags & 0x80))
        return NO;
    // After the 44 bytes every class descriptor has: a resilient superclass, then how its metadata is initialized
    const uint8_t *tables = descriptor + 44 + (classFlags & 0x2000 ? 4 : 0) + ((classFlags & 3) == 1 ? 12 : (classFlags & 3) == 2 ? 4 : 0);
    *vtable = classFlags & 0x8000 ? (const uint32_t *)tables : NULL;
    if(*vtable)
        tables += 8 + (*vtable)[1] * sizeof(FMSwiftMethodDescriptor);
    *overrides = classFlags & 0x4000 ? (const uint32_t *)tables : NULL;
    return YES;
}

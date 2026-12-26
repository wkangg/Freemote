#import <Foundation/Foundation.h>

// Reads Swift values and class metadata in memory, laid out as the Swift ABI fixes them. Nothing here knows about a
// particular Twitch class, so whoever calls these checks that the class still looks as expected.

#pragma mark - Values

// Nothing is mapped below 4 GB in an arm64 app, so a Swift reference is never under this, and an Optional's nil (an extra
// inhabitant of a reference in it) always is
#define FMLeastValidPointer 0x100000000ULL

// The object in an ivar, or nil if there's no such ivar. Only for ivars that hold a class reference.
id swiftIvar(id object, const char *name);
// Where an ivar's value is stored in the object, or NULL: for Swift values that aren't objects
const uint8_t *ivarAddress(id object, const char *name);
// A Swift String's value, or nil for a kind this doesn't read
NSString *swiftString(const uint8_t *value);
// A Swift [Int: SomeClass] as an NSDictionary, or nil for a kind this doesn't read. The object holding the
// value keeps its last conversion for repeated lookups.
NSDictionary<NSNumber *, id> *swiftIntKeyedDictionary(const uint8_t *value, id container);

#pragma mark - Methods

// Parts of a Swift class descriptor (swift/ABI/Metadata.h). A relative pointer is an offset from its own address; an
// indirectable one with bit 0 set points to a pointer to the target.
typedef struct {
    uint32_t flags;
    int32_t impl;
} FMSwiftMethodDescriptor;

typedef struct {
    int32_t cls, method, impl;
} FMSwiftMethodOverride;

// What a relative pointer points to, or NULL
const void *relativeTarget(const int32_t *field, BOOL indirectable);
// A Swift class's vtable ({offset in words, entry count}, then that many method descriptors) and override table ({count},
// then that many overrides), each NULL if it has none. NO if it isn't a non-generic Swift class.
BOOL swiftClassTables(Class cls, const uint32_t **vtable, const uint32_t **overrides);
// The vtable entry for the Swift method behind an ObjC method, or NULL
void **swiftMethodEntry(Class cls, SEL selector);
// Puts a replacement in a vtable entry. NO, with nothing changed, if the entry can't be made writable.
BOOL replaceSwiftMethod(void **entry, void *replacement, void **original);

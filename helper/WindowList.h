#include <CoreGraphics/CoreGraphics.h>

// CGWindowListCreate is unavailable in Swift. Its CFArray stores integer IDs
// directly in pointer slots, so never bridge it to NSArray or retain its values.
static inline bool FocusWindowOrderMatches(const CGWindowID *_Nonnull ids, CFIndex count) {
    CFArrayRef current = CGWindowListCreate(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    if (!current) return false;
    bool same = CFArrayGetCount(current) == count;
    for (CFIndex i = 0; same && i < count; ++i) {
        same = (uintptr_t)CFArrayGetValueAtIndex(current, i) == ids[i];
    }
    CFRelease(current);
    return same;
}

static inline CFArrayRef _Nullable FocusCopyWindowDetails(const CGWindowID *_Nonnull ids, CFIndex count) CF_RETURNS_RETAINED {
    CFMutableArrayRef selected = CFArrayCreateMutable(NULL, count, NULL);
    for (CFIndex i = 0; i < count; ++i) {
        CFArrayAppendValue(selected, (const void *)(uintptr_t)ids[i]);
    }
    CFArrayRef details = CGWindowListCreateDescriptionFromArray(selected);
    CFRelease(selected);
    return details;
}

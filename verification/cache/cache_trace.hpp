#pragma once

#include <cstdint>

namespace prism {
struct Geometry {
    unsigned sets;
    unsigned ways;
    unsigned line_bytes;
};

// Addresses are byte addresses. Keep invalidations in order with requests.
// The enclosing trace identifies the hart and cache channel.
enum class EventKind : unsigned { Fetch, Load, Store, Drain, Invalidate, Flush };

struct CacheEvent {
    std::uint64_t cycle;
    EventKind kind;
    std::uint32_t address;
    bool miss;
    bool evicted;
    std::uint32_t victim_address;
};

struct CacheTrace {
    // TODO: Add storage for the ordered events of one cache.
    void record(const CacheEvent& event);
};
}

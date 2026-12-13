#pragma once

#include "cache_trace.hpp"

#include <optional>
#include <vector>

namespace prism {
// A missing next use means that the line never appears again in the trace.
struct Decision {
    std::uint64_t access;
    std::uint32_t requested_line;
    std::uint32_t actual_victim;
    std::uint32_t optimal_victim;
    std::optional<std::uint64_t> actual_next_use;
    std::optional<std::uint64_t> optimal_next_use;
};

struct CacheResult {
    std::uint64_t accesses;
    std::uint64_t misses;
    std::uint64_t optimal_misses;
    std::vector<Decision> examples;
};

std::optional<CacheResult> belady_opt(const CacheTrace& trace, Geometry geometry);
}

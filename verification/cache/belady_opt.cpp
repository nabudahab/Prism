#include "belady_opt.hpp"

std::optional<prism::CacheResult> prism::belady_opt(const CacheTrace& trace, Geometry geometry) {
    // TODO: Compare observed and optimal misses for the same references,
    // initial contents, set mapping, allocation rules and invalidations.
    (void)trace;
    (void)geometry;
    return std::nullopt;
}

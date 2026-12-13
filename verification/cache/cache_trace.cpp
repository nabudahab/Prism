#include "cache_trace.hpp"

void prism::CacheTrace::record(const CacheEvent& event) {
    // TODO: Retain each event for replay after the simulation completes.
    (void)event;
}

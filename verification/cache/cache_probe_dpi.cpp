#include "belady_opt.hpp"

#include <map>
#include <sstream>
#include <string>
#include <utility>

namespace {
struct Probe {
    prism::Geometry geometry;
    prism::CacheTrace trace;
};

using Key = std::pair<unsigned, unsigned>;
std::map<Key, Probe> probes;

std::string next_use(std::optional<std::uint64_t> index) {
    return index ? std::to_string(*index) : "null";
}
}

extern "C" void prism_cache_start(unsigned hart, unsigned channel, unsigned sets,
                                  unsigned ways, unsigned line_bytes) {
    probes[{hart, channel}] = {{sets, ways, line_bytes}, {}};
}

extern "C" void prism_cache_event(unsigned hart, unsigned channel, unsigned long long cycle,
                                  unsigned kind, unsigned address, unsigned miss,
                                  unsigned evicted, unsigned victim_address) {
    probes.at({hart, channel}).trace.record({cycle, static_cast<prism::EventKind>(kind),
                                            address, miss != 0, evicted != 0, victim_address});
}

// The DPI string must outlive the call. Publish only after every cache has
// seen its last event, so a trace needs no intermediate file.
extern "C" const char* prism_cache_finish() {
    static std::string report;
    std::ostringstream out;
    out << '[';
    bool first = true;
    for (const auto& [key, probe] : probes) {
        if (!first) {
            out << ',';
        }
        first = false;
        const auto result = prism::belady_opt(probe.trace, probe.geometry);
        out << "{\"hart\":" << key.first
            << ",\"channel\":\"" << (key.second ? "data" : "instruction") << "\"";
        if (!result) {
            out << ",\"status\":\"unavailable\"}";
            continue;
        }
        out << ",\"status\":\"complete\",\"accesses\":" << result->accesses
            << ",\"misses\":" << result->misses
            << ",\"optimal_misses\":" << result->optimal_misses << ",\"examples\":[";
        bool first_example = true;
        for (const auto& item : result->examples) {
            if (!first_example) {
                out << ',';
            }
            first_example = false;
            out << "{\"access\":" << item.access
                << ",\"requested_line\":" << item.requested_line
                << ",\"actual_victim\":" << item.actual_victim
                << ",\"optimal_victim\":" << item.optimal_victim
                << ",\"actual_next_use\":" << next_use(item.actual_next_use)
                << ",\"optimal_next_use\":" << next_use(item.optimal_next_use) << '}';
        }
        out << "]}";
    }
    out << ']';
    report = out.str();
    return report.c_str();
}

// Machine-mode Spike harts share zero-filled flat RAM and an optional read-only
// ROM, and start at --reset-pc (the RAM base by default). Commit logs supply GPR
// and memory effects. Capture PC and the instruction before a Spike step and
// pc_after afterwards. With --rtl-stdin, each step takes timing and device
// inputs from the corresponding RTL record, and several harts step in the RTL
// records' global retirement order; the streams then carry a hart column.
// Without --rtl-stdin, several harts run in turns, the trace contains only the
// CSV header, and only final RAM of race-free programs is comparable.
// CSV normalization follows datapath_report_pkg.vh and stream_compare.py.
#include <sys/syscall.h>
#include <riscv/processor.h>
#include <riscv/simif.h>
#include <riscv/mmu.h>
#include <algorithm>
#include <charconv>
#include <deque>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <iterator>
#include <limits>
#include <memory>
#include <numeric>
#include <optional>
#include <sstream>
#include <stdexcept>
#include <string_view>
#include <unordered_map>
#include <vector>

static constexpr uint32_t interrupt_bit = uint32_t{1} << 31;
static constexpr uint32_t software_interrupt_cause = interrupt_bit | IRQ_M_SOFT;
static constexpr uint32_t atomic_opcode = 0x2f;
static constexpr uint32_t lr_funct5 = 2;
static constexpr uint32_t sc_funct5 = 3;

static std::string hex(uint64_t value) {
    std::ostringstream text;
    text << "0x" << std::hex << value;
    return text.str();
}

struct retirement_record {
    uint64_t order = 0;
    uint32_t pc = 0;
    uint32_t instruction = 0;
    uint32_t pc_after = 0;
    uint32_t rd_write = 0;
    uint32_t rd = 0;
    uint32_t rd_value = 0;
    uint32_t memory_completed = 0;
    uint32_t memory_address = 0;
    uint32_t read_mask = 0;
    uint32_t write_mask = 0;
    uint32_t read_value = 0;
    uint32_t write_value = 0;
    uint32_t trap = 0;
    uint32_t cause = 0;
    uint32_t halt = 0;
    // The 17th CSV column, present only when several harts share the stream.
    uint32_t hart = 0;
    bool hart_column = false;

    template<class Record, class Visit>
    static void fields(Record& row, Visit visit) {
        visit(row.order, row.pc, row.instruction, row.pc_after, row.rd_write, row.rd,
              row.rd_value, row.memory_completed, row.memory_address, row.read_mask,
              row.write_mask, row.read_value, row.write_value, row.trap, row.cause, row.halt);
    }

    bool interrupt() const {
        return trap && (cause & interrupt_bit);
    }

    std::string location() const {
        if (hart_column) {
            return " at hart " + std::to_string(hart) + " order " + std::to_string(order);
        }
        return " at order " + std::to_string(order);
    }

    void write(std::ostream& trace) const {
        fields(*this, [&](auto first, auto... rest) {
            trace << std::hex << first;
            ((trace << ',' << rest), ...);
        });
        if (hart_column) {
            trace << ',' << hart;
        }
        trace << '\n';
    }

    // row is the record's position in the input, for diagnostics only.
    static retirement_record read(std::istream& input, bool hart_column, uint64_t row_index) {
        retirement_record row;
        row.hart_column = hart_column;
        std::string line;
        const std::string location = " at input record " + std::to_string(row_index);
        if (!std::getline(input, line)) {
            throw std::runtime_error("Missing RTL record" + location);
        }
        std::string_view remaining(line);
        const auto parse = [&](auto& value) {
            const size_t comma = remaining.find(',');
            const auto field = remaining.substr(0, comma);
            const auto [end, error] = std::from_chars(field.data(), field.data() + field.size(), value, 16);
            if (error != std::errc{} || end != field.data() + field.size()) {
                throw std::runtime_error("Invalid RTL record" + location);
            }
            remaining.remove_prefix(comma == remaining.npos ? remaining.size() : comma + 1);
        };
        fields(row, [&](auto&... values) { (parse(values), ...); });
        if (hart_column) {
            parse(row.hart);
        }
        if (!remaining.empty()) {
            throw std::runtime_error("Invalid RTL record" + location);
        }
        return row;
    }
};

static uint32_t byte_mask(uint32_t address, size_t size) {
    return ((1u << size) - 1u) << (address & 3);
}

// Expand a 4-bit byte-lane mask into the bits of those lanes.
static uint32_t lane_bits(uint32_t lanes) {
    uint32_t bits = 0;
    for (unsigned lane = 0; lane < 4; ++lane) {
        if (lanes & (1u << lane)) {
            bits |= 0xffu << (8 * lane);
        }
    }
    return bits;
}

class flat_machine final : public simif_t {
    const retirement_record* rtl = nullptr; // Validated record for the current Spike step.

    bool mmio_effect(reg_t address, size_t size, bool write) const {
        if (!rtl) {
            if (address >= mmio_base && address - mmio_base < mmio_bytes) {
                throw std::runtime_error("MMIO access requires an RTL input record");
            }
            return false;
        }
        // A rejected transaction has no memory effect. Let Spike raise its
        // access fault and compare the resulting trap like any other entry.
        if (rtl->trap) {
            return false;
        }
        const uint32_t mask = write ? rtl->write_mask : rtl->read_mask;
        if (!rtl->memory_completed || address != rtl->memory_address || size > 4 ||
            mask != byte_mask(address, size)) {
            throw std::runtime_error(std::string("MMIO ") + (write ? "store" : "load") +
                                     " has no matching RTL memory effect" + rtl->location());
        }
        return true;
    }

    static reg_t page_floor(reg_t address) {
        return address & ~(reg_t(PGSIZE) - 1);
    }

    static reg_t page_ceiling(reg_t address) {
        return (address + PGSIZE - 1) & ~(reg_t(PGSIZE) - 1);
    }

    static bool within(reg_t address, size_t count, reg_t start, size_t bytes) {
        return address >= start && count <= bytes && address - start <= bytes - count;
    }

public:
    cfg_t cfg;
    std::vector<char> ram;
    reg_t base;
    std::vector<char> rom;
    reg_t rom_base = 0;
    reg_t mmio_base = 0;
    reg_t mmio_bytes = 0;
    bool hart_column = false;
    std::map<size_t, processor_t*> harts;
    flat_machine(size_t bytes, const char* isa, reg_t start, size_t hart_count) : ram(bytes, 0), base(start) {
        cfg.isa = isa;
        cfg.priv = "m";
        cfg.hartids.resize(hart_count);
        std::iota(cfg.hartids.begin(), cfg.hartids.end(), size_t{0});
        // Spike describes physical regions in pages. Only the bytes in ram
        // belong to the simulated SoC, including any partial boundary pages.
        cfg.mem_layout = {mem_cfg_t(page_floor(base), page_ceiling(base + bytes) - page_floor(base))};
        debug_mmu = nullptr;
    }
    // ROM bytes are fetchable and readable; stores to them raise access faults.
    void install_rom(std::vector<char> image, reg_t start) {
        if (image.empty() || (start < base + ram.size() && base < start + image.size())) {
            throw std::runtime_error("ROM must be nonempty and outside RAM");
        }
        rom = std::move(image);
        rom_base = start;
        cfg.mem_layout.push_back(mem_cfg_t(page_floor(start), page_ceiling(start + rom.size()) - page_floor(start)));
        std::sort(cfg.mem_layout.begin(), cfg.mem_layout.end(),
                  [](const mem_cfg_t& a, const mem_cfg_t& b) { return a.get_base() < b.get_base(); });
    }
    bool contains(reg_t address, size_t count) const {
        return within(address, count, base, ram.size());
    }
    bool in_rom(reg_t address, size_t count) const {
        return !rom.empty() && within(address, count, rom_base, rom.size());
    }
    char* addr_to_mem(reg_t address) override {
        // Spike caches a direct pointer for the whole page. Route partial
        // pages and ROM through the checked byte callbacks, so RAM bounds hold
        // and ROM stores fault.
        if (contains(page_floor(address), PGSIZE)) {
            return ram.data() + (address - base);
        }
        return nullptr;
    }
    bool reservable(reg_t address) override { return contains(address, 1); }
    void set_rtl_record(const retirement_record* row) { rtl = row; }
    // Fetches come only from RAM and ROM; the RTL record carries no fetched bytes.
    bool mmio_fetch(reg_t address, size_t count, uint8_t* bytes) override {
        if (contains(address, count)) {
            std::copy_n(ram.data() + (address - base), count, bytes);
            return true;
        }
        if (in_rom(address, count)) {
            std::copy_n(rom.data() + (address - rom_base), count, bytes);
            return true;
        }
        return false;
    }
    // RAM bytes on a partial boundary page and ROM bytes arrive here as well as
    // device loads; only accesses outside RAM and ROM take their value from the
    // RTL record.
    bool mmio_load(reg_t address, size_t count, uint8_t* bytes) override {
        if (contains(address, count)) {
            std::copy_n(ram.data() + (address - base), count, bytes);
            return true;
        }
        if (in_rom(address, count)) {
            std::copy_n(rom.data() + (address - rom_base), count, bytes);
            return true;
        }
        if (!mmio_effect(address, count, false)) {
            return false;
        }
        for (size_t i = 0; i < count; ++i) {
            bytes[i] = rtl->read_value >> (8 * ((address & 3) + i));
        }
        return true;
    }
    bool mmio_store(reg_t address, size_t count, const uint8_t* bytes) override {
        if (contains(address, count)) {
            std::copy_n(bytes, count, ram.data() + (address - base));
            return true;
        }
        if (in_rom(address, count)) {
            return false;
        }
        return mmio_effect(address, count, true);
    }
    void proc_reset(unsigned) override {}
    const cfg_t& get_cfg() const override { return cfg; }
    const std::map<size_t, processor_t*>& get_harts() const override { return harts; }
    const char* get_symbol(uint64_t) override { return nullptr; }
    bool in_ram(uint32_t address, size_t size) const {
        return address >= base && uint64_t(address) - base + size <= ram.size();
    }
    bool readable(uint32_t address, size_t size) const {
        return in_ram(address, size) || in_rom(address, size);
    }
    uint32_t bytes(uint32_t a, unsigned count) const {
        const char* source = nullptr;
        if (in_ram(a, count)) {
            source = ram.data() + (a - base);
        }
        else if (in_rom(a, count)) {
            source = rom.data() + (a - rom_base);
        }
        else {
            throw std::runtime_error("Reference address outside RAM and ROM");
        }
        uint32_t v = 0;
        for (unsigned b = 0; b < count; ++b) {
            v |= uint32_t(uint8_t(source[b])) << (8*b);
        }
        return v;
    }
    uint32_t word(uint32_t a) const {
        return bytes(a, 4);
    }
    void set_word(uint32_t a, uint32_t value) {
        if (!in_ram(a, 4)) {
            throw std::runtime_error("Reference address outside RAM");
        }
        for (unsigned b = 0; b < 4; ++b) {
            ram[a - base + b] = char(value >> (8 * b));
        }
    }
    uint32_t instruction(uint32_t a, bool compressed) const {
        if (!readable(a, 2)) {
            return 0;
        }
        const uint32_t parcel = bytes(a, 2);
        if (compressed && (parcel & 3) != 3) {
            return parcel;
        }
        return readable(a, 4) ? bytes(a, 4) : 0;
    }
};

// The bench treats masked WFI as terminal retirement and reports PC+4 as
// the next PC without waiting for an interrupt.
static bool is_terminal_wfi(uint32_t instruction, const state_t& state, bool finish_on_wfi) {
    constexpr uint32_t wfi = 0x10500073; // wfi
    return finish_on_wfi && instruction == wfi && state.mie->read() == 0;
}

static bool reads_timing_csr(uint32_t instruction) {
    constexpr uint32_t system_opcode = 0x73;
    const uint32_t funct3 = (instruction >> 12) & 7;
    if ((instruction & 0x7f) != system_opcode || funct3 == 0 || funct3 == 4) {
        return false;
    }
    const uint32_t csr = instruction >> 20;
    return csr == CSR_CYCLE || csr == CSR_CYCLEH || csr == CSR_TIME || csr == CSR_TIMEH ||
        csr == CSR_MCYCLE || csr == CSR_MCYCLEH || csr == CSR_MIP ||
        (csr >= CSR_MHPMCOUNTER3 && csr <= CSR_MHPMCOUNTER31) ||
        (csr >= CSR_MHPMCOUNTER3H && csr <= CSR_MHPMCOUNTER31H) ||
        (csr >= CSR_HPMCOUNTER3 && csr <= CSR_HPMCOUNTER31) ||
        (csr >= CSR_HPMCOUNTER3H && csr <= CSR_HPMCOUNTER31H);
}

static uint32_t atomic_funct5(uint32_t instruction) {
    return (instruction >> 27) & 31;
}

static bool is_atomic(uint32_t instruction) {
    return (instruction & 0x7f) == atomic_opcode;
}

static bool is_sc(uint32_t instruction) {
    return is_atomic(instruction) && atomic_funct5(instruction) == sc_funct5;
}

static bool is_lr(uint32_t instruction) {
    return is_atomic(instruction) && atomic_funct5(instruction) == lr_funct5;
}

static bool is_amo(uint32_t instruction) {
    return is_atomic(instruction) && !is_lr(instruction) && !is_sc(instruction);
}

// RAM bytes that a relaxed load reads in place of Spike's newest value. The
// destructor restores the original word unless keep() hands the bytes to an
// AMO, whose write then replaces them.
class ram_patch {
    flat_machine* machine = nullptr;
    uint32_t address = 0;
    uint32_t original = 0;

public:
    ram_patch() = default;
    ram_patch(flat_machine& target, uint32_t word_address, uint32_t value)
        : machine(&target), address(word_address), original(target.word(word_address)) {
        target.set_word(word_address, value);
    }
    ram_patch(const ram_patch&) = delete;
    ram_patch& operator=(const ram_patch&) = delete;
    ~ram_patch() {
        if (machine) {
            machine->set_word(address, original);
        }
    }
    void keep() {
        machine = nullptr;
    }
};

// Several harts' RAM effects in RTL retirement order. A retired store can stay
// invisible to peers until its hart passes an ordering point, so a load may
// return any of a bounded history of each word's versions that coherence
// still allows. Each RAM store, AMO and successful SC adds a version tagged
// with its global record number. A hart's stores stay pending until an
// ordering point of that hart (FENCE, FENCE.I, AMO, LR, SC, MMIO access, trap
// entry or MRET) floors them, `slack` records later; the slack absorbs the
// skew between when a peer's access executes and when it retires. A version
// written while a peer's version of the same word is pending races it: their
// coherence order is unknown, so flooring either keeps both observable.
class visibility_model {
    static constexpr size_t no_hart = std::numeric_limits<size_t>::max();
    static constexpr size_t history_limit = 64; // versions kept per word

    struct version {
        uint64_t seq;        // global record number + 1; 0 is the initial image
        uint64_t race_floor; // oldest seq among the versions this one races; its own seq without a race
        size_t hart;
        uint32_t value;
        bool pending;        // retired but not yet floored
    };

    struct word_state {
        std::deque<version> versions;
        uint64_t floor = 0; // every hart observes versions from this seq on
        bool racy = false;
    };

    // A hart observes its own newest version and the version it last read, or a
    // version coherence may order after them.
    struct per_hart_word {
        uint64_t newest_own = 0;
        uint64_t last_read = 0;
    };

    struct floor_event {
        uint64_t effective; // record number at which the floor applies
        uint64_t cutoff;    // floor this hart's pending versions up to this seq
    };

    struct reservation {
        uint32_t word = 0;
        uint64_t read_seq = 0;
        bool valid = false;
    };

    flat_machine& machine;
    std::vector<char> image; // RAM before the first step: each word's initial version
    size_t hart_count;
    uint64_t slack;
    std::unordered_map<uint32_t, word_state> words;
    std::vector<std::unordered_map<uint32_t, per_hart_word>> hart_words;
    std::vector<std::deque<std::pair<uint64_t, uint32_t>>> pending;
    std::vector<std::deque<floor_event>> floors;
    std::vector<reservation> reservations;

    word_state& state(uint32_t word) {
        auto [entry, inserted] = words.try_emplace(word);
        if (inserted) {
            uint32_t initial = 0;
            for (unsigned b = 0; b < 4; ++b) {
                initial |= uint32_t(uint8_t(image[word - machine.base + b])) << (8 * b);
            }
            entry->second.versions.push_back({0, 0, no_hart, initial, false});
        }
        return entry->second;
    }

    uint64_t floor_for(size_t hart, uint32_t word, const word_state& history) {
        const auto& own = hart_words[hart][word];
        return std::max({history.floor, own.newest_own, own.last_read});
    }

    bool allowed(size_t hart, uint64_t floor, const version& candidate) const {
        return candidate.seq >= floor || (candidate.hart != hart && candidate.pending);
    }

    void floor_version(uint32_t word, uint64_t seq) {
        auto& history = words.at(word);
        uint64_t race_floor = seq;
        for (auto& candidate : history.versions) {
            if (candidate.seq == seq) {
                candidate.pending = false;
                race_floor = candidate.race_floor;
            }
        }
        history.floor = std::max(history.floor, race_floor);
    }

public:
    uint64_t relaxed_loads = 0;

    visibility_model(flat_machine& target, size_t harts, uint64_t visibility_slack)
        : machine(target), image(target.ram), hart_count(harts), slack(visibility_slack), hart_words(harts),
          pending(harts), floors(harts), reservations(harts) {}

    // Apply ordering points whose slack has elapsed before record row_index.
    void begin_record(uint64_t row_index) {
        for (size_t hart = 0; hart < hart_count; ++hart) {
            while (!floors[hart].empty() && floors[hart].front().effective <= row_index) {
                const uint64_t cutoff = floors[hart].front().cutoff;
                floors[hart].pop_front();
                while (!pending[hart].empty() && pending[hart].front().first <= cutoff) {
                    floor_version(pending[hart].front().second, pending[hart].front().first);
                    pending[hart].pop_front();
                }
            }
        }
    }

    // Check the RTL record's RAM read against the versions this hart may
    // observe. Returns a patch holding the RTL bytes when they differ from
    // Spike's newest value; the step then reads them.
    ram_patch check_read(size_t hart, const retirement_record& rtl, mmu_t& mmu) {
        const uint32_t insn = rtl.instruction;
        const uint32_t word = rtl.memory_address & ~3u;
        if (rtl.trap || !rtl.memory_completed || !machine.in_ram(word, 4)) {
            return {};
        }
        if (is_sc(insn)) {
            check_sc(hart, rtl, mmu, word);
            return {};
        }
        if (!rtl.read_mask) {
            return {};
        }
        auto& history = state(word);
        const uint32_t bits = lane_bits(rtl.read_mask);
        const uint32_t observed = rtl.read_value & bits;
        const uint64_t floor = floor_for(hart, word, history);
        const version* match = nullptr;
        for (const auto& candidate : history.versions) {
            if (allowed(hart, floor, candidate) && (candidate.value & bits) == observed) {
                match = &candidate;
                break;
            }
        }
        if (!match) {
            std::ostringstream error;
            error << "RTL read of " << hex(rtl.memory_address) << " returns " << hex(observed)
                  << ", which hart " << hart << " cannot observe" << rtl.location() << "; allowed values:";
            for (const auto& candidate : history.versions) {
                if (allowed(hart, floor, candidate)) {
                    error << ' ' << hex(candidate.value & bits);
                }
            }
            throw std::runtime_error(error.str());
        }
        auto& own = hart_words[hart][word];
        own.last_read = std::max(own.last_read, match->race_floor);
        if (is_lr(insn)) {
            reservations[hart] = {word, match->seq, true};
        }
        const uint32_t current = machine.word(word);
        if ((current & bits) == observed) {
            return {};
        }
        ++relaxed_loads;
        return ram_patch(machine, word, (current & ~bits) | observed);
    }

    // A failed RTL SC is always legal, so Spike fails it too. A successful
    // one needs Spike's reservation and no peer version that floored after
    // the LR's read.
    void check_sc(size_t hart, const retirement_record& rtl, mmu_t& mmu, uint32_t word) {
        const auto held = reservations[hart];
        reservations[hart].valid = false;
        if (!rtl.write_mask) {
            mmu.yield_load_reservation();
            return;
        }
        if ((rtl.memory_address & 3) || !mmu.check_load_reservation(rtl.memory_address, 4)) {
            throw std::runtime_error("RTL SC succeeds without a Spike reservation" + rtl.location());
        }
        if (!held.valid || held.word != word) {
            return;
        }
        // A version racing the one the LR read may precede it in coherence order.
        for (const auto& candidate : state(word).versions) {
            if (candidate.hart != hart && candidate.race_floor > held.read_seq && !candidate.pending) {
                throw std::runtime_error("RTL SC succeeds after hart " + std::to_string(candidate.hart) +
                                         "'s store to " + hex(word) + " became visible" + rtl.location());
            }
        }
    }

    // Record the retired row's RAM write and ordering effect.
    void retire(size_t hart, const retirement_record& row, uint64_t row_index) {
        const uint64_t seq = row_index + 1;
        const uint32_t word = row.memory_address & ~3u;
        const bool in_ram = machine.in_ram(word, 4);
        const bool mmio = row.memory_completed && !in_ram && !machine.in_rom(word, 4);
        const uint32_t insn = row.instruction;
        const bool ordering = row.trap || (insn & 0x7f) == 0x0f || is_atomic(insn) ||
            insn == 0x30200073 || mmio; // 0x0f: FENCE/FENCE.I; mret
        if (!row.trap && row.write_mask && in_ram) {
            auto& history = state(word);
            uint64_t race_floor = seq;
            for (const auto& candidate : history.versions) {
                if (candidate.hart != hart && candidate.pending) {
                    history.racy = true;
                    race_floor = std::min(race_floor, candidate.race_floor);
                }
            }
            history.versions.push_back({seq, race_floor, hart, machine.word(word), true});
            if (history.versions.size() > history_limit) {
                history.versions.pop_front();
            }
            hart_words[hart][word].newest_own = race_floor;
            pending[hart].emplace_back(seq, word);
        }
        if (ordering) {
            floors[hart].push_back({row_index + slack, seq});
        }
    }

    size_t racy_words() const {
        return std::count_if(words.begin(), words.end(), [](const auto& entry) { return entry.second.racy; });
    }

    // One line per RAM word: 1 where the final value depends on visibility timing.
    void write_racy(std::ostream& output) const {
        for (uint32_t offset = 0; offset < machine.ram.size(); offset += 4) {
            const auto entry = words.find(uint32_t(machine.base + offset));
            output << (entry != words.end() && entry->second.racy ? '1' : '0') << '\n';
        }
    }
};

// msip_set and msip_clear register addresses of the interrupt controller.
// Stores to them maintain the pending software interrupt bits that every
// RTL software interrupt entry must match. An MMIO store retires after its
// write completes, so the woken hart's entry may come first: the set must
// then retire within `slack` records, and it wakes only that entry.
struct software_interrupts {
    uint32_t set_address = 0;
    uint32_t clear_address = 0;
    uint32_t pending = 0;
    uint64_t slack = 0;
    std::vector<std::optional<retirement_record>> awaiting; // per hart: entry still owed a set
    std::vector<uint64_t> deadline;                         // record number by which the set must retire

    void check(const retirement_record& rtl, uint64_t row_index) {
        if (awaiting.size() <= rtl.hart) {
            awaiting.resize(rtl.hart + 1);
            deadline.resize(rtl.hart + 1);
        }
        for (size_t hart = 0; hart < awaiting.size(); ++hart) {
            if (awaiting[hart] && row_index > deadline[hart]) {
                throw std::runtime_error("Software interrupt without a matching MSIP set" + awaiting[hart]->location());
            }
        }
        if (!rtl.trap || rtl.cause != software_interrupt_cause || rtl.hart >= 32 || ((pending >> rtl.hart) & 1)) {
            return;
        }
        if (awaiting[rtl.hart]) {
            throw std::runtime_error("Software interrupt without a matching MSIP set" + awaiting[rtl.hart]->location());
        }
        awaiting[rtl.hart] = rtl;
        deadline[rtl.hart] = row_index + slack;
    }

    void retire(const retirement_record& row) {
        if (row.trap || !row.memory_completed || !row.write_mask) {
            return;
        }
        uint32_t bits = row.write_value & lane_bits(row.write_mask);
        if ((row.memory_address & ~3u) == set_address) {
            for (size_t hart = 0; hart < awaiting.size(); ++hart) {
                if (awaiting[hart] && ((bits >> hart) & 1)) {
                    awaiting[hart].reset();
                    bits &= ~(uint32_t{1} << hart);
                }
            }
            pending |= bits;
        }
        else if ((row.memory_address & ~3u) == clear_address) {
            pending &= ~bits;
        }
    }

    void finish() const {
        for (const auto& entry : awaiting) {
            if (entry) {
                throw std::runtime_error("Software interrupt without a matching MSIP set" + entry->location());
            }
        }
    }
};

struct hart_context {
    processor_t* hart = nullptr;
    size_t id = 0;
    uint64_t order = 0;
    bool compressed = false;
    bool halted = false;
};

static void enable_counters(processor_t& hart) {
    hart.enable_log_commits();
    auto* state = hart.get_state();
    // Prism's machine cores expose these aliases even on profiles that do
    // not select all of Zicntr. Preserve the profile's time CSR availability.
    if (!hart.extension_enabled(EXT_ZICNTR)) {
        for (const auto& [alias, machine_csr] : {std::pair{CSR_CYCLE, CSR_MCYCLE},
                                                std::pair{CSR_CYCLEH, CSR_MCYCLEH},
                                                std::pair{CSR_INSTRET, CSR_MINSTRET},
                                                std::pair{CSR_INSTRETH, CSR_MINSTRETH}}) {
            state->csrmap[alias] = std::make_shared<counter_proxy_csr_t>(
                &hart, alias, state->csrmap.at(machine_csr));
        }
    }
}

// Step one hart once and return its record. rtl, when present, is the RTL
// record of the same hart and order; its PC and encoding must match before
// any of its values reach Spike.
static retirement_record step_one(flat_machine& machine, hart_context& context, const retirement_record* rtl,
                                  bool finish_on_wfi, visibility_model* model) {
    auto& hart = *context.hart;
    auto* state = hart.get_state();
    retirement_record row;
    row.order = context.order;
    row.hart = context.id;
    row.hart_column = machine.hart_column;
    row.pc = state->pc;
    const bool inject_irq = rtl && rtl->interrupt();
    row.instruction = inject_irq ? 0 : machine.instruction(row.pc, context.compressed);
    if (rtl && (rtl->pc != row.pc || rtl->instruction != row.instruction)) {
        std::ostringstream error;
        error << "RTL PC or instruction differs before Spike step" << row.location() << std::hex
              << ": RTL pc=0x" << rtl->pc << " instruction=0x" << rtl->instruction
              << ", Spike pc=0x" << row.pc << " instruction=0x" << row.instruction;
        throw std::runtime_error(error.str());
    }
    row.halt = !inject_irq && is_terminal_wfi(row.instruction, *state, finish_on_wfi);
    if (row.halt) {
        row.pc_after = row.pc + 4;
        return row;
    }
    if (!rtl && hart.is_waiting_for_interrupt()) {
        throw std::runtime_error("Resuming WFI requires an RTL input record" + row.location());
    }
    state->log_reg_write.clear();
    state->log_mem_read.clear();
    state->log_mem_write.clear();
    const auto insn = row.instruction;
    const uint32_t atomic_address = state->XPR[(insn >> 15) & 31];
    const bool amo = is_amo(insn);
    // A relaxed read's bytes stay in RAM for this step only.
    ram_patch relaxed = model && rtl ? model->check_read(context.id, *rtl, *hart.get_mmu()) : ram_patch{};
    // An AMO's read log carries no value, and RAM after the step holds
    // its written value, so keep the word it reads.
    uint32_t amo_old = 0;
    if (amo && machine.in_ram(atomic_address, 4)) {
        amo_old = machine.word(atomic_address & ~3u);
    }
    reg_t pending_bit = 0;
    if (inject_irq) {
        const uint32_t code = rtl->cause & ~interrupt_bit;
        if (code >= 32) {
            throw std::runtime_error("Invalid RV32 interrupt cause" + row.location());
        }
        pending_bit = reg_t{1} << code;
        state->mip->backdoor_write_with_mask(pending_bit, pending_bit);
    }
    machine.set_rtl_record(rtl);
    hart.step(1);
    machine.set_rtl_record(nullptr);
    if (inject_irq) {
        state->mip->backdoor_write_with_mask(pending_bit, 0);
    }
    row.pc_after = state->pc;
    // Spike logs both CSR writes at entry, even if their values match
    // the previous entry. A CSR instruction writes at most one of them.
    row.trap = state->log_reg_write.count((CSR_MEPC << 4) | 4) &&
        state->log_reg_write.count((CSR_MCAUSE << 4) | 4);
    if (inject_irq && !row.trap) {
        throw std::runtime_error("Spike did not take the RTL interrupt" + row.location());
    }
    if (row.trap) {
        row.pc = state->mepc->read();
        row.cause = state->mcause->read();
        if (row.interrupt()) {
            row.instruction = 0;
        }
        if (state->mtvec->read() == 0) {
            throw std::runtime_error("Spike trapped at PC " + std::to_string(row.pc) + row.location());
        }
        return row;
    }
    // Select integer-register commit entries, ignoring x0 and CSR logs.
    // CSR writes therefore are not compared directly by this format.
    for (const auto& [id, result] : state->log_reg_write) {
        if ((id & 15) == 0 && (id >> 4) != 0) {
            row.rd_write = 1;
            row.rd = id >> 4;
            row.rd_value = result.v[0];
        }
    }
    if (row.rd_write && reads_timing_csr(insn)) {
        if (!rtl) {
            throw std::runtime_error("Timing-dependent CSR read requires an RTL input record" + row.location());
        }
        if (!rtl->rd_write || rtl->rd != row.rd) {
            throw std::runtime_error("Timing-dependent CSR read has no matching RTL destination" + row.location());
        }
        row.rd_value = rtl->rd_value;
        state->XPR.write(row.rd, static_cast<int32_t>(row.rd_value));
    }
    // Normalize touched bytes into a naturally aligned 32-bit word.
    // Preserve the unaligned byte address separately; raw memory bytes
    // differ from sign-extended load results recorded in the GPR field.
    if (!state->log_mem_read.empty()) {
        const auto& op = state->log_mem_read.front();
        row.memory_address = std::get<0>(op);
        const auto size = std::get<2>(op);
        const auto lane = row.memory_address & 3;
        const uint32_t mask = size == 4 ? 0xffffffffu : ((1u << (8 * size)) - 1u);
        row.read_mask = byte_mask(row.memory_address, size);
        if (machine.readable(row.memory_address, size)) {
            row.read_value = amo ? amo_old : machine.bytes(row.memory_address, size) << (8 * lane);
        }
        else {
            row.read_value = rtl->read_value & (mask << (8 * lane));
        }
        row.memory_completed = true;
    }
    if (!state->log_mem_write.empty()) {
        const auto& op = state->log_mem_write.front();
        row.memory_address = std::get<0>(op);
        const auto size = std::get<2>(op);
        row.write_mask = byte_mask(row.memory_address, size);
        const uint32_t mask = size == 4 ? 0xffffffffu : ((1u << (8*size)) - 1u);
        row.write_value = (uint32_t(std::get<1>(op)) & mask) << (8*(row.memory_address & 3));
        row.memory_completed = true;
    }
    // Failed SC still completes an access, without writing memory.
    if (is_sc(insn)) {
        row.memory_completed = true;
        row.memory_address = atomic_address;
    }
    // The AMO's write already replaced the relaxed bytes it read.
    if (amo) {
        relaxed.keep();
    }
    return row;
}

static bool run_single_hart(flat_machine& machine, hart_context& context, std::ofstream& trace,
                            uint64_t limit, bool finish_on_wfi) {
    for (; context.order < limit; ++context.order) {
        const auto row = step_one(machine, context, nullptr, finish_on_wfi, nullptr);
        row.write(trace);
        if (row.trap || (context.order & 31) == 31) {
            trace.flush();
        }
        if (row.halt) {
            return true;
        }
    }
    return false;
}

// Step the hart that each RTL record names, in the records' order. Harts keep
// their reservations across switches: the visibility model decides each SC.
static bool run_in_rtl_order(flat_machine& machine, std::vector<hart_context>& contexts, std::ofstream& trace,
                             uint64_t limit, bool finish_on_wfi, std::istream& input, visibility_model* model,
                             software_interrupts* software) {
    size_t running = contexts.size();
    for (uint64_t row_index = 0; running != 0; ++row_index) {
        if (row_index >= limit) {
            return false;
        }
        const auto rtl = retirement_record::read(input, machine.hart_column, row_index);
        if (rtl.hart >= contexts.size()) {
            throw std::runtime_error("RTL record names hart " + std::to_string(rtl.hart) + " of " +
                                     std::to_string(contexts.size()) + rtl.location());
        }
        auto& context = contexts[rtl.hart];
        if (rtl.order != context.order) {
            throw std::runtime_error("Invalid RTL record" + rtl.location() + "; expected order " +
                                     std::to_string(context.order));
        }
        if (context.halted) {
            throw std::runtime_error("RTL record follows the hart's halt record" + rtl.location());
        }
        if (software) {
            software->check(rtl, row_index);
        }
        if (model) {
            model->begin_record(row_index);
        }
        const auto row = step_one(machine, context, &rtl, finish_on_wfi, model);
        if (model) {
            model->retire(context.id, row, row_index);
        }
        if (software) {
            software->retire(row);
        }
        row.write(trace);
        if (row.trap || (row_index & 31) == 31) {
            trace.flush();
        }
        ++context.order;
        if (row.halt) {
            context.halted = true;
            --running;
        }
    }
    if (software) {
        software->finish();
    }
    return true;
}

static bool run_multiple_harts(flat_machine& machine, std::vector<hart_context>& contexts,
                               uint64_t limit, bool finish_on_wfi) {
    // Give each hart up to 64 steps per turn so peers get a chance to release
    // spin loops within a small fraction of the instruction budget.
    constexpr uint64_t steps_per_turn = 64;
    size_t remaining = contexts.size();
    uint64_t steps = 0;
    while (steps < limit && remaining != 0) {
        for (auto& context : contexts) {
            if (steps >= limit) {
                break;
            }
            if (context.halted) {
                continue;
            }
            auto& hart = *context.hart;
            const auto& state = *hart.get_state();
            const uint64_t end = steps + std::min(steps_per_turn, limit - steps);
            while (steps < end) {
                ++steps;
                if (is_terminal_wfi(machine.instruction(state.pc, context.compressed), state, finish_on_wfi)) {
                    context.halted = true;
                    --remaining;
                    break;
                }
                hart.step(1);
            }
            // Follow sim_t's switch rule so an SC across a hart switch fails.
            hart.get_mmu()->yield_load_reservation();
        }
    }
    return remaining == 0;
}

static reg_t number(std::string_view text, const char* option) {
    const std::string value(text);
    size_t end = 0;
    reg_t result = 0;
    try {
        result = std::stoull(value, &end, 0);
    }
    catch (const std::exception&) {
        end = std::string::npos;
    }
    if (value.empty() || end != value.size()) {
        throw std::runtime_error(std::string("Invalid number in ") + option);
    }
    return result;
}

// Split text at its last `count` colons, keeping colons in the first part.
static std::vector<std::string_view> split_tail(std::string_view text, size_t count, const char* option) {
    std::vector<std::string_view> parts(count + 1);
    for (size_t index = count; index > 0; --index) {
        const size_t colon = text.rfind(':');
        if (colon == text.npos) {
            throw std::runtime_error(std::string("Expected ") + option);
        }
        parts[index] = text.substr(colon + 1);
        text = text.substr(0, colon);
    }
    parts[0] = text;
    return parts;
}

struct options {
    bool rtl_input = false;
    std::optional<std::pair<reg_t, reg_t>> mmio_window;
    std::string rom_path;
    reg_t rom_base = 0;
    reg_t rom_bytes = 0;
    std::optional<reg_t> reset_pc;
    std::optional<software_interrupts> software;
    std::string model_summary;
    std::string racy_words;
    std::optional<uint64_t> visibility_slack;

    static options parse(int argc, char** argv, int first) {
        options result;
        for (int index = first; index < argc; ++index) {
            const std::string_view option(argv[index]);
            const auto value = [&](std::string_view name) {
                return option.substr(name.size());
            };
            if (option == "--rtl-stdin") {
                result.rtl_input = true;
            }
            else if (option.starts_with("--mmio-window=")) {
                const auto parts = split_tail(value("--mmio-window="), 1, "--mmio-window=base:bytes");
                result.mmio_window = {number(parts[0], "--mmio-window"), number(parts[1], "--mmio-window")};
            }
            else if (option.starts_with("--rom=")) {
                const auto parts = split_tail(value("--rom="), 2, "--rom=path:base:bytes");
                result.rom_path = parts[0];
                result.rom_base = number(parts[1], "--rom");
                result.rom_bytes = number(parts[2], "--rom");
            }
            else if (option.starts_with("--reset-pc=")) {
                result.reset_pc = number(value("--reset-pc="), "--reset-pc");
            }
            else if (option.starts_with("--software-interrupt=")) {
                const auto parts = split_tail(value("--software-interrupt="), 1, "--software-interrupt=set:clear");
                software_interrupts registers;
                registers.set_address = number(parts[0], "--software-interrupt");
                registers.clear_address = number(parts[1], "--software-interrupt");
                result.software = registers;
            }
            else if (option.starts_with("--model-summary=")) {
                result.model_summary = value("--model-summary=");
            }
            else if (option.starts_with("--racy-words=")) {
                result.racy_words = value("--racy-words=");
            }
            else if (option.starts_with("--visibility-slack=")) {
                result.visibility_slack = number(value("--visibility-slack="), "--visibility-slack");
            }
            else {
                throw std::runtime_error("Unknown option " + std::string(option));
            }
        }
        return result;
    }
};

int main(int argc, char** argv) try {
    if (argc < 6) {
        throw std::runtime_error("usage: spike_reference image.bin trace.csv memory.hex max_instructions "
                                 "memory_bytes [isa [base [finish_on_wfi [hart_count [--rtl-stdin] "
                                 "[--mmio-window=base:bytes] [--rom=path:base:bytes] [--reset-pc=address] "
                                 "[--software-interrupt=set:clear] [--model-summary=path] "
                                 "[--racy-words=path] [--visibility-slack=records]]]]]]");
    }
    int positional = 6;
    while (positional < argc && positional < 10 && !std::string_view(argv[positional]).starts_with("--")) {
        ++positional;
    }
    const auto selected = options::parse(argc, argv, positional);
    const auto limit = std::stoull(argv[4]);
    const auto hart_count = positional > 9 ? std::stoull(argv[9]) : 1;
    if (hart_count == 0 || hart_count > 32) {
        throw std::runtime_error("Invalid reference hart count");
    }
    flat_machine machine(std::stoull(argv[5]), positional > 6 ? argv[6] : "rv32i_zicsr_zalrsc",
                         positional > 7 ? std::stoull(argv[7]) : 0, hart_count);
    machine.hart_column = selected.rtl_input && hart_count > 1;
    // RTL decides when WFI wakes and supplies the next interrupt boundary.
    if (selected.rtl_input) {
        machine.cfg.wfi_as_nop = true;
    }
    if (selected.mmio_window) {
        machine.mmio_base = selected.mmio_window->first;
        machine.mmio_bytes = selected.mmio_window->second;
    }
    const bool finish_on_wfi = positional > 8 && std::stoul(argv[8]) != 0;
    std::ifstream image(argv[1], std::ios::binary);
    if (!image) {
        throw std::runtime_error("Cannot open image");
    }
    std::vector<char> bytes{std::istreambuf_iterator<char>(image), {}};
    if (bytes.size() > machine.ram.size()) {
        throw std::runtime_error("Image exceeds RAM");
    }
    std::copy(bytes.begin(), bytes.end(), machine.ram.begin());
    if (!selected.rom_path.empty()) {
        std::ifstream rom_file(selected.rom_path, std::ios::binary);
        if (!rom_file) {
            throw std::runtime_error("Cannot open ROM image");
        }
        std::vector<char> rom{std::istreambuf_iterator<char>(rom_file), {}};
        if (rom.size() != selected.rom_bytes) {
            throw std::runtime_error("ROM image size differs from --rom bytes");
        }
        machine.install_rom(std::move(rom), selected.rom_base);
    }
    FILE* quiet = std::fopen("/dev/null", "w");
    std::vector<std::unique_ptr<processor_t>> harts;
    std::vector<hart_context> contexts;
    for (size_t id : machine.cfg.hartids) {
        auto& hart = harts.emplace_back(
            std::make_unique<processor_t>(machine.cfg.isa, "m", &machine.cfg, &machine, id, false, quiet, std::cerr));
        machine.harts[id] = hart.get();
        hart->get_state()->pc = selected.reset_pc.value_or(machine.base);
        contexts.push_back({hart.get(), id, 0, hart->extension_enabled(EXT_ZCA), false});
    }
    std::ofstream trace(argv[2]);
    trace << "order,pc,instruction,pc_after,rd_write,rd,rd_value,memory_completed,memory_address,read_mask,"
             "write_mask,read_value,write_value,trap,cause,halt" << (machine.hart_column ? ",hart" : "") << '\n';
    trace.flush();
    const uint64_t slack = selected.visibility_slack.value_or(8 * hart_count);
    std::unique_ptr<visibility_model> model;
    if (selected.rtl_input && hart_count > 1) {
        model = std::make_unique<visibility_model>(machine, hart_count, slack);
    }
    auto software = selected.software;
    if (software) {
        software->slack = slack;
    }
    bool halted = false;
    if (selected.rtl_input) {
        for (auto& context : contexts) {
            enable_counters(*context.hart);
        }
        halted = run_in_rtl_order(machine, contexts, trace, limit, finish_on_wfi, std::cin, model.get(),
                                  software ? &*software : nullptr);
    }
    else if (hart_count == 1) {
        enable_counters(*contexts.front().hart);
        halted = run_single_hart(machine, contexts.front(), trace, limit, finish_on_wfi);
    }
    else {
        halted = run_multiple_harts(machine, contexts, limit, finish_on_wfi);
    }
    if (!halted) {
        throw std::runtime_error("Reference instruction limit exceeded without halt");
    }
    std::ofstream dump(argv[3]);
    for (uint32_t a = 0; a < machine.ram.size(); a += 4)
        dump << std::hex << std::setw(8) << std::setfill('0') << machine.word(machine.base + a) << '\n';
    dump.close();
    if (!selected.racy_words.empty()) {
        std::ofstream racy(selected.racy_words);
        if (model) {
            model->write_racy(racy);
        }
        else {
            for (uint32_t a = 0; a < machine.ram.size(); a += 4) {
                racy << "0\n";
            }
        }
    }
    if (!selected.model_summary.empty()) {
        std::ofstream summary(selected.model_summary);
        summary << "{\"relaxed_loads\": " << (model ? model->relaxed_loads : 0)
                << ", \"racy_words\": " << (model ? model->racy_words() : 0) << "}\n";
    }
    trace.close();
    if (hart_count == 1) {
        std::cout << "Spike: one hart completed normally\n";
    }
    else {
        std::cout << "Spike: " << hart_count << " harts completed normally\n";
    }
    return 0;
} catch (const std::exception& e) {
    std::cerr << "Spike reference: " << e.what() << '\n';
    return 1;
}

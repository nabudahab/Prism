// Machine-mode Spike harts share zero-filled flat RAM and an optional read-only
// ROM, and start at --reset-pc (the RAM base by default). Commit logs supply GPR
// and memory effects. Capture PC and the instruction before a Spike step and
// pc_after afterwards. With --rtl-stdin, each step takes timing and device
// inputs from the corresponding RTL record. With several harts, --rtl-stdin rows
// start with a hart column and arrive in RTL retirement order; each row steps
// its hart once and the trace repeats the hart column. A peer's store can become
// visible before or after it retires, so shared-RAM loads and SC outcomes come
// from the RTL row, and memory_model.py checks them against store visibility.
// Without --rtl-stdin, several harts run in fixed turns and the trace holds only
// the CSV header; compare final RAM for programs with deterministic checked results.
// CSV normalization follows datapath_report_pkg.vh and stream_compare.py.
#include <sys/syscall.h>
#include <riscv/processor.h>
#include <riscv/simif.h>
#include <riscv/mmu.h>
#include <algorithm>
#include <array>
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
    uint32_t hart = 0; // Leading column of multi-hart rows, outside fields().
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

    void write(std::ostream& trace, bool with_hart) const {
        if (with_hart) {
            trace << std::hex << hart << ',';
        }
        fields(*this, [&](auto first, auto... rest) {
            trace << std::hex << first;
            ((trace << ',' << rest), ...);
        });
        trace << '\n';
    }

    // Returns false at the end of input. The caller checks order.
    static bool read(std::istream& input, bool with_hart, uint64_t row_number, retirement_record& row) {
        row = {};
        row.hart_column = with_hart;
        std::string line;
        const std::string location = " in RTL row " + std::to_string(row_number);
        if (!std::getline(input, line)) {
            return false;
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
        if (with_hart) {
            parse(row.hart);
        }
        fields(row, [&](auto&... values) { (parse(values), ...); });
        if (!remaining.empty()) {
            throw std::runtime_error("Invalid RTL record" + location);
        }
        return true;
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

// Overwrites a shared-RAM load's bytes with the RTL value for one Spike
// step. Lanes that the step writes keep the written value; the destructor
// restores every other lane.
class load_value_patch {
    flat_machine& machine;
    uint32_t word = 0;
    uint32_t lanes = 0;
    uint32_t kept = 0;
    std::array<char, 4> saved{};

public:
    load_value_patch(flat_machine& machine, const retirement_record* rtl) : machine(machine) {
        if (!rtl || rtl->trap || !rtl->read_mask || !machine.in_ram(rtl->memory_address & ~3u, 4)) {
            return;
        }
        word = rtl->memory_address & ~3u;
        lanes = rtl->read_mask;
        char* bytes = machine.ram.data() + (word - machine.base);
        for (unsigned lane = 0; lane < 4; ++lane) {
            if (lanes & (1u << lane)) {
                saved[lane] = bytes[lane];
                bytes[lane] = char(rtl->read_value >> (8 * lane));
            }
        }
    }
    void keep_written(uint32_t address, uint32_t write_mask) {
        if ((address & ~3u) == word) {
            kept = write_mask;
        }
    }
    ~load_value_patch() {
        if (!lanes) {
            return;
        }
        char* bytes = machine.ram.data() + (word - machine.base);
        for (unsigned lane = 0; lane < 4; ++lane) {
            if ((lanes & ~kept) & (1u << lane)) {
                bytes[lane] = saved[lane];
            }
        }
    }
    load_value_patch(const load_value_patch&) = delete;
    load_value_patch& operator=(const load_value_patch&) = delete;
};

// Steps one Spike hart per retirement record and builds Spike's record.
// shared_ram selects the multi-hart rules: RAM load values and SC outcomes
// come from the RTL record, and each hart keeps its reservation while peers
// step.
class hart_replay {
    flat_machine& machine;
    processor_t& hart;
    const bool finish_on_wfi;
    const bool shared_ram;
    const bool compressed;

public:
    hart_replay(flat_machine& machine, processor_t& hart, bool finish_on_wfi, bool shared_ram)
        : machine(machine), hart(hart), finish_on_wfi(finish_on_wfi), shared_ram(shared_ram),
          compressed(hart.extension_enabled(EXT_ZCA)) {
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

    // rtl is the validated RTL record for this step, or null without input.
    retirement_record step(uint64_t order, const retirement_record* rtl) {
        static const retirement_record no_input{};
        const retirement_record& input = rtl ? *rtl : no_input;
        auto* state = hart.get_state();
        retirement_record row;
        row.order = order;
        row.pc = state->pc;
        const bool inject_irq = input.interrupt();
        row.instruction = inject_irq ? 0 : machine.instruction(row.pc, compressed);
        if (rtl && (input.pc != row.pc || input.instruction != row.instruction)) {
            std::ostringstream error;
            error << "RTL PC or instruction differs before Spike step" << row.location() << std::hex
                  << ": RTL pc=0x" << input.pc << " instruction=0x" << input.instruction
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
        const uint32_t atomic_funct5 = (insn >> 27) & 31;
        const bool atomic = (insn & 0x7f) == 0x2f;
        const bool sc = atomic && atomic_funct5 == 3;
        load_value_patch patch(machine, shared_ram ? rtl : nullptr);
        // An AMO's read log carries no value, and RAM after the step holds
        // its written value, so keep the word it reads.
        const bool amo = atomic && atomic_funct5 != 2 && !sc;
        uint32_t amo_old = 0;
        if (amo && machine.in_ram(atomic_address, 4)) {
            amo_old = machine.word(atomic_address & ~3u);
        }
        // SC may fail for any reason, so a failed RTL SC fails in Spike too.
        // A successful one must hold this hart's reservation, checked below.
        const bool rtl_sc_failed = rtl && !input.trap && !input.write_mask;
        if (shared_ram && sc && rtl_sc_failed) {
            hart.get_mmu()->yield_load_reservation();
        }
        reg_t pending_bit = 0;
        if (inject_irq) {
            const uint32_t code = input.cause & ~interrupt_bit;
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
            if (!input.rd_write || input.rd != row.rd) {
                throw std::runtime_error("Timing-dependent CSR read has no matching RTL destination" + row.location());
            }
            row.rd_value = input.rd_value;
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
                row.read_value = input.read_value & (mask << (8 * lane));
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
            patch.keep_written(row.memory_address, row.write_mask);
        }
        // Failed SC still completes an access, without writing memory.
        if (sc) {
            row.memory_completed = true;
            row.memory_address = atomic_address;
            if (shared_ram && rtl && input.write_mask && !row.write_mask) {
                throw std::runtime_error("RTL SC succeeded without a reservation from this hart's LR" +
                                         row.location());
            }
        }
        return row;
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

static bool run_single_hart(hart_replay& replay, std::ofstream& trace, uint64_t limit, std::istream* input,
                            software_interrupts* software) {
    for (uint64_t order = 0; order < limit; ++order) {
        retirement_record rtl;
        if (input) {
            if (!retirement_record::read(*input, false, order, rtl)) {
                throw std::runtime_error("Missing RTL record at order " + std::to_string(order));
            }
            if (rtl.order != order) {
                throw std::runtime_error("Invalid RTL record at order " + std::to_string(order));
            }
            if (software) {
                software->check(rtl, order);
            }
        }
        const auto row = replay.step(order, input ? &rtl : nullptr);
        if (software) {
            software->retire(row);
        }
        row.write(trace, false);
        if (row.trap || (order & 31) == 31) {
            trace.flush();
        }
        if (row.halt) {
            if (software) {
                software->finish();
            }
            return true;
        }
    }
    return false;
}

// Steps the hart that each RTL row names, in row order. Every hart must end
// with its halt record.
static bool replay_harts(std::vector<hart_replay>& harts, std::ofstream& trace, uint64_t limit, std::istream& input,
                         software_interrupts* software) {
    std::vector<uint64_t> next_order(harts.size(), 0);
    std::vector<bool> halted(harts.size(), false);
    size_t running = harts.size();
    for (uint64_t row_number = 0; running != 0; ++row_number) {
        if (row_number == limit) {
            return false;
        }
        retirement_record rtl;
        if (!retirement_record::read(input, true, row_number, rtl)) {
            throw std::runtime_error("RTL records ended before every hart halted");
        }
        const std::string location = " in RTL row " + std::to_string(row_number);
        if (rtl.hart >= harts.size()) {
            throw std::runtime_error("RTL record names an absent hart" + location);
        }
        if (halted[rtl.hart]) {
            throw std::runtime_error("RTL record follows its hart's halt" + location);
        }
        if (rtl.order != next_order[rtl.hart]) {
            throw std::runtime_error("RTL hart order discontinuity" + location);
        }
        if (software) {
            software->check(rtl, row_number);
        }
        auto row = harts[rtl.hart].step(next_order[rtl.hart]++, &rtl);
        row.hart = rtl.hart;
        row.hart_column = true;
        if (software) {
            software->retire(row);
        }
        row.write(trace, true);
        if (row.trap || row.halt || (row_number & 31) == 31) {
            trace.flush();
        }
        if (row.halt) {
            halted[rtl.hart] = true;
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

static std::vector<std::string> parse_hart_isas(std::string_view spec, size_t hart_count) {
    std::vector<std::string> parts;
    size_t start = 0;
    while (true) {
        const size_t comma = spec.find(',', start);
        const std::string_view item = comma == spec.npos ? spec.substr(start) : spec.substr(start, comma - start);
        if (item.empty()) {
            throw std::runtime_error("Empty ISA in per-hart ISA list");
        }
        parts.emplace_back(item);
        if (comma == spec.npos) {
            break;
        }
        start = comma + 1;
    }
    if (parts.size() == 1) {
        return std::vector<std::string>(hart_count, parts.front());
    }
    if (parts.size() != hart_count) {
        throw std::runtime_error("Per-hart ISA list length must equal hart_count");
    }
    return parts;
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
                                 "[--software-interrupt=set:clear]]]]]");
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
    const auto hart_isas = parse_hart_isas(positional > 6 ? argv[6] : "rv32i_zicsr_zalrsc", hart_count);
    flat_machine machine(std::stoull(argv[5]), hart_isas.front().c_str(),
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
            std::make_unique<processor_t>(hart_isas[id].c_str(), "m", &machine.cfg, &machine, id, false, quiet, std::cerr));
        machine.harts[id] = hart.get();
        hart->get_state()->pc = selected.reset_pc.value_or(machine.base);
        contexts.push_back({hart.get(), id, 0, hart->extension_enabled(EXT_ZCA), false});
    }
    std::ofstream trace(argv[2]);
    if (hart_count > 1) {
        trace << "hart,";
    }
    trace << "order,pc,instruction,pc_after,rd_write,rd,rd_value,memory_completed,memory_address,read_mask,write_mask,read_value,write_value,trap,cause,halt\n";
    trace.flush();
    auto software = selected.software;
    if (software) {
        software->slack = 8 * hart_count;
    }
    bool halted = false;
    if (hart_count == 1) {
        hart_replay replay(machine, *harts.front(), finish_on_wfi, false);
        halted = run_single_hart(replay, trace, limit, selected.rtl_input ? &std::cin : nullptr,
                                 software ? &*software : nullptr);
    }
    else if (selected.rtl_input) {
        std::vector<hart_replay> replays;
        replays.reserve(harts.size());
        for (auto& hart : harts) {
            replays.emplace_back(machine, *hart, finish_on_wfi, true);
        }
        halted = replay_harts(replays, trace, limit, std::cin, software ? &*software : nullptr);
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

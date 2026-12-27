"""Check multi-hart shared-RAM values against RVWMO store visibility.

The multi-hart Spike comparison takes each shared-RAM load value and SC
outcome from the RTL record, because a peer's store can become visible to a
load before or after the store retires. Spike checks everything those values
feed; MemoryModel checks the values themselves. compare_streams passes it every
matched record in RTL retirement order, and final_errors checks final RAM.

Every RAM writer must be a hart that publishes retirement records. The checks
work per byte and accept every RVWMO outcome; they reject a value only when
ordering that the records prove makes it impossible:
- A load returns the initial image byte or a byte some store wrote, never one
  that a store the loading hart already knows has overwritten. A hart knows
  its own stores and the stores it has read, at the same byte, and, after an
  acquiring FENCE or .aq, every store that a store it read was released after.
  A store is released after the writer's earlier stores and reads by a FENCE
  or .rl that orders them before it. Same-address coherence orders a hart's
  store after every store to that byte it read or wrote first.
- A store that retires up to `window` records after the load may already be
  visible to it, because a coherent cache can accept a store before the stage
  that reports retirement.
- An aligned access observes whole stores. Narrower writes can replace part
  of a word, but a load cannot mix two competing word stores.
- An AMO writes immediately after the store it read. Between an LR and its
  successful SC, only that hart can write the reserved bytes.
- Final RAM: a byte whose stores the records order completely must match
  Spike, which applies stores in retirement order. A byte with racing stores
  must hold the value of a store that no other store is known to follow.
  The word must be possible in one order of whole writes.
"""
from bisect import bisect_right
from collections import deque

from verification.stream_compare import FIELDS

INITIAL = -1  # writer of the program image
WINDOW_PER_HART = 32  # records after a load whose stores may already be visible to it
ORDER, PC, INSTRUCTION = (FIELDS.index(name) for name in ('order', 'pc', 'instruction'))
ADDRESS, READ_MASK, WRITE_MASK = (FIELDS.index(name) for name in ('memory_address', 'read_mask', 'write_mask'))
READ_VALUE, WRITE_VALUE = FIELDS.index('read_value'), FIELDS.index('write_value')
TRAP, COMPLETED = FIELDS.index('trap'), FIELDS.index('memory_completed')

# Instruction fields: FENCE predecessor/successor R and W bits, AMO aq/rl bits.
FENCE_OPCODE = 0x0f
ATOMIC_OPCODE = 0x2f
PRED_R, PRED_W, SUCC_R, SUCC_W = 1 << 25, 1 << 24, 1 << 21, 1 << 20
AQ, RL = 1 << 26, 1 << 25
FUNCT5_LR, FUNCT5_SC = 2, 3


class _Store:
    """One byte written by one record.

    seq counts the writer's stores to this byte from 1. count is the writer's
    store-record number, the unit of the vector clocks. floor maps each writer
    to the highest seq of its stores to this byte known to precede this one."""
    __slots__ = ('writer', 'seq', 'count', 'value', 'floor', 'release', 'write', 'atomic_successor')

    def __init__(self, writer, seq, count, value, floor, release, write):
        self.writer = writer
        self.seq = seq
        self.count = count
        self.value = value
        self.floor = floor
        self.release = release
        self.write = write  # (mask, hart, retirement order) shared by the written lanes
        self.atomic_successor = None


def _join(target, clock):
    for index, value in enumerate(clock):
        if value > target[index]:
            target[index] = value


def _whole_stores(lanes, matches, history=()):
    """Can whole writes in a legal order supply the observed lanes?"""
    if not lanes or lanes in matches.values():
        return True

    # A hart's overlapping writes are ordered. Observing its byte store
    # also makes the preceding word store visible on the other three lanes.
    # Track just these predecessors, so disjoint stores can still reorder.
    required = {}
    latest = {}
    for write in sorted(set(history).union(matches), key=lambda item: item[2]):
        mask, writer, order = write
        clock = [-1] * 4  # per-lane retirement order, starting at the initial image
        touched = [lane for lane in range(4) if mask >> lane & 1]
        for lane in touched:
            previous = latest.get((writer, lane))
            if previous is not None:
                _join(clock, previous)
        for lane in touched:
            clock[lane] = order
            latest[writer, lane] = clock
        if write in matches:
            required[write] = clock

    def overwrites(write, other, used):
        _, writer, _ = write
        _, source, source_order = other
        if source not in (INITIAL, writer):
            return False
        return any(used >> lane & 1 and order > source_order
                   for lane, order in enumerate(required[write]))

    def possible(remaining, chosen):
        # The last write must match every remaining lane it touches. At
        # most four writes can contribute to one RV32 word.
        for write, supplied in matches.items():
            overlap = write[0] & remaining
            if not overlap or overlap & supplied != overlap:
                continue
            if any(overwrites(write, other, used) or overwrites(other, write, overlap)
                   for other, used in chosen):
                continue
            if overlap == remaining or possible(remaining & ~overlap, chosen + [(write, overlap)]):
                return True
        return False

    return possible(lanes, [])


class MemoryModel:
    """Store-visibility checker for one multi-hart run; see the module docstring."""

    def __init__(self, image, base, harts, *, window=None):
        self.image = bytes(image)
        self.base = base
        self.harts = harts
        self.window = WINDOW_PER_HART * harts if window is None else window
        self.pending = deque()
        self.stores = {}  # byte address -> {writer: [_Store by seq]}
        self.last_value = {}  # byte address -> last value in cross-hart retirement order
        self.seen = [{} for _ in range(harts)]  # byte address -> {writer: seq at or before the hart's view}
        zero = [0] * harts
        self.store_count = list(zero)
        self.read_sources = [list(zero) for _ in range(harts)]  # every store read, with its release clock
        self.read_known = [list(zero) for _ in range(harts)]  # stores visible to later loads
        self.write_known = [list(zero) for _ in range(harts)]  # stores ordered before later same-byte stores
        self.release = [list(zero) for _ in range(harts)]  # stores ordered before the hart's later stores
        self.reservation = [None] * harts  # LR sources and the hart's store count at LR

    def __call__(self, hart, record):
        """Take one matched record; check the one `window` records older."""
        self.pending.append((hart, record))
        if len(self.pending) > self.window:
            self._check(*self.pending.popleft())

    def finish(self):
        while self.pending:
            self._check(*self.pending.popleft())

    def _in_ram(self, address):
        return 0 <= address - self.base < len(self.image)

    def _writers(self, address):
        writers = self.stores.get(address)
        if writers is None:
            initial = _Store(INITIAL, 0, 0, self.image[address - self.base], {}, [0] * self.harts,
                             (0xf, INITIAL, -1))
            writers = self.stores[address] = {INITIAL: [initial]}
        return writers

    def _known(self, hart, address, clock):
        """Latest store of each writer to address that hart knows, from its view or clock."""
        seen = self.seen[hart].get(address, {})
        known = {}
        for writer, stores in self._writers(address).items():
            if writer == INITIAL:
                continue
            seq = seen.get(writer, 0)
            if writer != hart and clock[writer]:
                seq = max(seq, bisect_right(stores, clock[writer], key=lambda store: store.count))
            if seq:
                known[writer] = stores[seq - 1]
        return known

    @staticmethod
    def _overwritten(known):
        """For each writer, the highest seq of its stores that a known store follows."""
        before = {}
        for store in known.values():
            for writer, seq in store.floor.items():
                if seq > before.get(writer, -1):
                    before[writer] = seq
            if store.seq - 1 > before.get(store.writer, -1):
                before[store.writer] = store.seq - 1
        return before

    def _candidates(self, address, value, before):
        result = []
        for writer, stores in self._writers(address).items():
            # Stores with seq above before[writer] remain visible; seq is index + 1.
            first = before.get(writer, -1) + 1 if writer == INITIAL else max(before.get(writer, 0), 0)
            result.extend(store for store in stores[first:] if store.value == value)
        return result

    def _future_stores(self, hart, word, read, matches):
        """Collect the lanes that a pending peer store could supply before retirement."""
        future = 0
        for writer, record in self.pending:
            if (writer == hart or not record[WRITE_MASK] or record[ADDRESS] & ~3 != word or
                    record[TRAP] or not record[COMPLETED]):
                continue
            lanes = record[WRITE_MASK] & read[READ_MASK]
            different = record[WRITE_VALUE] ^ read[READ_VALUE]
            for lane in range(4):
                if different >> (8 * lane) & 0xff:
                    lanes &= ~(1 << lane)
            matches[record[WRITE_MASK], writer, record[ORDER]] = lanes
            future |= lanes
        return future

    def _load(self, hart, record, acquire):
        """Check each loaded byte; return {address: unique source store or None}."""
        sources = {}
        word = record[ADDRESS] & ~3
        matches = {}
        pending = self._future_stores(hart, word, record, matches)
        for lane in range(4):
            address = word + lane
            if not record[READ_MASK] >> lane & 1 or not self._in_ram(address):
                continue
            value = (record[READ_VALUE] >> (8 * lane)) & 0xff
            before = self._overwritten(self._known(hart, address, self.read_known[hart]))
            candidates = self._candidates(address, value, before)
            future = pending & (1 << lane)
            if not candidates and not future:
                latest = self.last_value.get(address, self.image[address - self.base])
                raise RuntimeError(
                    f'hart {hart} order {record[ORDER]} (PC 0x{record[PC]:08x}) loaded 0x{value:02x} from '
                    f'0x{address:08x}, which no store visible to it wrote; the last retired store '
                    f'there wrote 0x{latest:02x}')
            sources[address] = candidates[0] if len(candidates) == 1 and not future else None
            for store in candidates:
                matches[store.write] = matches.get(store.write, 0) | (1 << lane)
            if future:
                continue
            # With several matching stores, keep only what all of them imply.
            seen = self.seen[hart].setdefault(address, {})
            implied = None
            clock = None
            for store in candidates:
                view = {**store.floor, store.writer: store.seq}
                implied = view if implied is None else {
                    writer: min(seq, view[writer]) for writer, seq in implied.items() if writer in view}
                # A clock entry covers a prefix of the writer's stores, so it
                # takes only what the store was released after; the hart's
                # view of this byte records the store itself.
                clock = list(store.release) if clock is None else [
                    min(a, b) for a, b in zip(clock, store.release)]
            for writer, seq in implied.items():
                if seq > seen.get(writer, -1):
                    seen[writer] = seq
            _join(self.read_sources[hart], clock)
            if acquire:
                _join(self.read_known[hart], clock)
                _join(self.write_known[hart], clock)
        history = (store.write for lane in range(4) for stores in self.stores.get(word + lane, {}).values()
                   for store in stores)
        if not _whole_stores(record[READ_MASK], matches, history):
            raise RuntimeError(
                f'hart {hart} order {record[ORDER]} (PC 0x{record[PC]:08x}) loaded a torn value '
                f'0x{record[READ_VALUE]:08x} from 0x{record[ADDRESS]:08x}')
        return sources

    def _store(self, hart, record, release):
        count = self.store_count[hart] + 1
        self.store_count[hart] = count
        clock = list(self.release[hart])
        if release:
            _join(clock, self.read_sources[hart])
            clock[hart] = max(clock[hart], count - 1)
        written = {}
        word = record[ADDRESS] & ~3
        write = (record[WRITE_MASK], hart, record[ORDER])
        for lane in range(4):
            address = word + lane
            if not record[WRITE_MASK] >> lane & 1 or not self._in_ram(address):
                continue
            floor = {INITIAL: 0}
            for store in self._known(hart, address, self.write_known[hart]).values():
                for writer, seq in store.floor.items():
                    floor[writer] = max(floor.get(writer, 0), seq)
                floor[store.writer] = max(floor.get(store.writer, 0), store.seq)
            stores = self._writers(address).setdefault(hart, [])
            store = _Store(hart, len(stores) + 1, count, (record[WRITE_VALUE] >> (8 * lane)) & 0xff,
                           floor, clock, write)
            stores.append(store)
            self.last_value[address] = store.value
            self.seen[hart].setdefault(address, {})[hart] = store.seq
            written[address] = store
        return written

    @staticmethod
    def _follow(hart, record, address, source, store):
        """Record that an atomic write follows its source store immediately."""
        if source.atomic_successor is not None and source.atomic_successor is not store:
            raise RuntimeError(
                f'hart {hart} order {record[ORDER]} (PC 0x{record[PC]:08x}): two atomic writes to '
                f'0x{address:08x} read the same store')
        source.atomic_successor = store

    def _check(self, hart, record):
        if record[TRAP]:
            return
        instruction = record[INSTRUCTION]
        opcode = instruction & 0x7f
        if opcode == FENCE_OPCODE and (instruction >> 12) & 7 == 0:
            if instruction & PRED_R and instruction & SUCC_R:
                _join(self.read_known[hart], self.read_sources[hart])
            if instruction & PRED_R and instruction & SUCC_W:
                _join(self.write_known[hart], self.read_sources[hart])
                _join(self.release[hart], self.read_sources[hart])
            if instruction & PRED_W and instruction & SUCC_W:
                self.release[hart][hart] = self.store_count[hart]
            return
        atomic = opcode == ATOMIC_OPCODE
        funct5 = instruction >> 27
        acquire = atomic and bool(instruction & AQ)
        release = atomic and bool(instruction & RL)
        if not record[COMPLETED] or not self._in_ram(record[ADDRESS] & ~3):
            return
        sources = self._load(hart, record, acquire) if record[READ_MASK] else {}
        if atomic and funct5 == FUNCT5_LR:
            self.reservation[hart] = (sources, self.store_count[hart])
            return
        if atomic and funct5 == FUNCT5_SC:
            reservation = self.reservation[hart]
            self.reservation[hart] = None
            if not record[WRITE_MASK]:
                return
            if reservation is None:
                raise RuntimeError(f'hart {hart} order {record[ORDER]} (PC 0x{record[PC]:08x}): '
                                   'SC succeeded without a reservation')
            reserved, count = reservation
            written = self._store(hart, record, release)
            for address in written:
                if address not in reserved:
                    continue
                source = reserved[address]
                known = self._known(hart, address, self.read_known[hart])
                known.pop(hart, None)
                if source is not None and source.seq <= self._overwritten(known).get(source.writer, -1):
                    raise RuntimeError(
                        f'hart {hart} order {record[ORDER]} (PC 0x{record[PC]:08x}): SC succeeded after '
                        f'the hart saw a newer store to 0x{address:08x} than its LR read')
                # An intervening local AMO can already link two of these
                # stores. SC closes the chain after the last local write.
                stores = self._writers(address)[hart]
                first = bisect_right(stores, count, key=lambda store: store.count)
                for store in stores[first:]:
                    if source is not None:
                        self._follow(hart, record, address, source, store)
                    source = store
            return
        if record[WRITE_MASK]:
            written = self._store(hart, record, release)
            if atomic:
                for address, store in written.items():
                    if sources.get(address) is not None:
                        self._follow(hart, record, address, sources[address], store)

    def final_errors(self, rtl_words, spike_words, mask):
        """Return up to eight final-RAM errors; mask holds 1 for each checked word."""
        self.finish()
        errors = []
        for index, (rtl, spike, checked) in enumerate(zip(rtl_words, spike_words, mask)):
            if not checked or rtl == spike:
                continue
            word = self.base + 4 * index
            matches = {}
            written = 0
            for lane in range(4):
                actual = (rtl >> (8 * lane)) & 0xff
                expected = (spike >> (8 * lane)) & 0xff
                address = word + lane
                last = self._unordered_last(address)
                if last:
                    written |= 1 << lane
                for store in last:
                    if store.value == actual:
                        matches[store.write] = matches.get(store.write, 0) | (1 << lane)
                if actual == expected or (len(last) > 1 and actual in {store.value for store in last}):
                    continue
                kind = 'racing stores wrote ' + ', '.join(sorted(f'0x{s.value:02x}' for s in last)) \
                    if len(last) > 1 else f'Spike=0x{expected:02x}'
                errors.append(f'memory 0x{address:08x}: RTL=0x{actual:02x}, {kind}')
                break
            else:
                if not _whole_stores(written, matches):
                    errors.append(f'memory 0x{word:08x}: torn RTL word 0x{rtl:08x}, Spike=0x{spike:08x}')
            if len(errors) == 8:
                break
        return errors

    def _unordered_last(self, address):
        """Stores to address that no other store is known to follow."""
        writers = self.stores.get(address)
        if writers is None:
            return []
        followed = {}
        for stores in writers.values():
            for store in stores:
                for writer, seq in store.floor.items():
                    followed[writer] = max(followed.get(writer, 0), seq)
        return [store for writer, stores in writers.items() if writer != INITIAL
                for store in stores if store.seq > followed.get(writer, 0)]

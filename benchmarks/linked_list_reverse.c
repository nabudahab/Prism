#include "common.h"
enum { NODES = 1024 };
typedef struct node { struct node *next; uint32_t value; } node_t;
static node_t nodes[NODES];
static node_t *head;

void benchmark_main(void) {
    // Scatter traversal order over the node array to expose dependent loads.
    for (unsigned i = 0; i < NODES; ++i) {
        unsigned index = (i * 73u) & (NODES - 1u);
        nodes[index].value = i;
        nodes[index].next = i + 1u < NODES ? &nodes[((i + 1u) * 73u) & (NODES - 1u)] : 0;
    }
    head = &nodes[0];
    MEASURE_START();
    node_t *previous = 0, *current = head;
    while (current) {
        node_t *next = current->next;
        current->next = previous;
        previous = current;
        current = next;
    }
    head = previous;
    MEASURE_END();
    uint32_t checksum = 0, failed = 0;
    current = head;
    for (unsigned i = 0; i < NODES; ++i) {
        if (!current) {
            failed = 1;
            break;
        }
        failed |= current->value != NODES - 1u - i;
        checksum += current->value;
        current = current->next;
    }
    failed |= current != 0;
    benchmark_checksum = checksum;
    benchmark_status = failed ? 4 : BENCHMARK_OK;
}

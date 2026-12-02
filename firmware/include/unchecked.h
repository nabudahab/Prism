/* Omit the initializer. The variable starts at zero and its final value is
 * excluded from the final-RAM comparison with Spike. */
#ifndef PRISM_UNCHECKED_H
#define PRISM_UNCHECKED_H

#define PRISM_UNCHECKED __attribute__((section(".unchecked")))

#endif

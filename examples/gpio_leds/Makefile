# This application owns its source and timer interval; reuse the Make starter's
# compiler/runtime/upload rules without selecting a CPU or board in the build.
PRISM_ROOT ?= $(abspath ../..)
LED_HOLD_TICKS ?= 25000000
CPPFLAGS += -DLED_HOLD_TICKS=$(LED_HOLD_TICKS)
include $(PRISM_ROOT)/examples/standalone/Makefile

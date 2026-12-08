.DEFAULT_GOAL := all
PIO ?= pio
.PHONY: all upload monitor clean

all:
	$(PIO) run

upload:
	$(if $(PORT),,$(error Set PORT to the boot service UART device))
	$(PIO) run -t upload --upload-port "$(PORT)"

monitor:
	$(if $(PORT),,$(error Set PORT to the boot service UART device))
	$(PIO) device monitor --port "$(PORT)" --baud 115200

clean:
	$(PIO) run -t clean

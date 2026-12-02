# make <verb> [<manifest>] [VARIABLE=value]
# scripts/workflow.py owns the verbs, the variables each verb accepts and
# `make help`; Make passes command-line assignments to it through MAKEFLAGS.
# Make splits goals on whitespace, so a manifest path cannot contain spaces.
.DEFAULT_GOAL := help
goals := $(or $(MAKECMDGOALS),help)
.PHONY: $(goals)

$(firstword $(goals)):
	@python3 scripts/workflow.py $(goals)

# The remaining goal is the manifest; the verb's recipe already received it.
ifneq ($(word 2,$(goals)),)
$(wordlist 2,$(words $(goals)),$(goals)):
	@:
endif

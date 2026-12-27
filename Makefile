INSTALL_DIR ?= /Applications

.PHONY: all app workflow install test

all: app workflow

app:
	./packaging/build-app.sh

workflow:
	./packaging/build-workflow.sh

install: app
	VOICE_INPUT_INSTALL_DIR="$(INSTALL_DIR)" ./packaging/install.sh dist/AlfredVoiceInput.app

test:
	swift test

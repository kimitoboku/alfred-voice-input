INSTALL_DIR ?= /Applications
BUNDLE_ID ?= com.kimitoboku.VoiceInput

.PHONY: all app workflow install reinstall test

all: app workflow

app:
	./packaging/build-app.sh

workflow:
	./packaging/build-workflow.sh

install: app
	VOICE_INPUT_INSTALL_DIR="$(INSTALL_DIR)" ./packaging/install.sh dist/AlfredVoiceInput.app

reinstall: app
	-@/usr/bin/killall AlfredVoiceInput 2>/dev/null
	-@/usr/bin/tccutil reset Accessibility $(BUNDLE_ID) 2>/dev/null
	VOICE_INPUT_INSTALL_DIR="$(INSTALL_DIR)" ./packaging/install.sh dist/AlfredVoiceInput.app
	@open "$(INSTALL_DIR)/AlfredVoiceInput.app"
	@printf '%s\n' "Reinstalled and relaunched. Grant Accessibility permission again in System Settings."

test:
	swift test

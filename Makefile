.DEFAULT_GOAL := help

SWIFT_BUILD_FLAGS ?=
SWIFT_BUILD_DIR ?= mac/.build
MAC_APP := mac/.build/AmbiCapture.app
MAC_SIGN_IDENTITY ?= -
MAC_INSTALL_DIR ?= /Applications

.PHONY: help mac-app mac-install mac-install-built

help:
	@echo 'mac-app, mac-install'

mac-app:
	swift build --package-path mac --scratch-path "$(SWIFT_BUILD_DIR)" -c release $(SWIFT_BUILD_FLAGS)
	mkdir -p $(MAC_APP)/Contents/MacOS $(MAC_APP)/Contents/Resources
	cp mac/Assets/AmbiDock.icns $(MAC_APP)/Contents/Resources/
	cp mac/Info.plist $(MAC_APP)/Contents/Info.plist
	cp "$(SWIFT_BUILD_DIR)/release/AmbiCapture" $(MAC_APP)/Contents/MacOS/
	rm -f "$(MAC_APP)/Contents/MacOS/ambi-worker"
	codesign --force --sign "$(MAC_SIGN_IDENTITY)" $(MAC_APP)
	touch $(MAC_APP)

mac-install: mac-app
	$(MAKE) mac-install-built

mac-install-built:
	codesign --verify --deep --strict "$(MAC_APP)"
	mkdir -p "$(MAC_INSTALL_DIR)"
	rsync -a --delete "$(MAC_APP)/" "$(MAC_INSTALL_DIR)/AmbiCapture.app/"
	codesign --verify --deep --strict "$(MAC_INSTALL_DIR)/AmbiCapture.app"

.PHONY: home-app home-install
home-app:
	MAC_SIGN_IDENTITY="$(MAC_SIGN_IDENTITY)" sh mac/build-home.sh

home-install: home-app
	ditto mac/.build/combined/homeNET.app "$(MAC_INSTALL_DIR)/homeNET.app"
	codesign --verify --deep --strict "$(MAC_INSTALL_DIR)/homeNET.app"

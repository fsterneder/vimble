APP := .build/Vimble.app

.PHONY: app run test
app:
	swift build -c release
	mkdir -p "$(APP)/Contents/MacOS"
	cp Info.plist "$(APP)/Contents/"
	install -m 755 .build/release/Vimble "$(APP)/Contents/MacOS/Vimble"
	codesign --force --sign - "$(APP)"

run: app
	open "$(APP)"

test:
	swift test $(TEST_FLAGS)

# Some Command Line Tools releases ship Testing without the Foundation overlay.
FRAMEWORKS := $(shell xcode-select -p)/Library/Developer/Frameworks
ifneq ($(wildcard $(FRAMEWORKS)/Testing.framework),)
TEST_FLAGS := -Xswiftc -F$(FRAMEWORKS) -Xlinker -rpath -Xlinker $(FRAMEWORKS) \
              -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays
endif

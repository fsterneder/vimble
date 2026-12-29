APP := .build/vimble.app

.PHONY: app run test
app: .build/vimble.icns
	swift build -c release
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp Info.plist "$(APP)/Contents/"
	cp .build/vimble.icns "$(APP)/Contents/Resources/"
	install -m 755 .build/release/vimble "$(APP)/Contents/MacOS/vimble"
	codesign --force --sign - "$(APP)"
	# In-place updates leave the directory timestamp unchanged, so Finder can cache an old icon.
	touch "$(APP)"

.build/vimble.icns: Resources/vimble.png
	mkdir -p .build/vimble.iconset
	@set -e; for size in 16 32 128 256 512; do \
		base=".build/vimble.iconset/icon_$${size}x$${size}"; \
		sips -Z $$size "$<" --out "$$base.png" >/dev/null; \
		sips -Z $$((size * 2)) "$<" --out "$$base@2x.png" >/dev/null; \
	done
	iconutil -c icns .build/vimble.iconset -o "$@"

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

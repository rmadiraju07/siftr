CC        = clang
CFLAGS    = -O2 -Wall -Wextra -mmacosx-version-min=11.0
OBJCFLAGS = -fobjc-arc
LDFLAGS   = -framework Cocoa -framework Carbon -framework QuartzCore \
            -framework ApplicationServices -framework ServiceManagement

SRC_C = src/index.c src/crawler.c src/search.c
SRC_M = src/main.m
OUT   = build/siftr
TEST_OUT = build/test-content-search
APP   = build/Siftr.app
ICNS  = build/Siftr.icns

all: $(OUT)

$(OUT): $(SRC_C) $(SRC_M) include/siftr.h
	@mkdir -p build
	$(CC) $(CFLAGS) $(OBJCFLAGS) $(SRC_C) $(SRC_M) $(LDFLAGS) -o $(OUT)

# Automatically generate build/Siftr.icns from icon.png and clean up temp folder
$(ICNS): icon.png
	@mkdir -p build/Siftr.iconset
	sips -z 16 16     icon.png --out build/Siftr.iconset/icon_16x16.png      > /dev/null
	sips -z 32 32     icon.png --out build/Siftr.iconset/icon_16x16@2x.png   > /dev/null
	sips -z 32 32     icon.png --out build/Siftr.iconset/icon_32x32.png      > /dev/null
	sips -z 64 64     icon.png --out build/Siftr.iconset/icon_32x32@2x.png   > /dev/null
	sips -z 128 128   icon.png --out build/Siftr.iconset/icon_128x128.png    > /dev/null
	sips -z 256 256   icon.png --out build/Siftr.iconset/icon_128x128@2x.png > /dev/null
	sips -z 256 256   icon.png --out build/Siftr.iconset/icon_256x256.png    > /dev/null
	sips -z 512 512   icon.png --out build/Siftr.iconset/icon_256x256@2x.png > /dev/null
	sips -z 512 512   icon.png --out build/Siftr.iconset/icon_512x512.png    > /dev/null
	sips -z 1024 1024 icon.png --out build/Siftr.iconset/icon_512x512@2x.png > /dev/null
	iconutil -c icns build/Siftr.iconset -o $(ICNS)
	rm -rf build/Siftr.iconset

# Build a double-clickable Siftr.app (menu-bar app, no Dock icon, no terminal).
app: $(OUT) Info.plist $(ICNS)
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp -X $(OUT) $(APP)/Contents/MacOS/Siftr
	cp -X Info.plist $(APP)/Contents/Info.plist
	cp -X $(ICNS) $(APP)/Contents/Resources/Siftr.icns
	find $(APP) \( -name "._*" -o -name ".DS_Store" \) -delete
	/usr/bin/xattr -cr $(APP)
	codesign --force --deep --sign - $(APP)
	@echo "Built $(APP)"

# Copy it into /Applications and launch it.
install: app
	-pkill -x Siftr
	rm -rf /Applications/Siftr.app
	cp -R $(APP) /Applications/Siftr.app
	/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/Siftr.app
	open /Applications/Siftr.app

run: $(OUT)
	./$(OUT)

$(TEST_OUT): src/index.c src/crawler.c src/search.c tests/test_content_search.c include/siftr.h
	@mkdir -p build
	$(CC) $(CFLAGS) src/index.c src/crawler.c src/search.c tests/test_content_search.c -o $(TEST_OUT)

test: $(TEST_OUT)
	./$(TEST_OUT)

clean:
	rm -rf build

.PHONY: all app install run test clean

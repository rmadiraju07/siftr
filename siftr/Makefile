CC        = clang
CFLAGS    = -O2 -Wall -Wextra -mmacosx-version-min=11.0
OBJCFLAGS = -fobjc-arc
LDFLAGS   = -framework Cocoa -framework Carbon -framework QuartzCore \
            -framework ApplicationServices -framework ServiceManagement

SRC_C = src/index.c src/crawler.c src/search.c
SRC_M = src/main.m
OUT   = build/siftr
APP   = build/Siftr.app

all: $(OUT)

$(OUT): $(SRC_C) $(SRC_M) include/siftr.h
	@mkdir -p build
	$(CC) $(CFLAGS) $(OBJCFLAGS) $(SRC_C) $(SRC_M) $(LDFLAGS) -o $(OUT)

# Build a double-clickable Siftr.app (menu-bar app, no Dock icon, no terminal).
app: $(OUT) Info.plist
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp -X $(OUT) $(APP)/Contents/MacOS/Siftr
	cp -X Info.plist $(APP)/Contents/Info.plist
	find $(APP) \( -name "._*" -o -name ".DS_Store" \) -delete
	/usr/bin/xattr -cr $(APP)
	codesign --force --deep --sign - $(APP)
	@echo "Built $(APP)"



# Copy it into /Applications and launch it.
install: app
	-pkill -x Siftr
	rm -rf /Applications/Siftr.app
	cp -R $(APP) /Applications/Siftr.app
	open /Applications/Siftr.app

run: $(OUT)
	./$(OUT)

clean:
	rm -rf build

.PHONY: all app install run clean
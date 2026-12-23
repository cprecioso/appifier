# Builds the builder itself and the parts it copies into every app.
# You normally run ./appifier, which calls this first.

SUPPORT := build/support
SWIFT_BIN := runtime/.build/release

.PHONY: all builder guest tools linux test clean

all: builder guest tools linux

builder:
	@mkdir -p build/bin
	@go build -o build/bin/appifier ./cmd/appifier

guest:
	@mkdir -p $(SUPPORT)
	@CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags='-s -w' -o $(SUPPORT)/appifier-guest ./cmd/appifier-guest

# Programs that only run while an app is built. Xcode builds the app itself.
TOOLS := AppifierMakeDisk AppifierMakeIcon
tools:
	@mkdir -p build/bin
	@# Quiet builds do not say what went wrong, so repeat a failed one.
	@cd runtime && for tool in $(TOOLS); do \
		xcrun swift build --configuration release --product $$tool --quiet 2>/dev/null || xcrun swift build --configuration release --product $$tool || exit 1; \
	done
	@cp $(TOOLS:%=$(SWIFT_BIN)/%) build/bin/

# The Linux kernel and mke2fs, from source. Only the first build takes long.
linux:
	@linux/build.sh $(SUPPORT)

test:
	go vet ./internal/... ./cmd/appifier
	GOOS=linux GOARCH=arm64 go vet ./cmd/appifier-guest
	go test ./internal/... ./cmd/appifier
	cd runtime && xcrun swift test

clean:
	rm -rf build runtime/.build

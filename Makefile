# Builds the builder itself and the parts it copies into every app.
# You normally run ./appifier, which calls this first.

SUPPORT := build/support
SWIFT_BIN := runtime/.build/release

.PHONY: all builder guest runtime linux test clean

all: builder guest runtime linux

builder:
	@mkdir -p build/bin
	@go build -o build/bin/appifier ./cmd/appifier

guest:
	@mkdir -p $(SUPPORT)
	@CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags='-s -w' -o $(SUPPORT)/appifier-guest ./cmd/appifier-guest

runtime:
	@mkdir -p $(SUPPORT)
	@# Quiet builds do not say what went wrong, so repeat a failed one.
	@cd runtime && { xcrun swift build --configuration release --quiet 2>/dev/null || xcrun swift build --configuration release; }
	@cp $(SWIFT_BIN)/AppifierRuntime $(SWIFT_BIN)/AppifierMakeDisk $(SWIFT_BIN)/AppifierMakeIcon runtime/runtime.entitlements $(SUPPORT)/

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

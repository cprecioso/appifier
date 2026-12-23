# Builds the builder itself and the parts it copies into every app.
# You normally run ./appifier, which calls this first.

SUPPORT := build/support
KATA_VERSION := 3.17.0
KATA_URL := https://github.com/kata-containers/kata-containers/releases/download/$(KATA_VERSION)/kata-static-$(KATA_VERSION)-arm64.tar.xz
KERNEL_SHA256 := 67bac9f416af4cdc9b151e4ba4962d6515e0ad7acc53816761cf964aa6af6ea0
SWIFT_BIN := runtime/.build/release

.PHONY: all builder guest tools kernel test clean

all: builder guest tools kernel

builder:
	@mkdir -p build/bin
	@go build -o build/bin/appifier ./cmd/appifier

guest:
	@mkdir -p $(SUPPORT)
	@CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags='-s -w' -o $(SUPPORT)/appifier-guest ./cmd/appifier-guest

# Programs that only run while an app is built. Xcode builds the app itself.
TOOLS := AppifierMakeDisk AppifierDrawLogo
tools:
	@mkdir -p build/bin
	@# Quiet builds do not say what went wrong, so repeat a failed one.
	@cd runtime && for tool in $(TOOLS); do \
		xcrun swift build --configuration release --product $$tool --quiet 2>/dev/null || xcrun swift build --configuration release --product $$tool || exit 1; \
	done
	@cp $(TOOLS:%=$(SWIFT_BIN)/%) build/bin/

# The kernel that Apple's containerization project recommends. It is checked on
# every build. APPIFIER_KERNEL can name a copy to use instead of downloading it.
kernel:
	@scripts/fetch-kernel.sh "$(KATA_URL)" "$(KERNEL_SHA256)" "$(SUPPORT)/vmlinux"

test:
	go vet ./internal/... ./cmd/appifier
	GOOS=linux GOARCH=arm64 go vet ./cmd/appifier-guest
	go test ./internal/... ./cmd/appifier
	cd runtime && xcrun swift test

clean:
	rm -rf build runtime/.build

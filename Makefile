# The .noindex suffix keeps Spotlight from listing build products next to the installed app.
DERIVED = build.noindex
SWIFTPM_DIR = VPSManager.xcodeproj/project.xcworkspace/xcshareddata/swiftpm

# Versions come from the committed Package.resolved; builds never pick up newer dependencies silently.
XCODEBUILD = xcodebuild -project VPSManager.xcodeproj -scheme VPSManager \
	-destination 'platform=macOS,arch=arm64' -derivedDataPath $(DERIVED) \
	-skipPackagePluginValidation -skipMacroValidation \
	-onlyUsePackageVersionsFromResolvedFile

.PHONY: project build release install test run clean resolve notices server server-test verify-manifest signing-gate

GO ?= go
SERVER_BIN = ServerBinaries
# Версия rulesd = версия репозитория: сервер и приложение всегда из одного коммита.
RULESD_VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)

# rulesd для серверов (linux/amd64 и linux/arm64) — кладётся в бандл приложения как ресурс.
# Приложение читает ServerBinaries/manifest.json: версию, api и sha256 каждого файла.
server:
	@command -v $(GO) >/dev/null || { echo "Нужен Go для сборки серверной части: brew install go"; exit 1; }
	rm -rf $(SERVER_BIN) && mkdir -p $(SERVER_BIN)
	cd server && for arch in amd64 arm64; do \
		CGO_ENABLED=0 GOOS=linux GOARCH=$$arch $(GO) build -trimpath \
			-ldflags "-s -w -X main.version=$(RULESD_VERSION)" \
			-o ../$(SERVER_BIN)/rulesd_linux_$$arch ./cmd/rulesd || exit 1; \
	done
	python3 scripts/server_manifest.py $(SERVER_BIN) "$(RULESD_VERSION)"

server-test:
	cd server && $(GO) vet ./... && $(GO) test -count=1 ./...

# Сверяет digest обеих архитектур. Испорченный manifest должен завершаться ошибкой.
verify-manifest: server
	python3 scripts/verify_manifest.py $(SERVER_BIN)
	python3 scripts/verify_manifest.py --self-test

# Опциональный gate для сценария распространения:
# RELEASE_DISTRIBUTION=1 make signing-gate
# Без флага выполняется режим личной ad-hoc установки (проверки пропускаются).
signing-gate:
	sh scripts/signing_gate.sh

# The Xcode project is generated, so restore the committed Package.resolved into it.
project: server
	xcodegen generate
	mkdir -p $(SWIFTPM_DIR)
	cp Package.resolved $(SWIFTPM_DIR)/Package.resolved

build: project
	$(XCODEBUILD) build

release: project
	$(XCODEBUILD) -configuration Release build

install: release
	rm -rf /Applications/VPSManager.app
	cp -R $(DERIVED)/Build/Products/Release/VPSManager.app /Applications/VPSManager.app
	@echo "Установлено в /Applications/VPSManager.app"

test: project
	$(XCODEBUILD) test

run: build
	open $(DERIVED)/Build/Products/Debug/VPSManager.app

# Update dependencies deliberately: re-resolve, then review and commit the Package.resolved diff.
resolve:
	xcodegen generate
	mkdir -p $(SWIFTPM_DIR)
	rm -f $(SWIFTPM_DIR)/Package.resolved
	xcodebuild -project VPSManager.xcodeproj -scheme VPSManager -resolvePackageDependencies -skipPackagePluginValidation -skipMacroValidation
	cp $(SWIFTPM_DIR)/Package.resolved Package.resolved

# Regenerates THIRD_PARTY_NOTICES.md after dependency changes (needs resolved checkouts in $(DERIVED)/).
notices: resolve
	xcodebuild -project VPSManager.xcodeproj -scheme VPSManager -derivedDataPath $(DERIVED) -resolvePackageDependencies -skipPackagePluginValidation -skipMacroValidation
	python3 scripts/generate_notices.py

clean:
	rm -rf $(DERIVED) build VPSManager.xcodeproj $(SERVER_BIN)

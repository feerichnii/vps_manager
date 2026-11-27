XCODEBUILD = xcodebuild -project VPSManager.xcodeproj -scheme VPSManager \
	-destination 'platform=macOS,arch=arm64' -derivedDataPath build \
	-skipPackagePluginValidation -skipMacroValidation

.PHONY: project build test run clean

project:
	xcodegen generate

build: project
	$(XCODEBUILD) build

test: project
	$(XCODEBUILD) test

run: build
	open build/Build/Products/Debug/VPSManager.app

clean:
	rm -rf build VPSManager.xcodeproj

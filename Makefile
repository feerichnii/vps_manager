SWIFTPM_DIR = VPSManager.xcodeproj/project.xcworkspace/xcshareddata/swiftpm

# Versions come from the committed Package.resolved; builds never pick up newer dependencies silently.
XCODEBUILD = xcodebuild -project VPSManager.xcodeproj -scheme VPSManager \
	-destination 'platform=macOS,arch=arm64' -derivedDataPath build \
	-skipPackagePluginValidation -skipMacroValidation \
	-onlyUsePackageVersionsFromResolvedFile

.PHONY: project build test run clean resolve notices

# The Xcode project is generated, so restore the committed Package.resolved into it.
project:
	xcodegen generate
	mkdir -p $(SWIFTPM_DIR)
	cp Package.resolved $(SWIFTPM_DIR)/Package.resolved

build: project
	$(XCODEBUILD) build

test: project
	$(XCODEBUILD) test

run: build
	open build/Build/Products/Debug/VPSManager.app

# Update dependencies deliberately: re-resolve, then review and commit the Package.resolved diff.
resolve:
	xcodegen generate
	mkdir -p $(SWIFTPM_DIR)
	rm -f $(SWIFTPM_DIR)/Package.resolved
	xcodebuild -project VPSManager.xcodeproj -scheme VPSManager -resolvePackageDependencies -skipPackagePluginValidation -skipMacroValidation
	cp $(SWIFTPM_DIR)/Package.resolved Package.resolved

# Regenerates THIRD_PARTY_NOTICES.md after dependency changes (needs resolved checkouts in build/).
notices: resolve
	xcodebuild -project VPSManager.xcodeproj -scheme VPSManager -derivedDataPath build -resolvePackageDependencies -skipPackagePluginValidation -skipMacroValidation
	python3 scripts/generate_notices.py

clean:
	rm -rf build VPSManager.xcodeproj

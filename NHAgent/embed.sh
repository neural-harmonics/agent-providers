#!/bin/sh
set -eu
cd "$(dirname "$0")"
configuration=debug
if [ "$CONFIGURATION" = Release ]; then configuration=release; fi
unset SDKROOT TOOLCHAINS SWIFT_EXEC SWIFT_DRIVER_SWIFT_FRONTEND_EXEC
swift build --disable-automatic-resolution --configuration "$configuration" --product nh-agent
destination="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH"
mkdir -p "$destination"
staged=$(mktemp "$destination/.nh-agent.XXXXXX")
trap 'rm -f "$staged"' EXIT
cp ".build/$configuration/nh-agent" "$staged"
chmod 755 "$staged"
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --identifier org.neuralharmonics.nh-agent "$staged"
codesign --verify --strict "$staged"
mv -f "$staged" "$destination/nh-agent"
notices="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/NHAgent"
mkdir -p "$notices"
install -m 0644 .build/checkouts/Swarm/LICENSE "$notices/Swarm-LICENSE"
install -m 0644 .build/checkouts/swift-log/LICENSE.txt "$notices/SwiftLog-LICENSE"
install -m 0644 .build/checkouts/swift-log/NOTICE.txt "$notices/SwiftLog-NOTICE"

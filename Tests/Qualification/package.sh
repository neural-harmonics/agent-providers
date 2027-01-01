#!/bin/sh
# Produces an unpublished candidate only after testing the actual packaged executable.
set -eu
cd "$(dirname "$0")/../.."
case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) target=darwin-arm64 ;;
    Darwin-x86_64) target=darwin-amd64 ;;
    Linux-aarch64) target=linux-arm64 ;;
    Linux-x86_64) target=linux-amd64 ;;
    *) echo "Unsupported runtime target" >&2; exit 1 ;;
esac
swift build --product agent-provider-test
set -- --product nh-agent --disable-automatic-resolution -c release -j "${NH_JOBS:-4}"
if [ "$(uname -s)" = Linux ]; then set -- "$@" --static-swift-stdlib; fi
swift build --package-path NHAgent "$@"
source="NHAgent/.build/release/nh-agent"
export NH_AGENT_HOME="$(mktemp -d)"
trap 'rm -rf "$NH_AGENT_HOME"' EXIT
version=$("$source" --version | awk '$1=="nh-agent" {print $2}')
test -n "$version"
dir="$PWD/.build/runtimes/$version/$target"
mkdir -p "$dir"
cp "$source" "$dir/nh-agent"
install -m 0644 NHAgent/.build/checkouts/Swarm/LICENSE "$dir/Swarm-LICENSE"
install -m 0644 NHAgent/.build/checkouts/swift-log/LICENSE.txt "$dir/SwiftLog-LICENSE"
install -m 0644 NHAgent/.build/checkouts/swift-log/NOTICE.txt "$dir/SwiftLog-NOTICE"
if [ "$(uname -s)" = Darwin ]; then
    codesign --force --sign - --identifier org.neuralharmonics.nh-agent "$dir/nh-agent"
    codesign --verify --strict "$dir/nh-agent"
else
    ldd "$dir/nh-agent" > "$dir/dependencies.txt"
    if grep -Eq 'not found|libswift' "$dir/dependencies.txt"; then exit 1; fi
fi
NH_RUNTIME="$dir/nh-agent" python3 -B Tests/Qualification/fixture.py
(cd "$dir"; shasum -a 256 nh-agent > SHA256SUMS; shasum -a 256 -c SHA256SUMS)

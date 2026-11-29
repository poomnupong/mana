#!/bin/sh
set -eu

SOURCE_ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$SOURCE_ROOT"

swift build --product OCRCoreSelfTests
exec "$SOURCE_ROOT/.build/debug/OCRCoreSelfTests"

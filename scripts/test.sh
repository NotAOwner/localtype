#!/bin/bash
# --full adds the update check and permission-dependent checks in a disposable editor.
set -euo pipefail
full=0
coverage=0
usage() { echo "Usage: scripts/test.sh [--full] [--coverage] [model.litertlm]"; }
while (( $# )); do
    case "$1" in
        --full) full=1 ;;
        --coverage) coverage=1 ;;
        -h|--help) usage; exit 0 ;;
        -*) usage >&2; exit 2 ;;
        *) break ;;
    esac
    shift
done
if (( $# > 1 )); then usage >&2; exit 2; fi
model="${1:-}"
if [[ -z "$model" ]]; then
    for candidate in "$HOME/Library/Application Support/LocalType/Models/"*.litertlm; do
        if [[ -f "$candidate" && -r "$candidate" ]]; then model="$candidate"; break; fi
    done
fi
if [[ -n "$model" && ( ! -f "$model" || ! -r "$model" || "$model" != *.litertlm ) ]]; then
    echo "Expected a readable .litertlm model." >&2
    exit 2
fi
if [[ -n "$model" && "$model" != /* ]]; then model="$PWD/$model"; fi
cd "$(dirname "$0")/.."
mkdir -p .build
scratch=$(mktemp -d "$PWD/.build/LocalType-Tests.XXXXXXXX")
fixturePID=""
stopFixture() {
    if [[ -n "$fixturePID" ]]; then
        kill "$fixturePID" 2>/dev/null || true
        wait "$fixturePID" 2>/dev/null || true
        fixturePID=""
    fi
}
cleanup() {
    stopFixture
    rm -rf "$scratch"
}
trap cleanup EXIT
export LOCALTYPE_SUPPORT_DIR="$scratch/support"
export LOCALTYPE_TEST_MODEL="fixture.litertlm"
export LOCALTYPE_APP_PATH="$scratch/LocalType.app"
unset LT_CASES LT_REPEAT LT_PLACE LT_DEBUG LT_SCREEN_BOXES
mkdir -p "$LOCALTYPE_SUPPORT_DIR/Models"
if [[ -n "$model" ]]; then ln -s "$model" "$LOCALTYPE_SUPPORT_DIR/Models/$LOCALTYPE_TEST_MODEL"; fi

if (( coverage )); then swift test --enable-code-coverage; else swift test; fi
swift test -c release
SIGN_ID=- LOCALTYPE_DISTRIBUTION_SIGNING=0 ./build.sh
codesign --verify --deep --strict "$LOCALTYPE_APP_PATH"
plutil -lint "$LOCALTYPE_APP_PATH/Contents/Info.plist"
bin="$LOCALTYPE_APP_PATH/Contents/MacOS/LocalType"
if (( coverage )); then
    # Collect profiles from the app and the tests using the same instrumented build.
    debug=$(swift build --show-bin-path)
    cp "$debug/LocalType" "$bin"
    codesign --force --sign - "$LOCALTYPE_APP_PATH"
    codesign --verify --deep --strict "$LOCALTYPE_APP_PATH"
    export LLVM_PROFILE_FILE="$scratch/app-%p.profraw"
fi

failed=0
skipped=0
passed=0
check() {
    local status=0
    echo "Running $1"
    timeout 180 "$bin" "$@" > "$scratch/output" 2> "$scratch/error" || status=$?
    if (( status == 0 )); then
        case "$1" in
            --selftest-emoji)
                for glyph in "🔥" "👍" "🙂" "❤️"; do grep -Fq "$glyph" "$scratch/output" || status=1; done ;;
            --selftest-field)
                grep -Fq 'prefix: …"Thanks for the update' "$scratch/output" || status=1
                grep -Fq 'caret: ' "$scratch/output" || status=1 ;;
            --selftest-screen)
                [[ $(grep -ic 'review the document' "$scratch/output") == 2 ]] || status=1 ;;
        esac
    fi
    if (( status == 77 )); then
        skipped=$((skipped + 1))
        echo "Skipped $1"
        cat "$scratch/output"
    elif (( status != 0 )); then
        failed=$((failed + 1))
        echo "Failed $1 (status $status)" >&2
        cat "$scratch/output"
        tail -20 "$scratch/error" >&2
    else
        passed=$((passed + 1))
        tail -3 "$scratch/output"
    fi
}

check --selftest-ui
ditto -c -k --sequesterRsrc --keepParent "$LOCALTYPE_APP_PATH" "$scratch/LocalType.zip"
checksum=$(shasum -a 256 "$scratch/LocalType.zip" | cut -d' ' -f1)
check --selftest-archive "$scratch/LocalType.zip" "$checksum"
check --selftest-sync
check --selftest-emoji ":fire:" ":thumbs_up:" "Hi :-)" "Hi <3" "10:30"
check --selftest-speed
if [[ -n "$model" ]]; then
    check --selftest "$model" "Thanks for the update, I'll" "I'll send you the docum" "Hola, mañana no puedo ir porque"
    check --selftest-cancel "$model"
    check --selftest-practice
    check --selftest-labs
    check --selftest-prompts
    check --selftest-halfwords
    check --selftest-midline
    check --selftest-diverse
else
    echo "No model found. Skipped the Neural Engine checks."
    skipped=$((skipped + 8))
fi

if (( full )); then
    if [[ -n "$model" ]]; then check --selftest-import "$model"; else skipped=$((skipped + 1)); fi
    check --selftest-update
    check --selftest-screen-layout
    # Give the fixture a unique bundle ID so the field probe can never select an unrelated running app.
    host="$scratch/TestWindow.app/Contents"
    bundle="io.localtype.testwindow.$(uuidgen)"
    mkdir -p "$host/MacOS"
    plutil -create xml1 "$host/Info.plist"
    plutil -insert CFBundleIdentifier -string "$bundle" "$host/Info.plist"
    plutil -insert CFBundleExecutable -string TestWindow "$host/Info.plist"
    plutil -insert CFBundlePackageType -string APPL "$host/Info.plist"
    swiftc scripts/TestWindow.swift -o "$host/MacOS/TestWindow"
    codesign --force --sign - "$scratch/TestWindow.app"
    startFixture() {
        local ready="$scratch/$1.ready" i
        "$host/MacOS/TestWindow" "$ready" "$1" &
        fixturePID=$!
        for ((i=0; i<100; i++)); do
            [[ ! -e "$ready" ]] || break
            kill -0 "$fixturePID"
            sleep 0.1
        done
        [[ -e "$ready" ]] || { echo "Test window did not start." >&2; exit 1; }
    }
    startFixture private
    check --selftest-fields "$bundle"
    check --selftest-screen-private "$fixturePID"
    stopFixture
    startFixture clean
    if [[ -n "$model" ]]; then check --selftest-field "$bundle"; else skipped=$((skipped + 1)); fi
    check --selftest-screen "$fixturePID"
fi
echo "App checks passed $passed, skipped $skipped, failed $failed."
if (( coverage )); then
    report="$PWD/.build/coverage"
    mkdir -p "$report"
    xcrun llvm-profdata merge -sparse "$debug/codecov/default.profdata" "$scratch"/app-*.profraw -o "$scratch/all.profdata"
    xcrun llvm-cov report "$debug/LocalType" -instr-profile "$scratch/all.profdata" | tee "$report/summary.txt"
    xcrun llvm-cov show "$debug/LocalType" -instr-profile "$scratch/all.profdata" -format=html -output-dir="$report"
    echo "Coverage report at $report/index.html"
fi
if (( failed != 0 || (full && skipped != 0) )); then exit 1; fi

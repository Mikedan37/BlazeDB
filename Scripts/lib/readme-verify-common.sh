#!/bin/bash
# Shared helpers for README quickstart/sample verification scripts.
# Worktrees verify a clean source snapshot but must not cold-compile BlazeDB in
# isolation — that duplicates memory use on CI and triggers OOM (Killed: 9).

# shellcheck disable=SC2034  # ROOT_DIR set by caller before source
: "${ROOT_DIR:?ROOT_DIR must be set before sourcing readme-verify-common.sh}"

README_VERIFY_BUILD_PATH="${ROOT_DIR}/.build"

# Build `product` from worktree sources using the main repo's SwiftPM build path,
# then run the executable (not `swift run`, which re-resolves and adds overhead).
# A third argument is used as the home folder of the run, for samples that open a
# database in the default location.
readme_verify_run_product() {
    local product="$1"
    local worktree_dir="$2"
    local run_home="${3:-$HOME}"

    if [ -z "$product" ] || [ -z "$worktree_dir" ]; then
        echo "readme_verify_run_product: product and worktree_dir required" >&2
        return 2
    fi

    (
        # Callers use this function in `if`, where bash ignores `set -e`. Without these exits
        # a failed build would run the binary of the previous one.
        cd "$worktree_dir" || exit 1
        env -i PATH="$PATH" HOME="$HOME" TERM="${TERM:-dumb}" \
            swift build --product "$product" --build-path "$README_VERIFY_BUILD_PATH" -c debug || exit 1
        local bin_dir
        bin_dir="$(
            env -i PATH="$PATH" HOME="$HOME" \
                swift build --product "$product" --build-path "$README_VERIFY_BUILD_PATH" -c debug --show-bin-path
        )" || exit 1
        env -i PATH="$PATH" HOME="$run_home" CFFIXED_USER_HOME="$run_home" TERM="${TERM:-dumb}" \
            "$bin_dir/$product"
    )
}

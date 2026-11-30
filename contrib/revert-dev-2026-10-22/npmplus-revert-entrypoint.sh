#!/usr/bin/env sh
# Entrypoint of the transitional image: reverts a 2026-10-22-r1 dev build installation to the 2026-11-18-r1
# state, then starts NPMplus 2026-11-18-r1 exactly like the official image does.
# It runs before envs.sh, which is what decides to regenerate every nginx config.

if ! node /usr/local/share/npmplus-revert/revert-dev.mjs; then
    echo "--------------------------------------------------------------------------------------------------"
    echo "npmplus-revert did not complete, NPMplus is not started. Read the messages above."
    echo "--------------------------------------------------------------------------------------------------"
    sleep inf
fi

if [ "$NPMPLUS_REVERT_DRY_RUN" = "true" ]; then
    echo "--------------------------------------------------------------------------------------------------"
    echo "npmplus-revert dry run finished, NPMplus is not started. Remove NPMPLUS_REVERT_DRY_RUN to revert."
    echo "--------------------------------------------------------------------------------------------------"
    sleep inf
fi

exec entrypoint.sh "$@"

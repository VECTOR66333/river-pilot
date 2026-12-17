#!/usr/bin/env bash
# Gives the river-pilot-android/latest page its own copy of the APK of the release that
# page names, so one address always downloads the current APK:
#   releases/download/river-pilot-android/latest/river-pilot-android.apk
# android-publish.sh moves the page from one release to the next. The River Pilot Android
# latest APK workflow runs this from main after every River Pilot Android run, so the
# copy follows the page whichever commit's publisher moved it, a rollback's included.
# Safe to run at any time, and again after a failure.
#
# Needs gh, GH_TOKEN and GITHUB_REPOSITORY.
set -euo pipefail

if [ $# -ne 0 ]; then
    echo "usage: $0" >&2
    exit 2
fi
asset=river-pilot-android.apk
pointer=river-pilot-android/latest
staged="staged-$asset"
previous="previous-$asset"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The published release with this tag as JSON, or null, from the release list: there a
# missing release is an answer and a failed request is an error that stops the script.
releases=$(gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" | jq -s 'add')
release() {
    jq --arg tag "$1" '[.[] | select(.tag_name == $tag and (.draft | not))] | first // null' <<< "$releases"
}
# The version code in the first line of a latest page, which is what android-publish.sh
# writes and the app's updater reads.
named_version() {
    jq -r '.body' <<< "$1" | tr -d '\r' \
        | sed -n '1s/^<!-- river-pilot-android version code: \([1-9][0-9]*\) -->$/\1/p'
}

if [ "$(release "$pointer")" = null ]; then
    echo "There is no $pointer page yet; nothing to do"
    exit 0
fi

# GitHub cannot replace an asset in place, and deleting the page's APK before a 40 MB
# upload would break the download address for as long as the upload takes. So the new
# APK goes up beside the old one as $staged, the old one is renamed to $previous, and the
# new one takes its name: the address is gone only between the two renames. Neither
# spare copy is deleted until the page lists the wanted APK under its own name, so a run
# that stops anywhere leaves something to serve, and the next run serves it before it
# uploads anything.
read_page() {
    page=$(gh api "repos/$GITHUB_REPOSITORY/releases/tags/$pointer")
    assets=$(jq '.assets' <<< "$page")
}
# The id of the uploaded asset with this name, and with this digest when one is given.
asset_id() {
    jq -r --arg name "$1" --arg digest "${2:-}" \
        '[.[] | select(.name == $name and .state == "uploaded" and ($digest == "" or .digest == $digest))]
            | first | .id // empty' <<< "$assets"
}
rename_asset() {
    gh api --method PATCH "repos/$GITHUB_REPOSITORY/releases/assets/$1" -f "name=$2" > /dev/null
}
# Removes every asset with this name, an upload that never finished included.
remove_assets() {
    local id
    for id in $(jq -r --arg name "$1" '.[] | select(.name == $name) | .id' <<< "$assets"); do
        gh api --method DELETE "repos/$GITHUB_REPOSITORY/releases/assets/$id"
    done
}
# Puts the APK the page had back under its own name when a swap stopped between its
# renames. It reads the page first, because a rename whose answer was lost may still
# have happened.
settle() {
    local id
    read_page
    id=$(asset_id "$previous")
    if [ -z "$(asset_id "$asset")" ] && [ -n "$id" ]; then
        rename_asset "$id" "$asset"
        read_page
    fi
}

unsettled() {
    settle || true
    echo "$pointer could not take the APK of $version_code; run this again to finish" >&2
    exit 1
}

# Before anything can stop this run: a page whose version line cannot be read should
# still serve the APK it had.
settle
version_code=$(named_version "$page")
if [ -z "$version_code" ]; then
    echo "$pointer does not start with its version line; refusing to guess which APK it should carry" >&2
    exit 1
fi
tag="river-pilot-android/$version_code"
published=$(release "$tag")
if ! jq -e --arg asset "$asset" \
    '. != null and ([.assets[] | select(.name == $asset and .state == "uploaded")] | length == 1)' <<< "$published" > /dev/null; then
    echo "$pointer names $version_code, but $tag is not a published release with $asset" >&2
    exit 1
fi

# The APK $tag holds, by the SHA-256 GitHub reports for it. Every asset uploaded since
# GitHub began reporting one has it, and a release the page comes to name is new.
wanted=$(jq -r --arg asset "$asset" '.assets[] | select(.name == $asset) | .digest // empty' <<< "$published")
if [ -z "$wanted" ]; then
    echo "GitHub reports no SHA-256 for the $asset of $tag; cannot tell which APK $pointer should carry" >&2
    exit 1
fi

if [ -n "$(asset_id "$asset" "$wanted")" ]; then
    echo "$pointer already carries the APK of $version_code"
else
    new=$(asset_id "$staged" "$wanted")
    if [ -z "$new" ]; then
        remove_assets "$staged"
        gh release download "$tag" --repo "$GITHUB_REPOSITORY" --pattern "$asset" --dir "$work"
        if [ "sha256:$(shasum -a 256 "$work/$asset" | cut -d ' ' -f 1)" != "$wanted" ]; then
            echo "The $asset downloaded from $tag is not the one GitHub lists ($wanted)" >&2
            exit 1
        fi
        mv "$work/$asset" "$work/$staged"
        gh release upload "$pointer" "$work/$staged" --repo "$GITHUB_REPOSITORY"
        read_page
        new=$(asset_id "$staged" "$wanted")
        if [ -z "$new" ]; then
            echo "$pointer does not list $staged as $wanted after its upload; run this again to finish" >&2
            exit 1
        fi
    fi
    # A publisher may have moved the page while the APK uploaded.
    now=$(named_version "$page")
    if [ "$now" != "$version_code" ]; then
        echo "$pointer moved from $version_code to ${now:-an unreadable version} meanwhile; run this again" >&2
        exit 1
    fi
    old=$(asset_id "$asset")
    # A cancelled or timed-out job gets a few seconds before it is killed: enough to put
    # the old APK back. The signal reaches this script only if it is the step's own
    # process, which is why the workflow runs it with exec.
    trap unsettled INT TERM
    if [ -n "$old" ]; then
        # The page has an APK under its own name, so a copy set aside is an older run's.
        remove_assets "$previous"
        rename_asset "$old" "$previous" || unsettled
    fi
    rename_asset "$new" "$asset" || unsettled
    trap - INT TERM
    read_page
    if [ "$(asset_id "$asset")" != "$new" ]; then
        echo "$pointer does not list the APK of $version_code under $asset; run this again to finish" >&2
        exit 1
    fi
    echo "$pointer carries the APK of $version_code"
fi
remove_assets "$staged"
remove_assets "$previous"

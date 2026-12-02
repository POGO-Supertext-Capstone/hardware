# shellcheck shell=bash
# gets the Supertext server for the Pi. sourced by deploy.sh and setup_pi.sh
# it only defines functions and does nothing when run on its own
#
# the Supertext repo's release workflow builds the server on GitHub on every push
# to main and attaches the Pi build to a new release
# the newest release is used, whether or not it is marked as a pre-release, unless POGO_RELEASE_TAG
# names one: the build tested during rehearsal, or an older one to go back to

RELEASE_REPO="${POGO_RELEASE_REPO:-POGO-Supertext-Capstone/Supertext}"
RELEASE_ASSET="supertext_linux_arm64"
RELEASES_URL="https://github.com/$RELEASE_REPO/releases"
NO_INTERNET="While wlan0 is the Supertext hotspot the Pi has no internet; connect ethernet or wi-fi adapter and retry."

# check_server_file FILE [NAME]: dies unless FILE is a 64-bit ARM Linux program
# this catches a windows or PC build copied over by mistake before it replaces the working server
check_server_file() {
    local header
    [[ -f "$1" ]] || die "${2:-$1} does not exist."
    header="$(od -An -tx1 -N20 -- "$1" | tr -d ' \n')"
    [[ "$header" == 7f454c4602* && "${header:36:4}" == b700 ]] || \
        die "${2:-$1} is not a 64-bit ARM Linux program, the kind the Pi runs. Build it with GOOS=linux and GOARCH=arm64."
}

# get_server FILE [LOCAL_FILE]: puts the server in FILE, copied from LOCAL_FILE
# if one is given, otherwise downloaded from a release
get_server() {
    local file="$1" local_file="${2:-}" latest

    if [[ -n "$local_file" ]]; then
        check_server_file "$local_file"
        cp -- "$local_file" "$file"
        RELEASE_TAG="local file $(basename -- "$local_file")"
        return
    fi

    # .../releases/latest redirects to .../releases/tag/<latest tag> 
    # reading the tag first means build/RELEASE records which build this is
    # and the download below gets that exact build
    RELEASE_TAG="${POGO_RELEASE_TAG:-}"
    if [[ -z "$RELEASE_TAG" ]]; then
        log "Looking up the latest release of $RELEASE_REPO"
        latest="$(curl -fsSL --connect-timeout 10 -o /dev/null -w '%{url_effective}' "$RELEASES_URL/latest")" || \
            die "Could not reach GitHub. $NO_INTERNET"
        [[ "$latest" == */releases/tag/* ]] || die "$RELEASE_REPO has no releases yet."
        RELEASE_TAG="${latest##*/}"
    fi

    # -L follows GitHub's redirect to the file, -f fails on a missing file
    # instead of saving GitHub's error page, and -o writes to the temporary name
    # the caller gave, so a half-finished download never replaces the live server
    log "Downloading $RELEASE_ASSET from release $RELEASE_TAG"
    curl -fsSL --retry 3 --connect-timeout 10 -o "$file" "$RELEASES_URL/download/$RELEASE_TAG/$RELEASE_ASSET" || \
        die "Could not download $RELEASE_ASSET from release $RELEASE_TAG. Check the tag name. $NO_INTERNET"
    check_server_file "$file" "$RELEASE_ASSET from release $RELEASE_TAG"
}

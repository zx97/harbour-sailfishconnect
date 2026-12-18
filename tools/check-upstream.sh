#!/usr/bin/env bash
#
# Report the state of the upstream project and of our pull requests, and
# notify when something changed since the previous run.
#
# Every pull request authored by AUTHOR on UPSTREAM_REPO is followed. The
# first run records the current state and sends a summary. Afterwards a
# notification is only sent when a pull request or the upstream branch moved.
#
# Usage:
#   tools/check-upstream.sh [--dry-run] [--force] [--no-notify]
#
# Options:
#   --dry-run     print the report, change no state, send nothing
#   --force       notify even when nothing changed
#   --no-notify   print the report and record the state, send nothing
#
# Environment:
#   UPSTREAM_REPO   default R1tschY/harbour-sailfishconnect
#   FORK            default zx97/harbour-sailfishconnect
#   AUTHOR          default zx97 (GitHub login whose pull requests are followed)
#   NTFY_URL        default https://ntfy.sh/Openc0d3_M4nu
#   MAIL_TO         default manuel.flury@gmail.com
#   GITHUB_TOKEN    optional, raises the API rate limit (GH_TOKEN is used
#                   when GITHUB_TOKEN is not set)
#
# Exit status: 0 on success (changed or not), 1 on a network or API error.

set -u

UPSTREAM_REPO=${UPSTREAM_REPO:-R1tschY/harbour-sailfishconnect}
FORK=${FORK:-zx97/harbour-sailfishconnect}
AUTHOR=${AUTHOR:-zx97}
NTFY_URL=${NTFY_URL:-https://ntfy.sh/Openc0d3_M4nu}
MAIL_TO=${MAIL_TO:-manuel.flury@gmail.com}
STATE_DIR=${XDG_STATE_HOME:-$HOME/.local/state}/sailfish-connect
STATE_FILE=$STATE_DIR/upstream-state

DRY_RUN=0
FORCE=0
NOTIFY=1
for argument in "$@"; do
    case "$argument" in
        --dry-run) DRY_RUN=1; NOTIFY=0 ;;
        --force) FORCE=1 ;;
        --no-notify) NOTIFY=0 ;;
        -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) printf 'Unknown option: %s\n' "$argument" >&2; exit 1 ;;
    esac
done

command -v curl >/dev/null || { echo "curl is required" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

if [ -z "${GITHUB_TOKEN:-}" ] && [ -n "${GH_TOKEN:-}" ]; then
    GITHUB_TOKEN=$GH_TOKEN
fi

api() {
    local path=$1
    local headers=(-H "Accept: application/vnd.github+json"
                   -H "User-Agent: sailfishconnect-upstream-check")
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        headers+=(-H "Authorization: Bearer $GITHUB_TOKEN")
    fi
    curl -fsS --max-time 20 "${headers[@]}" "https://api.github.com$path"
}

die() {
    printf '%s\n' "$1" >&2
    exit 1
}

if ! pulls=$(api "/repos/$UPSTREAM_REPO/pulls?state=all&per_page=100"); then
    die "Cannot read the pull requests of $UPSTREAM_REPO (network or API error)"
fi
api_message=$(printf '%s' "$pulls" | jq -r 'if type == "object" then (.message // empty) else empty end')
case "$api_message" in
    "API rate limit"*|"Not Found"*) die "GitHub API: $api_message" ;;
esac

if ! upstream=$(api "/repos/$UPSTREAM_REPO/commits/master"); then
    die "Cannot read the master branch of $UPSTREAM_REPO"
fi

upstream_sha=$(printf '%s' "$upstream" | jq -r '.sha[0:8]')
upstream_date=$(printf '%s' "$upstream" | jq -r '.commit.committer.date')
upstream_subject=$(printf '%s' "$upstream" | jq -r '.commit.message | split("\n")[0]')

# Previous state: "upstream <sha>" and "pr <num> <state> <merged> <updated>
# <comments> <review comments> <reviews>" lines.
declare -A PREV
previous_upstream=""
first_run=1
if [ -r "$STATE_FILE" ]; then
    first_run=0
    while read -r kind a b c d e f g; do
        case "$kind" in
            upstream) previous_upstream="$a" ;;
            pr) [ -n "${a:-}" ] && PREV[$a]="$b $c $d ${e:-0} ${f:-0} ${g:-0}" ;;
        esac
    done <"$STATE_FILE"
fi

report=""
changes=()
state_out="upstream $upstream_sha"$'\n'
count=0

while IFS=$'\t' read -r num state merged updated title; do
    [ -z "${num:-}" ] && continue
    count=$((count + 1))

    prev=${PREV[$num]:-}
    pstate="" pmerged="" pupdated="" pcomments=0 prcomments=0 previews=0
    if [ -n "$prev" ]; then
        read -r pstate pmerged pupdated pcomments prcomments previews <<<"$prev"
    fi

    # The counters and the reviews are only requested when the pull request
    # moved; the list endpoint does not carry the comment counts.
    comments=$pcomments rcomments=$prcomments reviews=$previews
    if [ -z "$prev" ] || [ "$pupdated" != "$updated" ]; then
        if detail=$(api "/repos/$UPSTREAM_REPO/pulls/$num" 2>/dev/null); then
            comments=$(printf '%s' "$detail" | jq -r '.comments // 0')
            rcomments=$(printf '%s' "$detail" | jq -r '.review_comments // 0')
        fi
        if rv=$(api "/repos/$UPSTREAM_REPO/pulls/$num/reviews" 2>/dev/null); then
            reviews=$(printf '%s' "$rv" | jq -r 'length')
        fi
    fi

    state_out+="$(printf 'pr %s %s %s %s %s %s %s' \
        "$num" "$state" "$merged" "$updated" "$comments" "$rcomments" "$reviews")"$'\n'


    merged_info=""
    [ "$merged" = "true" ] && merged_info=", merged"
    report+="$(printf 'PR #%s (%s%s)\n  %s\n  updated %s, %s comment(s), %s review comment(s), %s review(s)\n  https://github.com/%s/pull/%s' \
        "$num" "$state" "$merged_info" "$title" "$updated" \
        "$comments" "$rcomments" "$reviews" "$UPSTREAM_REPO" "$num")"$'\n'

    if [ "$first_run" = 1 ]; then
        continue
    fi
    if [ -z "$prev" ]; then
        changes+=("new PR #$num: $title")
        continue
    fi
    [ "$state" != "$pstate" ] && changes+=("PR #$num is now $state")
    [ "$merged" = "true" ] && [ "$pmerged" != "true" ] && changes+=("PR #$num was merged")
    [ "$updated" != "$pupdated" ] && changes+=("PR #$num: activity")
    [ "$comments" -gt "${pcomments:-0}" ] &&
        changes+=("PR #$num: $((comments - pcomments)) new comment(s)")
    [ "$rcomments" -gt "${prcomments:-0}" ] &&
        changes+=("PR #$num: $((rcomments - prcomments)) new review comment(s)")
    [ "$reviews" -gt "${previews:-0}" ] &&
        changes+=("PR #$num: $((reviews - previews)) new review(s)")
done < <(printf '%s' "$pulls" |
    jq -r --arg author "$AUTHOR" '
        .[] | select(.user.login == $author) |
        [.number, .state, (.merged_at != null), .updated_at,
         .title] | @tsv')

if [ "$first_run" = 0 ] && [ "$upstream_sha" != "${previous_upstream:-}" ]; then
    changes+=("upstream master moved to $upstream_sha")
fi

report+=$(printf '\nUpstream master: %s (%s)\n  %s\nOur fork master: https://github.com/%s/commits/master' \
    "$upstream_sha" "$upstream_date" "$upstream_subject" "$FORK")

if [ "$first_run" = 1 ]; then
    changes=("first run, $count pull request(s) recorded")
fi

printf '%s' "$report"
if [ ${#changes[@]} -gt 0 ]; then
    printf '\nChanges:\n'
    printf '  - %s\n' "${changes[@]}"
else
    printf '\nNo change.\n'
fi

notify_ntfy() {
    local title=$1
    local body=$2
    curl -fsS --max-time 20 -H "Title: $title" -H "Tags: bell" \
        -d "$body" "$NTFY_URL" >/dev/null
}

notify_mail() {
    local subject=$1
    local body=$2
    if ! command -v mail >/dev/null; then
        printf 'mail(1) not available, email not sent\n' >&2
        return 1
    fi
    printf '%s\n' "$body" | mail -s "$subject" "$MAIL_TO"
}

if [ "$DRY_RUN" = 0 ]; then
    mkdir -p "$STATE_DIR"
    printf '%s' "$state_out" >"$STATE_FILE"
fi

if [ "$NOTIFY" = 1 ] && { [ ${#changes[@]} -gt 0 ] || [ "$FORCE" = 1 ]; }; then
    if [ ${#changes[@]} -gt 0 ]; then
        summary="KDE Connect: ${changes[*]}"
    else
        summary="KDE Connect: forced report"
    fi

    notify_ntfy "KDE Connect upstream" "$summary" ||
        printf 'ntfy notification failed\n' >&2
    notify_mail "[sailfishconnect] upstream: $summary" "$report
Changes:
  $(printf '%s\n  ' "${changes[@]:-none}")" ||
        printf 'email notification failed\n' >&2
fi

exit 0

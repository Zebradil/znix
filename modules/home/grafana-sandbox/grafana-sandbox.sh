#!/usr/bin/env bash
#
# Uploads, renders and deletes dashboard drafts in the "Agent sandbox" folder of
# the homelab Grafana. The service account can write to that folder only, so
# Grafana itself rejects anything outside it.
#
# $GRAFANA_SANDBOX_TOKEN_FILE holds its token. On the agent box it is unset and
# $GRAFANA_SANDBOX_API points at a proxy that adds the token.

set -euo pipefail
# Without this, bash ignores failures inside $(...).
shopt -s inherit_errexit

url=https://grafana.lan.zebradil.dev
api_url=${GRAFANA_SANDBOX_API:-$url}
folder=eg8d6gfjqh9fkf

usage() {
    cat <<EOF
Usage: grafana-sandbox push FILE
       grafana-sandbox shot UID PNG [PARAM=VALUE...]
       grafana-sandbox delete UID

Drafts live in the "Agent sandbox" folder of $url
under the UID sandbox-<dashboard UID>; UID works with or without the prefix.

  push    create or overwrite the draft from a dashboard JSON file (classic or
          schema v2) and print its URL
  shot    save a screenshot of the draft. PARAM is any dashboard URL parameter:
            from=now-1h  viewPanel=4  dtab=sizing  var-node=d1  width=1600
          height=-1 captures the full page
  delete  delete the draft
EOF
}

die() {
    echo "grafana-sandbox: $*" >&2
    exit 1
}

# Grafana accepts at most 40 characters. The character check also keeps "../"
# out of the request path.
draft_uid() {
    [[ $1 =~ ^[A-Za-z0-9_-]+$ ]] || die "invalid dashboard UID: '$1'"
    local uid=sandbox-${1#sandbox-}
    echo "${uid:0:40}"
}

# api OUTPUT PATH [CURL_ARG...]: saves the response to OUTPUT, prints it on failure.
api() {
    local out=$1 path=$2 token auth=''
    shift 2
    if [[ ${GRAFANA_SANDBOX_TOKEN_FILE:-} ]]; then
        token=$(cat "$GRAFANA_SANDBOX_TOKEN_FILE") || die "cannot read the Grafana token"
        auth="Authorization: Bearer $token"
    fi
    # A file descriptor keeps the token out of the process list.
    curl --silent --show-error --fail-with-body --output "$out" "$api_url$path" \
        --header @<(printf '%s\n' "$auth") "$@" ||
        die "$path failed: $(cat "$out")"
}

push() {
    local file=$1 uid version
    uid=$(jq -r '.metadata.name // .uid // ""' "$file")
    uid=$(draft_uid "$uid") || exit 1
    version=$(jq -r '.apiVersion // ""' "$file")
    local args=(--max-time 30 --header 'Content-Type: application/json' --data-binary "@$tmp/body")
    if [[ $version ]]; then
        jq --arg uid "$uid" --arg folder "$folder" \
            '.metadata = {name: $uid, annotations: {"grafana.app/folder": $folder}}' "$file" >"$tmp/body"
        api "$tmp/out" "/apis/$version/namespaces/default/dashboards/$uid" --request PUT "${args[@]}"
    else
        jq --arg uid "$uid" --arg folder "$folder" \
            '{dashboard: (. + {id: null, uid: $uid}), folderUid: $folder, overwrite: true}' "$file" >"$tmp/body"
        api "$tmp/out" /api/dashboards/db --request POST "${args[@]}"
    fi
    echo "$url/d/$uid"
}

shot() {
    local uid png=$2 param args=()
    uid=$(draft_uid "$1") || exit 1
    shift 2
    # Grafana reads the first value of a repeated parameter, so the defaults go last.
    for param in "$@" width=1200 height=900 kiosk=true; do
        [[ $param == *=* ]] || die "expected PARAM=VALUE, got '$param'"
        args+=(--data-urlencode "$param")
    done
    api "$tmp/out" "/render/d/$uid" --max-time 90 --get "${args[@]}"
    # An expired token gets a redirect to the login page, which curl counts as success.
    [[ $(head -c 4 "$tmp/out" | tail -c 3) == PNG ]] || die "Grafana returned no image for $uid"
    cp "$tmp/out" "$png"
    echo "$png"
}

delete() {
    local uid
    uid=$(draft_uid "$1") || exit 1
    api "$tmp/out" "/api/dashboards/uid/$uid" --max-time 30 --request DELETE
    echo "deleted $uid"
}

self_test() {
    # shellcheck disable=SC2329 # called by api
    curl() {
        printf '%s\n' "$@" >"$tmp/args"
        printf '\x89PNG' >"$tmp/out"
    }
    sent() { grep -qxF -- "$1" "$tmp/args" || die "self-test: '$1' not sent"; }
    body() { jq -e "$1" "$tmp/body" >/dev/null || die "self-test: body does not match $1"; }
    echo token >"$tmp/token"
    GRAFANA_SANDBOX_TOKEN_FILE=$tmp/token

    echo '{"apiVersion": "dashboard.grafana.app/v2", "metadata": {"name": "x"}}' >"$tmp/in"
    push "$tmp/in" >/dev/null
    sent PUT
    sent "$api_url/apis/dashboard.grafana.app/v2/namespaces/default/dashboards/sandbox-x"
    body '.metadata | .name == "sandbox-x" and .annotations["grafana.app/folder"] != null'

    echo '{"id": 7, "uid": "d11cb5b1-cb9b-47a9-98a6-94cc40fbc0a6"}' >"$tmp/in"
    push "$tmp/in" >/dev/null
    sent "$api_url/api/dashboards/db"
    body '.dashboard.id == null and (.dashboard.uid | startswith("sandbox-") and length == 40) and .folderUid != null'

    shot x "$tmp/png" from=now-1h >/dev/null
    sent "$api_url/render/d/sandbox-x"
    sent from=now-1h

    delete sandbox-x >/dev/null
    sent "$api_url/api/dashboards/uid/sandbox-x"

    rm "$tmp/args"
    local uid
    for uid in ../folders/x a/b ''; do
        if (delete "$uid") 2>/dev/null; then die "self-test: accepted UID '$uid'"; fi
    done
    [[ ! -e $tmp/args ]] || die "self-test: sent a request for an invalid UID"
    echo "grafana-sandbox: self-test ok"
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

case "${1:-} $#" in
"push 2") push "$2" ;;
"delete 2") delete "$2" ;;
"--self-test 1") self_test ;;
"-h 1" | "--help 1") usage ;;
*)
    if [[ ${1:-} == shot ]] && (($# >= 3)); then
        shift
        shot "$@"
    else
        usage >&2
        exit 1
    fi
    ;;
esac

#!/usr/bin/env bash
# canonical-repo.sh <owner> <repo>

set -uo pipefail

error() {
  echo "CANONICAL_REPO_ERROR code=$1"
  exit 2
}

[ "$#" -eq 2 ] || error usage
owner="$1"
repo="$2"

script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || error operation
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" >/dev/null 2>&1 || error operation
github_owner_ok "${owner}" || error usage
github_repo_ok "${repo}" || error usage

GH="${GH_BIN:-gh}"
response=$("${GH}" api --hostname github.com "repos/${owner}/${repo}" 2>/dev/null) || error api
printf '%s' "${response}" | jq -e -s '
  length==1 and (.[0]|type)=="object"
  and (.[0].owner.login|type)=="string"
  and (.[0].name|type)=="string"
  and (.[0].full_name|type)=="string"
  and (.[0].html_url|type)=="string"
  and .[0].full_name==(.[0].owner.login+"/"+.[0].name)
  and .[0].html_url==("https://github.com/"+.[0].full_name)' >/dev/null 2>&1 || error response

canonical_owner=$(printf '%s' "${response}" | jq -er '.owner.login' 2>/dev/null) || error response
canonical_repo=$(printf '%s' "${response}" | jq -er '.name' 2>/dev/null) || error response
github_owner_ok "${canonical_owner}" || error response
github_repo_ok "${canonical_repo}" || error response

printf 'CANONICAL_REPO owner=%s repo=%s\n' "${canonical_owner}" "${canonical_repo}"

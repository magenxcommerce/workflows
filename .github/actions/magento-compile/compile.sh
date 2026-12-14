#!/usr/bin/env bash
# Installs the module in $MODULE_PATH into a minimal Magento project and runs
# setup:di:compile against it. Fails on what a deploy would fail on:
#   - composer cannot resolve the module next to Magento (version conflicts),
#   - a class cannot be loaded or generated (incompatible overrides, missing
#     classes, broken di.xml) during setup:di:compile.
#
# Environment (all set by action.yml):
#   MODULE_PATH        module checkout (absolute or relative to the cwd)
#   MAGENTO_VERSION    magento/project-community-edition version
#   REPOSITORY_URL     composer repository holding magento/* packages
#   PROJECT_DIR        where the Magento project is created (must not exist)
#   EXTRA_PACKAGES     space-separated extra requires, e.g. packages the module
#                      only suggests but whose connector code it ships
#   REPLACE_FILE       JSON object merged into the project's "replace"
#   ADVISORIES_FILE    JSON object (advisory ID => reason) merged into
#                      config.policy.advisories.ignore-id
#   COMPOSER_AUTH      credentials, kept in the environment (never auth.json)
#   MAGENX_MODULES_TOKEN  optional; read access to private magenxcommerce/* repos
set -euo pipefail

module_dir="$(cd "$MODULE_PATH" && pwd)"
manifest="$module_dir/composer.json"
[ -f "$manifest" ] || { echo "::error::no composer.json in $module_dir"; exit 1; }
name="$(jq -r '.name // empty' "$manifest")"
[ -n "$name" ] || { echo "::error::$manifest has no \"name\""; exit 1; }
[ -e "$PROJECT_DIR" ] && { echo "::error::$PROJECT_DIR already exists"; exit 1; }

echo "::group::Create magento/project-community-edition $MAGENTO_VERSION"
composer create-project --no-interaction --no-progress --no-install \
  --repository-url="$REPOSITORY_URL" \
  "magento/project-community-edition=$MAGENTO_VERSION" "$PROJECT_DIR"
echo "::endgroup::"

cd "$PROJECT_DIR"

# The project points at repo.magento.com; a mirror given as REPOSITORY_URL
# replaces it so every magento/* package comes from the same place.
if [ "$REPOSITORY_URL" != "https://repo.magento.com/" ]; then
  jq --arg url "$REPOSITORY_URL" \
    '.repositories |= (if type == "object" then with_entries(if .value.url == "https://repo.magento.com/" then .value.url = $url else . end)
                       else map(if .url == "https://repo.magento.com/" then .url = $url else . end) end)' \
    composer.json > composer.json.tmp && mv composer.json.tmp composer.json
fi

# Same trimmed module set as production: the replaced packages are never
# installed, so a module that silently depends on one fails here too.
jq --slurpfile replace "$REPLACE_FILE" '.replace = ((.replace // {}) + $replace[0])' \
  composer.json > composer.json.tmp && mv composer.json.tmp composer.json

# Same advisory exceptions as production. Composer refuses every version of a
# package with an open advisory, and Magento requires some that have no fixed
# release in the range it allows (web-token/jwt-framework ^3.4).
jq --slurpfile ignore "$ADVISORIES_FILE" \
  '.config.policy.advisories["ignore-id"] = ((.config.policy.advisories["ignore-id"] // {}) + $ignore[0])' \
  composer.json > composer.json.tmp && mv composer.json.tmp composer.json

# The module under test comes from the checkout. A path repository with a
# fixed version keeps the require independent of the branch or tag checked out.
repos="$(jq -n --arg url "$module_dir" --arg name "$name" \
  '[{type: "path", url: $url, options: {symlink: false, versions: {($name): "dev-ci"}}}]')"

# Sibling modules (magenxcommerce/module-x lives at github.com/magenxcommerce/module-x)
# are private, so they resolve only with a token.
mapfile -t siblings < <(jq -r '(.require // {}) | keys[] | select(startswith("magenxcommerce/"))' "$manifest")
if [ "${#siblings[@]}" -gt 0 ]; then
  if [ -z "${MAGENX_MODULES_TOKEN:-}" ]; then
    echo "::error::$name requires ${siblings[*]}; pass MAGENX_MODULES_TOKEN so they can be installed"
    exit 1
  fi
  for sibling in "${siblings[@]}"; do
    repos="$(jq --arg url "https://github.com/$sibling.git" '. + [{type: "vcs", url: $url}]' <<< "$repos")"
  done
fi

# Our repositories go first so they win over anything with the same name.
jq --argjson ours "$repos" \
  '.repositories = ($ours + (if (.repositories | type) == "object" then [.repositories[]] else (.repositories // []) end))' \
  composer.json > composer.json.tmp && mv composer.json.tmp composer.json

# A word-split list is intended: each extra package is its own argument.
# shellcheck disable=SC2206
extra=($EXTRA_PACKAGES)

echo "::group::composer require $name ${extra[*]}"
if ! composer require --no-interaction --no-progress --update-no-dev \
  "$name:dev-ci" "${extra[@]}"; then
  echo "::error::$name does not install next to Magento $MAGENTO_VERSION (see the composer output above)"
  exit 1
fi
echo "::endgroup::"

echo "::group::module:enable --all"
php bin/magento module:enable --all
echo "::endgroup::"

# setup:di:compile loads every class of every enabled module. An incompatible
# method override or a missing parent class is a fatal error here, exactly as
# in a deploy. Some generator errors are printed without a failing exit code,
# so the output is checked as well.
log="$(mktemp)"
status=0
php -d memory_limit=-1 bin/magento setup:di:compile 2>&1 | tee "$log" || status=$?
if [ "$status" -ne 0 ] || grep -qE 'PHP Fatal error|Errors during compilation|^\s*In [A-Za-z]+\.php line [0-9]+:' "$log"; then
  echo "::error::setup:di:compile failed with $name installed (see the output above)"
  exit 1
fi
echo "setup:di:compile passed with $name on Magento $MAGENTO_VERSION"

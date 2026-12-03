#!/bin/bash
# The steps of the local check (.dev-tools/config), run by `dev-tools check` in a clean copy of
# what is checked. Each step needs only Docker (and Node for the tests); none needs PHP on the Mac.
#
#   scripts/check.sh php-lint   php -l on every PHP file git tracks, in PHP 7.4 (the plugin's
#                               "Requires PHP") and in the newest PHP
#   scripts/check.sh phpcs      PHPCS with the WordPress standards, on the files .phpcs.xml.dist
#                               names (those that pass so far)
#   scripts/check.sh wp-tests   the behaviour tests (npm test) and the PHPUnit tests
#                               (npm run test:unit) against a wp-env test site of the check's own
#
# wp-tests runs the wp-env test site (.wp-env.tests.json) from a copy of the commit in a fixed
# folder, the main checkout's .git/sermon-browser-check/sermon-browser, so that wp-env reuses its
# environment (images, WordPress, database) from one check to the next, and the plugin's folder is
# called sermon-browser, as it must be. It serves the site on port 8893, so the development site
# (8890) and the test site npm start runs (8891) can keep running beside it, and stops it at the
# end. dev-tools runs this step in its Docker queue, one at a time on this Mac, so two checks never
# share the folder.
set -euo pipefail

step="${1:-}"
cd "$(dirname "$0")/.."

# Every PHP file git tracks, NUL-separated.
php_files() {
    git ls-files -z -- '*.php'
}

case "$step" in
php-lint)
    status=0
    for image in php:7.4-cli composer:2; do
        echo "php -l in $image"
        # Pulled first, so that Docker's progress isn't taken for lint output.
        docker image inspect "$image" > /dev/null 2>&1 || docker pull -q "$image" > /dev/null
        # composer:2 is there for its PHP, the newest release. One file a call: before PHP 8.3,
        # php -l checks only the first file it is given.
        if ! php_files | docker run --rm -i -v "$PWD":/app:ro -w /app "$image" \
            sh -c 'xargs -0 -n 1 -P 8 php -l | grep -v "^No syntax errors"; exit 0' > lint.out 2>&1; then
            status=1
        fi
        if [ -s lint.out ]; then
            cat lint.out
            status=1
        fi
        rm -f lint.out
    done
    exit "$status"
    ;;
phpcs)
    # Composer's cache is a Docker volume of its own, so the packages are downloaded once.
    docker run --rm -v "$PWD":/app -w /app -v sermon-browser-check-composer:/tmp/cache composer:2 \
        sh -c 'composer install --quiet --no-interaction --no-progress && vendor/bin/phpcs -q'
    ;;
wp-tests)
    common="$(cd "$(git rev-parse --git-common-dir)" && pwd)"
    site="$common/sermon-browser-check/sermon-browser"
    mkdir -p "$site"
    # The clean copy holds only what is committed (and what earlier steps made: vendor). Its .git
    # file is not wanted, and node_modules and vendor are kept from the last run.
    rsync -a --delete --exclude=/.git --exclude=/node_modules --exclude=/vendor \
        --exclude=/.wp-env.tests.override.json ./ "$site/"
    cd "$site"
    printf '{ "port": 8893 }\n' > .wp-env.tests.override.json
    # node_modules is made again when package.json or package-lock.json changes, so that npm ci
    # still fails here when the two disagree, as it would on a clean clone.
    if ! cat package.json package-lock.json | cmp -s - node_modules/.check-lock 2> /dev/null; then
        npm ci --no-audit --no-fund
        cat package.json package-lock.json > node_modules/.check-lock
    fi
    # The site is stopped however the step ends; a stop that fails is said, not hidden, though the
    # step's result is the tests' (the next check's start takes the site as it finds it).
    trap 'npx wp-env stop --config=.wp-env.tests.json > /dev/null 2>&1 || echo "Warning: wp-env could not stop the check'"'"'s site (port 8893)." >&2' EXIT
    npx wp-env start --config=.wp-env.tests.json
    SB_TEST_SITE=http://localhost:8893 npm test
    npm run test:unit
    ;;
*)
    echo "Usage: scripts/check.sh php-lint|phpcs|wp-tests" >&2
    exit 2
    ;;
esac

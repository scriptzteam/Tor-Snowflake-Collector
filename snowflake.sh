#!/usr/bin/env bash
set -euo pipefail

: "${SNOWFLAKE_RUN:?Missing SNOWFLAKE_RUN secret}"

wget -q -O snowflake-run.sh "$SNOWFLAKE_RUN"
bash snowflake-run.sh

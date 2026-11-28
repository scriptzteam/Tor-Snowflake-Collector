#!/usr/bin/env bash

wget ${{ secrets.SNOWFLAKE_RUN }}
bash snowflake-run.sh

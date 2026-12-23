#!/usr/bin/env bash
# exchange skill test suite. Non-zero exit fails CI.
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE" && PYTHONDONTWRITEBYTECODE=1 python3 -m unittest -v test_exchange test_exchange_comm test_exchange_screen test_exchange_pull test_exchange_relay_watch

#!/bin/bash
# Double-click: build SlowFlowX, (re)generate the synthetic corpus if missing, run the evaluation.
# Writes TestData/synthetic/report-<label>.md (label = first argument or "current").
cd "$(dirname "$0")/../.." || exit 1
LABEL="${1:-current}"
mkdir -p build
LOG=build/eval.log
{
  [ -d TestData/synthetic ] || python3 Tools/eval/make_corpus.py TestData/synthetic
  ./Scripts/build_app.sh release arm64 || exit 1
  ./build/arm64/SlowFlowX.app/Contents/MacOS/SlowFlowX --eval "$PWD/TestData/synthetic" --label "$LABEL"
  echo "EVAL STATUS: $?"
} 2>&1 | tee "$LOG"

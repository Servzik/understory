#!/usr/bin/env bash
# build-step.sh <dockerfile> <context> <tag>: build, and report what happened to the `go build` step
# (CACHED, or DONE with its duration), parsed from BuildKit's plain progress output.
out=$(docker build --load --progress=plain -f "$1" -t "$3" "$2" 2>&1)
id=$(echo "$out" | grep -m1 -E '^#[0-9]+ \[.*go build' | cut -d' ' -f1)
echo "$out" | grep -E "^$id (CACHED|DONE)" | tail -1 | sed "s/^$id //"

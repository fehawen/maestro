#!/bin/sh

set -eu

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "usage: $0 RUN [OUTPUT]" >&2
    exit 1
fi

RUN=$1
OUTPUT=${2:-analysis}

if [ ! -d "$RUN" ]; then
    echo "error: run directory does not exist: $RUN" >&2
    exit 1
fi

if [ ! -f "$RUN/manifest.json" ]; then
    echo "error: not a collector run: $RUN" >&2
    exit 1
fi

if [ ! -f "$RUN/observations.jsonl" ]; then
    echo "error: observations.jsonl not found: $RUN" >&2
    exit 1
fi

if [ ! -f "$RUN/responses.jsonl" ]; then
    echo "error: responses.jsonl not found: $RUN" >&2
    exit 1
fi

if [ ! -f "$RUN/artifacts.jsonl" ]; then
    echo "error: artifacts.jsonl not found: $RUN" >&2
    exit 1
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)

RUN_ID=$(basename "$RUN")
ANALYSIS_DIR="$OUTPUT/$RUN_ID"

mkdir -p "$ANALYSIS_DIR"

MODEL=${MODEL:-gpt-5.6-luna}

OUTPUT_FILE="$ANALYSIS_DIR/pages.txt"

if [ ! -f "$OUTPUT_FILE" ]; then
    echo "Analyzing pages..."

    TMP_FILE=$(mktemp "$ANALYSIS_DIR/.pages.txt.XXXXXX")

    if osai \
        -model "$MODEL" \
        -system "@$SCRIPT_DIR/prompts/system-v1.txt" \
        -prompt "@$SCRIPT_DIR/prompts/pages-v1.txt" \
        -input "$RUN/observations.jsonl" \
        > "$TMP_FILE"
    then
        mv "$TMP_FILE" "$OUTPUT_FILE"
    else
        rm -f "$TMP_FILE"
        exit 1
    fi
fi

OUTPUT_FILE="$ANALYSIS_DIR/responses.txt"

if [ ! -f "$OUTPUT_FILE" ]; then
    echo "Analyzing responses..."

    TMP_FILE=$(mktemp "$ANALYSIS_DIR/.responses.txt.XXXXXX")

    if osai \
        -model "$MODEL" \
        -system "@$SCRIPT_DIR/prompts/system-v1.txt" \
        -prompt "@$SCRIPT_DIR/prompts/responses-v1.txt" \
        -input "$RUN/responses.jsonl" \
        > "$TMP_FILE"
    then
        mv "$TMP_FILE" "$OUTPUT_FILE"
    else
        rm -f "$TMP_FILE"
        exit 1
    fi
fi

OUTPUT_FILE="$ANALYSIS_DIR/javascript.txt"

if [ ! -f "$OUTPUT_FILE" ]; then
    echo "Analyzing javascript..."

    META_FILE=$(mktemp "$ANALYSIS_DIR/.javascript-meta.XXXXXX")
    INPUT_FILE=$(mktemp "$ANALYSIS_DIR/.javascript-input.XXXXXX")
    TMP_FILE=$(mktemp "$ANALYSIS_DIR/.javascript.txt.XXXXXX")

    jq -r -s \
        --argjson origins "$(jq -c '.origins' "$RUN/manifest.json")" '
        map(select(.type == "script"))
        | map(
            . + {
                origin: (
                    .url
                    | capture("^(?<origin>[^/]+://[^/]+)")
                    | .origin
                )
            }
        )
        | group_by(.sha256)
        | map({
            sha256: .[0].sha256,
            path: .[0].path,
            urls: ([.[].url] | unique),
            origins: ([.[].origin] | unique)
        })
        | map(select(any(.origins[]; . as $origin | $origins | index($origin) != null)))
        | .[]
        | @base64
    ' "$RUN/artifacts.jsonl" > "$META_FILE"

    : > "$INPUT_FILE"

    while IFS= read -r encoded
    do
        artifact=$(printf '%s' "$encoded" | base64 -d)
        sha256=$(printf '%s' "$artifact" | jq -r '.sha256')
        path=$(printf '%s' "$artifact" | jq -r '.path')

        {
            printf '===== ARTIFACT =====\n'
            printf 'Type: script\n'
            printf 'SHA-256: %s\n' "$sha256"
            printf 'Path: %s\n' "$path"
            printf 'Source URLs:\n'

            printf '%s' "$artifact" |
                jq -r '.urls[] | "  " + .'

            printf '\n----- SOURCE -----\n\n'
            cat "$RUN/$path"
            printf '\n\n'
        } >> "$INPUT_FILE"
    done < "$META_FILE"

    rm -f "$META_FILE"

    if osai \
        -model "$MODEL" \
        -system "@$SCRIPT_DIR/prompts/system-v1.txt" \
        -prompt "@$SCRIPT_DIR/prompts/javascript-v1.txt" \
        -input "$INPUT_FILE" \
        > "$TMP_FILE"
    then
        mv "$TMP_FILE" "$OUTPUT_FILE"
        rm -f "$INPUT_FILE"
    else
        rm -f "$TMP_FILE" "$INPUT_FILE"
        exit 1
    fi
fi

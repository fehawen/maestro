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

PAGES_PROVIDER=${PAGES_PROVIDER:-openai}
PAGES_MODEL=${PAGES_MODEL:-gpt-5.6-luna}

RESPONSES_PROVIDER=${RESPONSES_PROVIDER:-openai}
RESPONSES_MODEL=${RESPONSES_MODEL:-gpt-5.6-luna}

JAVASCRIPT_PROVIDER=${JAVASCRIPT_PROVIDER:-xai}
JAVASCRIPT_MODEL=${JAVASCRIPT_MODEL:-grok-4.7}

CSS_PROVIDER=${CSS_PROVIDER:-openai}
CSS_MODEL=${CSS_MODEL:-gpt-5.6-luna}

REPORT_PROVIDER=${REPORT_PROVIDER:-openai}
REPORT_MODEL=${REPORT_MODEL:-gpt-5.6-sol}

if [ ! -f "$ANALYSIS_DIR/pages.txt" ]; then
    require_api_key "$PAGES_PROVIDER"
fi

if [ ! -f "$ANALYSIS_DIR/responses.txt" ]; then
    require_api_key "$RESPONSES_PROVIDER"
fi

if [ ! -f "$ANALYSIS_DIR/javascript.txt" ]; then
    require_api_key "$JAVASCRIPT_PROVIDER"
fi

if [ ! -f "$ANALYSIS_DIR/css.txt" ]; then
    require_api_key "$CSS_PROVIDER"
fi

if [ ! -f "$ANALYSIS_DIR/report.txt" ]; then
    require_api_key "$REPORT_PROVIDER"
fi

OUTPUT_FILE="$ANALYSIS_DIR/pages.txt"

if [ ! -f "$OUTPUT_FILE" ]; then
    echo "Analyzing pages..."

    TMP_FILE=$(mktemp "$ANALYSIS_DIR/.pages.txt.XXXXXX")

    if osai \
        -provider "$PAGES_PROVIDER" \
        -model "$PAGES_MODEL" \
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
else
    echo "Found existing pages analysis, skipping."
fi

OUTPUT_FILE="$ANALYSIS_DIR/responses.txt"

if [ ! -f "$OUTPUT_FILE" ]; then
    echo "Analyzing responses..."

    TMP_FILE=$(mktemp "$ANALYSIS_DIR/.responses.txt.XXXXXX")

    if osai \
        -provider "$RESPONSES_PROVIDER" \
        -model "$RESPONSES_MODEL" \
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
else
    echo "Found existing responses analysis, skipping."
fi

OUTPUT_FILE="$ANALYSIS_DIR/javascript.txt"

if [ ! -f "$OUTPUT_FILE" ]; then
    echo "Analyzing JavaScript..."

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

    if [ ! -s "$INPUT_FILE" ]; then
        printf 'No first-party JavaScript artifacts were found.\n' \
            > "$TMP_FILE"
        mv "$TMP_FILE" "$OUTPUT_FILE"
        rm -f "$INPUT_FILE"
    elif osai \
        -provider "$JAVASCRIPT_PROVIDER" \
        -model "$JAVASCRIPT_MODEL" \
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
else
    echo "Found existing JavaScript analysis, skipping."
fi

OUTPUT_FILE="$ANALYSIS_DIR/css.txt"

if [ ! -f "$OUTPUT_FILE" ]; then
    echo "Analyzing CSS..."

    TMP_FILE=$(mktemp "$ANALYSIS_DIR/.css.txt.XXXXXX")
    INPUT_FILE=$(mktemp "$ANALYSIS_DIR/.css-input.XXXXXX")
    META_FILE=$(mktemp "$ANALYSIS_DIR/.css-meta.XXXXXX")

    jq -r -s \
        --argjson origins "$(jq -c '.origins' "$RUN/manifest.json")" '
        map(select(.type == "stylesheet"))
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
            printf 'Type: stylesheet\n'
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

    if [ ! -s "$INPUT_FILE" ]; then
        printf 'No first-party CSS artifacts were found.\n' \
            > "$TMP_FILE"
        mv "$TMP_FILE" "$OUTPUT_FILE"
        rm -f "$INPUT_FILE"
    elif osai \
        -provider "$CSS_PROVIDER" \
        -model "$CSS_MODEL" \
        -system "@$SCRIPT_DIR/prompts/system-v1.txt" \
        -prompt "@$SCRIPT_DIR/prompts/css-v1.txt" \
        -input "$INPUT_FILE" \
        > "$TMP_FILE"
    then
        mv "$TMP_FILE" "$OUTPUT_FILE"
        rm -f "$INPUT_FILE"
    else
        rm -f "$TMP_FILE" "$INPUT_FILE"
        exit 1
    fi
else
    echo "Found existing CSS analysis, skipping."
fi

OUTPUT_FILE="$ANALYSIS_DIR/report.txt"

if [ ! -f "$OUTPUT_FILE" ]; then
    echo "Generating report..."

    INPUT_FILE=$(mktemp "$ANALYSIS_DIR/.report-input.XXXXXX")
    OUTPUT_TMP=$(mktemp "$ANALYSIS_DIR/.report.txt.XXXXXX")

    {
        printf '===== PAGES ANALYSIS =====\n\n'
        cat "$ANALYSIS_DIR/pages.txt"
        printf '\n\n===== HTTP RESPONSES ANALYSIS =====\n\n'
        cat "$ANALYSIS_DIR/responses.txt"
        printf '\n\n===== JAVASCRIPT ANALYSIS =====\n\n'
        cat "$ANALYSIS_DIR/javascript.txt"
        printf '\n\n===== CSS ANALYSIS =====\n\n'
        cat "$ANALYSIS_DIR/css.txt"
        printf '\n'
    } > "$INPUT_FILE"

    if osai \
        -provider "$REPORT_PROVIDER" \
        -model "$REPORT_MODEL" \
        -system "@$SCRIPT_DIR/prompts/system-v1.txt" \
        -prompt "@$SCRIPT_DIR/prompts/report-v1.txt" \
        -input "$INPUT_FILE" \
        > "$OUTPUT_TMP"
    then
        mv "$OUTPUT_TMP" "$OUTPUT_FILE"
        rm -f "$INPUT_FILE"
    else
        rm -f "$INPUT_FILE" "$OUTPUT_TMP"
        exit 1
    fi
else
    echo "Found existing report, skipping."
fi

require_api_key() {
    provider=$1

    case "$provider" in
        openai)
            key_name=OPENAI_API_KEY
            key_value=${OPENAI_API_KEY:-}
            ;;
        xai)
            key_name=XAI_API_KEY
            key_value=${XAI_API_KEY:-}
            ;;
        *)
            echo "error: unsupported provider: $provider" >&2
            exit 1
            ;;
    esac

    if [ -z "$key_value" ]; then
        echo "error: $key_name is required for a stage that must run" >&2
        exit 1
    fi
}

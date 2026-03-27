#!/bin/bash
# overleaf-diff: Generate a visual diff PDF for Overleaf/LaTeX projects.
# Additions are shown in blue; deletions optionally in red strikethrough.
#
# Usage:
#   ./overleaf-diff.sh <base-commit> [options]
#
# Options:
#   --min-words N      Ignore changes shorter than N consecutive words (default: 1)
#   --show-deletions   Show deletions as red strikethrough (default: hidden)
#   --output DIR       Output directory (default: ./output)
#   --name PREFIX      PDF name prefix (default: project directory name)
#   --no-open          Don't auto-open PDF after generation
#
# Examples:
#   ./overleaf-diff.sh HEAD~5
#   ./overleaf-diff.sh abc1234 --min-words 3
#   ./overleaf-diff.sh abc1234 --min-words 3 --show-deletions
#   ./overleaf-diff.sh abc1234 --output ./build --name MyPaper

set -e

# --- Parse arguments ---
BASE_COMMIT=""
MIN_WORDS=1
SHOW_DEL=false
OUTPUT_DIR=""
NAME_PREFIX=""
AUTO_OPEN=true

while [ $# -gt 0 ]; do
    case "$1" in
        --min-words)      MIN_WORDS="$2"; shift 2 ;;
        --show-deletions) SHOW_DEL=true; shift ;;
        --output)         OUTPUT_DIR="$2"; shift 2 ;;
        --name)           NAME_PREFIX="$2"; shift 2 ;;
        --no-open)        AUTO_OPEN=false; shift ;;
        -*)               echo "Unknown option: $1"; exit 1 ;;
        *)
            if [ -z "$BASE_COMMIT" ]; then
                BASE_COMMIT="$1"
            else
                echo "Unexpected argument: $1"; exit 1
            fi
            shift ;;
    esac
done

if [ -z "$BASE_COMMIT" ]; then
    echo "Usage: $0 <base-commit> [--min-words N] [--show-deletions] [--output DIR] [--name PREFIX]"
    exit 1
fi

# --- Resolve paths ---
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(pwd)"

if [ ! -f "$PROJECT_DIR/main.tex" ]; then
    echo "ERROR: No main.tex found in current directory ($PROJECT_DIR)"
    echo "Run this script from your LaTeX project root."
    exit 1
fi

WORK_DIR="$(mktemp -d)"
OLD_DIR="$(mktemp -d)"

# Resolve HEAD: if merge commit, use second parent for meaningful diff
RESOLVED_HEAD=$(git rev-parse HEAD)
if [ "$(git rev-list --parents -1 "$RESOLVED_HEAD" | wc -w)" -gt 2 ]; then
    RESOLVED_HEAD=$(git rev-parse HEAD^2 2>/dev/null || git rev-parse HEAD^1)
fi

SHORT_BASE=$(git rev-parse --short "$BASE_COMMIT")
SHORT_HEAD=$(git rev-parse --short "$RESOLVED_HEAD")

if [ -z "$NAME_PREFIX" ]; then
    NAME_PREFIX=$(basename "$PROJECT_DIR")
    NAME_PREFIX="$(echo "${NAME_PREFIX:0:1}" | tr '[:lower:]' '[:upper:]')${NAME_PREFIX:1}"
fi

if [ -z "$OUTPUT_DIR" ]; then
    OUTPUT_DIR="$PROJECT_DIR/output"
fi
mkdir -p "$OUTPUT_DIR"

OUTPUT_NAME="${NAME_PREFIX}_diff_${SHORT_BASE}_${SHORT_HEAD}.pdf"

echo "Project:   $PROJECT_DIR"
echo "Base:      $BASE_COMMIT ($SHORT_BASE)"
echo "Head:      $SHORT_HEAD"
echo "Min words: $MIN_WORDS"
echo "Deletions: $([ "$SHOW_DEL" = "true" ] && echo "visible" || echo "hidden")"
echo "Output:    $OUTPUT_DIR/$OUTPUT_NAME"

# --- Extract versions ---
git archive "$RESOLVED_HEAD" | tar -x -C "$WORK_DIR"
git archive "$BASE_COMMIT" | tar -x -C "$OLD_DIR"

# --- Collect changed .tex files ---
CHANGED_TEX=$(git diff --name-only "$BASE_COMMIT" "$RESOLVED_HEAD" -- '*.tex' \
    | grep -v 'main\.tex' \
    | grep -v 'definition' \
    | grep -v 'listing' \
    | grep -v 'backup/' \
    | grep -v 'diagram/' \
    || true)

CHANGED_TABLES=""
CHANGED_SECTIONS=""
for f in $CHANGED_TEX; do
    case "$f" in
        figure/*) CHANGED_TABLES="$CHANGED_TABLES $f" ;;
        *)        CHANGED_SECTIONS="$CHANGED_SECTIONS $f" ;;
    esac
done
CHANGED_TEX="$CHANGED_SECTIONS"

# --- Generate per-file diffs ---
DIFFED_FILES=""
for f in $CHANGED_TEX; do
    if [ -f "$OLD_DIR/$f" ] && [ -f "$WORK_DIR/$f" ]; then
        latexdiff \
            --disable-auto-mbox \
            --exclude-textcmd="section,subsection,subsubsection,subsubsec" \
            --config="MINWORDSBLOCK=$MIN_WORDS" \
            "$OLD_DIR/$f" "$WORK_DIR/$f" 2>/dev/null \
            | sed '/^%DIF/d' \
            | sed '/^%DIFDELCMD/d' \
            | sed 's/\\DIFdelbegin //g; s/\\DIFdelend //g' \
            | sed 's/\\DIFaddbegin //g; s/\\DIFaddend //g' \
            | sed 's/\\DIFaddbeginFL //g; s/\\DIFaddendFL //g' \
            | sed 's/\\DIFdelbeginFL //g; s/\\DIFdelendFL //g' \
            | python3 "$SCRIPT_DIR/strip_short_diff.py" "$MIN_WORDS" \
            | cat -s \
            > "$WORK_DIR/${f%.tex}_diff.tex" \
            && DIFFED_FILES="$DIFFED_FILES $f"
    elif [ ! -f "$OLD_DIR/$f" ] && [ -f "$WORK_DIR/$f" ]; then
        mkdir -p "$(dirname "$OLD_DIR/$f")"
        touch "$OLD_DIR/$f"
        latexdiff \
            --disable-auto-mbox \
            --exclude-textcmd="section,subsection,subsubsection,subsubsec" \
            "$OLD_DIR/$f" "$WORK_DIR/$f" \
            > "$WORK_DIR/${f%.tex}_diff.tex" 2>/dev/null \
            && DIFFED_FILES="$DIFFED_FILES $f"
    fi
done

# --- Handle new table/figure .tex files ---
for f in $CHANGED_TABLES; do
    if [ ! -f "$OLD_DIR/$f" ] && [ -f "$WORK_DIR/$f" ]; then
        sed -E \
            -e 's/\\begin\{table\*\}(\[[^]]*\])?/&\\begingroup\\color{blue}/' \
            -e 's/\\end\{table\*\}/\\endgroup&/' \
            -e 's/\\begin\{table\}(\[[^]]*\])?/&\\begingroup\\color{blue}/' \
            -e 's/\\end\{table\}/\\endgroup&/' \
            "$WORK_DIR/$f" > "$WORK_DIR/${f%.tex}_diff.tex"
        DIFFED_FILES="$DIFFED_FILES $f"
    fi
done

echo "Diffed: $(echo $DIFFED_FILES | wc -w | tr -d ' ') files"

# --- Create main_diff.tex ---
cd "$WORK_DIR"
cp main.tex main_diff.tex

for f in $DIFFED_FILES; do
    base="${f%.tex}"
    sed -i '' "s|\\\\input{${base}}|\\\\input{${base}_diff}|g" main_diff.tex
    sed -i '' "s|\\\\input{${f}}|\\\\input{${base}_diff.tex}|g" main_diff.tex
    find . -name '*_diff.tex' -exec sed -i '' \
        -e "s|\\\\input{${base}}|\\\\input{${base}_diff}|g" \
        -e "s|\\\\input{${f}}|\\\\input{${base}_diff.tex}|g" \
        {} +
done

# --- Insert DIF preamble ---
if [ "$SHOW_DEL" = "true" ]; then
    DEL_CMD='{\protect\color{red}\sout{#1}}'
else
    DEL_CMD='{}'
fi

cat > /tmp/dif_preamble.tex <<DIFEOF

%% overleaf-diff preamble
\\RequirePackage[normalem]{ulem}
\\providecommand{\\DIFaddtex}[1]{{\\protect\\color{blue}#1}}
\\providecommand{\\DIFdeltex}[1]{${DEL_CMD}}
\\providecommand{\\DIFadd}[1]{\\texorpdfstring{\\DIFaddtex{#1}}{#1}}
\\providecommand{\\DIFdel}[1]{\\texorpdfstring{\\DIFdeltex{#1}}{}}
\\providecommand{\\DIFaddbegin}{}
\\providecommand{\\DIFaddend}{}
\\providecommand{\\DIFdelbegin}{}
\\providecommand{\\DIFdelend}{}
\\providecommand{\\DIFmodbegin}{}
\\providecommand{\\DIFmodend}{}
\\providecommand{\\DIFaddFL}[1]{\\DIFadd{#1}}
\\providecommand{\\DIFdelFL}[1]{\\DIFdel{#1}}
\\providecommand{\\DIFaddbeginFL}{}
\\providecommand{\\DIFaddendFL}{}
\\providecommand{\\DIFdelbeginFL}{}
\\providecommand{\\DIFdelendFL}{}
DIFEOF

if grep -q '\\input{definition.tex}' main_diff.tex; then
    sed -i '' '/\\input{definition.tex}/r /tmp/dif_preamble.tex' main_diff.tex
elif grep -q '\\input{definition}' main_diff.tex; then
    sed -i '' '/\\input{definition}/r /tmp/dif_preamble.tex' main_diff.tex
else
    sed -i '' '/\\begin{document}/r /tmp/dif_preamble.tex' main_diff.tex
fi

# --- Compile ---
echo "Compiling..."
pdflatex -interaction=nonstopmode main_diff.tex > /dev/null 2>&1 || true
bibtex main_diff > /dev/null 2>&1 || true
pdflatex -interaction=nonstopmode main_diff.tex > /dev/null 2>&1 || true
pdflatex -interaction=nonstopmode main_diff.tex > /dev/null 2>&1 || true

if [ -f main_diff.pdf ]; then
    cp main_diff.pdf "$OUTPUT_DIR/$OUTPUT_NAME"
    echo "Output: $OUTPUT_DIR/$OUTPUT_NAME"
    if [ "$AUTO_OPEN" = "true" ] && command -v open &> /dev/null; then
        open "$OUTPUT_DIR/$OUTPUT_NAME"
    fi
else
    echo "ERROR: Compilation failed. Check $WORK_DIR/main_diff.log"
    exit 1
fi

rm -rf "$OLD_DIR" "$WORK_DIR"
echo "Done."

# shellcheck shell=bash

cd "$HOME/Documents/obsidian" || exit

IFS= read -r -d '' line < <(
    find . -type f -name '*.md' \
        -not -path './.git/*' \
        -not -path './.obsidian/*' \
        -not -path './.trash/*' \
        -printf '%T@ %p\0' |
        sort -zrn
) || exit 0

exec nvim -- "${line#* }"

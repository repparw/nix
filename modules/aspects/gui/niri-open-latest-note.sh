# shellcheck shell=bash

cd "$HOME/Documents/obsidian" || exit

note=""
while IFS= read -r line; do
    if [ -z "$note" ]; then
        note="${line#* }"
    fi
done < <(
    find . -type f -name '*.md' \
        -not -path './.git/*' \
        -not -path './.obsidian/*' \
        -not -path './.trash/*' \
        -printf '%T@ %p\n' |
        sort -nr
)

[ -n "$note" ] || exit 0

exec nvim -- "$note"
